# Running heavy jobs from PowerShell 7

The scripts under `tools/compute` run on demand. They add no profile startup work, services, network calls or persistent environment variables. Use a trusted local copy. Resolve the scripts before changing to the checkout to build.

```powershell
$tools = (Resolve-Path ./tools/compute).Path
$launch = Join-Path $tools 'Invoke-ComputeJob.ps1'
```

## Check capacity and share workers

Estimate peak **additional** memory for the whole process tree from a comparable run. Allow room for other applications. Keep any stricter project or machine limits. For a first run with no reliable estimate, start with a small representative input and measure it separately. The following numbers illustrate two concurrent jobs on an eight-worker budget.

```powershell
$plan = & $launch -CheckOnly -Workers 4 -WorkerLimit 8 -MemoryMiB 2048
$plan | ConvertTo-Json
# From the Rust checkout
& $launch -Workers 4 -WorkerLimit 8 -MemoryMiB 2048 -WaitSeconds 90 `
    -FilePath cargo.exe -ArgumentList @('test','--locked','--jobs','{workers}','--','--test-threads','{workers}')
if ($LASTEXITCODE -ne 0) { throw "Cargo exited with $LASTEXITCODE" }

# From the Go checkout in another shell
& $launch -Workers 4 -WorkerLimit 8 -MemoryMiB 768 -WaitSeconds 90 `
    -FilePath go.exe -ArgumentList @('test','-p','{workers}','-parallel','1','./...')
if ($LASTEXITCODE -ne 0) { throw "Go exited with $LASTEXITCODE" }
```

- Go applies `-parallel` inside each test binary. The example runs up to four packages with one parallel test per package. For a single package with many parallel tests, use `-p 1` and pass `{workers}` to `-parallel`.
- A check returns a snapshot. Running the command checks again and reserves capacity under an exclusive lock. If the job does not fit, the launcher refuses immediately by default. A positive `-WaitSeconds` gives it time to retry admission. It never retries a launched command. Budget the outer shell timeout for both admission and execution.
- Workers are cooperative. The smallest active worker limit wins. The default is the processor count visible to PowerShell. Use the same budget in all competing shells. Each standalone `{workers}` argument becomes the requested count. For CMake use `@('--build','build','--parallel','{workers}')`. For CTest use `@('--test-dir','build','-j','{workers}')`. Reserve the whole demand of nested pools. Verify that the program honors its flags. Without a placeholder the reservation still counts and the program keeps its own options.
- Windows available RAM and commit headroom must each cover the new estimate, active estimates and the largest requested safety margin (`-ReserveMiB`, default 1,024). Keeping full estimates until exit can count some allocated bytes twice. An exhausted configured pagefile blocks launch. A host without a pagefile must still meet both memory checks.
- For WSL, select a trusted distribution explicitly with `-WslDistribution` and an absolute Linux executable path. The probe can start that distribution. It also checks guest available RAM, active WSL estimates and configured swap. For example, from a Windows checkout accessible to WSL, use `-FilePath /usr/bin/make -ArgumentList @('-j','{workers}')`. Check container and GPU limits separately when applicable.
- Use synchronous foreground commands. Unwrapped jobs, other accounts and detached workers are outside the reservation mechanism. No OS limits are changed. Avoid changing parallelism in acceptance benchmarks that require specific settings.
- The launcher uses standard native argument passing on PowerShell 7.3 and later. Earlier versions reject empty arguments and literal double quotes before launch.

### Interrupted jobs

Reservations are small JSON files under `%LOCALAPPDATA%\PowerShell\Compute\v1`. The filename contains the launching shell PID and a unique suffix. Use `-Verbose` to record the exact path. Normal exits release the reservation, including nonzero exits. The launcher also releases it if the executable disappears during admission or Windows rejects its format before startup. An interruption or ambiguous failure can leave a reservation behind. Confirm the original shell, descendants, WSL work and durable outputs before removing just that job's `.lease` by literal path. Never clear the directory by age or PID alone.

## Reconcile a quota interruption

Keep each attempt's task ID and run ID in the work record, including replacements. Follow the orchestrator's completion notices. Use the returned `task_status` structured payloads. Treat a still-active attempt or unknown side effects as a reason to hold. Check scope, current revision, actual output and any partial writes before marking proof true. Never infer success or a quota failure from free text.

```powershell
$params = @{
    ExpectedTaskIds = @($originalId, $replacementId)
    TaskStatuses = @($originalStatus, $replacementStatus)
    CurrentRevision = $currentHead
    ExternalEffects = $effectState
    VerifiedOutput = @{
        taskId = $replacementId
        childRunId = $verifiedRun
        revision = $verifiedHead
        scopeMatches = $sameScope
        outputsVerified = $checkedOutput
        noPartialOrMissingWrites = $allWritesAccountedFor
    }
}
& "$tools/Get-AgentRetryDecision.ps1" @params
```

Use `ExternalEffects None` only after ruling out unresolved external actions. `Hold` calls for investigation or waiting. `ReuseVerifiedOutput` identifies the result to reuse. If the original resumes or the head changes, recheck the evidence.

For a read-only retry assessment, omit `VerifiedOutput` and provide `-QuotaEvidence` with an object per failed attempt containing `taskId`, `childRunId`, structured `errorCode` and `resetAt` with a time zone. Supply `-ConsiderReadOnlyRetry -AsOf ([datetimeoffset]::UtcNow) -RetryLimit 1` only if a retry is permitted. The limit counts replacements already made. The helper can suggest consideration after a confirmed quota reset. It cannot authorize or launch work.

## Measure CI intervals

Use already collected Actions metadata for the exact commit, run and attempt. Check pagination. Keep raw payloads private.

```powershell
$rows = & "$tools/Measure-CiTiming.ps1" -Jobs $response.jobs -RunCreatedAt $run.created_at
$rows | Format-Table Name, CreatedToStartSeconds, RunCreatedToStartUpperBoundSeconds, ExecutionSeconds
$rows[0].Steps | Format-Table Phase, Name, TimingState, ElapsedSeconds
& "$tools/Measure-CiTiming.ps1" -ForgejoRuns $forgejoResponse.workflow_runs
```

Creation to start can include dependency and scheduling delays. When job creation is absent, the run timestamp supplies only an upper bound. Job execution is elapsed time. CPU consumption needs process counters. Step phases use explicit name prefixes. Inspect unclassified steps and avoid summing overlapping intervals.

Some Forgejo versions expose only run timestamps. Match `commit_sha`, API `id` and repository `index_in_repo` to the intended run. Run wall time includes idle gaps. Leave missing, pending, skipped and invalid measurements out of averages. A missing duration is never a measured zero.
