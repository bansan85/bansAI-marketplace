# GitHub API reference for github-fix-actions

Base URL: `https://api.github.com/repos/<owner>/<repo>`. The owner and the repo come from the input URL. Both match `[A-Za-z0-9_.-]+`, so they need no URL encoding. Only github.com is supported.

Status meanings: **verified** means a read-only call returned the expected data in this environment. **unverified** means a call ran here but the expected result is not seen yet. The log endpoint is one case: it returns 403 without a token. **documented, not run** means the endpoint comes from the REST API reference or the OpenAPI spec, and no call has run. The verified calls ran without a token on the public repository `cli/cli` on 2026-12-16. Check each unverified or documented, not run call on its first real use, and report the result.

## Authentication

Shell variables do not persist between PowerShell calls. Set the headers in each call:

```powershell
$headers = @{
    Authorization          = "Bearer $(Get-Secret -Name 'github.com' -Vault LocalStore -AsPlainText)"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'github-fix-actions'
}
$api = 'https://api.github.com/repos/<owner>/<repo>'
```

Never print `$headers`, and never write the token to a file, a commit, or a report. Send it only to `https://api.github.com`. The log download sends no token to its redirect target, see the log recipe.

## Lookups (read-only)

| Need | Call | Status |
|---|---|---|
| Pull request (`state`, `head.sha`, `head.ref`, `base.ref`, repository ids) | `GET $api/pulls/<n>` | documented, not run |
| Open pull requests of a branch (`head` is `<owner>:<branch>`) | `GET $api/pulls?state=open&head=<owner>:<branch>&per_page=100` | verified (the `head` filter is accepted) |
| Runs of a commit (array in `workflow_runs`, one commit has many runs) | `GET $api/actions/runs?head_sha=<sha>&per_page=100` | verified (61 runs for one commit on cli/cli) |
| Run | `GET $api/actions/runs/<run id>` | documented, not run |
| Jobs of a run, latest attempt (array in `jobs`) | `GET $api/actions/runs/<run id>/jobs?filter=latest&per_page=100` | verified |
| Job (gives `run_id`) | `GET $api/actions/jobs/<job id>` | documented, not run |
| Job log (302 with a `Location` header, see the log recipe) | `GET $api/actions/jobs/<job id>/logs` | unverified. Without a token the call returns 403, seen on cli/cli. |
| Check runs of a commit | `GET $api/commits/<sha>/check-runs` | documented, not run |
| Artifacts of a run | `GET $api/actions/runs/<run id>/artifacts` | documented, not run |
| Secret names (no values) | `GET $api/actions/secrets` | documented, not run. Needs admin rights or the secrets and variables read permissions. |
| Variable names (no values) | `GET $api/actions/variables` | documented, not run. Needs admin rights or the secrets and variables read permissions. |

## Actions (change the repository)

| Action | Call | Status |
|---|---|---|
| Rerun the failed jobs of a run, with their dependent jobs | `POST $api/actions/runs/<run id>/rerun-failed-jobs` | documented, not run |
| Rerun one job, with its dependent jobs | `POST $api/actions/jobs/<job id>/rerun` | documented, not run. Never on a `waiting` job. |
| Cancel a run (also `force-cancel`) | `POST $api/actions/runs/<run id>/cancel` | documented, not run. Called only in section 5b of `SKILL.md`. No endpoint cancels one job, so the call stops every unfinished job of that run. |
| Environment approval of a waiting deployment | `POST $api/actions/runs/<run id>/pending_deployments` | documented, not run. Never called. |
| Approval of a fork pull request run | `POST $api/actions/runs/<run id>/approve` | documented, not run. Never called. |

## Token scopes

A fine-grained token on the repository needs Actions read and write, Pull requests read, Contents read, Metadata read, Secrets read, and Variables read. A classic token needs `repo` and `workflow`. Pushes use the git credentials of the clone. This token serves the REST calls only.

## Recipes

The recipes make the calls of the tables above, so each call has that status. No recipe has run with the token yet.

### Find the runs of a commit

Lists every run of one commit, whatever its event.

```powershell
$headers = @{
    Authorization          = "Bearer $(Get-Secret -Name 'github.com' -Vault LocalStore -AsPlainText)"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'github-fix-actions'
}
$api = 'https://api.github.com/repos/<owner>/<repo>'
(Invoke-RestMethod -Headers $headers -Uri "$api/actions/runs?head_sha=<sha>&per_page=100").workflow_runs |
    Select-Object id, name, event, status, conclusion, run_attempt, head_branch
```

### Rerun the failed jobs of a run

Starts the failed jobs of one run again, with the jobs that depend on them. The call prints the HTTP status. Check it on first use.

```powershell
$headers = @{
    Authorization          = "Bearer $(Get-Secret -Name 'github.com' -Vault LocalStore -AsPlainText)"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'github-fix-actions'
}
$api = 'https://api.github.com/repos/<owner>/<repo>'
(Invoke-WebRequest -Method Post -Headers $headers -Uri "$api/actions/runs/<run id>/rerun-failed-jobs").StatusCode
```

### Rerun one job

Starts one job again on the same commit, with the jobs that depend on it. Use it on a cancelled or failed job, never on a `waiting` job.

```powershell
$headers = @{
    Authorization          = "Bearer $(Get-Secret -Name 'github.com' -Vault LocalStore -AsPlainText)"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'github-fix-actions'
}
$api = 'https://api.github.com/repos/<owner>/<repo>'
(Invoke-WebRequest -Method Post -Headers $headers -Uri "$api/actions/jobs/<job id>/rerun").StatusCode
```

### Cancel a run

Stops every unfinished job of one run, because no endpoint cancels one job. Use it
only in section 5b of `SKILL.md`. The call prints the HTTP status, and a run that
already ended may return another status. Check it on first use.

```powershell
$headers = @{
    Authorization          = "Bearer $(Get-Secret -Name 'github.com' -Vault LocalStore -AsPlainText)"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'github-fix-actions'
}
$api = 'https://api.github.com/repos/<owner>/<repo>'
(Invoke-WebRequest -Method Post -Headers $headers -Uri "$api/actions/runs/<run id>/cancel" -SkipHttpErrorCheck).StatusCode
```

### Download a job log

A log download takes two requests. The first sends the token and reads the 302 `Location` header. Then the second fetches that location without the token, because its host is not the GitHub API. Its link is valid for one minute, so the second request follows the first at once. The file is written to `.part` and renamed when complete.

```powershell
$headers = @{
    Authorization          = "Bearer $(Get-Secret -Name 'github.com' -Vault LocalStore -AsPlainText)"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'github-fix-actions'
}
$api = 'https://api.github.com/repos/<owner>/<repo>'
$jobId = <job id>
$path = "<log dir>\$jobId.log"
# Request 1: with the token. Do not follow the redirect.
$response = Invoke-WebRequest -Headers $headers -Uri "$api/actions/jobs/$jobId/logs" -MaximumRedirection 0 -SkipHttpErrorCheck
if ($response.StatusCode -ne 302) { throw "Log request failed: HTTP $($response.StatusCode) for job $jobId" }
# Request 2: the Location, without the token.
Invoke-WebRequest -Uri @($response.Headers['Location'])[0] -OutFile "$path.part"
Move-Item -Force "$path.part" $path
```

## Limits

Rate limit: 5000 requests per hour with a token. Logs expire after the repository retention period.
