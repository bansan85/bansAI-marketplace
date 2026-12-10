# GitLab API reference for gitlab-fix-mergerequest

Base URL: `https://<host>/api/v4/projects/<project path, URL-encoded>`, where
`<host>` is the host of the merge request URL (shown below as `gitlab.example.com`).
The project path is the part of the merge request URL between the host and `/-/`.
URL-encode its slashes as `%2F` (for example `group/sub/project` becomes
`group%2Fsub%2Fproject`). Use `[uri]::EscapeDataString` in PowerShell.

Status meanings: **verified** means a read-only call returned the expected data
in this environment. **unverified** means a documented GitLab endpoint that no
test has run yet. Check an unverified call on its first real use, and report
the result.

## Authentication

Shell variables do not persist between PowerShell calls. Set the headers in
each call:

```powershell
$headers = @{ 'PRIVATE-TOKEN' = (Get-Secret -Name 'gitlab.example.com' -Vault LocalStore -AsPlainText) }
$api = "https://gitlab.example.com/api/v4/projects/$([uri]::EscapeDataString('<group/sub/project>'))"
```

Never print `$headers`. Never write the token to a file, a commit, or a report.
Send it only to the host of the merge request URL.

## Lookups (read-only)

| Need | Call | Status |
|---|---|---|
| Merge request (state, `source_branch`, `sha`, project ids) | `GET $api/merge_requests/<iid>` | verified |
| Open merge requests of a branch (pipeline `ref` is the branch name outside merge request pipelines, keep those whose `source_project_id` equals the pipeline `project_id`) | `GET $api/merge_requests?state=opened&source_branch=<ref>&per_page=100` | verified |
| Merge request of a merge request pipeline (`ref` is `refs/merge-requests/<iid>/head`) | `GET $api/merge_requests/<iid>` | verified |
| Pipelines of a merge request (the latest has the highest `id`, empty list when none) | `GET $api/merge_requests/<iid>/pipelines?per_page=100` | verified |
| Pipeline | `GET $api/pipelines/<id>` | verified |
| Jobs, latest attempt only | `GET $api/pipelines/<id>/jobs?include_retried=false&per_page=100`, follow the `X-Next-Page` header | verified |
| Child pipelines | `GET $api/pipelines/<id>/bridges`, field `downstream_pipeline.web_url` | endpoint verified, field not seen (no bridge in the tested pipelines) |
| Job trace (log) | `GET $api/jobs/<job id>/trace`, plain text with ANSI codes | verified |
| Declared needs and stage order | GraphQL `POST https://gitlab.example.com/api/graphql`, `project(fullPath) { pipeline(iid) { stages { nodes { name } } jobs { nodes { name needs { nodes { name } } } } } }` | verified |

The GraphQL `pipeline(iid:)` argument takes the `iid` field of the REST
pipeline object, not its `id`. The script handles both.

## Actions (change the project)

| Action | Call | Status |
|---|---|---|
| Cancel a job | `POST $api/jobs/<job id>/cancel` | unverified |
| Retry a job | `POST $api/jobs/<job id>/retry` | unverified. Check on first use that a canceled job accepts it. If it refuses, stop and report. |
| Play a manual job | `POST $api/jobs/<job id>/play` | unverified. Only with explicit approval from the user. |

### Recipes

Retry the `rerun_set` of the script output in one pipeline:

```powershell
$headers = @{ 'PRIVATE-TOKEN' = (Get-Secret -Name 'gitlab.example.com' -Vault LocalStore -AsPlainText) }
$api = "https://gitlab.example.com/api/v4/projects/$([uri]::EscapeDataString('<group/sub/project>'))"
$names = @('<job name>', '<job name>')
$jobs = Invoke-RestMethod -Headers $headers -Uri "$api/pipelines/<pipeline id>/jobs?include_retried=false&per_page=100"
foreach ($job in $jobs | Where-Object { $_.name -in $names }) {
    Invoke-RestMethod -Method Post -Headers $headers -Uri "$api/jobs/$($job.id)/retry" | Select-Object name, status
}
```

Find the latest pipeline of the merge request (the new one after a push):

```powershell
$headers = @{ 'PRIVATE-TOKEN' = (Get-Secret -Name 'gitlab.example.com' -Vault LocalStore -AsPlainText) }
$api = "https://gitlab.example.com/api/v4/projects/$([uri]::EscapeDataString('<group/sub/project>'))"
Invoke-RestMethod -Headers $headers -Uri "$api/merge_requests/<iid>/pipelines?per_page=100" |
    ForEach-Object { $_ } | Sort-Object id -Descending | Select-Object -First 1 id, status, sha
```

Cancel the jobs of a pipeline that are not in the rerun set:

```powershell
$headers = @{ 'PRIVATE-TOKEN' = (Get-Secret -Name 'gitlab.example.com' -Vault LocalStore -AsPlainText) }
$api = "https://gitlab.example.com/api/v4/projects/$([uri]::EscapeDataString('<group/sub/project>'))"
$keep = @('<job name>', '<job name>')
$waiting = 'created', 'pending', 'running', 'scheduled'
$jobs = Invoke-RestMethod -Headers $headers -Uri "$api/pipelines/<pipeline id>/jobs?include_retried=false&per_page=100"
foreach ($job in $jobs | Where-Object { $_.name -notin $keep -and $_.status -in $waiting }) {
    Invoke-RestMethod -Method Post -Headers $headers -Uri "$api/jobs/$($job.id)/cancel" | Select-Object name, status
}
```
