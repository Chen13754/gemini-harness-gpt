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

function Install-ManagedFile([string] $sourcePath, [string] $destination) {
    $staged = Join-Path ([IO.Path]::GetDirectoryName($destination)) ".gemini-harness-gpt-$([Guid]::NewGuid().ToString('N')).tmp"
    $output = [IO.File]::Open($staged, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
    try {
        try {
            $inputFile = [IO.File]::OpenRead($sourcePath)
            try { $inputFile.CopyTo($output) } finally { $inputFile.Dispose() }
        } finally { $output.Dispose() }
        # Replace the directory entry so existing hard links keep their data.
        if (Assert-PathType $destination $false) { [IO.File]::Delete($destination) }
        [IO.File]::Move($staged, $destination)
    } finally { [IO.File]::Delete($staged) }
}

try {
    $target = Resolve-InstallTarget $TargetDir $source
    if ($args.Count) { throw "Unknown argument: $($args[0])" }
    $root = [IO.Path]::GetPathRoot($target)
    $markerText = 'gemini-harness-gpt'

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
    if ($managed -and [IO.File]::ReadAllText($marker) -cne $markerText) {
        throw "Invalid Gemini Harness GPT ownership marker: $marker"
    }
    if ($Uninstall -and !$managed) {
        throw 'Cannot uninstall an unmanaged directory. The Gemini Harness GPT ownership marker is missing.'
    }
    $scripts = Join-Path $target 'scripts'
    $hasScripts = Assert-PathType $scripts $true
    $files = 'SKILL.md', 'scripts\codex-bridge.ps1'
    $installedFiles = @{}
    foreach ($relativePath in $files) {
        $destination = Join-Path $target $relativePath
        if (Assert-PathType $destination $false) { $installedFiles[$relativePath] = $destination }
        if (!$Uninstall -and ![IO.File]::Exists((Join-Path $source $relativePath))) {
            throw "Required source file is missing: $relativePath"
        }
    }
    if (!$Uninstall -and !$managed -and $installedFiles.Count -and !$Force) {
        throw 'The target contains unmanaged skill files. Use -Force to replace them and take ownership.'
    }

    if ($Uninstall) {
        foreach ($destination in $installedFiles.Values) { [IO.File]::Delete($destination) }
        if ($hasScripts) { Remove-EmptyDirectory $scripts }
        [IO.File]::Delete($marker)
        Remove-EmptyDirectory $target
        Write-Output "Codex Partner uninstalled from $target"
    } else {
        [void][IO.Directory]::CreateDirectory($scripts)
        if (!$managed) {
            $markerFile = [IO.File]::Open($marker, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
            try {
                $markerBytes = [Text.Encoding]::ASCII.GetBytes($markerText)
                $markerFile.Write($markerBytes, 0, $markerBytes.Length)
            } finally { $markerFile.Dispose() }
        }
        foreach ($relativePath in $files) {
            Install-ManagedFile (Join-Path $source $relativePath) (Join-Path $target $relativePath)
        }
        Write-Output "Codex Partner installed or updated in $target"
    }
} catch {
    [Console]::Error.WriteLine("Codex Partner installer: $($_.Exception.Message)")
    exit 1
}
exit 0
