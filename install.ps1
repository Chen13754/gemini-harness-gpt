#requires -Version 5.1
param(
    [string] $TargetDir = (Join-Path $HOME '.gemini\config\skills\codex-partner'),
    [switch] $Uninstall,
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot 'skill'

function Resolve-InstallTarget([string] $path, [string] $sourcePath) {
    if ([string]::IsNullOrWhiteSpace($path) -or $path -match '^[A-Za-z]:$|^[/\\]{2}[?.][/\\]') {
        throw '-TargetDir must be a non-empty filesystem directory path.'
    }
    $provider = $null
    $drive = $null
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') { throw '-TargetDir must use the FileSystem provider.' }
    $fullPath = [IO.Path]::GetFullPath($path)
    if ($fullPath -match '^[/\\]{2}[?.][/\\]') { throw 'Device paths are not supported.' }
    $target = $fullPath.TrimEnd('\', '/')
    $root = [IO.Path]::GetPathRoot($fullPath).TrimEnd('\', '/')
    $homePath = [IO.Path]::GetFullPath($HOME).TrimEnd('\', '/')
    if (!$target -or $target -in @($root, $homePath, $sourcePath)) {
        throw '-TargetDir cannot be a filesystem root, the home directory, or the source skill directory.'
    }
    return $target
}

function Assert-PathType([string] $path, [bool] $directory) {
    try { $attributes = [IO.File]::GetAttributes($path) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $false }
    if ($attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "Symbolic links, junctions, and other reparse points are not supported: $path"
    }
    if ([bool]($attributes -band [IO.FileAttributes]::Directory) -ne $directory) {
        throw "Unexpected filesystem item type: $path"
    }
    return $true
}

function Remove-EmptyDirectory([string] $path) {
    if ([IO.Directory]::Exists($path) -and !(Get-ChildItem -LiteralPath $path -Force | Select-Object -First 1)) {
        [IO.Directory]::Delete($path, $false)
    }
}

function Install-ManagedFile([IO.Stream] $content, [string] $destination) {
    $staged = Join-Path ([IO.Path]::GetDirectoryName($destination)) ".gemini-harness-gpt-$([Guid]::NewGuid().ToString('N')).tmp"
    $output = [IO.File]::Open($staged, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try {
        try { $content.CopyTo($output) } finally { $output.Dispose() }
        # Replace the directory entry so existing hard links keep their data.
        if (Assert-PathType $destination $false) { [IO.File]::Replace($staged, $destination, [NullString]::Value) }
        else { [IO.File]::Move($staged, $destination) }
    } finally { [IO.File]::Delete($staged) }
}

try {
    $target = Resolve-InstallTarget $TargetDir $source
    if ($args.Count) { throw "Unknown argument: $($args[0])" }
    $root = [IO.Path]::GetPathRoot($target)
    $legacyFiles = 'SKILL.md', 'scripts\codex-bridge.ps1'
    $files = $legacyFiles + 'scripts\codex-usage.ps1'

    # Inspect each component before using it so child paths cannot traverse links.
    $current = $root
    $components = $target.Substring($root.Length).Split([char[]]'\/', [StringSplitOptions]::RemoveEmptyEntries)
    foreach ($component in $components) {
        if ($component -match ':|[. ]$') { throw "Unsafe directory name: $component" }
        $current = [IO.Path]::Combine($current, $component)
        [void](Assert-PathType $current $true)
    }
    $marker = Join-Path $target '.gemini-harness-gpt-managed'
    $managed = Assert-PathType $marker $false
    $owned = @()
    $legacyMarker = $false
    if ($managed) {
        $entries = [IO.File]::ReadAllLines($marker)
        $legacyMarker = $entries.Length -eq 1 -and [string]::Equals($entries[0], 'gemini-harness-gpt', [StringComparison]::Ordinal)
        if ($legacyMarker) { $owned = $legacyFiles }
        else {
            if (!$entries.Length) { throw "Invalid Gemini Harness GPT ownership marker: $marker" }
            foreach ($entry in $entries) {
                $relativePath = $files | Where-Object { [string]::Equals($_, $entry, [StringComparison]::OrdinalIgnoreCase) }
                if (!$relativePath -or $relativePath -in $owned) {
                    throw "Invalid Gemini Harness GPT ownership marker: $marker"
                }
                $owned += $relativePath
            }
        }
    }
    if ($Uninstall -and !$managed) {
        throw 'Cannot uninstall an unmanaged directory. The Gemini Harness GPT ownership marker is missing.'
    }
    $scripts = Join-Path $target 'scripts'
    $plannedFiles = if ($Uninstall) { $owned } else { $files }
    $hasScripts = $false
    if ($plannedFiles -like 'scripts\*') { $hasScripts = Assert-PathType $scripts $true }
    $installedFiles = @()
    foreach ($relativePath in $plannedFiles) {
        $destination = Join-Path $target $relativePath
        if (Assert-PathType $destination $false) {
            if (!$Uninstall -and $relativePath -notin $owned -and !$Force) {
                throw "The target contains an unmanaged skill file ($relativePath). Use -Force to replace it and take ownership."
            }
            $installedFiles += $destination
        }
        if (!$Uninstall -and ![IO.File]::Exists((Join-Path $source $relativePath))) {
            throw "Required source file is missing: $relativePath"
        }
    }
    if ($Uninstall) {
        foreach ($destination in $installedFiles) { [IO.File]::Delete($destination) }
        if ($hasScripts) { Remove-EmptyDirectory $scripts }
        [IO.File]::Delete($marker)
        Remove-EmptyDirectory $target
        Write-Output "Codex Partner uninstalled from $target"
    } else {
        [void][IO.Directory]::CreateDirectory($scripts)
        $initialCount = $owned.Count
        $installed = $false
        try {
            foreach ($relativePath in $files) {
                $content = [IO.File]::OpenRead((Join-Path $source $relativePath))
                try { Install-ManagedFile $content (Join-Path $target $relativePath) }
                finally { $content.Dispose() }
                if ($relativePath -notin $owned) { $owned += $relativePath }
            }
            $installed = $true
        } finally {
            if ($owned.Count -gt $initialCount -or ($legacyMarker -and $installed)) {
                $entries = $files | Where-Object { $_ -in $owned }
                $manifest = ($entries -join "`r`n") + "`r`n"
                $content = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes($manifest))
                try { Install-ManagedFile $content $marker } finally { $content.Dispose() }
            }
        }
        Write-Output "Codex Partner installed or updated in $target"
    }
} catch {
    [Console]::Error.WriteLine("Codex Partner installer: $($_.Exception.Message)")
    exit 1
}
exit 0
