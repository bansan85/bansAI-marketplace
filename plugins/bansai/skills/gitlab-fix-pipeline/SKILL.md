---
name: gitlab-fix-pipeline
description: >-
  Drives a failing GitLab CI pipeline to green from its URL, for example
  https://gitlab.example.com/<group>/<project>/-/pipelines/<id>. Monitors the running
  jobs, reads the log of each failed job as soon as it fails, fixes the root
  causes and makes one commit per root cause. Then it cancels the pipeline,
  pushes, cancels the jobs that the push started, and retries only the failed
  jobs with their upstream jobs. It repeats until every job passes, then runs
  the jobs that never ran on the final commit. Trigger for: a GitLab
  pipeline URL with "fix", "fais passer", "corrige", "repare", or
  "gitlab-fix-pipeline". Modifies code, creates commits, pushes, and starts or
  cancels CI jobs. Never force-pushes, never plays manual jobs, never merges.
---

# gitlab-fix-pipeline

Input: a GitLab pipeline URL. Output: a pipeline where every job
passes, or a report that names what blocks it. Talk to the user in their
language.

## Workflow

```mermaid
flowchart TD
    A[Check URL, repo and branch] --> B[Monitor until all jobs are terminal]
    B -->|job fails| L[Read its log now]
    L --> B
    B -->|all terminal| C{failed jobs?}
    C -->|no| D[Fix root causes, one commit each, or retry infra failures]
    D --> E[Re-run rerun_set, pushing first if committed]
    E --> B
    C -->|yes| F{final_set empty?}
    F -->|no| G[Retry final_set on this commit]
    G --> B
    F -->|yes| H[Done: report]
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

1. Parse the URL: host, project path, pipeline id. Stop if it is not a GitLab
   pipeline URL. The token comes from the vault entry named after the host, so
   a host without an entry fails before any request is sent.
2. Run `scripts/pipeline-state.ps1` once. Pass `-LogDir` as a folder under the
   session scratchpad, named after the pipeline id. Read `pipeline.ref` and
   `pipeline.sha`.
3. `git rev-parse HEAD` must equal `pipeline.sha`. If not, stop and ask: fixes
   would land on another commit.
4. Find the branch to push. For `refs/heads/<name>`, it is `<name>`. For
   `refs/merge-requests/<iid>/head`, it is the `source_branch` of that merge
   request (see `reference/gitlab-api.md`). A tag or a bare commit cannot take
   a push: stop. The branch must be the current local branch
   (`git symbolic-ref --short HEAD`). If it is the project default branch, ask
   before any push.
5. `git remote get-url origin` must name the same project path. Otherwise stop.
6. `git -c core.quotePath=false status --porcelain -uall` must show nothing
   except files this run creates. If it shows unrelated changes, stop and ask.

## 2. Monitor

Load the Monitor tool with ToolSearch (`select:Monitor`). Run the loop below as
a PowerShell script in Monitor. It polls every 60 seconds. It prints one
`FAILED` line per failed job, and the script has already saved that job's log.
It ends with `ALL_TERMINAL`, or `TIMEOUT` after 6 hours.

```powershell
$url = '<pipeline-url>'
$logDir = '<scratchpad>/logs-<pipeline-id>'
$script = "${CLAUDE_SKILL_DIR}/scripts/pipeline-state.ps1"
$seen = @{}
$deadline = (Get-Date).AddHours(6)
while ($true) {
    $state = pwsh -NoProfile -File $script -PipelineUrl $url -LogDir $logDir | ConvertFrom-Json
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

Read a failed log as soon as its `FAILED` line appears, even while other jobs
run. Analyse only after `ALL_TERMINAL`, because one root cause often explains
several failures. If `child_pipelines` is not empty, run the same loop on each
child URL and report each child pipeline separately.

## 3. Triage

Search each failed log with the Grep tool (case-insensitive, `error|fatal|
exception|assert|undefined|no such file|exit code`, 10 lines of context). Read
the first real error, not the cascade that follows it. Classify each failure:

- **Code, test, or CI config bug**: fix it (step 4).
- **Infrastructure**: runner or job timeout, disk full, Docker pull rate limit,
  network error, stuck job. No code change. Retry on the same commit (step 5a),
  at most twice per job name.
- **Missing variable, secret, or access right**: the repository cannot fix it.
  Stop and ask.
- A failure in an `allow_failure: true` job counts too. The goal is all green.
- Failures with the same root cause form one group, with one fix and one commit.

## 4. Fix and commit, one group at a time

For each group, in dependency order:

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

## 5. Re-run

The script's `rerun_set` holds each failed job and all its upstream jobs,
recursively. The upstream jobs of a job are its `needs:`. A job without
`needs:` waits for every job of the earlier stages, which is GitLab's own rule.

**a. No commit (infrastructure only).** Retry every job of `rerun_set` in the
current pipeline (see `reference/gitlab-api.md`). Restart the monitor loop.

**b. At least one commit.**

1. Cancel the current pipeline. Wait until `running` in the script output is empty.
2. `git push origin <branch>`. Fast-forward only. If the push is rejected,
   stop and report. Never force.
3. Find the pipeline of the new commit on the same ref. Wait up to 5 minutes.
   If it does not appear, stop and ask: a CI rule may have skipped it.
4. Cancel every job of that pipeline that is `created`, `pending`, or
   `running`. Wait until none is running.
5. Retry each job of `rerun_set` in that pipeline, matched by name. A name
   missing from the pipeline: stop and report.
6. Restart the monitor loop on the new pipeline.

## 6. Final set

When `ALL_TERMINAL` shows no failed job, the pipeline is green for the jobs
that ran. Run the script's `final_set` on this same commit: retry each job of
that list. It holds the jobs that never reached success on this commit, which
are `canceled` or `created` jobs, and `skipped` jobs blocked by such jobs.
`left_out` holds the manual jobs and the jobs excluded by their rules. Report
`left_out` and do not run it. Restart the monitor loop. A new failure goes back
to step 3.

The run ends when `ALL_TERMINAL` shows no failed job and `final_set` is empty.

## 7. Stop and ask

Stop, report, and ask the user when:

- a check in step 1 fails.
- a job fails again after a fix, or a fix attempt has failed twice.
- an infrastructure failure persists after two retries.
- the cause is a missing variable, secret, or access right.
- the `rerun_set` or `final_set` contains a manual job or a production deploy,
  publish, or release job.
- the push is rejected, or the pipeline of the new commit does not appear.
- five fix cycles have run without a green pipeline.

## 8. Report

In the user's language: each pipeline with its id and URL, the failed jobs and
their root causes per cycle, each commit (short hash and title), each push, the
final status, the jobs in `left_out`, and the checks that were not run locally.

## Files

- `scripts/pipeline-state.ps1`: read-only snapshot. Its JSON fields are
  `pipeline`, `jobs` (id, name, stage, status, upstream, log), `failed`,
  `running`, `all_terminal`, `rerun_set`, `final_set`, `left_out`, and
  `child_pipelines`.
- `reference/gitlab-api.md`: lookups and write calls, with their verification
  status.
