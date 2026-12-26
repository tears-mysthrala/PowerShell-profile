function Get-FileLineRange {
    <#
    .SYNOPSIS
        Read a window of lines from a text file.
    .DESCRIPTION
        Skip lines without sending them through the PowerShell pipeline. Reads a
        literal file path as UTF-8 unless a byte order mark specifies the encoding.
        Stops at the requested count or the end of the file.
    .EXAMPLE
        Get-FileLineRange -LiteralPath .\app.log -Skip 5000 -First 40
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$LiteralPath,
        [ValidateRange(0, [int]::MaxValue)]
        [int]$Skip = 0,
        [Parameter(Mandatory)]
        [ValidateRange(1, [int]::MaxValue)]
        [int]$First
    )

    $provider = $drive = $null
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $LiteralPath, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') {
        throw 'Get-FileLineRange requires a filesystem path.'
    }

    try {
        $lines = [System.IO.File]::ReadLines($path)
    }
    catch [System.IO.IOException] {
        # Windows sharing violation. Get-Content can coexist with a log writer.
        if (-not $IsWindows -or $_.Exception.GetBaseException().HResult -ne 0x80070020) { throw }
        Get-Content -LiteralPath $LiteralPath -ErrorAction Stop | Select-Object -Skip $Skip -First $First
        return
    }
    $iterator = [System.Linq.Enumerable]::Skip($lines, $Skip).GetEnumerator()
    try {
        for ($i = 0; $i -lt $First -and $iterator.MoveNext(); $i++) {
            $iterator.Current
        }
    }
    finally {
        $iterator.Dispose()
    }
}
