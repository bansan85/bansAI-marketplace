---
name: github-fix-actions
description: >-
  Iteratively fixes the latest workflow runs of a GitHub pull request until
  every job passes. Trigger for: a GitHub pull request, Actions run or job URL
  (github.com, for the owner bansan85) with "fix", "fais passer", "corrige",
  "repare", or "github-fix-actions". Add "jusqu'à épuisement", "débrouille-toi"
  or "par tous les moyens" to make it try every means before it stops. Trigger
  also for a github.com commit URL of the owner bansan85 with a verification verb ("vérifie",
  "verifie", "check", "verify") to confirm that every job of the commit passed,
  with no change made. May push commits, rerun jobs, and cancel runs. Never
  force-pushes, never approves a deployment, never merges.
---

# github-fix-actions

Input: a GitHub pull request URL, Actions run URL, job URL or commit URL, on
github.com, for the owner bansan85 only. Output: a latest run set where every
job passes, or a report that names what blocks it. The run set is every
workflow run of the watched commit, whatever its event. A run, job or commit
URL whose branch has no open pull request runs in no-PR mode: the skill commits
fixes locally and never pushes. Talk to the user in their language.

## Modes

- **PR mode**: the input resolves to an open pull request. Commits can be pushed.
- **No-PR mode**: the branch of the input has no open pull request. Commits stay
  local, nothing is pushed, nothing is rerun or canceled.
- **Verification**: a commit URL with a verification verb. The skill reads,
  triages and reports. It never fixes, checks out, pushes, reruns or cancels.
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
    A{URL kind?} -->|run, job or commit| R{Open PR of its branch?}
    A -->|pull request| B{Runs of its head commit?}
    R -->|yes: use its URL| B
    R -->|none: no-PR mode| CK
    B -->|none| X[Stop and warn the user]
    B -->|found| CK[Check repo, branch and commit]
    CK --> C[Monitor until all jobs are terminal]
    C -->|job fails| L[Read its log, triage the root cause]
    L -->|verification: triage only, no change| C
    L -->|other modes: fix and commit at once| S{Error spreads to running jobs?}
    S -->|yes, PR mode: cancel unfinished runs, push now| K[Find the new run set]
    S -->|no, or no-PR mode| C
    C -->|all terminal| V{Verification mode?}
    V -->|yes: report and stop, no change| H[Stop and report]
    V -->|no| Q{PR found?}
    Q -->|no: commits stay local, no push| H
    Q -->|yes| D{failed jobs?}
    D -->|no| E{final_set empty?}
    E -->|yes| H
    E -->|no| G[Rerun final_set on this commit]
    G --> C
    D -->|yes| P[Push, or rerun infrastructure failures]
    P --> K
    K --> C
```

## Rules

- No `git push --force`, `--no-verify`, `git commit --amend`, rebase, deleting a
  branch or tag, editing Actions secrets or variables, merging, closing the pull
  request, enabling auto-merge, or changing its draft state.
- In no-PR mode, the skill pushes nothing, reruns nothing, and cancels nothing.
- In verification mode, nothing changes: no fix, checkout, push, rerun, or cancel.
- The skill cancels runs only in section 5c, because a cancel also stops every
  unfinished job of that run. It cancels only when the propagation criterion of
  section 3 holds.
- The skill never approves an environment or a fork run. Report the waiting jobs
  in `left_out` and let the user decide.
- Workflows are never started by hand (`workflow_dispatch`, `repository_dispatch`).
- Commit messages describe the bug and its fix. They never name the run, a job,
  or log content.
- The token never appears in output, files, commits, or reports. Logs stay in
  the session scratchpad, never in the repository.
- In exhaustion mode, the hard limits of section 7bis apply on top of these rules.

## 1. Check the start

1. The input must be a pull request URL, a run URL, a job URL or a commit URL
   (`/commit/<sha>`, with or without `/checks`) on github.com. Its owner must be
   `bansan85`: the script refuses any other owner, so for another owner, stop and
   ask. For anything else (a branch name, a checks-only URL, another host), stop
   and ask for a pull request, run, job or commit URL. Parse the host, owner and
   repository. The token comes from the vault entry named `github.com`, so a
   missing entry fails before any request is sent.
2. Run the script once. `<dir>` is a folder under the session scratchpad, named
   after the pull request number or the run id.
   - Pull request URL: `scripts/run-state.ps1 -PullRequestUrl <url> -LogDir <dir>`.
   - Run URL: `scripts/run-state.ps1 -RunUrl <url> -LogDir <dir>`. The script
     finds the open pull request of the run's branch through the GitHub API. If
     it stops because several open pull requests share the branch, ask the user
     for the pull request URL.
   - Job URL: `scripts/run-state.ps1 -JobUrl <url> -LogDir <dir>`. The script
     reads the run of the job, then finds its open pull request as for a run URL.
     The same stop applies.
   - Commit URL: `scripts/run-state.ps1 -CommitUrl <url> -LogDir <dir>`. The
     script reads the runs of the commit, then the open pull request of their
     branch whose head is that commit.
3. After a run, job or commit URL, `pull_request` decides the mode:
   - not null: PR mode. Drop the run, job or commit URL and run the script again
     with `-PullRequestUrl <pull_request.web_url>`, so the head commit of the
     pull request is the one fixed, even when the job belongs to an older run.
   - null: no-PR mode. The commit of the run or commit URL is the watched commit.
     Keep its `head_sha` and pin the monitor on it (section 2).
4. PR mode: a verification run skips the HEAD and branch checks of items 4 and
   5, and the checks of items 6 and 7, because they guard a fix or a push. The
   other checks of this item still run.
   - `pull_request.state` must be `open`, and `pull_request.same_repository` must
     be `true` (a fork cannot take the push). Otherwise stop.
   - `runs_found` must be `true`. Otherwise the commit has no workflow run: stop
     and tell the user.
   - `git rev-parse HEAD` must equal `head_sha`, and `git symbolic-ref --short HEAD`
     must equal `pull_request.head_ref`. If not, stop and ask: fixes would land on
     another commit. If the branch is the default branch of the repository, ask
     before any push.
5. No-PR mode: `git rev-parse HEAD` must equal `head_sha`, and
   `git symbolic-ref --short HEAD` must equal the `head_branch` of the run. If not
   (a tag, a bare commit, another branch), stop and ask.
6. `git remote get-url origin` must name the same repository, case-insensitive,
   over HTTPS or SSH. Otherwise stop.
7. `git -c core.quotePath=false status --porcelain -uall` must show nothing
   except files this run creates. If it shows unrelated changes, stop and ask.
8. Keep `head_sha` as the watched commit.

## 2. Monitor

Load the Monitor tool with ToolSearch (`select:Monitor`). Monitor runs its
command in bash, so the loop cannot be typed inline. Write it to a `.ps1` file
in the scratchpad, then start it with
`"C:/Program Files/PowerShell/7/pwsh.exe" -NoProfile -File "<file>.ps1"`.
Never prefix the command with `&` (bash rejects it), and do not rely on `pwsh`
being on PATH. `<skill dir>` is this skill's folder, shown as its base
directory when the skill loads.

The loop polls every 60 seconds. Each failed job prints one `FAILED` line, and
the script has already saved its log. A job that waits for an environment
approval prints one `WAITING_APPROVAL` line. Each blocked run prints one
`BLOCKED_RUN` line. The loop ends with `ALL_TERMINAL`, or with `TIMEOUT` after
6 hours. `$scriptArgs` pins the watched commit with
`-HeadSha` or with a commit URL, so a commit pushed later does not replace it.

```powershell
# PR mode:
$scriptArgs = @('-PullRequestUrl', '<pull-request-url>', '-HeadSha', '<watched sha>')
# No-PR mode:
# $scriptArgs = @('-RunUrl', '<run-url>', '-HeadSha', '<watched sha>')
# Commit mode: $scriptArgs = @('-CommitUrl', '<commit-url>')
$logDir = '<scratchpad>/logs-<pull-request-number or run-id>'
$script = '<skill dir>/scripts/run-state.ps1'
$pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'
$seen = @{}
$waiting = @{}
$blocked = @{}
$deadline = (Get-Date).AddHours(6)
while ($true) {
    $state = & $pwsh -NoProfile -File $script @scriptArgs -LogDir $logDir | ConvertFrom-Json
    foreach ($job in $state.jobs) {
        if ($null -ne $job.log -and -not $seen.ContainsKey($job.id)) {
            $seen[$job.id] = $true
            "FAILED $($job.label) log=$($job.log)"
        }
        $isWaiting = $job.status -eq 'waiting' -or $job.conclusion -eq 'action_required'
        if ($isWaiting -and -not $waiting.ContainsKey($job.id)) {
            $waiting[$job.id] = $true
            "WAITING_APPROVAL $($job.label) id=$($job.id)"
        }
    }
    foreach ($runId in $state.blocked_run_ids) {
        if (-not $blocked.ContainsKey($runId)) {
            $blocked[$runId] = $true
            $run = $state.runs | Where-Object { $_.id -eq $runId }
            "BLOCKED_RUN $($run.name) id=$runId url=$($run.web_url)"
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
other jobs run. Its fix and commit (step 4) follow at once too, without waiting
for `ALL_TERMINAL`. A job that ends later gets the same treatment: if its error
was already found in another job's log or already fixed by a commit of this
run, it needs no new fix.

When `ALL_TERMINAL` appears, run the script once more (still with
`$scriptArgs`). Keep its `failed`, `failed_run_ids`, `blocked_run_ids`,
`final_set` and `left_out`. `final_set` and `left_out` hold job ids.
Reusable workflows appear as jobs of their caller's run, and every other run of
the commit is already in the set, so this one loop covers them all.

## 3. Triage

Search the failed log with the Grep tool (case-insensitive,
`##\[error\]|error|fatal|exception|assert|undefined|no such file|exit code`, 10
lines of context). Read the first real error, before the cascade that follows
it. Classify the failure:

- **Code, test, or workflow file bug**: fix it (step 4).
- **Infrastructure**: runner lost or shut down ("lost communication", "received
  a shutdown signal", "not acquired"), job timeout with no code cause, disk
  full, Docker pull rate limit, network error, stuck job. No code change. Rerun
  the failed jobs of the run (step 5a), at most twice per job label. In no-PR
  mode, report it and do not rerun.
- **Missing secret, variable, or access right**: the repository cannot fix it.
  A missing secret expands to an empty value, so the error often shows up in a
  later step. Check each `secrets.<NAME>` and `vars.<NAME>` reference of the
  workflow file against the secret and variable names of the repository (names
  only, see `reference/github-api.md`). Stop and ask in default mode. In
  exhaustion mode, look for the value in the secret store and the sibling
  repositories first (section 7bis, steps 3 and 4).
- **Startup failure** (a run with no job, or an invalid workflow file): read the
  error on the run page (`web_url`) or in the check runs of the commit (see
  `reference/github-api.md`). Fix the workflow file. If no message can be read,
  stop and ask for it.
- **Blocked run** (its id is in `blocked_run_ids`, no job ran): open its
  `web_url`. A startup failure or an invalid workflow file: fix the workflow
  file (step 4). With conclusion `action_required`, the run waits for an
  approval. Report it and ask. Never approve. Any other conclusion
  (`cancelled`, `timed_out`, `stale`): report it, stop and ask.
- **Wrapper error only** (`vcpkg install failed`, `Configuring incomplete`,
  `cmake --build` returned an error, `make: ***`): the real error is in the
  tool's own log, which CI does not keep. Do not classify the job from the
  wrapper. Start section 7bis, step 1.
- **Non-Actions check** (a check run from an external app): report only. The
  skill cannot fix it.
- Before a failure is called outside the repository or unexplained, run section
  7bis, steps 1 to 3.
- A failure counts even when the workflow marks the job `continue-on-error:
  true`. The goal is all green.
- Jobs with the same root cause form one group, with one fix and one commit. At
  most one commit per failed job.
- In verification mode, triage each failed job from its log, read only, and report
  its root cause. Do not fix.
- The error spreads when the root cause of the failure sits in code, config, or a
  step that unfinished jobs also use (a shared header or library, a toolchain or
  build-system file, a common workflow step, a shared image or action), and at
  least 3 unfinished jobs would hit it. Unfinished means not yet completed. Judge
  from the failed log and the workflow file, which jobs run the same step. When in
  doubt, it does not spread. The criterion applies to a code or config fix only,
  never to an infrastructure rerun, and only in PR mode.

## 4. Fix and commit, one group at a time

Before the first fix, the HEAD and branch checks of section 1 must pass. If they
fail, stop and ask for a checkout of the commit.

For each new root cause:

1. Read the failing code and its callers. Fix the root cause once, in the
   shared code.
2. For a code bug, add a regression test that fails without the fix. The
   project `CLAUDE.md` gives the build and test commands. Run the ones that work
   on this machine. Say in the report which checks only run in CI.
3. Add the group's paths explicitly (`git add -- <path>`). Never `git add -A`
   or `git add .`.
4. Invoke the `bansai:git-commit-already-added` skill. It writes the message and
   creates the commit. Never write the message yourself.
5. Never bypass a hook. If a hook fails, fix its cause.

Commits stay local until a push in step 5b or 5c. Only step 5c pushes while a job
still runs. After each commit, check the propagation criterion of section 3, and
go to step 5c when it holds. In no-PR mode they stay local for good.

## 5. Next run set (PR mode only)

In no-PR mode, skip steps 5 and 6. When `ALL_TERMINAL` appears and every failed
job has been triaged, go to step 8 and stop. Do not push.

A rerun of a job also reruns the jobs that depend on it, and the rerun calls in
`reference/github-api.md` already include them. The script does not read the
workflow file, so no dependency list is built. Take `failed_run_ids` from the
last snapshot of the run set that just ended.

**a. No commit (infrastructure failures only).** For each id of
`failed_run_ids`, rerun the failed jobs of that run (recipe "rerun failed jobs
of a run" in `reference/github-api.md`). Restart the monitor loop on that commit
with the same `-HeadSha`.

**b. At least one commit.**

1. `git push origin <head_ref>`. Fast-forward only. If the push is rejected,
   stop and report. Never force.
2. Run the script with `-PullRequestUrl` and without `-HeadSha` every 30 seconds,
   up to 5 minutes, until `head_sha` differs from the old one and `runs_found` is
   `true`. Then wait until `active_runs_without_jobs` is empty. If no run
   appears within 5 minutes, stop and ask: a `paths-ignore` or branch filter in
   the workflow may have skipped it.
3. Start the monitor loop (section 2) on the new commit, with `-HeadSha` set to
   the new `head_sha`. Its first snapshot also covers the jobs that already run.
4. No cancel of the new runs, in 5b or 5c. A cancel also stops the jobs the fix
   needs, so every job of the new runs runs. The report states this, because it
   costs more CI time.
5. Every job of the new runs is meant to run, so a failure in any of them goes
   back to triage (step 3). A push in 5b waits for `ALL_TERMINAL`, and a push in
   5c does not.

**c. Propagation (PR mode only).** Use it when the propagation criterion of
section 3 holds after a commit of step 4. Steps, in order:

1. Cancel the unfinished runs of the watched commit. Collect the `run_id` of each
   job in `jobs` of the last snapshot whose `status` is not `completed`, and add
   each id in `active_runs_without_jobs`. Cancel each run once with the recipe
   "Cancel a run" in `reference/github-api.md`. Log each call with its HTTP
   status. A run that already ended is fine: note it and go on. Never cancel a
   run of another commit.
2. Stop the monitor loop of the old commit with TaskStop (the task id returned
   when Monitor started).
3. Push as in 5b.1 (`git push origin <head_ref>`, fast-forward only, never force).
4. Run 5b steps 2 and 3 (wait for the new run set, start the monitor on the new
   `head_sha`). Do not cancel any run of the new run set, as step 5b.4 says.
5. A failure in the new run set goes back to triage (step 3), as in 5b.5.

## 6. Final set (PR mode only)

When `ALL_TERMINAL` shows no failed job, the jobs that ran are green. Run the
script's `final_set` on this same commit: rerun each JOB ID in `final_set`
(never a label), with the recipe "rerun one job" in
`reference/github-api.md`. The rerun also covers the dependent jobs.
`left_out` holds the waiting jobs, which need an environment approval. Do not
rerun them, and report them. Restart the monitor loop with the same `-HeadSha`.
A new failure goes back to step 3.

The run ends when `ALL_TERMINAL` shows no failed job, `blocked_run_ids` is
empty and `final_set` is empty. A waiting job in `left_out` is reported and does
not block the end. If that is
already true at the first snapshot, report it and stop.

## 7. Stop and ask

In default mode, stop, report, and ask the user when:

- a check in step 1 fails, or the head commit has no workflow run.
- several open pull requests share the branch of the run or job URL.
- a job fails again after a fix, or a fix attempt has failed twice.
- an infrastructure failure persists after two reruns.
- the cause is a missing variable, secret, or access right.
- a rerun would start a deploy, publish, or release job, or a job the fix needs
  waits for environment approval.
- the push is rejected, or the push creates no run within 5 minutes.
- a startup failure has no readable message.
- a run in `blocked_run_ids` that section 3 cannot fix.
- five fix cycles have run without a green run set.

In exhaustion mode, none of these stops the run by itself. Each one starts
section 7bis. The run stops at the end of that ladder.

## 7bis. Exhaustion ladder

Run the steps in order. Log the outcome of each one: done, failed, or not
applicable, with the reason. Go back to step 1 whenever a step gives new
information.

1. **Real error.** Read the trace of every job that ran the same code, not only
   the failed one. Follow any path the log names, such as the tool's own log
   (for example a `buildtrees/.../*-out.log` file). Look for the same error in
   the other traces. List the artifacts of the run (see
   `reference/github-api.md`) and download a zip when the workflow uploads its
   tool logs.
2. **Local reproduction.** Run the failing command on this machine, with the
   same tool, triplet, flags and steps. For a Linux CI image, use a container:
   start Docker Desktop when it is not running, which the user's global
   instructions allow. Put scratch files in the scratchpad.
3. **Source at the pinned commit.** Read the code the error points to, at the
   exact commit the build uses (the run's `head_sha`). Check sibling clones of
   the same project in the user's workspace (for example `c:\r\<project>`) for
   that commit, or a later fix.
4. **Existing solutions.** Search the user's other repositories (sibling clones
   such as `c:\r\<project>`) for the same dependency, port, action, or workflow
   step that already works (manifests, workflow files, patches). Reuse the
   proven form.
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

- No force push, `--no-verify`, amend, rebase, merge, or edit of an Actions
  secret or variable.
- No environment approval, no fork run approval, no workflow started by hand,
  and no run canceled outside section 5c.
- No weakening of the CI to make a job pass. No removed feature, test, job or
  condition, no `continue-on-error`, and no skipped check.
- No push or commit in another repository, and no edit of a shared registry.

## 8. Report

In the user's language: the pull request (or that the branch has none), the
watched commit, each run with its id and URL, the failed jobs and their root
causes per cycle, each rerun call (run or job id), each commit (short hash and
title), each push (in no-PR mode, say that nothing was pushed), the final
status, the waiting jobs in `left_out`, and the checks that were not run
locally. After a push in 5b, say that no run was canceled and that the jobs of
the new runs ran, which costs more CI time. For a push in 5c, list each canceled
run id with its HTTP status, and say which unfinished jobs it stopped.

In exhaustion mode, also: the ladder of section 7bis with the outcome of each
step, and the full path of each patch written in the scratchpad.

In verification mode: the state of each job (green, or failed with its root
cause), the commit and its pull request if any, and that nothing was changed.
Then ask whether to fix.

## Files

- `SKILL.md`: this procedure.
- `scripts/run-state.ps1`: read-only snapshot, from a pull request, run, job or
  commit URL, given as `-PullRequestUrl`, `-RunUrl`, `-JobUrl` or `-CommitUrl`.
  Its JSON fields are `pull_request` (null when the branch has no open pull
  request), `head_sha`, `runs` (id, name, event, status, conclusion,
  run_attempt, head_branch, path, web_url), `jobs` (id, run_id, workflow_name,
  name, label, status, conclusion, run_attempt, web_url, log), `runs_found`,
  `running`, `active_runs_without_jobs`, `failed` (labels, for display),
  `failed_run_ids`, `blocked_run_ids`, `final_set`, `left_out`, and
  `all_terminal`. `jobs` lists only the jobs of runs that are not green. A job
  `label` is the workflow name and the job name joined by a slash. `final_set`
  and `left_out` hold job ids.
- `reference/github-api.md`: lookups and rerun calls, with their verification
  status.
