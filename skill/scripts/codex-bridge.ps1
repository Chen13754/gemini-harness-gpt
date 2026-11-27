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
    [int] $TimeoutSeconds = 0
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$newline = [Environment]::NewLine
$consoleLock = [string]::Intern('codex-bridge.console-encoding')
$effortLevels = 'low', 'medium', 'high', 'xhigh'

function Resolve-CodexExe([string] $path, [string] $option) {
    try {
        $file = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($file -isnot [IO.FileInfo] -or $file.Extension -ne '.exe') { throw 'Expected an .exe file.' }
        $share = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
        [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, $share).Dispose()
    } catch {
        throw "$option must point to an accessible .exe file. $($_.Exception.Message)"
    }
    $file.FullName
}

function Find-CodexExe {
    foreach ($command in (Get-Command codex -CommandType Application -All -ErrorAction SilentlyContinue)) {
        if ($command.Path -like '*.exe') { return $command.Path }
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
    throw 'codex.exe was not found. Set -CodexPath or CODEX_EXE_PATH to an accessible executable.'
}

function ConvertTo-NativeArgument([string] $value) {
    # ProcessStartInfo on .NET Framework takes a single Windows command line.
    # Double backslashes before a literal quote and before the closing quote.
    '"' + (($value -replace '(\\*)"', '$1$1\"') -replace '(\\+)\z', '$1$1') + '"'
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

$exitCode = 1
$resultThread = ''
$resultModel = 'default'
$resultEffort = 'default'
$reply = ''
$failure = ''
$outputFile = $null
$child = $null
$childStarted = $false
$stdin = $stdout = $stderr = $null
try {
    if ($args.Count) { throw "Unknown argument: $($args[0])" }
    if ($PSBoundParameters.ContainsKey('ThreadId')) {
        if (!$ThreadId -or $ThreadId -match '^-|[\s\p{Cc}]') {
            throw '-ThreadId requires a non-empty session ID without leading hyphens, whitespace, or control characters.'
        }
        $resultThread = $ThreadId
        if ($PSBoundParameters.ContainsKey('Sandbox')) { throw '-Sandbox cannot be used with -ThreadId (resume).' }
    }
    if ($Sandbox -cnotin 'read-only', 'workspace-write') { throw 'Use -Sandbox read-only or workspace-write.' }
    if ($PSBoundParameters.ContainsKey('Tier') -and $Tier -notin 'sol', 'astra') {
        throw 'Use -Tier sol or astra.'
    }
    if ($PSBoundParameters.ContainsKey('ReasoningEffort') -and $ReasoningEffort -notin $effortLevels) {
        throw 'Use -ReasoningEffort low, medium, high, or xhigh.'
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
                throw 'CODEX_PARTNER_DEFAULT_EFFORT must be low, medium, high, or xhigh.'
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
    # powershell.exe -File also sets ExpectingInput when redirected stdin is empty.
    # Let ConsoleHost finish decoding that pipeline; racing its reader loses data.
    $records = @($input)
    if (([int]$hasPrompt + [int]$hasFile + [int]($records.Count -gt 0)) -gt 1) {
        throw 'Supply only one of -Prompt, -PromptFile, or pipeline input.'
    }
    if ($hasFile) {
        $file = Get-Item -LiteralPath $PromptFile
        $Prompt = [IO.File]::ReadAllText($file.FullName, $utf8)
    } elseif (!$hasPrompt -and $MyInvocation.ExpectingInput) {
        $Prompt = $records -join $newline
    } elseif (!$hasPrompt -and [Console]::IsInputRedirected) {
        $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), $utf8, $false)
        try { $Prompt = $reader.ReadToEnd() } finally { $reader.Dispose() }
        if ($Prompt.StartsWith([string][char]0xFEFF, [StringComparison]::Ordinal)) { $Prompt = $Prompt.Substring(1) }
    }
    if ([string]::IsNullOrWhiteSpace($Prompt)) { throw 'Supply a non-empty -Prompt, -PromptFile, or UTF-8 pipeline input.' }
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
    $start.FileName = $exe
    $start.Arguments = ($cliArgs | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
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
                'item.completed' { if ($event.item.type -eq 'agent_message') { $reply = [string]$event.item.text } }
                'turn.failed'    { if ($event.error.message) { $eventError = Get-BriefError @($event.error.message) } }
                'error'          { if ($event.message) { $eventError = Get-BriefError @($event.message) } }
            }
            $event = $null
        }
    }
    while (!$child.WaitForExit((Get-BridgeWaitMilliseconds))) { }
    $exitCode = $child.ExitCode
    if ($exitCode -ne 0) {
        $failure = Get-BriefError @($eventError, ($stderrLines -join $newline), $plainError)
        if (!$failure) { $failure = "codex.exe exited with code $exitCode without a diagnostic." }
    } else {
        if ($writeFailure) { throw $writeFailure }
        if ([IO.File]::Exists($outputFile)) {
            $finalText = [IO.File]::ReadAllText($outputFile, $utf8)
            if (![string]::IsNullOrWhiteSpace($finalText)) { $reply = $finalText }
        }
        if ([string]::IsNullOrWhiteSpace($reply)) { throw 'No valid reply was received from codex.exe.' }
    }
} catch {
    if ($exitCode -eq 0) { $exitCode = 1 }
    $failure = Get-BriefError @($_.Exception.Message)
    if (!$failure) { $failure = 'The bridge could not complete the request.' }
} finally {
    $canRemoveOutput = $true
    try {
        if ($childStarted -and !$child.HasExited) {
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
    if ($outputFile -and $canRemoveOutput) {
        try { [IO.File]::Delete($outputFile) } catch {
            if ($exitCode -eq 0) { $exitCode = 1 }
            $failure = Get-BriefError @("Could not remove temporary file: $outputFile", $failure, $_.Exception.Message)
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
