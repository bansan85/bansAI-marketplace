#Requires -Version 7
<#
.SYNOPSIS
Read-only snapshot of a GitLab pipeline, found from a merge request, a pipeline or a job URL.
.DESCRIPTION
Prints one JSON object on stdout: merge request data, pipeline status, job
states, the closure of the failed jobs (rerun_set), the jobs to run on the
pipeline commit (final_set) and the jobs left out (left_out). The trace of each
failed job is saved as <LogDir>/<job id>.log. Existing log files are kept, so
repeated polls do not download them again.
With -MergeRequestUrl, the latest pipeline of the merge request is used, or the
one pinned by -PipelineId (same project, for example a child pipeline or the
pipeline watched since the start). `pipeline` is null when the merge request has
no pipeline.
With -PipelineUrl, that pipeline is used. `merge_request` is the open merge
request of its ref, or null when there is none. The script stops with an error
when several open merge requests share the branch.
With -JobUrl, the pipeline of that job is used, then resolved as with -PipelineUrl.
.EXAMPLE
pwsh -NoProfile -File pipeline-state.ps1 -MergeRequestUrl https://gitlab.example.com/<group>/<project>/-/merge_requests/<iid> -LogDir <scratchpad>/logs
.EXAMPLE
pwsh -NoProfile -File pipeline-state.ps1 -PipelineUrl https://gitlab.example.com/<group>/<project>/-/pipelines/<id> -LogDir <scratchpad>/logs
.EXAMPLE
pwsh -NoProfile -File pipeline-state.ps1 -JobUrl https://gitlab.example.com/<group>/<project>/-/jobs/<id> -LogDir <scratchpad>/logs
#>
[CmdletBinding(DefaultParameterSetName = 'MergeRequest')]
param(
    [Parameter(Mandatory, ParameterSetName = 'MergeRequest')][string]$MergeRequestUrl,
    [Parameter(Mandatory, ParameterSetName = 'Pipeline')][string]$PipelineUrl,
    [Parameter(Mandatory, ParameterSetName = 'Job')][string]$JobUrl,
    [Parameter(Mandatory)][string]$LogDir,
    [Parameter(ParameterSetName = 'MergeRequest')][int]$PipelineId
)
$ErrorActionPreference = 'Stop'

# The token is read from the vault entry named after the host, so it only goes
# to a host that has its own entry.
if ($PSCmdlet.ParameterSetName -eq 'Job') {
    if ($JobUrl -notmatch '^https://([a-z0-9.-]+)/(.+)/-/jobs/(\d+)/?$') {
        throw "Not a job URL: $JobUrl"
    }
    $jobId = [int]$Matches[3]
    $mergeRequestIid = $null
}
elseif ($PSCmdlet.ParameterSetName -eq 'Pipeline') {
    if ($PipelineUrl -notmatch '^https://([a-z0-9.-]+)/(.+)/-/pipelines/(\d+)/?$') {
        throw "Not a pipeline URL: $PipelineUrl"
    }
    $PipelineId = [int]$Matches[3]
    $mergeRequestIid = $null
}
else {
    if ($MergeRequestUrl -notmatch '^https://([a-z0-9.-]+)/(.+)/-/merge_requests/(\d+)/?$') {
        throw "Not a merge request URL: $MergeRequestUrl"
    }
    $mergeRequestIid = $Matches[3]
}
$gitHost = $Matches[1]
$projectPath = $Matches[2]

$headers = @{ 'PRIVATE-TOKEN' = (Get-Secret -Name $gitHost -Vault LocalStore -AsPlainText) }
$api = "https://$gitHost/api/v4/projects/$([uri]::EscapeDataString($projectPath))"

# Reads every page of a list endpoint (GitLab returns 20 items by default).
function Get-AllPages([string]$Uri) {
    $page = 1
    do {
        $sep = if ($Uri.Contains('?')) { '&' } else { '?' }
        $response = Invoke-WebRequest -Headers $headers -Uri "$Uri${sep}per_page=100&page=$page"
        $response.Content | ConvertFrom-Json
        $page = @($response.Headers['X-Next-Page'])[0]
    } while ($page)
}

# Builds the merge request part of the report, or null when there is no merge request.
function ConvertTo-MergeRequestReport($mergeRequest) {
    if (-not $mergeRequest) { return $null }
    [ordered]@{
        iid               = $mergeRequest.iid
        state             = $mergeRequest.state
        source_branch     = $mergeRequest.source_branch
        target_branch     = $mergeRequest.target_branch
        sha               = $mergeRequest.sha
        source_project_id = $mergeRequest.source_project_id
        target_project_id = $mergeRequest.target_project_id
        web_url           = $mergeRequest.web_url
    }
}

# Finds the open merge request of a pipeline: the one named by a merge request
# ref (refs/merge-requests/<iid>/head), else the one whose source branch in this
# project is the ref. Returns null when there is none.
function Find-MergeRequestOfPipeline($pipeline) {
    if ($pipeline.ref -match '^refs/merge-requests/(\d+)/head$') {
        return Invoke-RestMethod -Headers $headers -Uri "$api/merge_requests/$($Matches[1])"
    }
    $branch = [uri]::EscapeDataString($pipeline.ref)
    $found = @(Get-AllPages "$api/merge_requests?state=opened&source_branch=$branch" |
            Where-Object { $_.source_project_id -eq $pipeline.project_id })
    if ($found.Count -gt 1) {
        throw "Several open merge requests have source branch '$($pipeline.ref)': $($found.web_url -join ', ')"
    }
    return $found | Select-Object -First 1
}

# A job belongs to one pipeline: that pipeline is then handled as with -PipelineUrl.
if ($PSCmdlet.ParameterSetName -eq 'Job') {
    $jobInfo = Invoke-RestMethod -Headers $headers -Uri "$api/jobs/$jobId"
    if (-not $jobInfo.pipeline) { throw "Job $jobId has no pipeline." }
    $PipelineId = $jobInfo.pipeline.id
}

# --- REST: merge request, pipeline (pinned or latest), jobs (latest attempt of each job), child pipelines ---
if ($mergeRequestIid) {
    $mergeRequest = Invoke-RestMethod -Headers $headers -Uri "$api/merge_requests/$mergeRequestIid"
}
if ($PipelineId) {
    $watchedPipelineId = $PipelineId
}
else {
    $latest = Invoke-RestMethod -Headers $headers -Uri "$api/merge_requests/$mergeRequestIid/pipelines?per_page=100" |
        ForEach-Object { $_ } | Sort-Object id -Descending | Select-Object -First 1
    if (-not $latest) {
        [ordered]@{ merge_request = (ConvertTo-MergeRequestReport $mergeRequest); pipeline = $null } | ConvertTo-Json -Depth 6
        return
    }
    $watchedPipelineId = $latest.id
}
$pipeline = Invoke-RestMethod -Headers $headers -Uri "$api/pipelines/$watchedPipelineId"
if ($PSCmdlet.ParameterSetName -ne 'MergeRequest') {
    $mergeRequest = Find-MergeRequestOfPipeline $pipeline
}
$mergeRequestReport = ConvertTo-MergeRequestReport $mergeRequest
$jobs = @(Get-AllPages "$api/pipelines/$watchedPipelineId/jobs?include_retried=false")
$children = @(Get-AllPages "$api/pipelines/$watchedPipelineId/bridges" |
        Where-Object { $_.downstream_pipeline } |
        ForEach-Object { $_.downstream_pipeline.web_url })

# --- GraphQL: stage order and declared needs (REST does not expose needs) ---
$gqlQuery = @'
query($fp: ID!, $iid: ID!, $after: String) {
  project(fullPath: $fp) {
    pipeline(iid: $iid) {
      stages { nodes { name } }
      jobs(first: 100, after: $after) {
        pageInfo { hasNextPage endCursor }
        nodes { name needs { nodes { name } } }
      }
    }
  }
}
'@
$stages = @()
$declaredNeeds = @{}
$after = $null
do {
    $body = @{
        query     = $gqlQuery
        variables = @{ fp = $projectPath; iid = [string]$pipeline.iid; after = $after }
    } | ConvertTo-Json -Depth 8
    $result = Invoke-RestMethod -Method Post -Headers $headers -ContentType 'application/json' `
        -Uri "https://$gitHost/api/graphql" -Body $body
    if ($result.errors) { throw "GraphQL error: $($result.errors[0].message)" }
    $graph = $result.data.project.pipeline
    if (-not $graph) { throw "No GraphQL pipeline for iid $($pipeline.iid)" }
    $stages = @($graph.stages.nodes.name)
    foreach ($node in $graph.jobs.nodes) {
        $known = @($declaredNeeds[$node.name])
        $declaredNeeds[$node.name] = @($known + @($node.needs.nodes.name) | Where-Object { $_ } | Select-Object -Unique)
    }
    $after = if ($graph.jobs.pageInfo.hasNextPage) { $graph.jobs.pageInfo.endCursor } else { $null }
} while ($after)

# --- Dependencies: declared needs, or every job of the earlier stages ---
$rank = @{}
for ($i = 0; $i -lt $stages.Count; $i++) { $rank[$stages[$i]] = $i }
$status = @{}
foreach ($job in $jobs) {
    if (-not $rank.ContainsKey($job.stage)) {
        throw "Stage '$($job.stage)' of job '$($job.name)' is not in the pipeline stages."
    }
    $status[$job.name] = $job.status
}
$upstream = @{}
foreach ($job in $jobs) {
    $declared = @($declaredNeeds[$job.name] | Where-Object { $status.ContainsKey($_) })
    if ($declared.Count -gt 0) {
        $upstream[$job.name] = $declared
    }
    else {
        # No needs keyword: GitLab makes the job wait for every job of the earlier stages.
        $upstream[$job.name] = @($jobs | Where-Object { $rank[$_.stage] -lt $rank[$job.stage] } | ForEach-Object { $_.name })
    }
}

# --- Rerun set: failed jobs plus their upstream closure ---
$failed = @($jobs | Where-Object { $_.status -eq 'failed' } | ForEach-Object { $_.name })
$rerun = [System.Collections.Generic.List[string]]::new()
$queue = [System.Collections.Generic.Queue[string]]::new()
$failed | ForEach-Object { $queue.Enqueue($_) }
while ($queue.Count -gt 0) {
    $name = $queue.Dequeue()
    if ($rerun.Contains($name)) { continue }
    $rerun.Add($name)
    $upstream[$name] | ForEach-Object { $queue.Enqueue($_) }
}

# --- Final set: jobs that did not run to success on this commit ---
$finalSet = [System.Collections.Generic.List[string]]::new()
$leftOut = [System.Collections.Generic.List[string]]::new()
foreach ($job in $jobs) {
    if ($job.status -in 'canceled', 'created') {
        $finalSet.Add($job.name)
    }
    elseif ($job.status -eq 'manual') {
        $leftOut.Add($job.name)
    }
    elseif ($job.status -eq 'skipped') {
        # A skipped job blocked by a chain of canceled or skipped jobs was not excluded by its rules.
        $up = @($upstream[$job.name] | ForEach-Object { $status[$_] })
        if ($up -contains 'manual') {
            $leftOut.Add($job.name)
        }
        elseif (@($up | Where-Object { $_ -in 'canceled', 'created', 'skipped', 'failed' }).Count -gt 0) {
            $finalSet.Add($job.name)
        }
        else {
            $leftOut.Add($job.name)
        }
    }
}

# --- Running jobs: anything that can still change state ---
$running = @('canceling', 'created', 'pending', 'preparing', 'running', 'scheduled', 'waiting_for_callback', 'waiting_for_resource')
$runningJobs = @($jobs | Where-Object { $_.status -in $running } | ForEach-Object { $_.name })

# --- Logs of failed jobs: saved now, never re-downloaded ---
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$logs = @{}
foreach ($job in @($jobs | Where-Object { $_.status -eq 'failed' })) {
    $path = Join-Path $LogDir "$($job.id).log"
    if (-not (Test-Path -LiteralPath $path)) {
        $trace = Invoke-WebRequest -Headers $headers -Uri "$api/jobs/$($job.id)/trace"
        # Write under a temporary name, then rename, so a cut download never looks complete.
        $partial = "${path}.part"
        [System.IO.File]::WriteAllBytes($partial, $trace.RawContentStream.ToArray())
        [System.IO.File]::Move($partial, $path, $true)
    }
    $logs[$job.name] = $path
}

$report = [ordered]@{
    merge_request   = $mergeRequestReport
    pipeline        = [ordered]@{
        id = $pipeline.id; iid = $pipeline.iid; status = $pipeline.status
        ref = $pipeline.ref; sha = $pipeline.sha; source = $pipeline.source; web_url = $pipeline.web_url
    }
    stages          = $stages
    jobs            = @($jobs | ForEach-Object {
            [ordered]@{
                id            = $_.id
                name          = $_.name
                stage         = $_.stage
                status        = $_.status
                allow_failure = $_.allow_failure
                manual        = ($_.status -eq 'manual')
                upstream      = @($upstream[$_.name])
                log           = $logs[$_.name]
            }
        })
    failed          = $failed
    running         = $runningJobs
    all_terminal    = ($runningJobs.Count -eq 0)
    rerun_set       = @($rerun)
    final_set       = @($finalSet)
    left_out        = @($leftOut)
    child_pipelines = $children
}
$report | ConvertTo-Json -Depth 6
