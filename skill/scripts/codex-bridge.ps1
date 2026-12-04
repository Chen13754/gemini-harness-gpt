#requires -Version 5.1
param(
    [string] $Prompt,
    [string] $PromptFile,
    [string] $WorkDir = '.',
    [string] $Sandbox = 'read-only',
    [string] $ThreadId,
    [string] $Model,
    [switch] $Worktree,
    [string] $CodexPath,
    [switch] $AsJson,
    [string] $Tier,
    [string] $ReasoningEffort,
    [int] $TimeoutSeconds = 0,
    [string] $UsageLogPath,
    [switch] $NoUsageLog,
    [switch] $NoPreamble
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$newline = [Environment]::NewLine
$consoleLock = [string]::Intern('codex-bridge.console-encoding')
$effortLevels = 'low', 'medium', 'high', 'xhigh', 'max', 'ultra'

function Resolve-CodexExe([string] $path, [string] $option) {
    try {
        $file = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($file -isnot [IO.FileInfo] -or $file.Extension -notin '.exe', '.cmd', '.bat') {
            throw 'Expected an .exe, .cmd, or .bat file.'
        }
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share).Dispose()
    } catch {
        throw "$option must point to an accessible .exe, .cmd, or .bat file. $($_.Exception.Message)"
    }
    $file.FullName
}

function Find-CodexExe {
    $shim = $null
    foreach ($command in (Get-Command codex -CommandType Application -All -ErrorAction SilentlyContinue)) {
        if ($command.Path -like '*.exe') { return $command.Path }
        if (!$shim -and [IO.Path]::GetExtension($command.Path) -in '.cmd', '.bat') { $shim = $command.Path }
    }
    try {
        $packages = Get-AppxPackage -Name OpenAI.Codex -ErrorAction Stop |
            Sort-Object { [version]$_.Version } -Descending
        foreach ($package in $packages) {
            $path = Join-Path $package.InstallLocation 'app\resources\codex.exe'
            if ([IO.File]::Exists($path)) { return $path }
        }
    } catch {
        # AppX inventory can be unavailable in a restricted host.
    }
    $programFiles = $env:ProgramW6432
    if (!$programFiles) { $programFiles = $env:ProgramFiles }
    $versionKey = @{ Expression = {
        $version = $null
        if ([version]::TryParse(($_.Name -split '_')[1], [ref]$version)) { $version }
        else { [version]'0.0' }
    } }
    $folders = Get-ChildItem -LiteralPath (Join-Path $programFiles 'WindowsApps') -Directory -Force `
        -Filter 'OpenAI.Codex_*' -ErrorAction SilentlyContinue | Sort-Object $versionKey, LastWriteTimeUtc -Descending
    foreach ($folder in $folders) {
        $path = Join-Path $folder.FullName 'app\resources\codex.exe'
        if ([IO.File]::Exists($path)) { return $path }
    }
    if ($shim) { return $shim }
    throw 'Codex was not found. Set -CodexPath or CODEX_EXE_PATH to an accessible .exe, .cmd, or .bat file.'
}

function ConvertTo-NativeArgument([string] $value, [switch] $ForBatch) {
    # Double backslashes before quotes for the final native argv parser.
    # For cmd's two parses (launch and %* forwarding), adjacent quotes encode
    # a literal CRT quote without exposing any data outside the quoted word.
    $replacement = if ($ForBatch) { '$1$1""' } else { '$1$1\"' }
    '"' + (($value -replace '(\\*)"', $replacement) -replace '(\\+)\z', '$1$1') + '"'
}

$noise = 'Under-development features enabled:\s*local_thread_store_compression\b|WARNING:\s*proceeding, even though we could not create PATH aliases'
function Format-DiagnosticLine([string] $line) {
    $line = $line.Trim()
    if (!$line -or $line -match $noise) { return }
    if ($line.Length -gt 320) {
        $length = 317
        if ([char]::IsHighSurrogate($line[$length - 1])) { $length-- }
        $line.Substring(0, $length) + '...'
    } else { $line }
}

function Get-BriefError([string[]] $messages) {
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($message in $messages) {
        if (!$message) { continue }
        $reader = [IO.StringReader]::new($message)
        while ($null -ne ($line = $reader.ReadLine())) {
            $line = Format-DiagnosticLine $line
            if ($line -and !$lines.Contains($line)) { $lines.Add($line) }
            if ($lines.Count -eq 4) { break }
        }
        if ($lines.Count -eq 4) { break }
    }
    $lines -join $newline
}

function Get-BridgeWaitMilliseconds {
    # Return to PowerShell periodically so a stopped pipeline can run finally.
    if (!$TimeoutSeconds) { return 250 }
    $remaining = [long]$TimeoutSeconds * 1000 - $processTimer.ElapsedMilliseconds
    if ($remaining -le 0) { throw "codex.exe timed out after $TimeoutSeconds second(s)." }
    [int][Math]::Min($remaining, 250)
}

function Stop-CodexDescendants([Diagnostics.Process] $process) {
    if (!('GeminiHarnessGpt.ProcessSnapshot' -as [type])) {
        $snapshotLock = [string]::Intern('codex-bridge.process-snapshot')
        [Threading.Monitor]::Enter($snapshotLock)
        try {
            if (!('GeminiHarnessGpt.ProcessSnapshot' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;

namespace GeminiHarnessGpt
{
    public static class ProcessSnapshot
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct Entry
        {
            public uint Size, Usage, Id;
            public IntPtr DefaultHeapId;
            public uint ModuleId, ThreadCount, ParentId;
            public int BasePriority;
            public uint Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string ExeFile;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint processId);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool Process32First(IntPtr snapshot, ref Entry entry);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool Process32Next(IntPtr snapshot, ref Entry entry);
        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);

        public static int[] Descendants(int rootId)
        {
            IntPtr snapshot = CreateToolhelp32Snapshot(2, 0);
            if (snapshot == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
            var byParent = new Dictionary<int, List<int>>();
            try
            {
                var entry = new Entry { Size = (uint)Marshal.SizeOf(typeof(Entry)) };
                if (!Process32First(snapshot, ref entry)) throw new Win32Exception(Marshal.GetLastWin32Error());
                do
                {
                    int parentId = (int)entry.ParentId;
                    List<int> children;
                    if (!byParent.TryGetValue(parentId, out children))
                        byParent[parentId] = children = new List<int>();
                    children.Add((int)entry.Id);
                } while (Process32Next(snapshot, ref entry));
            }
            finally { CloseHandle(snapshot); }

            var tree = new List<int> { rootId };
            var seen = new HashSet<int> { rootId };
            for (int i = 0; i < tree.Count; ++i)
            {
                List<int> children;
                if (!byParent.TryGetValue(tree[i], out children)) continue;
                foreach (int childId in children)
                    if (seen.Add(childId)) tree.Add(childId);
            }
            tree.RemoveAt(0);
            tree.Reverse();
            return tree.ToArray();
        }
    }
}
'@
            }
        } finally { [Threading.Monitor]::Exit($snapshotLock) }
    }

    $startedAt = $process.StartTime
    foreach ($descendantId in [GeminiHarnessGpt.ProcessSnapshot]::Descendants($process.Id)) {
        $descendant = $null
        try {
            $descendant = [Diagnostics.Process]::GetProcessById($descendantId)
            # Ignore an older process whose recorded parent PID was reused.
            if (!$descendant.HasExited -and $descendant.StartTime -ge $startedAt) {
                $descendant.Kill()
                [void]$descendant.WaitForExit(2000)
            }
        } catch {
            # A descendant can exit between taking the snapshot and opening it.
        } finally { if ($descendant) { $descendant.Dispose() } }
    }
}

function Stop-CodexProcess([Diagnostics.Process] $process) {
    # A shim can exit while its descendant still has a redirected pipe open.
    if ($process.HasExited) { Stop-CodexDescendants $process; return }
    $killer = [Diagnostics.Process]::new()
    $killerOutput = $killerErrors = $null
    $treeStopped = $false
    try {
        $start = $killer.StartInfo
        $start.FileName = Join-Path ([Environment]::SystemDirectory) 'taskkill.exe'
        $start.Arguments = "/PID $($process.Id) /T /F"
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        if ($killer.Start()) {
            $killerOutput = $killer.StandardOutput
            $killerErrors = $killer.StandardError
            [void]$killerOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
            [void]$killerErrors.BaseStream.CopyToAsync([IO.Stream]::Null)
            if ($killer.WaitForExit(5000)) { $treeStopped = $killer.ExitCode -eq 0 }
            else { $killer.Kill() }
        }
    } catch {
        # The direct process kill below also works if taskkill is unavailable.
    } finally {
        if ($killerOutput) { $killerOutput.Dispose() }
        if ($killerErrors) { $killerErrors.Dispose() }
        $killer.Dispose()
    }
    if (!$treeStopped) {
        # Some restricted hosts deny taskkill's process enumeration.
        try { Stop-CodexDescendants $process } catch { }
    }
    if (!$process.HasExited) {
        try { $process.Kill() } catch { if (!$process.HasExited) { throw } }
    }
    if (!$process.WaitForExit(2000)) { throw 'Timed out waiting for codex.exe to terminate.' }
}

function Assert-UsagePath([string] $path) {
    $root = [IO.Path]::GetPathRoot($path)
    if ([IO.File]::GetAttributes($root) -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid usage log root.' }
    $components = $path.Substring($root.Length).Split('\')
    $current = $root
    for ($i = 0; $i -lt $components.Length; $i++) {
        $component = $components[$i]
        if (!$component -or $component -match ':|[. ]$') { throw 'Invalid usage log path.' }
        $current = [IO.Path]::Combine($current, $component)
        try { $attributes = [IO.File]::GetAttributes($current) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { continue }
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -or
            [bool]($attributes -band [IO.FileAttributes]::Directory) -ne ($i -lt $components.Length - 1)) {
            throw 'Invalid usage log file or directory.'
        }
    }
}

function Read-UsageCounters($source, [string] $prefix) {
    $counts = @{}
    foreach ($field in $usageFields) {
        $name = $prefix + $field
        $value = $source.$name
        if ($null -eq $value -and $field -notin 'input_tokens', 'output_tokens') { $value = 0 }
        if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt 0) { return }
        $counts[$field] = [long]$value
    }
    return $counts
}

function Find-UsageBaseline([IO.FileStream] $file, [string] $thread) {
    $previous = $null
    $reader = [IO.StreamReader]::new($file, $utf8, $true, 4096, $true)
    try {
        while ($null -ne ($line = $reader.ReadLine())) {
            try {
                if (!$line.TrimStart().StartsWith('{')) { continue }
                $row = ConvertFrom-Json -InputObject $line
                if (![string]::Equals($row.thread_id, $thread, [StringComparison]::Ordinal) -or $row.has_usage -eq $false) { continue }
                $prefix = ''
                if ($row.PSObject.Properties['thread_total_input_tokens']) { $prefix = 'thread_total_' }
                $counts = Read-UsageCounters $row $prefix
                if ($counts) { $previous = $counts }
            } catch { }
        }
    } finally { $reader.Dispose() }
    return $previous
}

function Add-UsageRecord([string] $path, $record, $current) {
    $provider = $drive = $null
    if ($path -match '^[/\\]{2}[?.][/\\]') { throw 'Invalid usage log path.' }
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem' -or $path -match '^[/\\]{2}[?.][/\\]') { throw 'Invalid usage log path.' }
    $path = [IO.Path]::GetFullPath($path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes($path.ToUpperInvariant()))).Replace('-', '') }
    finally { $sha.Dispose() }

    $mutex = [Threading.Mutex]::new($false, "Global\codex-partner-usage-$hash")
    $locked = $false
    try {
        try { $locked = $mutex.WaitOne(1500) }
        catch [Threading.AbandonedMutexException] { $locked = $true }
        if (!$locked) { return }
        Assert-UsagePath $path
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        Assert-UsagePath $path
        $file = [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
        try {
            $previous = $null
            if ($record.has_usage -and $record.mode -eq 'resume' -and $record.thread_id -and $file.Length -gt 0) {
                $previous = Find-UsageBaseline $file $record.thread_id
            }
            $record.usage_basis = if ($record.mode -eq 'resume' -and !$previous) { 'thread_cumulative' } else { 'delta' }
            $canSubtract = $null -ne $previous -and $current.input_tokens -ge $previous.input_tokens -and
                $current.output_tokens -ge $previous.output_tokens
            foreach ($field in $usageFields) {
                $total = $current[$field]
                if ($canSubtract) {
                    # An omitted or lower optional counter must not erase its last observed total.
                    $total = [Math]::Max($total, $previous[$field])
                    $record[$field] = $total - $previous[$field]
                } else { $record[$field] = $total }
                $record["thread_total_$field"] = $total
            }
            $record.cached_input_tokens = [Math]::Min($record.cached_input_tokens, $record.input_tokens)
            $record.cache_write_input_tokens = [Math]::Min($record.cache_write_input_tokens, $record.input_tokens)
            $record.reasoning_output_tokens = [Math]::Min($record.reasoning_output_tokens, $record.output_tokens)
            $bytes = $utf8.GetBytes((ConvertTo-Json -InputObject $record -Compress) + $newline)
            if ($file.Length -gt 0) {
                [void]$file.Seek(-1, [IO.SeekOrigin]::End)
                if ($file.ReadByte() -ne 10) { $file.WriteByte(10) }
            }
            $file.Write($bytes, 0, $bytes.Length)
        } finally { $file.Dispose() }
    } finally {
        try { if ($locked) { $mutex.ReleaseMutex() } }
        finally { $mutex.Dispose() }
    }
}

$exitCode = 1
$resultThread = ''
$resultModel = 'default'
$resultEffort = 'default'
$reply = ''
$failure = ''
$outputFile = $null
$shimJunction = $null
$child = $null
$childStarted = $false
$stdin = $stdout = $stderr = $null
$stdoutTask = $stderrTask = $null
$processTimer = $null
$usagePath = $null
$hasUsage = $false
$usageFields = 'input_tokens', 'cached_input_tokens', 'cache_write_input_tokens', 'output_tokens', 'reasoning_output_tokens'
$usage = @{}
foreach ($field in $usageFields) { $usage[$field] = [long]0 }
try {
    if (!$NoUsageLog) {
        if ($PSBoundParameters.ContainsKey('UsageLogPath')) { $usagePath = $UsageLogPath }
        else {
            $usagePath = [Environment]::GetEnvironmentVariable('CODEX_PARTNER_USAGE_LOG')
            if ($null -eq $usagePath) { $usagePath = Join-Path $HOME '.gemini\codex-partner\usage.jsonl' }
        }
        if ([string]::IsNullOrWhiteSpace($usagePath) -or $usagePath.Trim() -in 'off', 'none', 'false', '0') {
            $usagePath = $null
        }
    }
} catch { $usagePath = $null }
try {
    if ($args.Count) { throw "Unknown argument: $($args[0])" }
    if ($PSBoundParameters.ContainsKey('ThreadId')) {
        if (!$ThreadId -or $ThreadId -match '^-|[\s\p{Cc}]') {
            throw '-ThreadId requires a non-empty session ID without leading hyphens, whitespace, or control characters.'
        }
        $resultThread = $ThreadId
        if ($PSBoundParameters.ContainsKey('Sandbox')) { throw '-Sandbox cannot be used with -ThreadId (resume).' }
        if ($Worktree) { throw '-Worktree cannot be used with -ThreadId (resume).' }
    }
    if ($Sandbox -cnotin 'read-only', 'workspace-write') { throw 'Use -Sandbox read-only or workspace-write.' }
    if ($PSBoundParameters.ContainsKey('Tier') -and $Tier -notin 'sol', 'astra') {
        throw 'Use -Tier sol or astra.'
    }
    if ($PSBoundParameters.ContainsKey('ReasoningEffort') -and $ReasoningEffort -notin $effortLevels) {
        throw "Use -ReasoningEffort with one of: $($effortLevels -join ', ')."
    }
    $modelOption = $null
    if ($PSBoundParameters.ContainsKey('Model')) {
        $modelOption = '-Model'
    } elseif ($Tier) {
        $modelOption = 'CODEX_PARTNER_{0}_MODEL' -f $Tier.ToUpperInvariant()
        $configuredModel = [Environment]::GetEnvironmentVariable($modelOption)
        if ($null -eq $configuredModel) { $configuredModel = "gpt-6.2-$($Tier.ToLowerInvariant())" }
        $Model = $configuredModel
    }
    if ($modelOption -and (!$Model -or $Model -match '^-|[\s\p{Cc}]')) {
        throw "$modelOption requires a non-empty model name without leading hyphens, whitespace, or control characters."
    }
    if ($Tier) {
        if (!$PSBoundParameters.ContainsKey('ReasoningEffort')) {
            $defaultEffort = $env:CODEX_PARTNER_DEFAULT_EFFORT
            if ($null -eq $defaultEffort) { $defaultEffort = 'xhigh' }
            if ($defaultEffort -notin $effortLevels) {
                throw "CODEX_PARTNER_DEFAULT_EFFORT must be one of: $($effortLevels -join ', ')."
            }
            $ReasoningEffort = $defaultEffort
        }
    }
    if ($TimeoutSeconds -lt 0) { throw '-TimeoutSeconds must be zero or a positive integer.' }
    $exe = $null
    if ($PSBoundParameters.ContainsKey('CodexPath')) {
        $exe = Resolve-CodexExe $CodexPath '-CodexPath'
    } elseif ($env:CODEX_EXE_PATH) {
        $exe = Resolve-CodexExe $env:CODEX_EXE_PATH 'CODEX_EXE_PATH'
    }
    $hasPrompt = $PSBoundParameters.ContainsKey('Prompt')
    $hasFile = $PSBoundParameters.ContainsKey('PromptFile')
    # A literal $input reference tells PS 5.1 ConsoleHost to pump -File stdin
    # to EOF, even if that branch never runs. Look up only the PowerShell records.
    $records = @($ExecutionContext.SessionState.PSVariable.GetValue('input'))
    # Direct -File can report ExpectingInput for the OS handle alone.
    $directFile = $Host.Name -eq 'ConsoleHost' -and !$MyInvocation.Line -and $MyInvocation.PipelinePosition -eq 1
    if (([int]$hasPrompt + [int]$hasFile + [int]($records.Count -gt 0)) -gt 1) {
        throw 'Supply only one of -Prompt, -PromptFile, or pipeline input.'
    }
    if ($hasFile) {
        $file = Get-Item -LiteralPath $PromptFile
        $Prompt = [IO.File]::ReadAllText($file.FullName, $utf8)
    } elseif (!$hasPrompt -and ($records.Count -or ($MyInvocation.ExpectingInput -and !$directFile))) {
        $Prompt = $records -join $newline
    } elseif (!$hasPrompt -and [Console]::IsInputRedirected) {
        $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), $utf8, $false)
        try {
            if ($MyInvocation.ExpectingInput) {
                # Preserve the line endings produced by ConsoleHost's pipeline reader.
                $records = while ($null -ne ($line = $reader.ReadLine())) { $line }
                $Prompt = $records -join $newline
            } else { $Prompt = $reader.ReadToEnd() }
        } finally { $reader.Dispose() }
        if ($Prompt.StartsWith([string][char]0xFEFF, [StringComparison]::Ordinal)) { $Prompt = $Prompt.Substring(1) }
    }
    if ([string]::IsNullOrWhiteSpace($Prompt)) { throw 'Supply a non-empty -Prompt, -PromptFile, or UTF-8 pipeline input.' }
    if (!$ThreadId -and !$NoPreamble) {
        $preamble = @(
            '[Collaboration defaults - follow unless the prompt below explicitly overrides them]'
            '- Reply in English (you may read non-English files and quote exact source text when needed).'
            if ($Sandbox -eq 'workspace-write') {
                '- Report concrete findings, changes, verification, and any open decisions or genuine blockers rather than speculative caveats.'
                '- Do not edit narrative or steering docs (README, AGENTS.md/GEMINI.md, design docs, experiment conclusions, or Chinese docs) unless explicitly asked; return verified facts and metrics instead.'
                '- Stop only for a genuine blocker that makes the goal impossible or unsafe; otherwise adapt within scope and finish until checks pass.'
            } else {
                '- Report concrete findings, verification, and any open decisions or genuine blockers rather than speculative caveats.'
            }
        ) -join $newline
        $Prompt = $preamble + $newline + $newline + $Prompt
    }
    $promptBytes = $utf8.GetBytes($Prompt)
    $directory = Get-Item -LiteralPath $WorkDir
    if ($directory -isnot [IO.DirectoryInfo]) { throw "-WorkDir must be a filesystem directory: $WorkDir" }
    if (!$exe) { $exe = Find-CodexExe }
    $tempPath = [IO.Path]::Combine([IO.Path]::GetTempPath(), "codex-bridge-$([Guid]::NewGuid().ToString('N')).tmp")
    $tempFile = [IO.File]::Open($tempPath, [IO.FileMode]::CreateNew)
    $outputFile = $tempPath
    $tempFile.Dispose()
    $cliArgs = @('exec')
    if ($ThreadId) { $cliArgs += 'resume' }
    $cliArgs += @('--skip-git-repo-check', '--json', '-o', $outputFile)
    if (!$ThreadId) { $cliArgs += @('-C', $directory.FullName, '-s', $Sandbox) }
    if ($Model) {
        $resultModel = $Model
        $cliArgs += @('-m', $resultModel)
    }
    if ($ReasoningEffort) {
        $resultEffort = $ReasoningEffort.ToLowerInvariant()
        $cliArgs += @('-c', "model_reasoning_effort=$resultEffort")
    }
    if ($Worktree) { $cliArgs += '--worktree' }
    if ($ThreadId) { $cliArgs += $ThreadId }
    $cliArgs += '-'

    $child = [Diagnostics.Process]::new()
    $start = $child.StartInfo
    $isBatch = [IO.Path]::GetExtension($exe) -in '.cmd', '.bat'
    $arguments = ($cliArgs | ForEach-Object { ConvertTo-NativeArgument $_ -ForBatch:$isBatch }) -join ' '
    if ($isBatch) {
        $shimDir = [IO.Path]::GetDirectoryName($exe)
        # npm's unquoted "SET dp0=%~dp0" reparses its own directory inside
        # the shim. Give that template a safe path to the same installation.
        if ($shimDir -match '[&^()]' -and (Select-String -LiteralPath $exe -Pattern '^\s*@?SET\s+dp0=%~dp0\s*$' -Quiet)) {
            $aliasDir = [IO.Path]::GetDirectoryName($outputFile)
            if ($aliasDir -match '[&^()]') {
                throw 'This npm shim expands its install path without quotes. Use a TMP directory without &, ^ or parentheses, or select codex.exe.'
            }
            $link = New-Item -ItemType Junction -Path ($outputFile + '.shim') -Target ([WildcardPattern]::Escape($shimDir))
            $shimJunction = $link.FullName
            $exe = [IO.Path]::Combine($shimJunction, [IO.Path]::GetFileName($exe))
        }
        $commandLine = '"' + $exe + '" ' + $arguments
        if ($commandLine.Length -gt 8191) { throw 'Codex batch command exceeds the cmd.exe length limit.' }
        # One child-local expansion keeps literal %VAR% from being expanded.
        # /s removes the outer quotes and /v:off leaves literal ! intact.
        $start.EnvironmentVariables['CODEX_BRIDGE_BATCH_COMMAND'] = $commandLine
        $start.EnvironmentVariables['NoDefaultCurrentDirectoryInExePath'] = '1'
        $start.FileName = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
        $start.Arguments = '/d /v:off /s /c "%CODEX_BRIDGE_BATCH_COMMAND%"'
    } else {
        $start.FileName = $exe
        $start.Arguments = $arguments
    }
    $start.WorkingDirectory = $directory.FullName
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    # Keep draining even if an unrelated diagnostic contains a malformed byte.
    $logEncoding = [Text.UTF8Encoding]::new($false)
    $start.StandardOutputEncoding = $logEncoding
    $start.StandardErrorEncoding = $logEncoding

    if ($start.PSObject.Properties['StandardInputEncoding']) {
        $start.StandardInputEncoding = $utf8
        $childStarted = $child.Start()
    } else {
        # .NET Framework flushes its stdin writer as it starts the process.
        # Only override the shared console setting if that flush would emit a BOM.
        [Threading.Monitor]::Enter($consoleLock)
        try {
            $previousInput = [Console]::InputEncoding
            $suppressPreamble = $previousInput.GetPreamble().Length -gt 0
            if ($suppressPreamble) { [Console]::InputEncoding = $utf8 }
            try { $childStarted = $child.Start() } finally {
                if ($suppressPreamble) { [Console]::InputEncoding = $previousInput }
            }
        } finally { [Threading.Monitor]::Exit($consoleLock) }
    }
    $processTimer = [Diagnostics.Stopwatch]::StartNew()
    $stdin = $child.StandardInput.BaseStream
    $stdout = $child.StandardOutput
    $stderr = $child.StandardError

    # Keep all three pipes moving while retaining only the current stdout line,
    # the final message and bounded diagnostics. Read stderr in fixed-size chunks
    # so diagnostics without newlines cannot grow the buffer.
    $stderrBuffer = [char[]]::new(4096)
    $stderrLines = [Collections.Generic.List[string]]::new()
    $stderrLine = ''
    $stdoutTask = $stdout.ReadLineAsync()
    $stderrTask = $stderr.ReadAsync($stderrBuffer, 0, $stderrBuffer.Length)
    $stdinTask = $stdin.WriteAsync($promptBytes, 0, $promptBytes.Length)
    $stdinFlushing = $false
    $writeFailure = ''
    $eventError = ''
    $turnInProgress = $false
    $plainError = ''
    $pending = [Collections.Generic.List[Threading.Tasks.Task]]::new()
    while ($stdoutTask -or $stderrTask -or $stdinTask) {
        $pending.Clear()
        if ($stdoutTask) { $pending.Add($stdoutTask) }
        if ($stderrTask) { $pending.Add($stderrTask) }
        if ($stdinTask) { $pending.Add($stdinTask) }
        if ([Threading.Tasks.Task]::WaitAny($pending.ToArray(), (Get-BridgeWaitMilliseconds)) -lt 0) { continue }

        if ($stdinTask -and $stdinTask.IsCompleted) {
            try {
                [void]$stdinTask.GetAwaiter().GetResult()
                if ($stdinFlushing) { $stdinTask = $null } else {
                    $stdinFlushing = $true
                    $stdinTask = $stdin.FlushAsync()
                }
            } catch {
                $writeFailure = $_.Exception.Message
                $stdinTask = $null
            }
            if (!$stdinTask) {
                try { $stdin.Dispose() } catch { $writeFailure = $_.Exception.Message }
                $stdin = $null
                $promptBytes = $null
            }
        }

        if ($stderrTask -and $stderrTask.IsCompleted) {
            $count = $stderrTask.GetAwaiter().GetResult()
            if ($stderrLines.Count -lt 4) {
                $parts = @('')
                if ($count) { $parts = [string]::new($stderrBuffer, 0, $count).Split([char[]]"`r`n") }
                for ($i = 0; $i -lt $parts.Length -and $stderrLines.Count -lt 4; $i++) {
                    $part = $parts[$i]
                    if (!$stderrLine) { $part = $part.TrimStart() }
                    $length = [Math]::Min(321 - $stderrLine.Length, $part.Length)
                    $stderrLine += $part.Substring(0, $length)
                    if ($count -and $i -eq $parts.Length - 1) { break }
                    $diagnostic = Format-DiagnosticLine $stderrLine
                    if ($diagnostic -and !$stderrLines.Contains($diagnostic)) { $stderrLines.Add($diagnostic) }
                    $stderrLine = ''
                }
            }
            $stderrTask = $null
            if ($count) { $stderrTask = $stderr.ReadAsync($stderrBuffer, 0, $stderrBuffer.Length) }
        }

        if ($stdoutTask -and $stdoutTask.IsCompleted) {
            $line = $stdoutTask.GetAwaiter().GetResult()
            $stdoutTask = $null
            if ($null -eq $line) { continue }
            $stdoutTask = $stdout.ReadLineAsync()
            if (!$line.TrimStart().StartsWith('{')) {
                $diagnostic = Format-DiagnosticLine $line
                if ($diagnostic) { $plainError = $diagnostic }
                continue
            }
            try { $event = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
            switch ($event.type) {
                'thread.started' { if ($event.thread_id) { $resultThread = $event.thread_id } }
                'turn.started' {
                    $turnInProgress = $true
                    $reply = ''
                    $eventError = ''
                }
                'item.completed' { if ($event.item.type -eq 'agent_message') { $reply = [string]$event.item.text } }
                'turn.completed' {
                    # A successful turn can follow a recoverable error (for example, a retry).
                    $turnInProgress = $false
                    $eventError = ''
                    try {
                        if ($usagePath -and $event.usage) {
                            $counts = Read-UsageCounters $event.usage ''
                            if ($counts) {
                                $usage = $counts
                                $hasUsage = $true
                            }
                        }
                    } catch { }
                }
                { $_ -in 'turn.failed', 'error' } {
                    if ($_ -eq 'turn.failed') {
                        $turnInProgress = $false
                        $reply = ''
                    }
                    $errorProperty = $event.PSObject.Properties['error']
                    $detail = Get-BriefError @(
                        if ($errorProperty -and $null -ne $errorProperty.Value -and $errorProperty.Value.PSObject.Properties['message']) {
                            $errorProperty.Value.message
                        }
                        if ($event.PSObject.Properties['message']) { $event.message }
                    )
                    if ($detail) { $eventError = $detail }
                    elseif (!$eventError) { $eventError = "codex.exe reported $($event.type)." }
                }
            }
            $event = $null
        }
    }
    while (!$child.WaitForExit((Get-BridgeWaitMilliseconds))) { }
    $exitCode = $child.ExitCode
    if ($exitCode -eq 0 -and $eventError) { $exitCode = 1 }
    if ($exitCode -ne 0) {
        $failure = Get-BriefError @($eventError, ($stderrLines -join $newline), $plainError)
        if (!$failure) { $failure = "codex.exe exited with code $exitCode without a diagnostic." }
    } else {
        if ($writeFailure) { throw $writeFailure }
        $finalText = $null
        if ([IO.File]::Exists($outputFile)) {
            $finalText = [IO.File]::ReadAllText($outputFile, $utf8)
        }
        if (![string]::IsNullOrWhiteSpace($finalText)) { $reply = $finalText }
        elseif ($turnInProgress) { throw 'codex.exe ended before turn.completed and produced no final reply file content.' }
        if ([string]::IsNullOrWhiteSpace($reply)) { throw 'No valid reply was received from codex.exe.' }
    }
} catch {
    if ($exitCode -eq 0) { $exitCode = 1 }
    $failure = Get-BriefError @($_.Exception.Message)
    if (!$failure) { $failure = 'The bridge could not complete the request.' }
} finally {
    $canRemoveOutput = $true
    try {
        if ($childStarted -and (!$child.HasExited -or $stdoutTask -or $stderrTask)) {
            Stop-CodexProcess $child
        }
    } catch {
        $canRemoveOutput = $false
        if ($exitCode -eq 0) { $exitCode = 1 }
        $failure = Get-BriefError @($failure, "Could not stop codex.exe: $($_.Exception.Message)", "Temporary file retained: $outputFile")
    }
    foreach ($resource in @($stdin, $stdout, $stderr, $child)) {
        if (!$resource) { continue }
        try { $resource.Dispose() } catch {
            if ($exitCode -eq 0) { $exitCode = 1 }
            $failure = Get-BriefError @($failure, $_.Exception.Message)
        }
    }
    if ($shimJunction) {
        # Removing the junction itself must never recurse into the installation.
        try { [IO.Directory]::Delete($shimJunction, $false) } catch {
            if ($exitCode -eq 0) { $exitCode = 1 }
            $failure = Get-BriefError @('Could not remove the temporary npm directory junction.', $failure, $_.Exception.Message)
        }
    }
    if ($outputFile -and $canRemoveOutput) {
        try { [IO.File]::Delete($outputFile) } catch {
            if ($exitCode -eq 0) { $exitCode = 1 }
            $failure = Get-BriefError @("Could not remove temporary file: $outputFile", $failure, $_.Exception.Message)
        }
    }
    if ($childStarted -and $usagePath) {
        try {
            $record = [ordered]@{
                timestamp = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
                status = if ($exitCode -eq 0) { 'ok' } else { 'error' }
                exit_code = $exitCode
                mode = if ($ThreadId) { 'resume' } else { 'new' }
                thread_id = [string]$resultThread
                project = $directory.Name
                model = $resultModel
                reasoning_effort = $resultEffort
                duration_ms = [long]$processTimer.ElapsedMilliseconds
                has_usage = $hasUsage
            }
            Add-UsageRecord $usagePath $record $usage
        } catch {
            # The optional ledger must never alter the bridge result.
        }
    }
}

$status = 'ok'
if ($exitCode -ne 0) { $status = 'error' }
if ($AsJson) {
    $result = [ordered]@{
        status = $status
        thread_id = [string]$resultThread
        model = $resultModel
        reasoning_effort = $resultEffort
        exit_code = $exitCode
    }
    if ($exitCode -eq 0) { $result.reply = $reply } else { $result.error = $failure }
    $outputText = ConvertTo-Json -InputObject $result -Compress
} else {
    $body = @('--- REPLY ---', $reply)
    if ($exitCode -ne 0) { $body = @('--- ERROR ---', $failure) }
    $outputText = (@("STATUS: $status", "THREAD_ID: $resultThread", "MODEL: $resultModel", "EFFORT: $resultEffort", "EXIT_CODE: $exitCode") + $body) -join $newline
}

# Only ConsoleHost's redirected text output can require a console encoding change.
if ($Host.Name -eq 'ConsoleHost' -and [Console]::IsOutputRedirected -and
    (!$MyInvocation.Line -or $MyInvocation.PipelinePosition -eq $MyInvocation.PipelineLength)) {
    [Threading.Monitor]::Enter($consoleLock)
    try {
        $previousOutput = [Console]::OutputEncoding
        $needsUtf8 = $previousOutput.CodePage -ne $utf8.CodePage -or $previousOutput.GetPreamble().Length -gt 0
        if ($needsUtf8) { [Console]::OutputEncoding = $utf8 }
        try { Write-Output $outputText } finally {
            if ($needsUtf8) { [Console]::OutputEncoding = $previousOutput }
        }
    } finally { [Threading.Monitor]::Exit($consoleLock) }
} else { Write-Output $outputText }
exit $exitCode
