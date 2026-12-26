# Linux-like utility functions for PowerShell

function sha256 {
    Get-FileHash -Algorithm SHA256 $args
}

function n {
    notepad $args
}

# Drive shortcuts
function HKLM: { Set-Location HKLM: }
function HKCU: { Set-Location HKCU: }
function Env: { Set-Location Env: }

# Recursive file listing (equivalent of dir /s /b)
function dirs {
    # Narrow enumeration for simple Windows extensions. Keep -Include for
    # PowerShell wildcard semantics and depth-first ordering of nested matches.
    if ($IsWindows -and $PWD.Provider.Name -eq 'FileSystem' -and
        $args.Count -eq 1 -and $args[0] -is [string] -and
        $args[0] -cmatch '\A\*\.[a-zA-Z0-9_-]+\z' -and
        # Windows filters can drop Unicode matches for I (İ) and K (K).
        $args[0] -cnotmatch '[iIkK]') {
        Get-ChildItem -Recurse -Filter $args[0] -Include $args[0] | ForEach-Object FullName
    } elseif ($args.Count -gt 0) {
        Get-ChildItem -Recurse -Include "$args" | ForEach-Object FullName
    } else {
        Get-ChildItem -Recurse | ForEach-Object FullName
    }
}
