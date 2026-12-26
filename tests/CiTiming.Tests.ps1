Describe 'Measure-CiTiming' {
    BeforeAll {
        $script:measureTiming = Join-Path $PSScriptRoot '../tools/compute/Measure-CiTiming.ps1'
        $script:runCreated = '2026-12-26T10:00:00Z'

        function Get-TimingJobFixture {
            @{
                id           = 1
                name         = 'CI'
                status       = 'completed'
                conclusion   = 'success'
                created_at   = '2026-12-26T10:00:10Z'
                started_at   = '2026-12-26T10:00:30Z'
                completed_at = '2026-12-26T10:01:00Z'
            }
        }
    }

    It 'accepts jobs from a JSON response and reports parallel intervals independently' {
        $first = Get-TimingJobFixture
        $second = Get-TimingJobFixture
        $second.id = 2
        $second.started_at = '2026-12-26T11:00:40+01:00'
        $response = @{ jobs = @($first, $second) } | ConvertTo-Json | ConvertFrom-Json
        $jobs = @(& $measureTiming -Jobs $response.jobs -RunCreatedAt $runCreated)
        $jobs.JobId | Should -Be @(1, 2)
        $jobs.CreatedToStartSeconds | Should -Be @(20, 30)
        $jobs.ExecutionSeconds | Should -Be @(30, 20)
        $jobs[0].RunCreatedToStartUpperBoundSeconds | Should -BeNullOrEmpty
        $jobs[0].Steps.Count | Should -Be 0
    }

    It 'uses the run timestamp only as an upper bound when job creation is absent' {
        $job = Get-TimingJobFixture
        $job.Remove('created_at')
        $result = & $measureTiming -Jobs $job -RunCreatedAt $runCreated
        $result.CreatedToStartState | Should -Be 'Missing'
        $result.CreatedToStartSeconds | Should -BeNullOrEmpty
        $result.RunCreatedToStartUpperBoundState | Should -Be 'Measured'
        $result.RunCreatedToStartUpperBoundSeconds | Should -Be 30
        $result.ExecutionSeconds | Should -Be 30
    }

    It 'rejects a run timestamp later than the job start' {
        $job = Get-TimingJobFixture
        $job.Remove('created_at')
        $result = & $measureTiming -Jobs $job -RunCreatedAt $job.completed_at
        $result.RunCreatedToStartUpperBoundState | Should -Be 'Invalid'
        $result.RunCreatedToStartUpperBoundSeconds | Should -BeNullOrEmpty
    }

    It 'distinguishes queued, running, and completed jobs without an end time' {
        $job = Get-TimingJobFixture
        $job.completed_at = $null
        $job.status = 'in_progress'
        $running = & $measureTiming -Jobs $job
        $running.CreatedToStartSeconds | Should -Be 20
        $running.ExecutionState | Should -Be 'Pending'
        $running.ExecutionSeconds | Should -BeNullOrEmpty

        $job.status = 'completed'
        (& $measureTiming -Jobs $job).ExecutionState | Should -Be 'Missing'

        $job.status = 'queued'
        $job.started_at = $null
        $queued = & $measureTiming -Jobs $job
        $queued.CreatedToStartState | Should -Be 'Pending'
        $queued.ExecutionState | Should -Be 'Pending'
    }

    It 'rejects malformed, timezone-less, zero-date and reversed timestamps' {
        $job = Get-TimingJobFixture
        $job.created_at = '2026-12-26T10:00:10'
        $job.completed_at = '2026-12-26T10:00:29Z'
        $result = & $measureTiming -Jobs $job -RunCreatedAt $runCreated
        $result.CreatedToStartState | Should -Be 'Invalid'
        $result.RunCreatedToStartUpperBoundState | Should -Be 'NotApplicable'
        $result.ExecutionState | Should -Be 'Invalid'
        $result.ExecutionSeconds | Should -BeNullOrEmpty

        foreach ($invalidTime in 'bad timestamp', '0001-01-01T00:00:00Z') {
            $job.started_at = $invalidTime
            (& $measureTiming -Jobs $job).ExecutionState | Should -Be 'Invalid'
        }
    }

    It 'preserves labeled, overlapping, incomplete and out-of-bounds step intervals' {
        $job = Get-TimingJobFixture
        $job.steps = @(
            @{ name = 'Set up job'; started_at = $job.started_at; completed_at = '2026-12-26T10:00:45Z' }
            @{ name = 'Run tests'; started_at = '2026-12-26T10:00:40Z'; completed_at = $job.completed_at }
            @{ name = 'Publish artifacts'; status = 'in_progress'; started_at = $job.completed_at }
            @{ name = 'Post Test cleanup'; status = 'completed' }
            @{ name = 'Validate'; started_at = $job.created_at; completed_at = $job.started_at }
            @{ name = 'Test summary'; started_at = $job.completed_at; completed_at = $job.completed_at }
        )
        $result = & $measureTiming -Jobs $job
        $result.ExecutionSeconds | Should -Be 30
        $result.Steps.Phase | Should -Be @('Setup', 'Test', 'Publish', 'Unclassified', 'Unclassified', 'Test')
        $result.Steps.TimingState | Should -Be @('Measured', 'Measured', 'Pending', 'Missing', 'Invalid', 'Measured')
        $result.Steps[0].ElapsedSeconds | Should -Be 15
        $result.Steps[1].ElapsedSeconds | Should -Be 20
        $result.Steps[2].ElapsedSeconds | Should -BeNullOrEmpty
        $result.Steps[4].ElapsedSeconds | Should -BeNullOrEmpty
        $result.Steps[5].ElapsedSeconds | Should -Be 0
    }

    It 'does not count synthetic execution timestamps on skipped jobs and steps' {
        $job = Get-TimingJobFixture
        $job.conclusion = 'skipped'
        $job.steps = @(
            @{ name = 'Publish'; conclusion = 'skipped'; started_at = $job.started_at; completed_at = $job.completed_at }
        )
        $result = & $measureTiming -Jobs $job
        $result.ExecutionState | Should -Be 'NotApplicable'
        $result.CreatedToStartState | Should -Be 'NotApplicable'
        $result.ExecutionSeconds | Should -BeNullOrEmpty
        $result.Steps[0].TimingState | Should -Be 'NotApplicable'
        $result.Steps[0].ElapsedSeconds | Should -BeNullOrEmpty
    }

    It 'recognizes generated Actions step names without counting post-job cleanup' {
        $job = Get-TimingJobFixture
        $job.steps = foreach ($label in 'Run actions/checkout@v7', 'Run actions/setup-go@v7', 'Run cargo build --locked', 'Run go test ./...', 'Run actions/upload-artifact@v7', 'Post Run actions/setup-go@v7') {
            @{ name = $label }
        }
        (& $measureTiming -Jobs $job).Steps.Phase | Should -Be @('Setup', 'Setup', 'Build', 'Test', 'Publish', 'Unclassified')
    }

    It 'accepts an empty job list' {
        @(& $measureTiming -Jobs @()).Count | Should -Be 0
    }

    It 'separates Forgejo run delay from elapsed wall time without inventing job data' {
        $run = @{ id = 80; index_in_repo = 4; commit_sha = 'abc'; created = $runCreated
            started = '2026-12-26T10:28:17Z'; stopped = $null; status = 'waiting' }
        $waiting = & $measureTiming -ForgejoRuns $run
        $waiting.RunId | Should -Be 80
        $waiting.RunNumber | Should -Be 4
        $waiting.CreatedToStartSeconds | Should -Be 1697
        $waiting.RunWallState | Should -Be 'Pending'
        $waiting.RunWallSeconds | Should -BeNullOrEmpty
        $run.status = 'success'
        $run.stopped = '2026-12-26T10:30:00Z'
        (& $measureTiming -ForgejoRuns $run).RunWallSeconds | Should -Be 103
        $job = & $measureTiming -Jobs @{ run_id = 80; id = 8; status = 'success' }
        $job.ExecutionState | Should -Be 'Missing'
        $job.ExecutionSeconds | Should -BeNullOrEmpty
    }
}
