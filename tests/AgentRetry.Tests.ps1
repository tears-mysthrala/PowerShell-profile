Describe 'T3 delegation retry decisions' {
    BeforeAll {
        $script:decisionScript = Join-Path $PSScriptRoot '../tools/compute/Get-AgentRetryDecision.ps1'

        function Get-AttemptStatus($TaskId, $Status) {
            @{
                taskId = $TaskId
                childRunId = "run-$TaskId"
                latestTerminalRunId = "run-$TaskId"
                latestTerminalStatus = $Status
                status = $Status
                workState = 'result_available'
                hasPendingChildRuns = $false
                hasPendingQuestion = $false
                pendingApproval = $null
            }
        }
    }

    BeforeEach {
        $original = Get-AttemptStatus original failed
        $replacement = Get-AttemptStatus replacement completed
        $quota = @{
            taskId = 'original'
            childRunId = 'run-original'
            errorCode = 'usage_limit'
            resetAt = '2026-12-26T19:00:00Z'
        }
        $proof = @{
            taskId = 'replacement'
            childRunId = 'run-replacement'
            revision = 'revision-a'
            scopeMatches = $true
            outputsVerified = $true
            noPartialOrMissingWrites = $true
        }
        $script:evidence = @{
            ExpectedTaskIds = @('original', 'replacement')
            TaskStatuses = @($original, $replacement)
            QuotaEvidence = @($quota)
            CurrentRevision = 'revision-a'
            VerifiedOutput = $proof
            ExternalEffects = 'None'
            AsOf = '2026-12-26T18:00:00Z'
        }
    }

    It 'reuses verified replacement output before the original quota reset, from JSON' {
        $payload = $script:evidence | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        $script:evidence.TaskStatuses = $payload.TaskStatuses
        $script:evidence.VerifiedOutput = $payload.VerifiedOutput
        $script:evidence.QuotaEvidence = $payload.QuotaEvidence
        $result = & $script:decisionScript @script:evidence
        $result.Decision | Should -BeExactly 'ReuseVerifiedOutput'
        $result.ReusableTaskId | Should -BeExactly 'replacement'
        $result.ReusableRunId | Should -BeExactly 'run-replacement'
    }

    It 'holds after the original resumes even with a verified replacement' {
        $original.childRunId = 'resumed-original'
        $original.status = 'running'
        $original.workState = 'working'
        (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'LiveAttempt'
    }

    It 'holds when a terminal parent still has pending child runs' {
        $original.hasPendingChildRuns = $true
        (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'LiveAttempt'
    }

    It 'holds for a missing, duplicated, or unexpected task ID' {
        foreach ($attempts in @(
            @{ Values = @($replacement) }
            @{ Values = @($replacement, $replacement) }
            @{ Values = @($replacement, (Get-AttemptStatus Original failed)) }
        )) {
            $script:evidence.TaskStatuses = $attempts.Values
            (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'InvalidTaskEvidence'
        }
    }

    It 'holds when terminal evidence describes a different run' {
        $original.latestTerminalRunId = 'old-run'
        (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'InvalidTaskEvidence'
    }

    It 'holds when observed status conflicts with the latest terminal status' {
        $original.latestTerminalStatus = 'completed'
        (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'InvalidTaskEvidence'
    }

    It 'holds on completed work without proof' {
        $script:evidence.Remove('VerifiedOutput')
        (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'UnverifiedOutput'
    }

    It 'holds on proof field <Field> set to <Value>' -ForEach @(
        @{ Field = 'revision'; Value = 'old-revision' }
        @{ Field = 'taskId'; Value = 'original' }
        @{ Field = 'childRunId'; Value = 'old-run' }
        @{ Field = 'scopeMatches'; Value = $false }
        @{ Field = 'outputsVerified'; Value = 'true' }
        @{ Field = 'noPartialOrMissingWrites'; Value = $false }
    ) {
        $proof[$Field] = $Value
        (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'UnverifiedOutput'
    }

    It 'holds when external effects remain possible' {
        $script:evidence.ExternalEffects = 'Possible'
        (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'UnresolvedExternalEffects'
    }

    Context 'when only the original attempt exists' {
        BeforeEach {
            $script:evidence.ExpectedTaskIds = @('original')
            $script:evidence.TaskStatuses = @($original)
            $script:evidence.Remove('VerifiedOutput')
            $script:evidence.ConsiderReadOnlyRetry = $true
            $script:evidence.RetryLimit = 1
        }

        It 'holds before the known reset and exposes the timestamp' {
            $result = & $script:decisionScript @script:evidence
            $result.Decision | Should -BeExactly 'Hold'
            $result.Reason | Should -BeExactly 'QuotaResetNotConfirmed'
            $result.RetryAfter | Should -Be ([datetimeoffset]'2026-12-26T19:00:00Z')
        }

        It 'allows consideration of a bounded read-only retry at reset' {
            $script:evidence.AsOf = '2026-12-26T19:00:00Z'
            (& $script:decisionScript @script:evidence).Decision | Should -BeExactly 'ConsiderBoundedReadOnlyRetry'
        }

        It 'uses the latest reset when two attempts were quota-interrupted' {
            $replacement.status = $replacement.latestTerminalStatus = 'interrupted'
            $script:evidence.ExpectedTaskIds += 'replacement'
            $script:evidence.TaskStatuses += $replacement
            $script:evidence.QuotaEvidence += @{
                taskId = 'replacement'
                childRunId = 'run-replacement'
                errorCode = 'usage_limit'
                resetAt = '2026-12-26T20:00:00Z'
            }
            $script:evidence.AsOf = '2026-12-26T19:30:00Z'
            $script:evidence.RetryLimit = 2
            (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'QuotaResetNotConfirmed'
            $script:evidence.AsOf = '2026-12-26T20:00:00Z'
            $script:evidence.RetryLimit = 1
            (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'RetryBudgetExhausted'
        }

        It 'requires explicit read-only confirmation' {
            $script:evidence.AsOf = '2026-12-26T19:00:00Z'
            $script:evidence.ConsiderReadOnlyRetry = $false
            (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'ReadOnlyScopeNotConfirmed'
        }

        It 'requires a known quota reset with an explicit timezone' {
            $quota.resetAt = '2026-12-26T19:00:00'
            (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'UnknownQuotaReset'
        }

        It 'requires explicit question and approval state for JSON and hashtable inputs' {
            foreach ($key in 'pendingApproval', 'hasPendingQuestion') {
                $missing = $original.Clone()
                $missing.Remove($key)
                $script:evidence.TaskStatuses = @($missing)
                (& $script:decisionScript @script:evidence).Reason | Should -Be 'InvalidTaskEvidence'
                $script:evidence.TaskStatuses = @($missing | ConvertTo-Json | ConvertFrom-Json)
                (& $script:decisionScript @script:evidence).Reason | Should -Be 'InvalidTaskEvidence'
            }
        }

        It 'rejects a placeholder reset time' {
            $quota.resetAt = '0001-01-01T00:00:00Z'
            (& $script:decisionScript @script:evidence).Reason | Should -Be 'UnknownQuotaReset'
        }

        It 'holds once, with no error stream, when strict callers supply incomplete JSON' {
            $script:evidence.AsOf = '2026-12-26T19:00:00Z'
            foreach ($key in $original.Keys) {
                $missing = $original.Clone()
                $missing.Remove($key)
                $script:evidence.TaskStatuses = @($missing | ConvertTo-Json | ConvertFrom-Json)
                $items = @(& {
                    Set-StrictMode -Version Latest
                    $ErrorActionPreference = 'Continue'
                    & $script:decisionScript @script:evidence 2>&1
                })
                $items.Count | Should -Be 1
                $items[0].Decision | Should -Be 'Hold'
                $items[0].Reason | Should -Be 'InvalidTaskEvidence'
            }
        }

        It 'holds when the observation time is missing' {
            $script:evidence.Remove('AsOf')
            (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'QuotaResetNotConfirmed'
        }

        It 'does not infer quota failure for structured error <ErrorCode> from summary text' -ForEach @(
            @{ ErrorCode = 'authentication_error' }
            @{ ErrorCode = 'test_failure' }
            @{ ErrorCode = $null }
        ) {
            $quota.errorCode = $ErrorCode
            $original.latestTerminalSummary = 'usage_limit, reset at 19:00'
            $script:evidence.AsOf = '2026-12-26T19:00:00Z'
            (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'UnverifiedFailure'
        }

        It 'requires quota evidence for the observed run' {
            $quota.childRunId = 'previous-original'
            (& $script:decisionScript @script:evidence).Reason | Should -BeExactly 'UnverifiedFailure'
        }
    }
}
