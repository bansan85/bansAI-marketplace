#Requires -Version 7
<#
.SYNOPSIS
Read-only snapshot of a GitHub pull request, Actions run, job or commit, and of the Actions runs of its commit.
.DESCRIPTION
Prints one JSON object on stdout: the open pull request of the branch (null when
there is none), the Actions runs of the watched commit, and the jobs. The jobs come
from the runs that are not green (conclusion other than success, skipped or neutral).
running and failed hold job labels. failed_run_ids holds the runs of the failed jobs.
final_set and left_out hold the job ids of the cancelled and of the waiting jobs.
blocked_run_ids holds the runs that block the green check without a job.
active_runs_without_jobs holds the active runs without a job. all_terminal is true when
runs were found, no job is running and no active run lacks a job. The log of each
failed job is saved as <LogDir>/<job id>.log. Existing log files are kept, so repeated
polls do not download them again.
With -PullRequestUrl, the head commit of the pull request is watched.
With -RunUrl or -JobUrl, the head commit of that run is watched. The script
stops with an error when several open pull requests share its branch.
With -HeadSha, that commit is watched instead.
With -CommitUrl, the runs of that commit are watched, and its pull request is the open one of the branch whose head is that commit, else null.
Only repositories of the owner bansan85 are supported.
The token is read from the vault secret 'github.com' in LocalStore.
.EXAMPLE
pwsh -NoProfile -File run-state.ps1 -PullRequestUrl https://github.com/<owner>/<repo>/pull/<n> -LogDir <scratchpad>/logs
.EXAMPLE
pwsh -NoProfile -File run-state.ps1 -RunUrl https://github.com/<owner>/<repo>/actions/runs/<run_id> -LogDir <scratchpad>/logs
.EXAMPLE
pwsh -NoProfile -File run-state.ps1 -JobUrl https://github.com/<owner>/<repo>/actions/runs/<run_id>/job/<job_id> -LogDir <scratchpad>/logs -HeadSha <40 lowercase hex>
.EXAMPLE
pwsh -NoProfile -File run-state.ps1 -CommitUrl https://github.com/<owner>/<repo>/commit/<40 lowercase hex> -LogDir <scratchpad>/logs
#>
[CmdletBinding(DefaultParameterSetName = 'PullRequest')]
param(
    [Parameter(Mandatory, ParameterSetName = 'PullRequest')][string]$PullRequestUrl,
    [Parameter(Mandatory, ParameterSetName = 'Run')][string]$RunUrl,
    [Parameter(Mandatory, ParameterSetName = 'Job')][string]$JobUrl,
    [Parameter(Mandatory, ParameterSetName = 'Commit')][string]$CommitUrl,
    [Parameter(Mandatory)][string]$LogDir,
    [string]$HeadSha
)
$ErrorActionPreference = 'Stop'

# --- Input: check the commit, then parse the URL into owner, repo and ids ---
if ($HeadSha -and $HeadSha -cnotmatch '^[0-9a-f]{40}$') {
    throw "Not a full lowercase commit SHA: $HeadSha"
}
# Run and job ids are larger than Int32, so they are Int64.
if ($PSCmdlet.ParameterSetName -eq 'Job') {
    if ($JobUrl -notmatch '^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/actions/runs/(\d+)/job/(\d+)/?$') {
        throw "Not a job URL: $JobUrl"
    }
    $jobId = [long]$Matches[4]
}
elseif ($PSCmdlet.ParameterSetName -eq 'Run') {
    if ($RunUrl -notmatch '^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/actions/runs/(\d+)(?:/attempts/\d+)?/?$') {
        throw "Not a run URL: $RunUrl"
    }
    $runId = [long]$Matches[3]
}
elseif ($PSCmdlet.ParameterSetName -eq 'Commit') {
    # The commit SHA must be lowercase, as for -HeadSha.
    if ($CommitUrl -cnotmatch '^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/commit/([0-9a-f]{40})(?:/checks)?/?$') {
        throw "Not a commit URL: $CommitUrl"
    }
    $commitSha = $Matches[3]
    if ($HeadSha -and $HeadSha -ne $commitSha) {
        throw "-HeadSha does not match the commit URL"
    }
}
else {
    if ($PullRequestUrl -notmatch '^https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/pull/(\d+)(?:/(?:files|commits|checks))?/?$') {
        throw "Not a pull request URL: $PullRequestUrl"
    }
    $pullNumber = [long]$Matches[3]
}
$owner = $Matches[1]
$repo = $Matches[2]
# The skill supports one owner only.
if ($owner -ne 'bansan85') { throw "Only github.com/bansan85 repositories are supported: $owner" }

# --- Token: vault secret for github.com, sent to api.github.com only ---
try {
    $token = Get-Secret -Name 'github.com' -Vault LocalStore -AsPlainText -ErrorAction Stop
}
catch {
    throw "Vault secret 'github.com' is missing in LocalStore. $($_.Exception.Message)"
}
if (-not $token) { throw "Vault secret 'github.com' is empty." }
$headers = @{
    Authorization          = "Bearer $token"
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
    'User-Agent'           = 'github-fix-actions'
}
$api = "https://api.github.com/repos/$owner/$repo"

# Calls the API. The error names the URL. Headers are never printed.
function Invoke-GitHubApi([string]$Uri) {
    try {
        Invoke-RestMethod -Headers $headers -Uri $Uri
    }
    catch {
        throw "GitHub API call failed: $Uri. $($_.Exception.Message)"
    }
}

# Reads every page of a list endpoint. Items are in the field $ArrayName, or in the body when $ArrayName is empty.
function Get-AllPages([string]$Uri, [string]$ArrayName = '') {
    $page = 1
    do {
        $sep = if ($Uri.Contains('?')) { '&' } else { '?' }
        $response = Invoke-GitHubApi "$Uri${sep}per_page=100&page=$page"
        $items = @(if ($ArrayName) { $response.$ArrayName } else { $response })
        $items
        $page++
    } while ($items.Count -eq 100)
}

# Builds the pull request part of the report.
function ConvertTo-PullRequestReport($pr) {
    [ordered]@{
        number          = $pr.number
        state           = $pr.state
        draft           = $pr.draft
        head_sha        = $pr.head.sha
        head_ref        = $pr.head.ref
        base_ref        = $pr.base.ref
        same_repository = ($null -ne $pr.head.repo -and $pr.head.repo.id -eq $pr.base.repo.id)
        web_url         = $pr.html_url
    }
}

# Finds the open pull request whose head branch is $Branch. Returns null when there is none.
function Find-PullRequestOfBranch([string]$Branch) {
    if (-not $Branch) { return $null }
    $found = @(Get-AllPages "$api/pulls?state=open&head=${owner}:$([uri]::EscapeDataString($Branch))")
    if ($found.Count -gt 1) {
        throw "Several open pull requests have head branch '$Branch': $($found.html_url -join ', ')"
    }
    if ($found.Count -eq 0) { return $null }
    ConvertTo-PullRequestReport $found[0]
}

# Finds the open pull request of a commit. Returns null when there is none.
# The commits endpoint (commits/<sha>/pulls) is not used: it returned no pull request for a fork pull request.
function Find-PullRequestOfCommit([string]$CommitSha) {
    $run = Get-AllPages "$api/actions/runs?head_sha=$CommitSha" 'workflow_runs' |
        Where-Object { $_.head_branch } | Select-Object -First 1
    if ($null -eq $run) { return $null }
    $found = Find-PullRequestOfBranch $run.head_branch
    # The open pull request of that branch may have another head commit.
    if (($null -ne $found) -and ($found.head_sha -ne $CommitSha)) { return $null }
    return $found
}

# Builds the run part of the report.
function ConvertTo-RunReport($run) {
    [ordered]@{
        id          = $run.id
        name        = $run.name
        event       = $run.event
        status      = $run.status
        conclusion  = $run.conclusion
        run_attempt = $run.run_attempt
        head_branch = $run.head_branch
        path        = $run.path
        web_url     = $run.html_url
    }
}

# Labels a job as "<workflow> / <job>", since job names repeat across workflows.
function Get-JobLabel($job) {
    "$($job.workflow_name) / $($job.name)"
}

# Maps a job to one state: waiting, running, failed, cancelled, or none.
function Get-JobState($job) {
    if ($job.status -eq 'waiting' -or $job.conclusion -eq 'action_required') { return 'waiting' }
    if ($job.status -in 'queued', 'in_progress', 'pending', 'requested') { return 'running' }
    if ($job.conclusion -in 'failure', 'timed_out') { return 'failed' }
    if ($job.conclusion -eq 'cancelled') { return 'cancelled' }
    return 'none'
}

# Labels of the jobs in one state.
function Get-LabelsInState([object[]]$Jobs, [string]$State) {
    $Jobs | Where-Object { (Get-JobState $_) -eq $State } | ForEach-Object { Get-JobLabel $_ }
}

# Builds the job part of the report. The log is set later, for failed jobs only.
function ConvertTo-JobReport($job) {
    [ordered]@{
        id            = $job.id
        run_id        = $job.run_id
        workflow_name = $job.workflow_name
        name          = $job.name
        label         = (Get-JobLabel $job)
        status        = $job.status
        conclusion    = $job.conclusion
        run_attempt   = $job.run_attempt
        web_url       = $job.html_url
        log           = $null
    }
}

# Saves the log of a failed job and returns its path. An existing log is kept.
function Save-JobLog($job) {
    $path = Join-Path $LogDir "$($job.id).log"
    if (Test-Path -LiteralPath $path) { return $path }
    $logUrl = "$api/actions/jobs/$($job.id)/logs"
    # The API answers with a redirect to a short-lived download URL.
    # A 302 is the expected answer. PowerShell 7 still writes an error for it, so only a missing response fails here.
    $redirect = Invoke-WebRequest -Headers $headers -Uri $logUrl -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction SilentlyContinue -ErrorVariable logRequestError
    if ($null -eq $redirect) { throw "Log request failed for job $($job.id): $($logRequestError[0].Exception.Message)" }
    $location = @($redirect.Headers['Location'])[0]
    if (-not $location) { throw "No log redirect for job $($job.id) (HTTP $($redirect.StatusCode)): $logUrl" }
    # The download URL is signed, so the token is not sent to it.
    $content = Invoke-WebRequest -Uri $location
    # Write under a temporary name, then rename, so a cut download never looks complete.
    $partial = "${path}.part"
    [System.IO.File]::WriteAllBytes($partial, $content.RawContentStream.ToArray())
    [System.IO.File]::Move($partial, $path, $true)
    return $path
}

# --- Watched commit and pull request ---
if ($PSCmdlet.ParameterSetName -eq 'Commit') {
    $watchedSha = $commitSha
    $pullRequest = Find-PullRequestOfCommit $commitSha
}
elseif ($PSCmdlet.ParameterSetName -eq 'PullRequest') {
    $pr = Invoke-GitHubApi "$api/pulls/$pullNumber"
    $pullRequest = ConvertTo-PullRequestReport $pr
    $watchedSha = if ($HeadSha) { $HeadSha } else { $pr.head.sha }
}
else {
    if ($PSCmdlet.ParameterSetName -eq 'Job') {
        $runId = (Invoke-GitHubApi "$api/actions/jobs/$jobId").run_id
    }
    $watchedRun = Invoke-GitHubApi "$api/actions/runs/$runId"
    $watchedSha = if ($HeadSha) { $HeadSha } else { $watchedRun.head_sha }
    $pullRequest = Find-PullRequestOfBranch $watchedRun.head_branch
}

# --- Actions runs of the watched commit, and the jobs of each run that is not green (latest attempt) ---
$runs = @(Get-AllPages "$api/actions/runs?head_sha=$watchedSha" 'workflow_runs')
# Green runs are skipped: their jobs are not read.
$rawJobs = @(foreach ($run in $runs) {
        if ($run.conclusion -notin 'success', 'skipped', 'neutral') {
            Get-AllPages "$api/actions/runs/$($run.id)/jobs?filter=latest" 'jobs'
        }
    })

# --- Job reports, with the log of each failed job ---
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$LogDir = (Resolve-Path -LiteralPath $LogDir).ProviderPath
$jobReports = @(foreach ($job in $rawJobs) {
        $entry = ConvertTo-JobReport $job
        if ((Get-JobState $job) -eq 'failed') { $entry['log'] = Save-JobLog $job }
        $entry
    })

# --- States ---
$running = @(Get-LabelsInState $rawJobs 'running')
$failed = @(Get-LabelsInState $rawJobs 'failed')
$failedRunIds = @($rawJobs | Where-Object { (Get-JobState $_) -eq 'failed' } | ForEach-Object { $_.run_id } | Select-Object -Unique)
$finalSet = @($rawJobs | Where-Object { (Get-JobState $_) -eq 'cancelled' } | ForEach-Object { $_.id })
$leftOut = @($rawJobs | Where-Object { (Get-JobState $_) -eq 'waiting' } | ForEach-Object { $_.id })
$jobRunIds = @($rawJobs | ForEach-Object { $_.run_id })
$activeStatuses = @('queued', 'in_progress', 'pending', 'requested')
$activeRunsWithoutJobs = @($runs | Where-Object { ($_.status -in $activeStatuses) -and ($_.id -notin $jobRunIds) } | ForEach-Object { $_.id })
# Runs without a job that block the green check, such as a startup failure or an approval gate.
$blockedRunIds = @($runs | Where-Object { ($null -ne $_.conclusion) -and ($_.conclusion -notin 'success', 'skipped', 'neutral') -and ($_.id -notin $jobRunIds) } | ForEach-Object { $_.id } | Select-Object -Unique)
$runsFound = ($runs.Count -gt 0)
$allTerminal = $runsFound -and ($running.Count -eq 0) -and ($activeRunsWithoutJobs.Count -eq 0)

$report = [ordered]@{
    pull_request             = $pullRequest
    head_sha                 = $watchedSha
    runs                     = @($runs | ForEach-Object { ConvertTo-RunReport $_ })
    jobs                     = $jobReports
    runs_found               = $runsFound
    running                  = $running
    active_runs_without_jobs = $activeRunsWithoutJobs
    failed                   = $failed
    failed_run_ids           = $failedRunIds
    blocked_run_ids          = $blockedRunIds
    final_set                = $finalSet
    left_out                 = $leftOut
    all_terminal             = $allTerminal
}
$report | ConvertTo-Json -Depth 6
