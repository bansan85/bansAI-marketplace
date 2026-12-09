# GitLab API reference for gitlab-fix-pipeline

Base URL: `https://<host>/api/v4/projects/<project path, URL-encoded>`, where
`<host>` is the host of the pipeline URL (shown below as `gitlab.example.com`).
The project path is the part of the pipeline URL between the host and `/-/`.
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
Send it only to the host of the pipeline URL.

## Lookups (read-only)

| Need | Call | Status |
|---|---|---|
| Pipeline | `GET $api/pipelines/<id>` | verified |
| Jobs, latest attempt only | `GET $api/pipelines/<id>/jobs?include_retried=false&per_page=100`, follow the `X-Next-Page` header | verified |
| Child pipelines | `GET $api/pipelines/<id>/bridges`, field `downstream_pipeline.web_url` | endpoint verified, field not seen (no bridge in the tested pipelines) |
| Job trace (log) | `GET $api/jobs/<job id>/trace`, plain text with ANSI codes | verified |
| Declared needs and stage order | GraphQL `POST https://gitlab.example.com/api/graphql`, `project(fullPath) { pipeline(iid) { stages { nodes { name } } jobs { nodes { name needs { nodes { name } } } } } }` | verified |
| Merge request source branch | `GET $api/merge_requests/<iid>`, field `source_branch` | verified |
| Pipelines of one commit | `GET $api/pipelines?sha=<sha>&per_page=100`, then filter on `ref` | verified |

The GraphQL `pipeline(iid:)` argument takes the `iid` field of the REST
pipeline object, not its `id`. The script handles both.

## Actions (change the project)

| Action | Call | Status |
|---|---|---|
| Cancel a pipeline | `POST $api/pipelines/<id>/cancel` | unverified |
| Cancel a job | `POST $api/jobs/<job id>/cancel` | unverified |
| Retry a job | `POST $api/jobs/<job id>/retry` | unverified. Check on first use that a canceled job accepts it. If it refuses, stop and report. |
| Play a manual job | `POST $api/jobs/<job id>/play` | unverified. Only with explicit approval from the user. |

### Recipes

Cancel a pipeline:

```powershell
$headers = @{ 'PRIVATE-TOKEN' = (Get-Secret -Name 'gitlab.example.com' -Vault LocalStore -AsPlainText) }
$api = "https://gitlab.example.com/api/v4/projects/$([uri]::EscapeDataString('<group/sub/project>'))"
Invoke-RestMethod -Method Post -Headers $headers -Uri "$api/pipelines/<pipeline id>/cancel" | Select-Object id, status
```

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

Find the pipeline of a new commit on the merge request ref:

```powershell
$headers = @{ 'PRIVATE-TOKEN' = (Get-Secret -Name 'gitlab.example.com' -Vault LocalStore -AsPlainText) }
$api = "https://gitlab.example.com/api/v4/projects/$([uri]::EscapeDataString('<group/sub/project>'))"
Invoke-RestMethod -Headers $headers -Uri "$api/pipelines?sha=<sha>&per_page=100" |
    Where-Object { $_.ref -eq '<ref>' } |
    Select-Object id, status, source
```

`<ref>` is `refs/merge-requests/<iid>/head` for a merge request pipeline. Use
`refs/heads/<branch>` for a branch pipeline.
