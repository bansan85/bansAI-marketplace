---
name: gitlab-fix-mergerequest
description: >-
  Fixes the latest pipeline of a GitLab merge request until it is green. The
  user must give a merge request URL, for example
  https://gitlab.example.com/<group>/<project>/-/merge_requests/<iid>. Finds the
  latest pipeline of the merge request and stops if there is none or if it
  already passes. Otherwise it reads the log of each failed job as soon as the
  job ends, fixes the root causes and makes one commit per root cause. When
  every job has ended, it pushes the branch, cancels the jobs of the new
  pipeline that did not fail before (except the jobs the failed ones need), and
  checks only the logs of the jobs that failed before. It repeats until
  stable, then runs the canceled jobs on the final commit. Trigger for: a GitLab
  merge request URL with "fix", "fais passer", "corrige", "repare", or
  "gitlab-fix-mergerequest". Modifies code, creates commits, pushes, and starts
  or cancels CI jobs. Never force-pushes, never plays manual jobs, never
  merges.
---

# gitlab-fix-mergerequest

Input: a GitLab merge request URL. Output: a latest pipeline where every job
passes, or a report that names what blocks it. Talk to the user in their
language.

## Workflow

```mermaid
flowchart TD
    A[Check MR URL, repo and branch] --> B{Latest MR pipeline?}
    B -->|none| X[Stop and warn the user]
    B -->|found| C[Monitor until all jobs are terminal]
    C -->|job fails| L[Read its log, fix a new root cause, commit]
    L --> C
    C -->|all terminal| D{failed jobs?}
    D -->|no| E{final_set empty?}
    E -->|yes| H[Done: report]
    E -->|no| G[Retry final_set on this commit]
    G --> C
    D -->|yes| P[Push, or retry infrastructure failures]
    P --> N[Find the new pipeline, check its jobs are created]
    N --> K[Cancel the jobs outside rerun_set]
    K --> C
```

## Rules

- Never `git push --force`, `--no-verify`, `git commit --amend`, rebase,
  delete a branch or tag, edit CI variables, merge, or close the merge request.
- Never play a manual job. Report the jobs in `left_out` and let the user decide.
- Commit messages describe the bug and its fix. They never name the pipeline,
  a job, or log content.
- The token never appears in output, files, commits, or reports. Logs stay in
  the session scratchpad, never in the repository.

## 1. Check the start

1. The user must give a merge request URL. If the input is anything else (a
   pipeline URL, a job URL, a branch name), stop and ask for the merge request
   URL. Parse host, project path and merge request iid. The token comes from the
   vault entry named after the host, so a host without an entry fails before
   any request is sent.
2. Run `scripts/pipeline-state.ps1 -MergeRequestUrl <url> -LogDir <dir>` once.
   `<dir>` is a folder under the session scratchpad, named after the merge
   request iid.
3. `pipeline` is null: the merge request has no pipeline. Stop and tell the
   user.
4. `merge_request.state` must be `opened`, and `source_project_id` must equal
   `target_project_id` (a fork cannot take the push). Otherwise stop.
5. `git rev-parse HEAD` must equal `merge_request.sha`, and
   `git symbolic-ref --short HEAD` must equal `merge_request.source_branch`.
   If not, stop and ask: fixes would land on another commit. If the branch is
   the project default branch, ask before any push.
6. `git remote get-url origin` must name the same project path. Otherwise stop.
7. `git -c core.quotePath=false status --porcelain -uall` must show nothing
   except files this run creates. If it shows unrelated changes, stop and ask.
8. Keep `pipeline.id` as the watched pipeline.

## 2. Monitor

Load the Monitor tool with ToolSearch (`select:Monitor`). Run the loop below as
a PowerShell script in Monitor. It polls every 60 seconds. It prints one
`FAILED` line per failed job, and the script has already saved that job's log.
It ends with `ALL_TERMINAL`, or `TIMEOUT` after 6 hours. `-PipelineId` pins the
pipeline, so a pipeline created later does not replace it.

```powershell
$url = '<merge-request-url>'
$pipelineId = <watched pipeline id>
$logDir = '<scratchpad>/logs-<merge-request-iid>'
$script = "${CLAUDE_SKILL_DIR}/scripts/pipeline-state.ps1"
$seen = @{}
$deadline = (Get-Date).AddHours(6)
while ($true) {
    $state = pwsh -NoProfile -File $script -MergeRequestUrl $url -PipelineId $pipelineId -LogDir $logDir | ConvertFrom-Json
    foreach ($job in $state.jobs) {
        if ($job.status -eq 'failed' -and -not $seen.ContainsKey($job.id)) {
            $seen[$job.id] = $true
            "FAILED $($job.name) log=$($job.log)"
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
run, it needs no new fix.

When `ALL_TERMINAL` appears, run the script once more (still with
`-PipelineId`). Keep its `failed`, `rerun_set`, `final_set` and `left_out`.
If `child_pipelines` is not empty, run the same loop on each child of the
same project (`-PipelineId <child id>`) and report each child separately.

## 3. Triage

Search the failed log with the Grep tool (case-insensitive, `error|fatal|
exception|assert|undefined|no such file|exit code`, 10 lines of context). Read
the first real error, not the cascade that follows it. Classify the failure:

- **Code, test, or CI config bug**: fix it (step 4).
- **Infrastructure**: runner or job timeout, disk full, Docker pull rate limit,
  network error, stuck job. No code change. Retry on the same commit (step 5a),
  at most twice per job name.
- **Missing variable, secret, or access right**: the repository cannot fix it.
  Stop and ask.
- A failure in an `allow_failure: true` job counts too. The goal is all green.
- Jobs with the same root cause form one group, with one fix and one commit. At
  most one commit per failed job.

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

Commits stay local until step 5b. Never push while a job still runs.

## 5. Next pipeline

The script's `rerun_set` holds each failed job and all its upstream jobs,
recursively. The upstream jobs of a job are its `needs:`. A job without
`needs:` waits for every job of the earlier stages, which is GitLab's own rule.
Take it from the last snapshot of the pipeline that just ended.

**a. No commit (infrastructure failures only).** Retry every job of `rerun_set`
in the same pipeline (see `reference/gitlab-api.md`). Restart the monitor loop
on that pipeline.

**b. At least one commit.**

1. `git push origin <source_branch>`. Fast-forward only. If the push is
   rejected, stop and report. Never force.
2. Run the script without `-PipelineId` every 30 seconds, up to 5 minutes,
   until `pipeline.id` differs from the old one. Then wait until the jobs of
   that pipeline all exist and are `created`, `pending`, `running` or
   `scheduled` (manual and skipped jobs excepted). If the pipeline does not
   appear, or has no job after 5 minutes, stop and ask: a CI rule may have
   skipped it.
3. Cancel every job of the new pipeline that is not in `rerun_set` and is
   `created`, `pending`, `running`, or `scheduled`. Never cancel a job of
   `rerun_set`: it holds the jobs the failed ones need. Wait until each
   canceled job is terminal.
4. Restart the monitor loop on the new pipeline. Only the jobs of `rerun_set`
   run, so only their logs are analysed. A failure there goes back to step 3,
   and the push waits for `ALL_TERMINAL`.

## 6. Final set

When `ALL_TERMINAL` shows no failed job, the jobs that ran are green. Run the
script's `final_set` on this same commit: retry each job of that list. It holds
the jobs that never reached success on this commit, which are `canceled` or
`created` jobs, and `skipped` jobs blocked by such jobs. `left_out` holds the
manual jobs and the jobs excluded by their rules. Report `left_out` and do not
run it. Restart the monitor loop. A new failure goes back to step 3.

The run ends when `ALL_TERMINAL` shows no failed job and `final_set` is empty.
If that is already true at the first snapshot, report it and stop.

## 7. Stop and ask

Stop, report, and ask the user when:

- a check in step 1 fails, or the merge request has no pipeline.
- a job fails again after a fix, or a fix attempt has failed twice.
- an infrastructure failure persists after two retries.
- the cause is a missing variable, secret, or access right.
- the `rerun_set` or `final_set` contains a manual job or a production deploy,
  publish, or release job.
- the push is rejected, or the pipeline of the new commit does not appear.
- five fix cycles have run without a green pipeline.

## 8. Report

In the user's language: the merge request, each pipeline with its id and URL,
the failed jobs and their root causes per cycle, each commit (short hash and
title), each push, the final status, the jobs in `left_out`, and the checks
that were not run locally.

## Files

- `scripts/pipeline-state.ps1`: read-only snapshot. Its JSON fields are
  `merge_request` (iid, state, source_branch, target_branch, sha,
  source_project_id, target_project_id), `pipeline` (null when the merge
  request has none), `jobs` (id, name, stage, status, upstream, log), `failed`,
  `running`, `all_terminal`, `rerun_set`, `final_set`, `left_out`, and
  `child_pipelines`.
- `reference/gitlab-api.md`: lookups and write calls, with their verification
  status.
