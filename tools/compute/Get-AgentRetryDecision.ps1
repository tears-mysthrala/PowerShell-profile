#Requires -Version 7.0
<#
.SYNOPSIS
Classifies a set of T3 delegation attempts using previously collected evidence.
.DESCRIPTION
ExpectedTaskIds lists the original and every replacement. TaskStatuses contains one
current task_status structured payload per ID (use structuredContent from the tool
envelope). Refresh the evidence if any attempt resumes or the revision changes.

VerifiedOutput binds a completed taskId and childRunId to currentRevision. The caller
must independently confirm scopeMatches, outputsVerified and noPartialOrMissingWrites.
These attestations cover the requested work and reconciliation of the attempts'
writes. Use ExternalEffects None only after ruling out unresolved external effects.

QuotaEvidence consists of caller-confirmed records with taskId, childRunId, errorCode
and resetAt. Only the exact structured error code usage_limit qualifies. resetAt
must be an ISO 8601 timestamp with an explicit UTC offset or Z. RetryLimit counts
additional attempts after the original, including replacements already started.
ConsiderReadOnlyRetry requires the caller to confirm the entire task is read-only.
.EXAMPLE
$evidence = Get-Content ./retry-evidence.json -Raw | ConvertFrom-Json -AsHashtable
./Get-AgentRetryDecision.ps1 @evidence
# JSON keys map to parameters, for example ExpectedTaskIds, TaskStatuses,
# ExternalEffects and CurrentRevision. Collect the structured statuses separately.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [AllowEmptyCollection()]
    [string[]]$ExpectedTaskIds,

    [Parameter(Mandatory)]
    [AllowEmptyCollection()]
    [object[]]$TaskStatuses,

    [string]$CurrentRevision,
    [object]$VerifiedOutput,
    [ValidateSet('Unknown', 'Possible', 'None')]
    [string]$ExternalEffects = 'Unknown',
    [object[]]$QuotaEvidence = @(),
    [datetimeoffset]$AsOf,
    [switch]$ConsiderReadOnlyRetry,
    [ValidateRange(0, 2)]
    [int]$RetryLimit = 0
)

function Test-AgentFields {
    param($Record, [string[]]$Names)
    if ($null -eq $Record) { return $false }
    foreach ($name in $Names) {
        if ($Record -is [Collections.IDictionary]) {
            if (!$Record.Contains($name)) { return $false }
        }
        elseif ($null -eq $Record.PSObject.Properties[$name]) { return $false }
    }
    return $true
}

$decision = [pscustomobject]@{
    Decision = 'Hold'
    Reason = 'InvalidTaskEvidence'
    ReusableTaskId = $null
    ReusableRunId = $null
    RetryAfter = $null
}

$expected = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
foreach ($taskId in $ExpectedTaskIds) {
    if ([string]::IsNullOrWhiteSpace($taskId) -or -not $expected.Add($taskId)) {
        return $decision
    }
}
if ($expected.Count -eq 0 -or $TaskStatuses.Count -ne $expected.Count) {
    return $decision
}

$observed = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
$hasLiveAttempt = $false
$required = 'taskId', 'status', 'workState', 'hasPendingChildRuns', 'hasPendingQuestion', 'pendingApproval'
foreach ($attempt in $TaskStatuses) {
    if (!(Test-AgentFields $attempt $required) -or
        $attempt.taskId -isnot [string] -or -not $expected.Contains($attempt.taskId) -or
        -not $observed.TryAdd($attempt.taskId, $attempt) -or
        $attempt.hasPendingChildRuns -isnot [bool] -or
        $attempt.hasPendingQuestion -isnot [bool] -or
        $attempt.status -isnot [string] -or $attempt.workState -isnot [string]) {
        return $decision
    }

    if ($attempt.status -cin @('queued', 'starting', 'running', 'waiting') -or
        $attempt.workState -cin @('working', 'waiting_for_children') -or
        $attempt.hasPendingChildRuns -or
        $attempt.hasPendingQuestion -eq $true -or $null -ne $attempt.pendingApproval) {
        $hasLiveAttempt = $true
        continue
    }

    if (!(Test-AgentFields $attempt @('latestTerminalStatus', 'childRunId', 'latestTerminalRunId')) -or
        $attempt.workState -cne 'result_available' -or
        $attempt.status -cnotin @('completed', 'failed', 'cancelled', 'interrupted') -or
        $attempt.latestTerminalStatus -isnot [string] -or
        $attempt.latestTerminalStatus -cne $attempt.status -or
        $attempt.childRunId -isnot [string] -or
        [string]::IsNullOrWhiteSpace($attempt.childRunId) -or
        $attempt.latestTerminalRunId -isnot [string] -or
        $attempt.latestTerminalRunId -cne $attempt.childRunId) {
        return $decision
    }
}

if ($hasLiveAttempt) {
    $decision.Reason = 'LiveAttempt'
    return $decision
}

if ($ExternalEffects -ne 'None') {
    $decision.Reason = 'UnresolvedExternalEffects'
    return $decision
}

if ($null -ne $VerifiedOutput) {
    $decision.Reason = 'UnverifiedOutput'
    $proofFields = 'taskId', 'childRunId', 'revision', 'scopeMatches', 'outputsVerified', 'noPartialOrMissingWrites'
    if ((Test-AgentFields $VerifiedOutput $proofFields) -and $VerifiedOutput.taskId -is [string] -and
        $observed.ContainsKey($VerifiedOutput.taskId)) {
        $candidate = $observed[$VerifiedOutput.taskId]
        if ($candidate.status -ceq 'completed' -and
            $VerifiedOutput.childRunId -is [string] -and
            $VerifiedOutput.childRunId -ceq $candidate.childRunId -and
            -not [string]::IsNullOrWhiteSpace($CurrentRevision) -and
            $VerifiedOutput.revision -is [string] -and
            $VerifiedOutput.revision -ceq $CurrentRevision -and
            $VerifiedOutput.scopeMatches -is [bool] -and $VerifiedOutput.scopeMatches -and
            $VerifiedOutput.outputsVerified -is [bool] -and $VerifiedOutput.outputsVerified -and
            $VerifiedOutput.noPartialOrMissingWrites -is [bool] -and $VerifiedOutput.noPartialOrMissingWrites) {
            $decision.Decision = 'ReuseVerifiedOutput'
            $decision.Reason = 'VerifiedAtCurrentRevision'
            $decision.ReusableTaskId = $candidate.taskId
            $decision.ReusableRunId = $candidate.childRunId
        }
    }
    return $decision
}

if ('completed' -cin @($TaskStatuses | ForEach-Object { $_.status })) {
    $decision.Reason = 'UnverifiedOutput'
    return $decision
}

$decision.Reason = 'UnverifiedFailure'
if ($null -eq $QuotaEvidence -or $QuotaEvidence.Count -ne $expected.Count) {
    return $decision
}

$quotaTaskIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$latestReset = [datetimeoffset]::MinValue
foreach ($quota in $QuotaEvidence) {
    if (!(Test-AgentFields $quota @('taskId', 'childRunId', 'errorCode', 'resetAt')) -or
        $quota.taskId -isnot [string] -or -not $observed.ContainsKey($quota.taskId) -or
        -not $quotaTaskIds.Add($quota.taskId) -or $quota.errorCode -isnot [string] -or
        $quota.errorCode -cne 'usage_limit') {
        return $decision
    }

    $attempt = $observed[$quota.taskId]
    if ($attempt.status -cnotin @('failed', 'interrupted') -or
        $quota.childRunId -isnot [string] -or
        $quota.childRunId -cne $attempt.childRunId) {
        return $decision
    }

    $resetAt = [datetimeoffset]::MinValue
    if ($quota.resetAt -is [datetimeoffset]) {
        $resetAt = $quota.resetAt
    }
    elseif ($quota.resetAt -is [datetime] -and $quota.resetAt.Kind -ne 'Unspecified') {
        $resetAt = [datetimeoffset]$quota.resetAt
    }
    elseif ($quota.resetAt -isnot [string] -or
        $quota.resetAt -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})$' -or
        -not [datetimeoffset]::TryParse(
            $quota.resetAt, [cultureinfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None, [ref]$resetAt)) {
        $decision.Reason = 'UnknownQuotaReset'
        return $decision
    }
    if ($resetAt -eq [datetimeoffset]::MinValue) {
        $decision.Reason = 'UnknownQuotaReset'
        return $decision
    }
    if ($resetAt -gt $latestReset) {
        $latestReset = $resetAt
    }
}

$decision.RetryAfter = $latestReset
if (-not $PSBoundParameters.ContainsKey('AsOf') -or $AsOf -lt $latestReset) {
    $decision.Reason = 'QuotaResetNotConfirmed'
}
elseif (-not $ConsiderReadOnlyRetry) {
    $decision.Reason = 'ReadOnlyScopeNotConfirmed'
}
elseif (($expected.Count - 1) -ge $RetryLimit) {
    $decision.Reason = 'RetryBudgetExhausted'
}
else {
    $decision.Decision = 'ConsiderBoundedReadOnlyRetry'
    $decision.Reason = 'VerifiedQuotaFailuresAfterReset'
}
$decision
