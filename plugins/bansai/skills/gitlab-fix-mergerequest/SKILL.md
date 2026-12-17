---
name: gitlab-fix-mergerequest
description: >-
  Iteratively fixes the latest pipeline of a GitLab merge request until every
  job passes. Trigger for: a GitLab merge request, pipeline or job URL with
  "fix", "fais passer", "corrige", "repare", or "gitlab-fix-mergerequest". Add
  "jusqu'à épuisement", "débrouille-toi" or "par tous les moyens" to make it
  try every means before it stops. May push commits and start or cancel CI
  jobs. Never force-pushes, never plays manual jobs, never merges.
---

# gitlab-fix-mergerequest

Input: a GitLab merge request URL, pipeline URL or job URL. Output: a latest
pipeline where every job passes, or a report that names what blocks it. A
pipeline or job URL whose ref has no open merge request runs in no-MR mode: the
skill commits fixes locally and never pushes. Talk to the user in their
language.

## Modes

- **Default**: stop at the first blocker that section 7 lists, report it, and
  ask the user.
- **Exhaustion**: the user asked for it ("jusqu'à épuisement", "débrouille-toi",
  "par tous les moyens", or similar). A blocker then starts the ladder of
  section 7bis instead of a stop. The run ends when the ladder has no means
  left, or when a hard limit of section 7bis forbids the next step. The report
  lists each means with its outcome.

## Workflow

```mermaid
flowchart TD
    A{URL kind?} -->|job: its pipeline| R{Open MR of its ref?}
    A -->|pipeline| R
    A -->|merge request| B{Latest MR pipeline?}
    R -->|yes: use its URL| B
    R -->|none: no-MR mode| CK
    B -->|none| X[Stop and warn the user]
    B -->|found| CK[Check repo, branch and commit]
    CK --> C[Monitor until all jobs are terminal]
    C -->|job fails| L[Triage, fix the root cause, commit at once]
    L --> S{Error spreads to running jobs?}
    S -->|no, or no-MR mode| C
    S -->|yes, MR mode| Pc[Cancel unfinished jobs, push now, find the new pipeline]
    Pc --> C
    C -->|all terminal| Q{MR found?}
    Q -->|no: commits stay local, no push| H[Done: report]
    Q -->|yes| D{failed jobs?}
    D -->|no| E{final_set empty?}
    E -->|yes| H
    E -->|no| G[Retry final_set on this commit]
    G --> C
    D -->|yes| P[Cancel unfinished jobs and push, or retry infrastructure failures]
    P --> K[Find the new pipeline, cancel its running jobs outside rerun_set]
    K --> C
```

## Rules

- Never `git push --force`, `--no-verify`, `git commit --amend`, rebase,
  delete a branch or tag, edit CI variables, merge, or close the merge request.
- In no-MR mode, never push, and never retry or cancel a job.
- Cancel a job only in sections 5b.1 and 5b.6.
- Never play a manual job. Report the jobs in `left_out` and let the user decide.
- Commit messages describe the bug and its fix. They never name the pipeline,
  a job, or log content.
- The token never appears in output, files, commits, or reports. Logs stay in
  the session scratchpad, never in the repository.
- In exhaustion mode, the hard limits of section 7bis apply on top of these rules.

## 1. Check the start

1. The input must be a merge request URL, a pipeline URL or a job URL. For
   anything else (a branch name), stop and ask for one of the three. Parse host
   and project path. The token comes from the vault entry named after the host,
   so a host without an entry fails before any request is sent.
2. Run the script once. `<dir>` is a folder under the session scratchpad, named
   after the merge request iid or the pipeline id.
   - Merge request URL: `scripts/pipeline-state.ps1 -MergeRequestUrl <url> -LogDir <dir>`.
   - Pipeline URL: `scripts/pipeline-state.ps1 -PipelineUrl <url> -LogDir <dir>`.
     The script finds the open merge request of the pipeline ref through the
     GitLab API. If it stops because several open merge requests share the
     branch, ask the user for the merge request URL.
   - Job URL: `scripts/pipeline-state.ps1 -JobUrl <url> -LogDir <dir>`. The
     script reads the pipeline of the job through the API, then finds its open
     merge request as for a pipeline URL. The same stop applies.
3. After a pipeline or job URL, `merge_request` decides the mode:
   - not null: MR mode. Drop the pipeline or job URL and run the script again
     with `-MergeRequestUrl <merge_request.web_url>`, so the latest pipeline of
     the merge request is the one fixed, even when the job belongs to an older
     pipeline.
   - null: no-MR mode. The pipeline of the URL is the watched pipeline. For a
     job URL, the watched pipeline is the one of the report's `pipeline.web_url`,
     used as `<pipeline-url>` in section 2.
4. MR mode:
   - `pipeline` is null: the merge request has no pipeline. Stop and tell the
     user.
   - `merge_request.state` must be `opened`, and `source_project_id` must equal
     `target_project_id` (a fork cannot take the push). Otherwise stop.
   - `git rev-parse HEAD` must equal `merge_request.sha`, and
     `git symbolic-ref --short HEAD` must equal `merge_request.source_branch`.
     If not, stop and ask: fixes would land on another commit. If the branch is
     the project default branch, ask before any push.
5. No-MR mode: `git rev-parse HEAD` must equal `pipeline.sha`, and
   `git symbolic-ref --short HEAD` must equal `pipeline.ref`. If not (a tag, a
   bare commit, another branch), stop and ask.
6. `git remote get-url origin` must name the same project path. Otherwise stop.
7. `git -c core.quotePath=false status --porcelain -uall` must show nothing
   except files this run creates. If it shows unrelated changes, stop and ask.
8. Keep `pipeline.id` as the watched pipeline.

## 2. Monitor

Load the Monitor tool with ToolSearch (`select:Monitor`). Monitor runs its
command in bash, so the loop cannot be typed inline. Write it to a `.ps1` file
in the scratchpad, then start it with
`"C:/Program Files/PowerShell/7/pwsh.exe" -NoProfile -File "<file>.ps1"`.
Never prefix the command with `&` (bash rejects it), and do not rely on `pwsh`
being on PATH. `<skill dir>` is this skill's folder, shown as its base
directory when the skill loads.

The loop polls every 60 seconds. It prints one
`FAILED` line per failed job, and the script has already saved that job's log.
When `$rerunSet` holds a list of job names, it also prints one
`RUNNING_OUTSIDE_RERUN <name> id=<id>` line per job outside that list that
starts running. It ends with `ALL_TERMINAL`, or `TIMEOUT` after 6 hours.
`$scriptArgs` pins the watched pipeline (`-PipelineId` in MR mode,
`-PipelineUrl` in no-MR mode), so a pipeline created later does not replace it.

```powershell
# MR mode:
$scriptArgs = @('-MergeRequestUrl', '<merge-request-url>', '-PipelineId', <watched pipeline id>)
# No-MR mode:
# $scriptArgs = @('-PipelineUrl', '<pipeline-url>')
# Step 5b: $rerunSet = <rerun_set of the previous pipeline, as job names>
$rerunSet = $null
$logDir = '<scratchpad>/logs-<merge-request-iid or pipeline-id>'
$script = '<skill dir>/scripts/pipeline-state.ps1'
$pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'
$seen = @{}
$outside = @{}
$deadline = (Get-Date).AddHours(6)
while ($true) {
    $state = & $pwsh -NoProfile -File $script @scriptArgs -LogDir $logDir | ConvertFrom-Json
    foreach ($job in $state.jobs) {
        if ($job.status -eq 'failed' -and -not $seen.ContainsKey($job.id)) {
            $seen[$job.id] = $true
            "FAILED $($job.name) log=$($job.log)"
        }
        if ($rerunSet -and $job.status -eq 'running' -and $job.name -notin $rerunSet -and -not $outside.ContainsKey($job.id)) {
            $outside[$job.id] = $true
            "RUNNING_OUTSIDE_RERUN $($job.name) id=$($job.id)"
        }
    }
    if ($state.all_terminal) {
        'ALL_TERMINAL'
        break
    }
    if ((Get-Date) -gt $deadline) {
        'TIMEOUT'
        break
    }
    Start-Sleep -Seconds 60
}
```

Each `FAILED` line starts the triage (step 3) of that job at once, even while
other jobs run. A job that ends later gets the same treatment: if its error
was already found in another job's log or already fixed by a commit of this
run, it needs no new fix. The fix and commit (step 4) of a failed job follow
at once too, without waiting for `ALL_TERMINAL`.

When `ALL_TERMINAL` appears, run the script once more (still with
`$scriptArgs`). Keep its `failed`, `rerun_set`, `final_set` and `left_out`.
If `child_pipelines` is not empty, run the same loop on each child of the
same project and report each child separately. In MR mode the child is
`-PipelineId <child id>`, in no-MR mode `-PipelineUrl <child url>`.

## 3. Triage

Search the failed log with the Grep tool (case-insensitive, `error|fatal|
exception|assert|undefined|no such file|exit code`, 10 lines of context). Read
the first real error, not the cascade that follows it. Classify the failure:

- **Code, test, or CI config bug**: fix it (step 4).
- **Infrastructure**: runner or job timeout, disk full, Docker pull rate limit,
  network error, stuck job. No code change. Retry on the same commit (step 5a),
  at most twice per job name. In no-MR mode, report it and do not retry.
- **Missing variable, secret, or access right**: the repository cannot fix it.
  Stop and ask in default mode. In exhaustion mode, look for the value in the
  secret store and the sibling repositories first (section 7bis, steps 3 and 4).
- **Wrapper error only** (`vcpkg install failed`, `Configuring incomplete`,
  `cmake --build` returned an error, `make: ***`): the real error is in the
  tool's own log, which CI does not keep. Do not classify the job from the
  wrapper. Start section 7bis, step 1.
- Before a failure is called outside the repository or unexplained, run
  section 7bis, steps 1 to 3.
- A failure in an `allow_failure: true` job counts too. The goal is all green.
- Jobs with the same root cause form one group, with one fix and one commit. At
  most one commit per failed job.
- The error spreads when the root cause of the failure sits in code, config, or a
  step that unfinished jobs also use (a shared header or library, a toolchain or
  build-system file, a common CI job template or script, a shared image), and at
  least 3 unfinished jobs would hit it. Unfinished means not yet in a terminal
  status. Judge from the failed log and the CI file, which jobs run the same
  step. When in doubt, it does not spread. The criterion applies to a code or
  config fix only, never to an infrastructure retry, and only in MR mode.

## 4. Fix and commit, one group at a time

For each new root cause:

1. Read the failing code and its callers. Fix the root cause once, in the
   shared code.
2. For a code bug, add a regression test that fails without the fix. The
   project `CLAUDE.md` gives the build and test commands. Run the ones that work
   on this machine. Say in the report which checks only run in CI.
3. Stage the group's paths explicitly (`git add -- <path>`). Never `git add -A`
   or `git add .`.
4. Invoke the `bansai:git-commit-already-added` skill. It writes the message and
   creates the commit. Never write the message yourself.
5. Never bypass a hook. If a hook fails, fix its cause.

Commits stay local until a push in step 5. A push waits for `ALL_TERMINAL`,
except when the propagation criterion of section 3 holds after a commit: then
push at once (step 5b), while jobs still run. In no-MR mode they stay local for
good.

## 5. Next pipeline (MR mode only)

In no-MR mode, skip steps 5 and 6. When `ALL_TERMINAL` appears and every failed
job has been triaged, go to step 8 and stop. Do not push.

The script's `rerun_set` holds each failed job and all its upstream jobs,
recursively. The upstream jobs of a job are its `needs:`. A job without
`needs:` waits for every job of the earlier stages, which is GitLab's own rule.
Take it from the last snapshot of the pipeline that just ended.

**a. No commit (infrastructure failures only).** Retry every job of `rerun_set`
in the same pipeline (see `reference/gitlab-api.md`). Restart the monitor loop
on that pipeline with `$rerunSet` set to `$null`.

**b. At least one commit.** Pushed after `ALL_TERMINAL`, or at once when the
propagation criterion of section 3 holds. The CI restarts every job on the new
commit, so the unfinished jobs of the old pipeline are canceled first.

1. Cancel the unfinished jobs of the old pipeline. Run the script again for a
   fresh snapshot. Take the `id` of each job in `jobs` whose `status` is one of
   `created`, `pending`, `preparing`, `running`, `scheduled`,
   `waiting_for_callback`, `waiting_for_resource`. The script's `running` field
   also counts `canceling`, a job already being canceled. Cancel each job by id
   with the recipe in `reference/gitlab-api.md`. Never cancel a `manual`,
   `skipped`, `success`, `failed`, or `canceled` job. A cancel call that fails:
   check the job, when it already ended, note it and go on, otherwise stop and
   ask. Record each cancel for the report. After `ALL_TERMINAL`, nothing is left
   to cancel.
2. Stop the monitor loop of the old pipeline with TaskStop (the task id returned
   when Monitor started), if it still runs.
3. `git push origin <source_branch>`. Fast-forward only. If the push is
   rejected, stop and report. Never force.
4. Run the script without `-PipelineId` every 30 seconds, up to 5 minutes,
   until `pipeline.id` differs from the old one. Then wait until the jobs of
   that pipeline all exist and are `created`, `pending`, `running` or
   `scheduled` (manual and skipped jobs excepted). If the pipeline does not
   appear, or has no job after 5 minutes, stop and ask: a CI rule may have
   skipped it.
5. Start the monitor loop (section 2) on the new pipeline. After `ALL_TERMINAL`,
   set `$rerunSet` to the `rerun_set` of the old pipeline. After an early push,
   set it to `$null`: every job of the new pipeline is meant to run. Its first
   snapshot also covers the jobs that already run.
6. On each `RUNNING_OUTSIDE_RERUN` line, cancel the job it names (see
   `reference/gitlab-api.md`). Never cancel a job of `rerun_set`: the failed
   jobs need it. If a cancel call fails, check the job: when it already ended,
   note it and go on; otherwise stop and ask. Leave the other statuses alone: a
   `created` job is judged only after it leaves `created`, and `manual` or
   `skipped` jobs are never canceled. With `$rerunSet` null, the monitor prints
   no such line, so nothing is canceled here.
7. The jobs meant to run are the ones of `rerun_set`, or every job after an early
   push. Only their logs are analysed. Failures there go back to triage
   (step 3).

## 6. Final set (MR mode only)

When `ALL_TERMINAL` shows no failed job, the jobs that ran are green. Run the
script's `final_set` on this same commit: retry each job of that list whose
start is not manual. The list holds the jobs that never reached success on this
commit, which are `canceled` or `created` jobs, and `skipped` jobs blocked by
such jobs. `left_out` holds the manual jobs and the jobs excluded by their
rules. Report `left_out` and do not run it. Restart the monitor loop with
`$rerunSet` set to `$null`. A new failure goes back to step 3.

The run ends when `ALL_TERMINAL` shows no failed job and `final_set` is empty.
If that is already true at the first snapshot, report it and stop.

## 7. Stop and ask

In default mode, stop, report, and ask the user when:

- a check in step 1 fails, or the merge request has no pipeline.
- several open merge requests share the branch of the pipeline or job URL.
- a job fails again after a fix, or a fix attempt has failed twice.
- an infrastructure failure persists after two retries.
- the cause is a missing variable, secret, or access right.
- the `rerun_set` or `final_set` contains a manual job or a production deploy,
  publish, or release job.
- the push is rejected, or the pipeline of the new commit does not appear.
- five fix cycles have run without a green pipeline.

In exhaustion mode, none of these stops the run by itself. Each one starts
section 7bis. The run stops at the end of that ladder.

## 7bis. Exhaustion ladder

Run the steps in order. Log the outcome of each one: done, failed, or not
applicable, with the reason. Go back to step 1 whenever a step gives new
information.

1. **Real error.** Read the trace of every job that ran the same code, not only
   the failed one. Follow any path the log names, such as the tool's own log
   (for example a `buildtrees/.../*-out.log` file). Look for the same error in
   the other traces.
2. **Local reproduction.** Run the failing command on this machine, with the
   same tool, triplet, flags and steps. For a Linux CI image, use a container:
   start Docker Desktop when it is not running, which the user's global
   instructions allow. Put scratch files in the scratchpad.
3. **Source at the pinned commit.** Read the code the error points to, at the
   exact commit the build uses. Check sibling clones of the same project in the
   user's workspace (for example `c:\r\<project>`) for that commit, or a later
   fix.
4. **Existing solutions.** Search the user's other repositories for the same
   dependency, port, or CI step that already works (manifests, CI files,
   patches). Reuse the proven form.
5. **Candidate fixes.** Prove each candidate with a cheap check before any
   commit: a dry-run resolution, the failing compile unit, or a probe build in
   the scratchpad. Keep the candidates that pass.
6. **External sources.** Search the upstream issue trackers and documentation
   for the error text, with WebSearch.
7. **Fix in another repository.** When the root cause sits in another
   repository (a shared registry, a dependency's source), write the change as a
   patch in the scratchpad, verify it with a probe that uses it, and report it.
   Do not push to that repository.

Hard limits. No means justifies these:

- no force push, `--no-verify`, amend, rebase, merge, or CI variable edit;
- no manual job played, and no job canceled outside sections 5b.1 and 5b.6;
- no weakening of the CI to make a job pass: no removed feature, test, job or
  condition, no `allow_failure`, no skipped check;
- no push or commit in another repository, and no edit of a shared registry.

## 8. Report

In the user's language: the merge request (or that the pipeline ref has none),
each pipeline with its id and URL, the failed jobs and their root causes per
cycle, each commit (short hash and title), each push (in no-MR mode, say that
nothing was pushed), the final status, the jobs in `left_out`, and the checks
that were not run locally. Each job canceled in 5b.1 or 5b.6 is listed with its
id, its name, and why it was canceled.

In exhaustion mode, also: the ladder of section 7bis with the outcome of each
step, and the full path of each patch written in the scratchpad.

## Files

- `scripts/pipeline-state.ps1`: read-only snapshot, from a merge request,
  pipeline or job URL. Its JSON fields are
  `merge_request` (iid, state, source_branch, target_branch, sha,
  source_project_id, target_project_id, web_url, null in no-MR mode),
  `pipeline` (null when the merge request has none), `jobs` (id, name, stage, status, upstream, log), `failed`,
  `running`, `all_terminal`, `rerun_set`, `final_set`, `left_out`, and
  `child_pipelines`.
- `reference/gitlab-api.md`: lookups and write calls, with their verification
  status.
