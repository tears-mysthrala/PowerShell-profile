function Get-FileLineRange {
    <#
    .SYNOPSIS
        Read a window of lines from a text file.
    .DESCRIPTION
        Skip lines in batches instead of piping each line separately. Reads a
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
    $null = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
        $LiteralPath, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') {
        throw 'Get-FileLineRange requires a filesystem path.'
    }

    # Dot-sourced callers may default Get-Content to raw, binary or non-UTF-8 reads.
    $local:PSDefaultParameterValues = @{}

    # Get-Content shares the file with writers even when we open it first.
    # Bound the final batch so a small window doesn't read past its last line.
    $limit = [long]$Skip + $First
    $remaining = $Skip
    Get-Content -LiteralPath $LiteralPath -ReadCount 1024 -TotalCount $limit -ErrorAction Stop |
        ForEach-Object {
            if ($remaining -ge $_.Count) {
                $remaining -= $_.Count
            } elseif ($remaining -gt 0) {
                $_[$remaining..($_.Count - 1)]
                $remaining = 0
            } else {
                $_
            }
        }
}
