#Requires -Version 7.0

<#
.SYNOPSIS
Measures job and step intervals from an existing Actions jobs response.
.DESCRIPTION
Emits one object per job. CreatedToStartSeconds can include dependency delays.
When job creation is absent, RunCreatedToStartUpperBoundSeconds is a separate
upper bound, assuming the run was created before the job. All durations use
seconds. Missing, pending, and invalid intervals have null durations.

Steps are reported individually. Explicit step-name prefixes identify phases;
other names are Unclassified. Steps may overlap or omit some job time.
For Forgejo installations without job timestamps, -ForgejoRuns uses the
run-level created, started and stopped fields. Run wall time includes idle gaps.
.EXAMPLE
$jobsResponse = Get-Content -Raw jobs.json | ConvertFrom-Json
./tools/compute/Measure-CiTiming.ps1 -Jobs $jobsResponse.jobs
.EXAMPLE
./tools/compute/Measure-CiTiming.ps1 -Jobs $jobsResponse.jobs -RunCreatedAt $run.created_at |
    ConvertTo-Json -Depth 6
.EXAMPLE
./tools/compute/Measure-CiTiming.ps1 -ForgejoRuns $response.workflow_runs
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, ParameterSetName = 'Jobs')]
    [AllowEmptyCollection()]
    [object[]] $Jobs,

    [Parameter(ParameterSetName = 'Jobs')]
    [object] $RunCreatedAt,

    [Parameter(Mandatory, ParameterSetName = 'Runs')]
    [AllowEmptyCollection()]
    [object[]] $ForgejoRuns
)

# API responses can omit fields. Keep this compatible with strict-mode callers.
Set-StrictMode -Off

function ConvertTo-CiTimestamp {
    param([object] $Value)

    $timestamp = [DateTimeOffset]::MinValue
    $state = 'Invalid'
    if ($null -eq $Value -or ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value))) {
        $state = 'Missing'
    }
    elseif ($Value -is [DateTimeOffset]) {
        $timestamp = $Value
    }
    elseif ($Value -is [DateTime] -and $Value.Kind -ne [DateTimeKind]::Unspecified) {
        $timestamp = [DateTimeOffset] $Value
    }
    elseif ($Value -is [string] -and $Value -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$') {
        if (-not [DateTimeOffset]::TryParse(
                $Value, [cultureinfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref] $timestamp
            )) {
            $timestamp = [DateTimeOffset]::MinValue
        }
    }

    if ($timestamp -ne [DateTimeOffset]::MinValue) {
        return @{ State = 'Measured'; Value = $timestamp }
    }
    return @{ State = $state; Value = $null }
}

function Get-CiInterval {
    param(
        [hashtable] $Start,
        [hashtable] $End,
        [bool] $Pending
    )

    if ('Invalid' -in ($Start.State, $End.State)) {
        return @{ State = 'Invalid'; Seconds = $null }
    }
    if ($null -ne $Start.Value -and $null -ne $End.Value -and $End.Value -lt $Start.Value) {
        return @{ State = 'Invalid'; Seconds = $null }
    }
    if ($Pending) {
        return @{ State = 'Pending'; Seconds = $null }
    }
    if ($null -eq $Start.Value -or $null -eq $End.Value) {
        return @{ State = 'Missing'; Seconds = $null }
    }
    return @{ State = 'Measured'; Seconds = ($End.Value - $Start.Value).TotalSeconds }
}

$waiting = 'queued', 'waiting', 'pending', 'requested', 'blocked'
$active = $waiting + 'in_progress' + 'running'
if ($PSCmdlet.ParameterSetName -eq 'Runs') {
    foreach ($run in $ForgejoRuns) {
        $created = ConvertTo-CiTimestamp $run.created
        $started = ConvertTo-CiTimestamp $run.started
        $stopped = ConvertTo-CiTimestamp $run.stopped
        # A run can be waiting on its next job after it has already started.
        $delay = Get-CiInterval $created $started ($run.status -in $waiting -and !$started.Value)
        $wall = Get-CiInterval $started $stopped ($run.status -in $active)
        if ($run.status -eq 'skipped') { $delay = $wall = @{ State = 'NotApplicable'; Seconds = $null } }
        [pscustomobject]@{
            RunId = $run.id
            RunNumber = $run.index_in_repo
            Commit = $run.commit_sha
            Status = $run.status
            CreatedToStartState = $delay.State
            CreatedToStartSeconds = $delay.Seconds
            RunWallState = $wall.State
            RunWallSeconds = $wall.Seconds
        }
    }
    return
}
$runCreated = ConvertTo-CiTimestamp $RunCreatedAt

foreach ($job in $Jobs) {
    $created = ConvertTo-CiTimestamp $job.created_at
    $started = ConvertTo-CiTimestamp $job.started_at
    $completed = ConvertTo-CiTimestamp $job.completed_at
    $hasNotStarted = $job.status -in $waiting
    $createdToStart = Get-CiInterval $created $started $hasNotStarted
    $execution = Get-CiInterval $started $completed ($job.status -in $active)

    $upperBound = @{ State = 'NotApplicable'; Seconds = $null }
    if ($created.State -eq 'Missing') {
        $upperBound = Get-CiInterval $runCreated $started $hasNotStarted
    }

    if ($job.conclusion -eq 'skipped' -or $job.status -eq 'skipped') {
        $execution = @{ State = 'NotApplicable'; Seconds = $null }
        $createdToStart = $upperBound = $execution
    }

    $steps = @(
        foreach ($step in $job.steps) {
            $stepStart = ConvertTo-CiTimestamp $step.started_at
            $stepEnd = ConvertTo-CiTimestamp $step.completed_at
            $interval = Get-CiInterval $stepStart $stepEnd ($step.status -in $active)
            if ($step.conclusion -eq 'skipped' -or $step.status -eq 'skipped' -or $execution.State -eq 'NotApplicable') {
                $interval = @{ State = 'NotApplicable'; Seconds = $null }
            }
            if ($interval.State -eq 'Measured') {
                if (($null -ne $started.Value -and $stepStart.Value -lt $started.Value) -or
                    ($null -ne $completed.Value -and $stepEnd.Value -gt $completed.Value)) {
                    $interval = @{ State = 'Invalid'; Seconds = $null }
                }
            }

            $phase = switch -Regex ([string] $step.name) {
                '^(set[ -]?up\b|checkout\b|run actions/(checkout|setup-\w+|cache)@)' { 'Setup'; break }
                '^(run )?(tests?\b|((cargo|go|mix|npm|dotnet) test|pytest|ctest|pester)\b)' { 'Test'; break }
                '^(run )?(build\b|(cargo|go|dotnet) build\b|cmake --build\b)' { 'Build'; break }
                '^(publish\b|run actions/upload-artifact@)' { 'Publish'; break }
                default { 'Unclassified' }
            }
            [pscustomobject] @{
                Number         = $step.number
                Name           = $step.name
                Phase          = $phase
                Status         = $step.status
                TimingState    = $interval.State
                ElapsedSeconds = $interval.Seconds
            }
        }
    )

    [pscustomobject] @{
        JobId                             = $job.id
        RunId                             = $job.run_id
        Attempt                           = $job.run_attempt
        Name                              = $job.name
        Status                            = $job.status
        Conclusion                        = $job.conclusion
        CreatedToStartState                = $createdToStart.State
        CreatedToStartSeconds              = $createdToStart.Seconds
        RunCreatedToStartUpperBoundState   = $upperBound.State
        RunCreatedToStartUpperBoundSeconds = $upperBound.Seconds
        ExecutionState                     = $execution.State
        ExecutionSeconds                   = $execution.Seconds
        Steps                              = $steps
    }
}
