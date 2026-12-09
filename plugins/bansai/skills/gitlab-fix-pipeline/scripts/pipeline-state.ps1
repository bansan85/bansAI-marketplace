#Requires -Version 7
<#
.SYNOPSIS
Read-only snapshot of a GitLab pipeline.
.DESCRIPTION
Prints one JSON object on stdout: pipeline status, job states, the closure of
the failed jobs (rerun_set), the jobs to run on the pipeline commit (final_set)
and the jobs left out (left_out). The trace of each failed job is saved as
<LogDir>/<job id>.log. Existing log files are kept, so repeated polls do not
download them again.
.EXAMPLE
pwsh -NoProfile -File pipeline-state.ps1 -PipelineUrl https://gitlab.example.com/<group>/<project>/-/pipelines/<id> -LogDir <scratchpad>/logs
#>
param(
    [Parameter(Mandatory)][string]$PipelineUrl,
    [Parameter(Mandatory)][string]$LogDir
)
$ErrorActionPreference = 'Stop'

if ($PipelineUrl -notmatch '^https://([a-z0-9.-]+)/(.+)/-/pipelines/(\d+)/?$') {
    throw "Not a pipeline URL: $PipelineUrl"
}
# The token is read from the vault entry named after the host, so it only goes
# to a host that has its own entry.
$gitHost = $Matches[1]
$projectPath = $Matches[2]
$pipelineId = $Matches[3]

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

# --- REST: pipeline, jobs (latest attempt of each job), child pipelines ---
$pipeline = Invoke-RestMethod -Headers $headers -Uri "$api/pipelines/$pipelineId"
$jobs = @(Get-AllPages "$api/pipelines/$pipelineId/jobs?include_retried=false")
$children = @(Get-AllPages "$api/pipelines/$pipelineId/bridges" |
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
