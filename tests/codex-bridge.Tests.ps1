#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Minor -ne 1) {
    & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$repo = Split-Path -Parent $PSScriptRoot
$bridge = Join-Path $repo 'skill\scripts\codex-bridge.ps1'
$usageScript = Join-Path $repo 'skill\scripts\codex-usage.ps1'
$installer = Join-Path $repo 'install.ps1'
$skill = Join-Path $repo 'skill\SKILL.md'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$tempParent = [IO.Path]::GetFullPath($repo)
$testRoot = [IO.Path]::Combine($tempParent, "codex-bridge-tests-$([Guid]::NewGuid().ToString('N'))")
$markerName = '.gemini-harness-gpt-managed'
$bridgeTemp = Join-Path $testRoot 'bridge temp'
$workingDir = Join-Path $testRoot 'working [dir]'
$isolatedHome = Join-Path $testRoot 'test home'
$isolatedLedger = Join-Path $isolatedHome '.gemini\codex-partner\usage.jsonl'
$managedPaths = 'SKILL.md', 'scripts\codex-bridge.ps1', 'scripts\codex-usage.ps1', 'references\operations.md'
$runner = Join-Path $testRoot 'invoke-test.ps1'
$mockSource = Join-Path $testRoot 'mock.cs'
$mockExe = Join-Path $testRoot 'codex.exe'
$shimDir = Join-Path $testRoot 'npm & [bin] (%BRIDGE_TEST_LITERAL%)!^'
$cmdShim = Join-Path $shimDir 'codex.cmd'
$batDir = Join-Path $testRoot 'bat only'
$batShim = Join-Path $batDir 'codex.bat'
$asyncShim = Join-Path $shimDir 'async.cmd'
$npmShim = Join-Path $shimDir 'npm-codex.cmd'
$shimWorkDir = Join-Path $testRoot 'project & [dir] ^(%BRIDGE_TEST_LITERAL%)!'
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$mockReports = [Collections.Generic.List[string]]::new()
$passed = 0
$failed = 0

function Assert-True([bool] $condition, [string] $message) {
    if (!$condition) { throw $message }
}

function Assert-Equal($actual, $expected, [string] $label) {
    if ($actual -cne $expected) { throw "Expected $label to be <$expected>, got <$actual>." }
}

function Assert-SameFile([string] $actual, [string] $expected) {
    Assert-Equal (Get-FileHash -LiteralPath $actual).Hash (Get-FileHash -LiteralPath $expected).Hash 'file hash'
}

function Test-Case([string] $name, [scriptblock] $body) {
    try {
        & $body
        $script:passed++
        Write-Host "PASS $name"
    } catch {
        $script:failed++
        Write-Host "FAIL $name - $($_.Exception.Message)"
    }
}

function Start-ScriptCase {
    param(
        [string] $Script,
        [hashtable] $Parameters = @{},
        [hashtable] $Environment = @{},
        [string[]] $Pipeline,
        [string] $HomeDirectory = $isolatedHome,
        [switch] $TrackUsage,
        [string] $DirectFileArguments,
        [switch] $KeepStdinOpen,
        [switch] $StrictMode
    )

    if (!$HomeDirectory) { $HomeDirectory = $isolatedHome }
    if ($Script -eq $bridge -and !$TrackUsage) {
        $Parameters = $Parameters.Clone()
        $Parameters.NoUsageLog = $true
    }
    $id = [Guid]::NewGuid().ToString('N')
    $invocationFile = Join-Path $testRoot "$id.clixml"
    $reportFile = Join-Path $testRoot "$id.json"
    $mockReports.Add($reportFile)
    $process = [Diagnostics.Process]::new()
    $start = $process.StartInfo
    $start.FileName = $windowsPowerShell
    if ($DirectFileArguments) {
        $start.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $Script + '" ' + $DirectFileArguments
    } else {
        Export-Clixml -LiteralPath $invocationFile -InputObject @{
            Script = $Script
            Parameters = $Parameters
            Pipeline = $Pipeline
            HomeDirectory = $HomeDirectory
            StrictMode = [bool]$StrictMode
        }
        $start.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $runner + '"'
    }
    $start.WorkingDirectory = $workingDir
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $start.EnvironmentVariables['CODEX_EXE_PATH'] = $mockExe
    $start.EnvironmentVariables['CODEX_PARTNER_USAGE_LOG'] = $isolatedLedger
    $start.EnvironmentVariables['BRIDGE_TEST_INVOCATION'] = $invocationFile
    $start.EnvironmentVariables['BRIDGE_TEST_REPORT'] = $reportFile
    $start.EnvironmentVariables['BRIDGE_TEST_MODE'] = 'echo'
    $start.EnvironmentVariables['BRIDGE_TEST_MOCK_EXE'] = $mockExe
    $start.EnvironmentVariables['TEMP'] = $bridgeTemp
    $start.EnvironmentVariables['TMP'] = $bridgeTemp
    foreach ($name in 'CODEX_PARTNER_SOL_MODEL', 'CODEX_PARTNER_ASTRA_MODEL', 'CODEX_PARTNER_DEFAULT_EFFORT') {
        $start.EnvironmentVariables.Remove($name)
    }
    foreach ($entry in $Environment.GetEnumerator()) {
        if ($null -eq $entry.Value) { $start.EnvironmentVariables.Remove($entry.Key) }
        else { $start.EnvironmentVariables[$entry.Key] = $entry.Value }
    }
    [void]$process.Start()
    $children.Add($process)
    if (!$KeepStdinOpen) { $process.StandardInput.Close() }
    [pscustomobject]@{
        Process = $process
        Output = $process.StandardOutput.ReadToEndAsync()
        Errors = $process.StandardError.ReadToEndAsync()
        ReportFile = $reportFile
    }
}

function Complete-ScriptCase($case, [int] $timeoutMilliseconds = 45000) {
    if (!$case.Process.WaitForExit($timeoutMilliseconds)) {
        $case.Process.Kill()
        throw "Test PowerShell process exceeded $timeoutMilliseconds ms."
    }
    if (![Threading.Tasks.Task]::WaitAll(@($case.Output, $case.Errors), 5000)) {
        throw 'Test PowerShell process did not close its output pipes.'
    }
    $result = [pscustomobject]@{
        ExitCode = $case.Process.ExitCode
        Output = $case.Output.GetAwaiter().GetResult()
        Errors = $case.Errors.GetAwaiter().GetResult()
        Report = $null
    }
    [void]$children.Remove($case.Process)
    $case.Process.Dispose()
    if ([IO.File]::Exists($case.ReportFile)) {
        $result.Report = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($case.ReportFile, $utf8))
    }
    $result
}

function Invoke-BridgeCase([hashtable] $Parameters = @{}, [hashtable] $Environment = @{}, [string[]] $Pipeline, [switch] $TrackUsage, [switch] $StrictMode) {
    $options = @{ AsJson = $true }
    if (!$Parameters.ContainsKey('PromptFile') -and !$Pipeline) { $options.Prompt = 'test prompt' }
    foreach ($entry in $Parameters.GetEnumerator()) { $options[$entry.Key] = $entry.Value }
    Complete-ScriptCase (Start-ScriptCase -Script $bridge -Parameters $options -Environment $Environment -Pipeline $Pipeline -TrackUsage:$TrackUsage -StrictMode:$StrictMode)
}

function Invoke-UsageCase([hashtable] $Parameters, [hashtable] $Environment = @{}) {
    Complete-ScriptCase (Start-ScriptCase -Script $usageScript -Parameters $Parameters -Environment $Environment)
}

function Read-UsageResult($run) {
    Assert-Equal $run.ExitCode 0 "usage script exit code ($($run.Errors))"
    Assert-Equal $run.Errors '' 'usage stderr'
    ConvertFrom-Json -InputObject $run.Output
}

function Read-BridgeResult($result, [int] $expectedCode = 0) {
    Assert-Equal $result.ExitCode $expectedCode "process exit code (stdout: $($result.Output) stderr: $($result.Errors))"
    Assert-True ([string]::IsNullOrWhiteSpace($result.Errors)) "Unexpected stderr: $($result.Errors)"
    $json = ConvertFrom-Json -InputObject $result.Output
    Assert-Equal $json.exit_code $expectedCode 'JSON exit_code'
    if ($expectedCode -eq 0) {
        Assert-Equal $json.status 'ok' 'JSON status'
        Assert-True ($null -ne $json.reply -and $null -eq $json.error) 'Expected a reply in the success envelope.'
    } else {
        Assert-Equal $json.status 'error' 'JSON status'
        Assert-True ($null -ne $json.error -and $null -eq $json.reply) 'Expected an error in the failure envelope.'
    }
    $json
}

function Assert-Argument($report, [string] $flag, [string] $value) {
    $index = [Array]::IndexOf($report.arguments, $flag)
    Assert-True ($index -ge 0 -and $index + 1 -lt $report.arguments.Count) "Missing argument $flag."
    Assert-Equal $report.arguments[$index + 1] $value "value of $flag"
}

function Assert-ForwardedPrompt($run, [string] $expected) {
    [void](Read-BridgeResult $run)
    $bytes = [Convert]::FromBase64String($run.Report.stdin)
    Assert-True ([string]::Equals($utf8.GetString($bytes), $expected, [StringComparison]::Ordinal)) 'Forwarded UTF-8 prompt differs from the expected text.'
}

function Assert-TextEffort($run, [string] $effort) {
    Assert-Equal $run.ExitCode 0 "bridge exit code ($($run.Output) $($run.Errors))"
    Assert-Argument $run.Report '-c' "model_reasoning_effort=$effort"
    Assert-True (($run.Output -split '\r?\n') -ccontains "EFFORT: $effort") "Missing EFFORT: $effort line."
}

function Assert-InvalidBridge([hashtable] $parameters, [string] $message, [hashtable] $environment = @{}) {
    $run = Invoke-BridgeCase $parameters $environment
    $json = Read-BridgeResult $run 1
    Assert-True ($json.error.Contains($message)) "Unexpected bridge error: $($json.error)"
    Assert-True ($null -eq $run.Report) 'Invalid inputs launched the mock.'
}

function Invoke-InstallerCase([hashtable] $Parameters, [string] $HomeDirectory, [string] $Script = $installer) {
    if (!$Parameters.ContainsKey('TargetDir') -and !$HomeDirectory) {
        throw 'Installer tests require an explicit target or an isolated home directory.'
    }
    Complete-ScriptCase (Start-ScriptCase -Script $Script -Parameters $Parameters -HomeDirectory $HomeDirectory)
}

function New-LegacyInstallation([string] $target, [switch] $WithUnmanagedUsage, [string[]] $Manifest = @('gemini-harness-gpt')) {
    [void][IO.Directory]::CreateDirectory((Join-Path $target 'scripts'))
    $legacyPaths = if ($Manifest[0] -eq 'gemini-harness-gpt') { 'SKILL.md', 'scripts\codex-bridge.ps1' } else { $Manifest }
    foreach ($relativePath in $legacyPaths) {
        [IO.File]::WriteAllText((Join-Path $target $relativePath), 'legacy content', $utf8)
    }
    [IO.File]::WriteAllText((Join-Path $target $markerName), ($Manifest -join [Environment]::NewLine), $utf8)
    if ($WithUnmanagedUsage) {
        [IO.File]::WriteAllText((Join-Path $target 'scripts\codex-usage.ps1'), 'user-owned usage', $utf8)
    }
}

try {
    [void][IO.Directory]::CreateDirectory($bridgeTemp)
    [void][IO.Directory]::CreateDirectory($workingDir)
    [void][IO.Directory]::CreateDirectory($isolatedHome)
    [void][IO.Directory]::CreateDirectory($shimDir)
    [void][IO.Directory]::CreateDirectory($batDir)
    [void][IO.Directory]::CreateDirectory($shimWorkDir)
    foreach ($shim in $cmdShim, $batShim) {
        [IO.File]::WriteAllLines($shim, @('@echo off', 'set "BRIDGE_TEST_USED_SHIM=%~x0"', '"%~dp0..\codex.exe" %*'), $utf8)
    }
    [IO.File]::WriteAllLines($asyncShim, @('@echo off', 'start "" /b "%~dp0..\codex.exe" %*'), $utf8)
    [IO.File]::WriteAllLines($npmShim, @('@echo off', 'SET dp0=%~dp0',
        'if not exist "%dp0%codex.cmd" exit /b 91', '"%BRIDGE_TEST_MOCK_EXE%" %*'), $utf8)
    [IO.File]::WriteAllText($runner, @'
$ErrorActionPreference = 'Stop'
$call = Import-Clixml -LiteralPath $env:BRIDGE_TEST_INVOCATION
function Get-AppxPackage {
    param($Name)
    if ($Name -eq 'OpenAI.Codex' -and $env:BRIDGE_TEST_APPX_LOCATION) {
        [pscustomobject]@{ Version = '1.0'; InstallLocation = $env:BRIDGE_TEST_APPX_LOCATION }
    }
}
if ($call.HomeDirectory) { Set-Variable -Name HOME -Value $call.HomeDirectory -Force }
$parameters = $call.Parameters
if ($call.StrictMode) { Set-StrictMode -Version Latest }
if ($call.Pipeline) { $call.Pipeline | & $call.Script @parameters }
else { & $call.Script @parameters }
exit $LASTEXITCODE
'@, $utf8)
    [IO.File]::WriteAllText($mockSource, @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

internal static class MockCodex
{
    private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();

    // Parent PID is the sixth pointer-sized field of PROCESS_BASIC_INFORMATION.
    [DllImport("ntdll.dll")]
    private static extern int NtQueryInformationProcess(IntPtr handle, int infoClass,
        [Out] IntPtr[] info, int size, out int returned);

    private static void Emit(object value)
    {
        Console.WriteLine(Json.Serialize(value));
    }

    private static void Reply(string text)
    {
        Emit(new { type = "item.completed", item = new { type = "agent_message", text = text } });
    }

    private static void Usage(long input, long cached, long written, long output, long reasoning)
    {
        Emit(new { type = "turn.completed", usage = new {
            input_tokens = input, cached_input_tokens = cached, cache_write_input_tokens = written,
            output_tokens = output, reasoning_output_tokens = reasoning
        }});
    }

    private static int Main(string[] args)
    {
        if (args.Length == 2 && args[0] == "--abandon-mutex")
        {
            var mutex = Mutex.OpenExisting(args[1]);
            mutex.WaitOne();
            GC.KeepAlive(mutex);
            return 0;
        }
        if (args.Length == 1 && args[0] == "--sleep-child")
        {
            Thread.Sleep(30000);
            return 0;
        }

        Console.OutputEncoding = Utf8;
        int outputIndex = Array.IndexOf(args, "-o");
        if (outputIndex < 0 || outputIndex + 1 >= args.Length)
            return 90;

        string output = args[outputIndex + 1];
        byte[] bytes;
        using (var stdin = new MemoryStream())
        {
            Console.OpenStandardInput().CopyTo(stdin);
            bytes = stdin.ToArray();
        }
        string mode = Environment.GetEnvironmentVariable("BRIDGE_TEST_MODE");
        int? childPid = null;
        int? parentPid = null;
        if (mode == "timeout")
        {
            var info = new IntPtr[6];
            int returned;
            if (NtQueryInformationProcess(new IntPtr(-1), 0, info, info.Length * IntPtr.Size, out returned) == 0)
                parentPid = info[5].ToInt32();
            using (var child = Process.Start(new ProcessStartInfo
            {
                FileName = typeof(MockCodex).Assembly.Location,
                Arguments = "--sleep-child",
                UseShellExecute = false,
                CreateNoWindow = true
            }))
            {
                childPid = child.Id;
            }
        }
        File.WriteAllText(Environment.GetEnvironmentVariable("BRIDGE_TEST_REPORT"),
            Json.Serialize(new {
                arguments = args,
                outputFile = output,
                workingDirectory = Directory.GetCurrentDirectory(),
                executable = typeof(MockCodex).Assembly.Location,
                noDefaultCwd = Environment.GetEnvironmentVariable("NoDefaultCurrentDirectoryInExePath"),
                shim = Environment.GetEnvironmentVariable("BRIDGE_TEST_USED_SHIM"),
                stdin = Convert.ToBase64String(bytes),
                pid = Process.GetCurrentProcess().Id,
                parentPid = parentPid,
                childPid = childPid
            }), Utf8);
        string prompt = Utf8.GetString(bytes);
        Emit(new { type = "thread.started", thread_id = "mock-thread" });
        if (mode == "usage" || mode == "multi-usage" || mode == "error-with-usage")
            Usage(22743, 15488, 0, 12, 3);
        if (mode == "multi-usage")
        {
            Emit(new { type = "turn.completed" });
            Usage(3000000000L, 15519, 4, 20, 8);
        }
        if (mode == "usage-100") Usage(100, 60, 10, 20, 8);
        if (mode == "usage-130-missing-cache")
            Emit(new { type = "turn.completed", usage = new {
                input_tokens = 130, cache_write_input_tokens = 55, output_tokens = 25, reasoning_output_tokens = 2
            }});
        if (mode == "usage-recovered") Usage(150, 65, 56, 29, 10);
        if (mode == "usage-130") Usage(130, 80, 13, 25, 10);
        if (mode == "usage-150") Usage(150, 90, 13, 29, 13);
        if (mode == "usage-clamp") Usage(130, 100, 13, 25, 20);
        switch (mode)
        {
            case "timeout":
                Thread.Sleep(30000);
                break;
            case "empty":
                File.WriteAllText(output, " \r\n", Utf8);
                break;
            case "fallback":
                Reply("first agent message");
                Console.WriteLine("non-JSON diagnostic");
                Console.WriteLine("{broken JSON");
                Reply(prompt);
                Emit(new { type = "item.completed", item = new { type = "command_execution", text = "tool noise" } });
                break;
            case "progress-then-failure":
                Reply("partial progress");
                Emit(new { type = "turn.failed", error = new { message = "final turn failure" } });
                break;
            case "failed-then-empty":
            case "completed-then-empty":
                Emit(new { type = "turn.started" });
                Reply("first turn text");
                if (mode == "failed-then-empty")
                    Emit(new { type = "turn.failed", error = new { message = "first turn failed" } });
                else
                    Emit(new { type = "turn.completed" });
                Emit(new { type = "turn.started" });
                Emit(new { type = "turn.completed" });
                break;
            case "truncated-turn":
            case "truncated-with-file":
                Emit(new { type = "turn.started" });
                Reply("unfinished progress");
                if (mode == "truncated-with-file")
                    File.WriteAllText(output, "final reply from file", Utf8);
                break;
            case "fatal-error":
                Reply("partial progress");
                File.WriteAllText(output, "partial reply file", Utf8);
                Emit(new { type = "error", message = "fatal stream error" });
                break;
            case "recovered":
                Emit(new { type = "turn.started" });
                Emit(new { type = "error", message = "connection interrupted, retrying" });
                Reply(prompt);
                Emit(new { type = "turn.completed" });
                break;
            case "error-with-usage":
            case "error":
                Console.Error.WriteLine("Under-development features enabled: local_thread_store_compression");
                Console.Error.WriteLine("WARNING: proceeding, even though we could not create PATH aliases");
                Console.Error.WriteLine("stderr detail");
                Console.Error.WriteLine(new string('X', 400000) + "hidden tail");
                Console.Error.WriteLine("third stderr line");
                Console.Error.WriteLine("discarded stderr line");
                Emit(new { type = "turn.failed", error = new { message = "event detail" } });
                return 23;
            case "volume":
                string eventLine = Json.Serialize(new {
                    type = "item.completed",
                    item = new { type = "command_execution", aggregated_output = new string('z', 2500) }
                });
                for (int i = 0; i < 5000; ++i)
                    Console.WriteLine(eventLine);
                Reply(prompt);
                break;
            default:
                if (mode == "parallel")
                    Thread.Sleep(1000);
                Reply("JSONL fallback");
                File.WriteAllBytes(output, bytes);
                break;
        }
        return 0;
    }
}
'@, $utf8)
    $compiler = Join-Path ([Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()) 'csc.exe'
    $previousTemp = $env:TEMP
    $previousTmp = $env:TMP
    try {
        $env:TEMP = $bridgeTemp
        $env:TMP = $bridgeTemp
        $compilerOutput = & $compiler /nologo /target:exe "/out:$mockExe" /reference:System.Web.Extensions.dll $mockSource 2>&1
        Assert-True ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($mockExe)) "Could not build offline mock: $compilerOutput"
    } finally {
        $env:TEMP = $previousTemp
        $env:TMP = $previousTmp
    }

    foreach ($file in $bridge, $usageScript, $installer, $PSCommandPath) {
        Test-Case ("Windows PowerShell 5.1 AST and UTF-8 - " + [IO.Path]::GetFileName($file)) {
            $tokens = $null
            $parseErrors = $null
            [void][Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$parseErrors)
            Assert-True ($parseErrors.Count -eq 0) ($parseErrors.Message -join '; ')
            $bytes = [IO.File]::ReadAllBytes($file)
            Assert-True (!($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) 'Found a UTF-8 BOM.'
            [void]$utf8.GetString($bytes)
        }
    }

    Test-Case 'Bridge source contains only ASCII bytes' {
        $bytes = [IO.File]::ReadAllBytes($bridge)
        Assert-Equal ($bytes -gt 0x7F).Count 0 'number of non-ASCII bytes in codex-bridge.ps1'
    }

    Test-Case 'New session arguments and sol defaults' {
        $run = Invoke-BridgeCase @{ Tier = 'sol'; WorkDir = $workingDir; Sandbox = 'workspace-write'; Worktree = $true }
        $json = Read-BridgeResult $run
        Assert-Equal $json.model 'gpt-6.2-sol' 'sol model'
        Assert-Equal $json.reasoning_effort 'xhigh' 'sol effort'
        Assert-Equal $json.thread_id 'mock-thread' 'thread ID'
        Assert-Equal $run.Report.arguments[0] 'exec' 'subcommand'
        Assert-Equal $run.Report.arguments[-1] '-' 'stdin argument'
        Assert-Argument $run.Report '-m' 'gpt-6.2-sol'
        Assert-Argument $run.Report '-c' 'model_reasoning_effort=xhigh'
        Assert-Argument $run.Report '-C' $workingDir
        Assert-Argument $run.Report '-s' 'workspace-write'
        foreach ($flag in '--json', '--skip-git-repo-check', '--worktree', '-o') {
            Assert-True ($run.Report.arguments -ccontains $flag) "Missing argument $flag."
        }
    }

    Test-Case 'Astra defaults and default read-only sandbox' {
        $run = Invoke-BridgeCase @{ Tier = 'astra' }
        $json = Read-BridgeResult $run
        Assert-Equal $json.model 'gpt-6.2-astra' 'astra model'
        Assert-Equal $json.reasoning_effort 'xhigh' 'astra effort'
        Assert-Argument $run.Report '-m' 'gpt-6.2-astra'
        Assert-Argument $run.Report '-s' 'read-only'
    }

    $overrides = @{
        CODEX_PARTNER_SOL_MODEL = 'custom-sol'
        CODEX_PARTNER_ASTRA_MODEL = 'custom-astra'
        CODEX_PARTNER_DEFAULT_EFFORT = 'medium'
    }
    Test-Case 'Tier model and effort environment overrides' {
        foreach ($tier in 'sol', 'astra') {
            $run = Invoke-BridgeCase @{ Tier = $tier } $overrides
            $json = Read-BridgeResult $run
            Assert-Equal $json.model "custom-$tier" 'model override'
            Assert-Equal $json.reasoning_effort 'medium' 'effort override'
            Assert-Argument $run.Report '-m' "custom-$tier"
            Assert-Argument $run.Report '-c' 'model_reasoning_effort=medium'
        }
    }

    Test-Case 'Explicit model and effort override the environment' {
        $model = 'custom"quoted"\'
        $run = Invoke-BridgeCase @{ Tier = 'astra'; Model = $model; ReasoningEffort = 'high' } $overrides
        $json = Read-BridgeResult $run
        Assert-Equal $json.model $model 'explicit model'
        Assert-Equal $json.reasoning_effort 'high' 'explicit effort'
        Assert-Argument $run.Report '-m' $model
        Assert-Argument $run.Report '-c' 'model_reasoning_effort=high'
    }

    foreach ($effort in 'max', 'ultra') {
        Test-Case "New session forwards and reports explicit $effort effort" {
            $run = Invoke-BridgeCase @{ ReasoningEffort = $effort; AsJson = $false }
            Assert-TextEffort $run $effort
            Assert-True ($run.Report.arguments -cnotcontains 'resume') 'Unexpected resume command.'
        }
        Test-Case "Resume forwards and reports explicit $effort effort" {
            $run = Invoke-BridgeCase @{ ThreadId = 'previous-thread'; ReasoningEffort = $effort; AsJson = $false }
            Assert-TextEffort $run $effort
            Assert-Equal $run.Report.arguments[1] 'resume' 'resume command'
            Assert-Equal $run.Report.arguments[-2] 'previous-thread' 'resume ID'
        }
        Test-Case "Tier forwards and reports configured $effort effort" {
            $run = Invoke-BridgeCase @{ Tier = 'astra'; AsJson = $false } @{ CODEX_PARTNER_DEFAULT_EFFORT = $effort }
            Assert-TextEffort $run $effort
        }
    }

    Test-Case 'Rejects unsafe explicit and configured model names before launch' {
        $multiline = 'model' + [Environment]::NewLine + 'STATUS: forged'
        Assert-InvalidBridge @{ Model = $multiline } '-Model'
        Assert-InvalidBridge @{ Model = '--json' } '-Model'
        Assert-InvalidBridge @{ Model = 'two words' } '-Model'
        Assert-InvalidBridge @{ Tier = 'sol' } 'CODEX_PARTNER_SOL_MODEL' @{ CODEX_PARTNER_SOL_MODEL = $multiline }
        Assert-InvalidBridge @{ Tier = 'astra' } 'CODEX_PARTNER_ASTRA_MODEL' @{ CODEX_PARTNER_ASTRA_MODEL = '-invalid' }
        $run = Invoke-BridgeCase @{ Tier = 'astra'; Model = 'override' } @{ CODEX_PARTNER_ASTRA_MODEL = '-invalid' }
        Assert-Equal (Read-BridgeResult $run).model 'override' 'explicit model over invalid configured value'
        $run = Invoke-BridgeCase @{ AsJson = $false; Model = $multiline }
        Assert-Equal $run.ExitCode 1 'unsafe model text exit code'
        Assert-True ($run.Output.Contains('MODEL: default') -and !$run.Output.Contains('STATUS: forged')) 'Unsafe model text entered the status envelope.'
    }

    Test-Case 'Invalid configured effort fails only when used' {
        $environment = @{ CODEX_PARTNER_DEFAULT_EFFORT = 'invalid' }
        Assert-InvalidBridge @{ Tier = 'sol' } 'CODEX_PARTNER_DEFAULT_EFFORT must be one of: low, medium, high, xhigh, max, ultra.' $environment
        Assert-InvalidBridge @{ Tier = 'astra' } 'CODEX_PARTNER_DEFAULT_EFFORT' @{ CODEX_PARTNER_DEFAULT_EFFORT = ' ' }
        $run = Invoke-BridgeCase @{ Tier = 'sol'; ReasoningEffort = 'low' } $environment
        Assert-Equal (Read-BridgeResult $run).reasoning_effort 'low' 'explicit effort'
        $run = Invoke-BridgeCase @{} $environment
        Assert-Equal (Read-BridgeResult $run).reasoning_effort 'default' 'effort without a tier'
        Assert-True ($run.Report.arguments -cnotcontains '-c') 'Passed a reasoning override without a tier.'
    }

    Test-Case 'Invalid tier, effort, and timeout return structured errors' {
        Assert-InvalidBridge @{ Tier = 'unknown' } '-Tier'
        Assert-InvalidBridge @{ ReasoningEffort = 'unknown' } 'Use -ReasoningEffort with one of: low, medium, high, xhigh, max, ultra.'
        Assert-InvalidBridge @{ TimeoutSeconds = -1 } '-TimeoutSeconds'
    }

    Test-Case 'Invalid thread IDs and explicit resume sandbox are rejected' {
        Assert-InvalidBridge @{ ThreadId = '-bad' } '-ThreadId'
        Assert-InvalidBridge @{ ThreadId = 'bad id' } '-ThreadId'
        Assert-InvalidBridge @{ ThreadId = '' } '-ThreadId'
        Assert-InvalidBridge @{ ThreadId = 'previous-thread'; Sandbox = 'read-only' } '-Sandbox'
    }

    Test-Case 'Resume switches model and effort without forwarding working directory or sandbox flags' {
        $run = Invoke-BridgeCase @{
            ThreadId = 'previous-thread'; WorkDir = $workingDir; Model = 'new-model'; ReasoningEffort = 'high'
        }
        $json = Read-BridgeResult $run
        Assert-Equal $json.model 'new-model' 'resumed model'
        Assert-Equal $json.reasoning_effort 'high' 'resumed effort'
        Assert-Equal $run.Report.arguments[1] 'resume' 'resume command'
        Assert-Equal $run.Report.arguments[-2] 'previous-thread' 'resume ID'
        Assert-Equal $run.Report.workingDirectory $workingDir 'child working directory'
        Assert-Argument $run.Report '-m' 'new-model'
        Assert-Argument $run.Report '-c' 'model_reasoning_effort=high'
        Assert-True ($run.Report.arguments -cnotcontains '-s' -and $run.Report.arguments -cnotcontains '-C') 'Found a new-session flag in resume.'
    }

    Test-Case 'Worktree is rejected with ThreadId before launch in JSON and text modes' {
        $parameters = @{ ThreadId = 'previous-thread'; Worktree = $true }
        $message = '-Worktree cannot be used with -ThreadId'
        Assert-InvalidBridge $parameters $message
        $run = Invoke-BridgeCase ($parameters + @{ AsJson = $false })
        Assert-Equal $run.ExitCode 1 'invalid resume exit code'
        Assert-True ($run.Output.StartsWith('STATUS: error') -and $run.Output.Contains($message)) 'Missing text error for resume with Worktree.'
        Assert-True ($null -eq $run.Report) 'Invalid resume launched the mock.'
    }

    Test-Case 'Finds codex.exe on PATH' {
        $run = Invoke-BridgeCase @{} @{ CODEX_EXE_PATH = $null; PATH = $testRoot }
        [void](Read-BridgeResult $run)
        Assert-True ($null -ne $run.Report) 'PATH lookup did not launch the mock.'
    }

    Test-Case 'Invalid explicit executable paths never fall back to another executable' {
        $missing = Join-Path $testRoot 'missing.exe'
        $environment = @{ PATH = $testRoot }
        Assert-InvalidBridge @{ CodexPath = $missing } '-CodexPath' $environment
        Assert-InvalidBridge @{ CodexPath = $mockSource } '-CodexPath' $environment
        Assert-InvalidBridge @{ CodexPath = '' } '-CodexPath' $environment
        Assert-InvalidBridge @{} 'CODEX_EXE_PATH' @{ CODEX_EXE_PATH = $missing; PATH = $testRoot }
        Assert-InvalidBridge @{} 'CODEX_EXE_PATH' @{ CODEX_EXE_PATH = $mockSource; PATH = $testRoot }
        $missingCmd = Join-Path $testRoot 'missing.cmd'
        Assert-InvalidBridge @{ CodexPath = $missingCmd } '-CodexPath' $environment
        Assert-InvalidBridge @{} 'CODEX_EXE_PATH' @{ CODEX_EXE_PATH = $missingCmd; PATH = $testRoot }
        $lockedExe = Join-Path $testRoot 'locked.exe'
        $lock = [IO.File]::Open($lockedExe, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            Assert-InvalidBridge @{ CodexPath = $lockedExe } '-CodexPath' $environment
        } finally { $lock.Dispose() }
        $run = Invoke-BridgeCase @{ CodexPath = $mockExe } @{ CODEX_EXE_PATH = $missing; PATH = $testRoot }
        [void](Read-BridgeResult $run)
        Assert-True ($null -ne $run.Report) 'Valid explicit path did not launch the mock.'
    }

    $chinese = [string][char]0x4E2D + [char]0x6587
    $lines = @(($chinese + ' "double quotes"'), "second line 'single quotes' \")
    $text = $lines -join [Environment]::NewLine
    $preambleHeader = '[Collaboration defaults - follow unless the prompt below explicitly overrides them]'
    $languageRule = '- Reply in English (you may read non-English files and quote exact source text when needed).'

    $readOnlyPrefix = @(
        $preambleHeader
        $languageRule
        '- Report concrete findings, verification, and any open decisions or genuine blockers rather than speculative caveats.'
        ''
        ''
    ) -join [Environment]::NewLine

    Test-Case 'Default read-only preamble preserves the UTF-8 prompt after a blank line' {
        Assert-ForwardedPrompt (Invoke-BridgeCase -Pipeline $lines) ($readOnlyPrefix + $text)
    }

    Test-Case 'Default preamble preserves the UTF-8 prompt file and its trailing newline' {
        $path = Join-Path $testRoot 'preamble prompt.txt'
        $body = $text + "`n"
        [IO.File]::WriteAllText($path, $body, $utf8)
        Assert-ForwardedPrompt (Invoke-BridgeCase @{ PromptFile = $path }) ($readOnlyPrefix + $body)
    }

    Test-Case 'Workspace-write preamble includes the document and genuine-blocker rules' {
        $expected = @(
            $preambleHeader
            $languageRule
            '- Report concrete findings, changes, verification, and any open decisions or genuine blockers rather than speculative caveats.'
            '- Do not edit narrative or steering docs (README, AGENTS.md/GEMINI.md, design docs, experiment conclusions, or Chinese docs) unless explicitly asked; return verified facts and metrics instead.'
            '- Stop only for a genuine blocker that makes the goal impossible or unsafe; otherwise adapt within scope and finish until checks pass.'
            ''
            $text
        ) -join [Environment]::NewLine
        Assert-ForwardedPrompt (Invoke-BridgeCase @{ Sandbox = 'workspace-write'; Prompt = $text }) $expected
    }

    Test-Case 'NoPreamble forwards the raw prompt on new sessions' {
        foreach ($sandbox in 'read-only', 'workspace-write') {
            Assert-ForwardedPrompt (Invoke-BridgeCase @{ Sandbox = $sandbox; Prompt = $text; NoPreamble = $true }) $text
        }
    }

    Test-Case 'Resume forwards the raw prompt with and without NoPreamble' {
        $parameters = @{ ThreadId = 'previous-thread'; Prompt = $text }
        Assert-ForwardedPrompt (Invoke-BridgeCase $parameters) $text
        Assert-ForwardedPrompt (Invoke-BridgeCase ($parameters + @{ NoPreamble = $true })) $text
    }

    $emptyPromptError = 'Supply a non-empty -Prompt, -PromptFile, or UTF-8 pipeline input.'
    Test-Case 'Default preamble rejects empty and whitespace-only prompts before launch' {
        foreach ($blank in '', " `t`r`n") {
            Assert-InvalidBridge @{ Prompt = $blank } $emptyPromptError
        }
    }

    Test-Case 'Default preamble rejects empty and whitespace-only prompt files before launch' {
        $path = Join-Path $testRoot 'blank prompt.txt'
        foreach ($blank in '', " `t`r`n") {
            [IO.File]::WriteAllText($path, $blank, $utf8)
            Assert-InvalidBridge @{ PromptFile = $path } $emptyPromptError
        }
    }

    Test-Case 'Default preamble rejects empty and whitespace-only native stdin before launch' {
        foreach ($blank in '', " `t`r`n") {
            $case = Start-ScriptCase -Script $bridge -DirectFileArguments '-AsJson -NoUsageLog' -KeepStdinOpen
            $bytes = $utf8.GetBytes($blank)
            $case.Process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $case.Process.StandardInput.Close()
            $run = Complete-ScriptCase $case
            Assert-Equal (Read-BridgeResult $run 1).error $emptyPromptError 'empty stdin error'
            Assert-True ($null -eq $run.Report) 'Blank stdin launched the mock.'
        }
    }

    $shimEnvironment = @{
        CODEX_EXE_PATH = $null; PATH = $shimDir; ProgramW6432 = $testRoot
        BRIDGE_TEST_LITERAL = 'expanded'; BRIDGE_TEST_APPX_LOCATION = $null
    }
    Test-Case 'Explicit cmd preserves metacharacters, working directory and UTF-8 stdin and JSONL' {
        $model = 'test\"quoted&|^%BRIDGE_TEST_LITERAL%!()<>"tail\'
        $prompt = $text + ' & | ^ %BRIDGE_TEST_LITERAL% ! ( ) < >'
        $environment = $shimEnvironment.Clone()
        $environment.CODEX_EXE_PATH = $mockExe
        $environment.TEMP = $shimWorkDir
        $environment.TMP = $shimWorkDir
        $environment.BRIDGE_TEST_MODE = 'fallback'
        $run = Invoke-BridgeCase @{ CodexPath = $cmdShim; WorkDir = $shimWorkDir; Model = $model; Prompt = $prompt; NoPreamble = $true } $environment
        Assert-Equal (Read-BridgeResult $run).reply $prompt 'UTF-8 reply from JSONL'
        Assert-Equal $run.Report.shim '.cmd' 'explicit shim'
        Assert-Equal $run.Report.stdin ([Convert]::ToBase64String($utf8.GetBytes($prompt))) 'BOM-free prompt bytes'
        Assert-Equal $run.Report.workingDirectory $shimWorkDir 'shim working directory'
        Assert-Equal ([IO.Path]::GetDirectoryName($run.Report.outputFile)) $shimWorkDir 'shim temporary directory'
        $expected = 'exec', '--skip-git-repo-check', '--json', '-o', $run.Report.outputFile, '-C', $shimWorkDir, '-s', 'read-only', '-m', $model, '-'
        Assert-Equal ($run.Report.arguments -join [char]0) ($expected -join [char]0) 'exact arguments, prompt only on stdin'
        Assert-Equal ([IO.Directory]::GetFileSystemEntries($shimWorkDir).Length) 0 'leftover shim work files'
    }

    Test-Case 'PATH finds cmd and bat shims and an explicit environment override accepts bat' {
        $environment = $shimEnvironment.Clone()
        foreach ($shim in $cmdShim, $batShim) {
            $environment.PATH = [IO.Path]::GetDirectoryName($shim)
            $run = Invoke-BridgeCase @{ Prompt = $text; WorkDir = $shimWorkDir; NoPreamble = $true } $environment
            Assert-Equal (Read-BridgeResult $run).reply $text 'PATH shim reply file'
            Assert-Equal $run.Report.shim ([IO.Path]::GetExtension($shim)) 'PATH shim type'
        }
        $environment.PATH = $testRoot
        $environment.CODEX_EXE_PATH = $batShim
        $thread = 'session^&|<>()%BRIDGE_TEST_LITERAL%!'
        $run = Invoke-BridgeCase @{ ThreadId = $thread } $environment
        [void](Read-BridgeResult $run)
        Assert-Equal $run.Report.shim '.bat' 'configured bat shim'
        Assert-Equal $run.Report.arguments[-2] $thread 'literal resume thread ID'
    }

    Test-Case 'PATH, AppX and WindowsApps executables take priority over PATH shims' {
        $environment = $shimEnvironment.Clone()
        $environment.PATH = "$shimDir;$testRoot"
        $run = Invoke-BridgeCase @{} $environment
        [void](Read-BridgeResult $run)
        Assert-True ($run.Report -and !$run.Report.shim) 'PATH shim overrode the PATH executable.'
        $environment.PATH = $shimDir
        foreach ($source in 'AppX', 'WindowsApps') {
            if ($source -eq 'AppX') {
                $folder = Join-Path $testRoot 'appx fixture'
                $environment.BRIDGE_TEST_APPX_LOCATION = $folder
            } else {
                $folder = Join-Path $testRoot 'WindowsApps\OpenAI.Codex_1.0_mock'
                $environment.BRIDGE_TEST_APPX_LOCATION = $null
            }
            $resources = [IO.Directory]::CreateDirectory((Join-Path $folder 'app\resources'))
            [IO.File]::Copy($mockExe, (Join-Path $resources.FullName 'codex.exe'))
            $run = Invoke-BridgeCase @{} $environment
            [void](Read-BridgeResult $run)
            Assert-True ($run.Report -and !$run.Report.shim) "PATH shim overrode the $source executable."
        }
    }

    Test-Case 'Batch launch resolves a bare program on PATH with a same-name mock in the working directory' {
        $project = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'lookup project'))
        $pathNode = Join-Path $testRoot 'node.exe'
        [IO.File]::Copy($mockExe, $pathNode)
        [IO.File]::Copy($mockExe, (Join-Path $project.FullName 'node.exe'))
        $environment = @{ PATH = $testRoot; PATHEXT = '.EXE;.CMD;.BAT'; NoDefaultCurrentDirectoryInExePath = $null }
        foreach ($extension in 'cmd', 'bat') {
            $shim = Join-Path $testRoot "lookup.$extension"
            [IO.File]::WriteAllLines($shim, @('@echo off', '"node" %*'), $utf8)
            $run = Invoke-BridgeCase @{ CodexPath = $shim; WorkDir = $project.FullName } $environment
            [void](Read-BridgeResult $run)
            Assert-Equal $run.Report.noDefaultCwd '1' "$extension child search setting"
            Assert-Equal $run.Report.workingDirectory $project.FullName "$extension current directory"
            Assert-Equal $run.Report.executable $pathNode "$extension selected PATH executable"
        }
    }

    Test-Case 'Cmd forwards nonzero exit codes and bounded stdout and stderr diagnostics' {
        $run = Invoke-BridgeCase @{ CodexPath = $cmdShim } @{ BRIDGE_TEST_MODE = 'error' }
        $json = Read-BridgeResult $run 23
        Assert-True ($json.error.Contains('event detail') -and $json.error.Contains('stderr detail') -and $json.error.Length -lt 512) 'Invalid batch diagnostics.'
        Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Batch failure retained the reply file.'
    }

    Test-Case 'An unquoted npm dp0 assignment gets a safe installation path and releases its junction' {
        $run = Invoke-BridgeCase @{ CodexPath = $npmShim; Prompt = $text; WorkDir = $shimWorkDir; NoPreamble = $true }
        Assert-Equal (Read-BridgeResult $run).reply $text 'npm shim reply'
        Assert-Equal $run.Report.workingDirectory $shimWorkDir 'npm shim working directory'
        Assert-Equal ([IO.Directory]::GetFileSystemEntries($bridgeTemp).Length) 0 'npm temporary files and junctions'
        Assert-True ([IO.File]::Exists($cmdShim)) 'Removing the junction affected the installation.'
        Assert-InvalidBridge @{ CodexPath = $npmShim } 'TMP directory' @{ TMP = $shimWorkDir; TEMP = $shimWorkDir }
        Assert-Equal ([IO.Directory]::GetFileSystemEntries($shimWorkDir).Length) 0 'unsafe TMP leftovers'
    }
    Test-Case 'UTF-8 pipeline input and reply file priority' {
        $run = Invoke-BridgeCase -Parameters @{ NoPreamble = $true } -Pipeline $lines
        $json = Read-BridgeResult $run
        Assert-Equal $run.Report.stdin ([Convert]::ToBase64String($utf8.GetBytes($text))) 'raw stdin bytes'
        Assert-Equal $json.reply $text 'reply file text'
        Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Reply file was not removed.'
    }

    $openStdinPrompt = "$chinese open stdin"
    $openStdinFile = Join-Path $testRoot 'open stdin prompt.txt'
    [IO.File]::WriteAllText($openStdinFile, $openStdinPrompt, $utf8)
    foreach ($option in 'Prompt', 'PromptFile') {
        $value = if ($option -eq 'Prompt') { $openStdinPrompt } else { $openStdinFile }
        Test-Case "Direct -File with -$option exits while redirected stdin stays open" {
            $arguments = '-AsJson -NoUsageLog -NoPreamble -' + $option + ' "' + $value + '"'
            $case = Start-ScriptCase -Script $bridge -DirectFileArguments $arguments -KeepStdinOpen
            $run = Complete-ScriptCase $case 5000
            Assert-Equal (Read-BridgeResult $run).reply $openStdinPrompt 'explicit prompt reply'
            Assert-Equal $run.Report.stdin ([Convert]::ToBase64String($utf8.GetBytes($openStdinPrompt))) 'mock stdin bytes'
        }
        Test-Case "PowerShell pipeline plus -$option is rejected while redirected stdin stays open" {
            $parameters = @{ AsJson = $true; $option = $value }
            $case = Start-ScriptCase -Script $bridge -Parameters $parameters -Pipeline 'another prompt' -KeepStdinOpen
            $run = Complete-ScriptCase $case 5000
            Assert-True ((Read-BridgeResult $run 1).error.Contains('Supply only one')) 'Missing prompt source conflict.'
            Assert-True ($null -eq $run.Report) 'Conflicting prompts launched the mock.'
        }
    }

    Test-Case 'Direct -File reads UTF-8 stdin when no explicit prompt is supplied' {
        $case = Start-ScriptCase -Script $bridge -DirectFileArguments '-AsJson -NoUsageLog -NoPreamble' -KeepStdinOpen
        $bytes = $utf8.GetBytes(($lines -join "`n") + "`n")
        $case.Process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $case.Process.StandardInput.Close()
        $run = Complete-ScriptCase $case 5000
        Assert-Equal (Read-BridgeResult $run).reply $text 'piped UTF-8 reply'
        Assert-Equal $run.Report.stdin ([Convert]::ToBase64String($utf8.GetBytes($text))) 'mock stdin bytes'
    }

    Test-Case 'Direct -File uses the explicit prompt even when native stdin contains text' {
        $case = Start-ScriptCase -Script $bridge -DirectFileArguments '-AsJson -NoUsageLog -NoPreamble -Prompt explicit' -KeepStdinOpen
        $case.Process.StandardInput.WriteLine('piped')
        $case.Process.StandardInput.Close()
        $run = Complete-ScriptCase $case 5000
        Assert-Equal (Read-BridgeResult $run).reply 'explicit' 'explicit prompt reply'
    }

    Test-Case 'UTF-8 prompt file preserves line breaks, quotes and trailing newline' {
        $promptFile = Join-Path $testRoot 'input [prompt].txt'
        $prompt = $text + [Environment]::NewLine
        [IO.File]::WriteAllText($promptFile, $prompt, $utf8)
        $run = Invoke-BridgeCase @{ PromptFile = $promptFile; NoPreamble = $true }
        Assert-Equal $run.Report.stdin ([Convert]::ToBase64String($utf8.GetBytes($prompt))) 'raw stdin bytes'
        Assert-Equal (Read-BridgeResult $run).reply $prompt 'reply text'
        Assert-InvalidBridge @{ PromptFile = $promptFile; Prompt = 'another prompt' } 'Supply only one'
    }

    Test-Case 'JSONL fallback uses only the last agent message' {
        $run = Invoke-BridgeCase @{ Prompt = $text; NoPreamble = $true } @{ BRIDGE_TEST_MODE = 'fallback' }
        Assert-Equal (Read-BridgeResult $run).reply $text 'JSONL fallback text'
    }

    Test-Case 'Final turn.failed overrides an earlier agent message and a zero child exit' {
        $run = Invoke-BridgeCase @{ AsJson = $false } @{ BRIDGE_TEST_MODE = 'progress-then-failure' } -StrictMode
        Assert-Equal $run.ExitCode 1 'bridge exit code'
        $lines = $run.Output.TrimEnd() -split '\r?\n'
        Assert-Equal $lines[0] 'STATUS: error' 'text status'
        Assert-Equal $lines[-1] 'final turn failure' 'failure message'
        Assert-True ($lines -ccontains '--- ERROR ---' -and !$run.Output.Contains('partial progress')) 'Progress leaked into the failure envelope.'
    }

    Test-Case 'A final error event overrides a nonempty reply file and a zero child exit' {
        $run = Invoke-BridgeCase @{} @{ BRIDGE_TEST_MODE = 'fatal-error' } -StrictMode
        Assert-Equal (Read-BridgeResult $run 1).error 'fatal stream error' 'fatal error message'
    }

    foreach ($strictMode in $false, $true) {
        Test-Case "A completed turn recovers from an earlier error event (strict mode: $strictMode)" {
            $run = Invoke-BridgeCase @{ Prompt = 'recovered reply'; NoPreamble = $true } @{ BRIDGE_TEST_MODE = 'recovered' } -StrictMode:$strictMode
            Assert-Equal (Read-BridgeResult $run).reply 'recovered reply' 'successful final reply'
        }
    }

    foreach ($mode in 'failed-then-empty', 'completed-then-empty') {
        Test-Case "An empty final turn cannot reuse the first turn's agent message ($mode)" {
            $run = Invoke-BridgeCase @{} @{ BRIDGE_TEST_MODE = $mode }
            Assert-True ((Read-BridgeResult $run 1).error.Contains('No valid reply')) 'Expected a missing reply for the final turn.'
        }
    }

    Test-Case 'A truncated turn with an empty reply file rejects JSONL progress' {
        $run = Invoke-BridgeCase @{} @{ BRIDGE_TEST_MODE = 'truncated-turn' }
        Assert-True ((Read-BridgeResult $run 1).error.Contains('ended before turn.completed')) 'Missing incomplete turn diagnostic.'
    }

    Test-Case 'A truncated JSONL stream can still return a nonempty final reply file' {
        $run = Invoke-BridgeCase @{} @{ BRIDGE_TEST_MODE = 'truncated-with-file' }
        Assert-Equal (Read-BridgeResult $run).reply 'final reply from file' 'final reply file content'
    }

    Test-Case 'Exit zero with an empty reply is a bridge error' {
        $run = Invoke-BridgeCase @{} @{ BRIDGE_TEST_MODE = 'empty' }
        $json = Read-BridgeResult $run 1
        Assert-True ($json.error.Contains('No valid reply')) 'Expected an empty reply error.'
        Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Empty reply file was not removed.'
    }

    Test-Case 'Structured failure filters noise and bounds stderr' {
        $run = Invoke-BridgeCase @{} @{ BRIDGE_TEST_MODE = 'error' }
        $json = Read-BridgeResult $run 23
        $diagnostics = $json.error -split '\r?\n'
        Assert-Equal $diagnostics.Count 4 'diagnostic line count'
        Assert-Equal $diagnostics[0] 'event detail' 'event error'
        Assert-Equal $diagnostics[1] 'stderr detail' 'stderr message'
        Assert-True ($diagnostics[2].Length -eq 320 -and $diagnostics[2].EndsWith('...')) 'Expected a truncated diagnostic.'
        Assert-Equal $diagnostics[3] 'third stderr line' 'last retained diagnostic'
        Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Failed reply file was not removed.'
    }

    Test-Case 'Plain text success and error envelopes' {
        $run = Invoke-BridgeCase @{ AsJson = $false; Prompt = $text; NoPreamble = $true }
        Assert-Equal $run.ExitCode 0 'plain text success exit code'
        Assert-True ($run.Output.StartsWith('STATUS: ok') -and $run.Output.Contains("--- REPLY ---" + [Environment]::NewLine + $text)) 'Invalid text success envelope.'
        $run = Invoke-BridgeCase @{ AsJson = $false; Tier = 'invalid' }
        Assert-Equal $run.ExitCode 1 'plain text failure exit code'
        Assert-True ($run.Output.StartsWith('STATUS: error') -and $run.Output.Contains("--- ERROR ---" + [Environment]::NewLine + 'Use -Tier')) 'Invalid text error envelope.'
    }

    Test-Case 'Streams over 12 MB of JSONL and returns only the final reply' {
        $run = Invoke-BridgeCase @{ Prompt = 'volume reply'; NoPreamble = $true } @{ BRIDGE_TEST_MODE = 'volume' }
        Assert-Equal (Read-BridgeResult $run).reply 'volume reply' 'large-stream final reply'
        Assert-True ($run.Output.Length -lt 512) 'Large-stream output included mock tool logs.'
    }

    Test-Case 'Concurrent calls isolate prompts, replies, and temporary files' {
        $environment = @{ BRIDGE_TEST_MODE = 'parallel' }
        $first = Start-ScriptCase $bridge @{ Prompt = 'first reply'; AsJson = $true; NoPreamble = $true } $environment
        $second = Start-ScriptCase $bridge @{ Prompt = 'second reply'; AsJson = $true; NoPreamble = $true } $environment
        $runs = @((Complete-ScriptCase $first), (Complete-ScriptCase $second))
        Assert-Equal (Read-BridgeResult $runs[0]).reply 'first reply' 'first concurrent reply'
        Assert-Equal (Read-BridgeResult $runs[1]).reply 'second reply' 'second concurrent reply'
        Assert-True ($runs[0].Report.outputFile -ne $runs[1].Report.outputFile) 'Concurrent reply paths collided.'
        foreach ($run in $runs) {
            Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Concurrent reply file was not removed.'
        }
    }

    foreach ($launcher in $mockExe, $cmdShim, $npmShim, $asyncShim) {
        Test-Case ("Timeout kills the process tree and removes its output file - " + [IO.Path]::GetFileName($launcher)) {
            $run = Invoke-BridgeCase @{ CodexPath = $launcher; TimeoutSeconds = 3 } @{ BRIDGE_TEST_MODE = 'timeout' }
            $json = Read-BridgeResult $run 1
            Assert-True ($json.error.Contains('timed out after 3 second')) "Unexpected timeout error: $($json.error)"
            Assert-True ($null -ne $run.Report -and $run.Report.childPid -gt 0) 'Mock did not spawn its child before timeout.'
            if ($launcher -ne $mockExe) {
                Assert-True ($run.Report.parentPid -gt 0) 'Missing cmd PID.'
                Assert-True (!(Get-Process -Id $run.Report.parentPid -ErrorAction SilentlyContinue)) 'Cmd survived the timeout.'
            }
            Assert-True (!(Get-Process -Id $run.Report.pid -ErrorAction SilentlyContinue)) 'Mock process survived the timeout.'
            Assert-True (!(Get-Process -Id $run.Report.childPid -ErrorAction SilentlyContinue)) 'Mock descendant survived the timeout.'
            Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Timed-out reply file was not removed.'
            Assert-Equal (@(Get-ChildItem -LiteralPath $bridgeTemp -Force).Count) 0 'temporary file count'
        }
    }
    Test-Case 'Single-turn ledger has the expected fields and preserves JSON stdout' {
        $path = Join-Path $testRoot 'ledger\single.jsonl'
        $baseline = Invoke-BridgeCase @{ Tier = 'sol'; WorkDir = $workingDir }
        $run = Invoke-BridgeCase -Parameters @{ Tier = 'sol'; WorkDir = (Join-Path $workingDir '.'); UsageLogPath = $path } `
            -Environment @{ BRIDGE_TEST_MODE = 'usage'; CODEX_PARTNER_USAGE_LOG = 'off' } -TrackUsage
        [void](Read-BridgeResult $run)
        Assert-Equal $run.Output $baseline.Output 'JSON stdout with logging enabled'
        $lines = [IO.File]::ReadAllLines($path, $utf8)
        Assert-Equal $lines.Count 1 'ledger line count'
        Assert-Equal ([IO.File]::ReadAllBytes($path)[0]) 0x7B 'first byte of BOM-free ledger'
        $row = ConvertFrom-Json -InputObject $lines[0]
        Assert-True ($row.timestamp -cmatch '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$') 'Expected an ISO-8601 UTC timestamp.'
        Assert-True ($row.duration_ms -is [ValueType] -and $row.duration_ms -ge 0) 'Expected a nonnegative numeric duration.'
        Assert-True ($row.has_usage -is [bool] -and $row.has_usage) 'Expected a true Boolean usage flag.'
        $expected = @{
            status = 'ok'; exit_code = 0; mode = 'new'; thread_id = 'mock-thread'; project = 'working [dir]'; usage_basis = 'delta'
            model = 'gpt-6.2-sol'; reasoning_effort = 'xhigh'; input_tokens = 22743; cached_input_tokens = 15488
            cache_write_input_tokens = 0; output_tokens = 12; reasoning_output_tokens = 3
            thread_total_input_tokens = 22743; thread_total_cached_input_tokens = 15488; thread_total_cache_write_input_tokens = 0
            thread_total_output_tokens = 12; thread_total_reasoning_output_tokens = 3
        }
        Assert-Equal @($row.PSObject.Properties).Count ($expected.Count + 3) 'ledger field count'
        foreach ($entry in $expected.GetEnumerator()) { Assert-Equal $row.($entry.Key) $entry.Value "ledger field $($entry.Key)" }
        Assert-True (!$row.PSObject.Properties['workdir'] -and !$lines[0].Contains($testRoot.Replace('\', '\\'))) 'Ledger leaked the working directory path.'
    }

    Test-Case 'Multiple turns keep the last 64-bit cumulative snapshot and preserve text stdout' {
        $path = Join-Path $testRoot 'multi.jsonl'
        $parameters = @{ AsJson = $false; ThreadId = 'earlier-thread'; Model = 'custom-model'; ReasoningEffort = 'low' }
        $baseline = Invoke-BridgeCase $parameters
        $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ CODEX_PARTNER_USAGE_LOG = $path; BRIDGE_TEST_MODE = 'multi-usage' } -TrackUsage
        Assert-Equal $run.ExitCode 0 'bridge exit code'
        Assert-Equal $run.Errors '' 'bridge stderr'
        Assert-Equal $run.Output $baseline.Output 'plain stdout with logging enabled'
        $rows = [IO.File]::ReadAllLines($path, $utf8)
        Assert-Equal $rows.Count 1 'rows per invocation'
        $row = ConvertFrom-Json -InputObject $rows[0]
        Assert-Equal $row.has_usage $true 'usage flag'
        Assert-Equal $row.mode 'resume' 'resume mode'
        Assert-Equal $row.model 'custom-model' 'resume model'
        Assert-Equal $row.reasoning_effort 'low' 'resume effort'
        Assert-Equal $row.usage_basis 'thread_cumulative' 'resume without baseline'
        Assert-Equal $row.input_tokens 3000000000L 'last cumulative input'
        Assert-Equal $row.thread_total_input_tokens 3000000000L 'saved cumulative input'
        Assert-Equal $row.cached_input_tokens 15519 'last cumulative cached input'
        Assert-Equal $row.cache_write_input_tokens 4 'last cumulative cache writes'
        Assert-Equal $row.output_tokens 20 'last cumulative output'
        Assert-Equal $row.reasoning_output_tokens 8 'last cumulative reasoning output'
    }

    Test-Case 'Same-day and cross-day resumes record only the increment from the latest snapshot' {
        $path = Join-Path $testRoot 'resume.jsonl'
        $run = Invoke-BridgeCase -Parameters @{ UsageLogPath = $path } -Environment @{ BRIDGE_TEST_MODE = 'usage-100' } -TrackUsage
        [void](Read-BridgeResult $run)
        $first = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path, $utf8))
        Assert-Equal $first.input_tokens 100 'new session input'
        $first.timestamp = [DateTime]::Today.AddDays(-1).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        [IO.File]::WriteAllLines($path, @((ConvertTo-Json -InputObject $first -Compress)), $utf8)
        $parameters = @{ UsageLogPath = $path; ThreadId = $first.thread_id }
        $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ BRIDGE_TEST_MODE = 'usage-130' } -TrackUsage
        [void](Read-BridgeResult $run)
        $rows = @([IO.File]::ReadAllLines($path, $utf8) | ForEach-Object { ConvertFrom-Json -InputObject $_ })
        Assert-Equal $rows[1].usage_basis 'delta' 'cross-day delta basis'
        Assert-Equal $rows[1].input_tokens 30 'cross-day input delta'
        Assert-Equal $rows[1].cached_input_tokens 20 'cross-day cached delta'
        Assert-Equal $rows[1].cache_write_input_tokens 3 'cross-day cache-write delta'
        Assert-Equal $rows[1].output_tokens 5 'cross-day output delta'
        Assert-Equal $rows[1].reasoning_output_tokens 2 'cross-day reasoning delta'
        Assert-Equal $rows[1].thread_total_input_tokens 130 'cross-day thread total'
        $all = Read-UsageResult (Invoke-UsageCase @{ UsageLogPath = $path; Period = 'all'; AsJson = $true })
        Assert-Equal $all.input_tokens 130 'all-days input after 100 then 130'
        $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ BRIDGE_TEST_MODE = 'usage-150' } -TrackUsage
        [void](Read-BridgeResult $run)
        $rows = @([IO.File]::ReadAllLines($path, $utf8) | ForEach-Object { ConvertFrom-Json -InputObject $_ })
        Assert-Equal $rows[2].input_tokens 20 'same-day input delta'
        $local = Read-UsageResult (Invoke-UsageCase @{ UsageLogPath = $path; Period = 'today'; AsJson = $true })
        Assert-Equal $local.calls 2 'today calls'
        Assert-Equal $local.input_tokens 50 'today input across both resumes'
    }

    Test-Case 'A missing or regressed optional counter preserves the main delta and the next baseline' {
        $path = Join-Path $testRoot 'partial-counters.jsonl'
        $parameters = @{ UsageLogPath = $path }
        foreach ($mode in 'usage-100', 'usage-130-missing-cache', 'usage-recovered') {
            $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ BRIDGE_TEST_MODE = $mode } -TrackUsage
            $parameters.ThreadId = (Read-BridgeResult $run).thread_id
        }
        $first, $partial, $next = @([IO.File]::ReadAllLines($path, $utf8) | ForEach-Object { ConvertFrom-Json $_ })
        Assert-Equal $first.input_tokens 100 'starting input'
        Assert-Equal $partial.usage_basis 'delta' 'partial snapshot basis'
        Assert-Equal $partial.input_tokens 30 '100 to 130 input delta'
        Assert-Equal $partial.output_tokens 5 '20 to 25 output delta'
        Assert-Equal $partial.cached_input_tokens 0 'missing cache delta'
        Assert-Equal $partial.thread_total_cached_input_tokens 60 'preserved cached baseline'
        Assert-Equal $partial.cache_write_input_tokens 30 'cache writes capped at the input delta'
        Assert-Equal $partial.thread_total_cache_write_input_tokens 55 'observed cache-write total'
        Assert-Equal $partial.reasoning_output_tokens 0 'regressed reasoning delta'
        Assert-Equal $partial.thread_total_reasoning_output_tokens 8 'preserved reasoning baseline'
        Assert-Equal $next.input_tokens 20 'next input delta'
        Assert-Equal $next.cached_input_tokens 5 'recovered cached delta'
        Assert-Equal $next.cache_write_input_tokens 1 'next cache-write delta'
        Assert-Equal $next.reasoning_output_tokens 2 'recovered reasoning delta'
    }

    Test-Case 'Resume uses legacy baselines, skips rows without usage, and clamps inverted deltas' {
        $path = Join-Path $testRoot 'legacy-resume.jsonl'
        $legacy = '{"thread_id":"mock-thread","has_usage":true,"input_tokens":100,"cached_input_tokens":10,"output_tokens":20,"reasoning_output_tokens":1}'
        [IO.File]::WriteAllLines($path, @($legacy, 'broken row'), $utf8)
        $parameters = @{ UsageLogPath = $path; ThreadId = 'mock-thread' }
        $run = Invoke-BridgeCase -Parameters $parameters -TrackUsage
        [void](Read-BridgeResult $run)
        $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ BRIDGE_TEST_MODE = 'usage-clamp' } -TrackUsage
        [void](Read-BridgeResult $run)
        $rows = [IO.File]::ReadAllLines($path, $utf8)
        $row = ConvertFrom-Json -InputObject $rows[-1]
        Assert-Equal $row.usage_basis 'delta' 'legacy baseline basis'
        Assert-Equal $row.input_tokens 30 'input delta from legacy counters'
        Assert-Equal $row.cached_input_tokens 30 'cached delta clamped to input'
        Assert-Equal $row.reasoning_output_tokens 5 'reasoning delta clamped to output'
        Assert-Equal $row.thread_total_cached_input_tokens 100 'original cached snapshot'
        Assert-Equal $row.thread_total_reasoning_output_tokens 20 'original reasoning snapshot'
        $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ BRIDGE_TEST_MODE = 'usage-100' } -TrackUsage
        [void](Read-BridgeResult $run)
        $rows = [IO.File]::ReadAllLines($path, $utf8)
        $row = ConvertFrom-Json -InputObject $rows[-1]
        Assert-Equal $row.input_tokens 100 'fresh value after a counter reset'
        Assert-Equal $row.thread_total_input_tokens 100 'new baseline after a counter reset'
        Assert-Equal $row.usage_basis 'delta' 'basis for a reset with a known baseline'
    }

    Test-Case 'Ledger records launched failures and missing usage, and ignores validation failures' {
        $path = Join-Path $testRoot 'failure.jsonl'
        $parameters = @{ UsageLogPath = $path }
        $invalid = Invoke-BridgeCase -Parameters @{ UsageLogPath = $path; Tier = 'invalid' } -TrackUsage
        [void](Read-BridgeResult $invalid 1)
        Assert-True (![IO.File]::Exists($path)) 'Validation failure created a ledger.'
        foreach ($mode in 'error-with-usage', 'error') {
            $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ BRIDGE_TEST_MODE = $mode } -TrackUsage
            [void](Read-BridgeResult $run 23)
        }
        $rows = @([IO.File]::ReadAllLines($path, $utf8) | ForEach-Object { ConvertFrom-Json -InputObject $_ })
        Assert-Equal $rows.Count 2 'launched failure rows'
        Assert-Equal $rows[0].status 'error' 'ledger failure status'
        Assert-Equal $rows[0].exit_code 23 'ledger failure exit code'
        Assert-Equal $rows[0].has_usage $true 'usage on failed run'
        Assert-Equal $rows[1].has_usage $false 'missing usage on failed run'
        Assert-Equal $rows[1].input_tokens 0 'missing input count'
        Assert-Equal $rows[1].output_tokens 0 'missing output count'
    }

    Test-Case 'Ledger controls disable writes and honor the isolated default path' {
        $path = Join-Path $testRoot 'disabled.jsonl'
        foreach ($option in 'off', 'none', 'false', '0', ' ') {
            $run = Invoke-BridgeCase -Parameters @{ UsageLogPath = $option } -Environment @{ CODEX_PARTNER_USAGE_LOG = $path } -TrackUsage
            [void](Read-BridgeResult $run)
        }
        $run = Invoke-BridgeCase -Parameters @{ UsageLogPath = $path; NoUsageLog = $true } -TrackUsage
        [void](Read-BridgeResult $run)
        $run = Invoke-BridgeCase -Environment @{ CODEX_PARTNER_USAGE_LOG = 'off' } -TrackUsage
        [void](Read-BridgeResult $run)
        Assert-True (![IO.File]::Exists($path) -and ![IO.File]::Exists($isolatedLedger)) 'Disabled logging wrote a ledger.'
        try {
            $run = Invoke-BridgeCase -Environment @{ CODEX_PARTNER_USAGE_LOG = $null } -TrackUsage
            [void](Read-BridgeResult $run)
            $row = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($isolatedLedger, $utf8))
            Assert-Equal $row.has_usage $false 'default ledger missing usage flag'
            $query = Invoke-UsageCase @{ AsJson = $true; Period = 'all' } @{ CODEX_PARTNER_USAGE_LOG = 'off' }
            Assert-Equal (Read-UsageResult $query).calls 1 'query fallback to default ledger'
        } finally { [IO.File]::Delete($isolatedLedger) }
    }

    Test-Case 'Locked, invalid, and directory ledger paths fail silently' {
        $path = Join-Path $testRoot 'locked-ledger.jsonl'
        $baseline = Invoke-BridgeCase @{ AsJson = $false }
        $failure = Invoke-BridgeCase -Environment @{ BRIDGE_TEST_MODE = 'error-with-usage' }
        $lock = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            foreach ($destination in $path, $workingDir, (Join-Path $path 'nested.jsonl')) {
                $run = Invoke-BridgeCase -Parameters @{ AsJson = $false; UsageLogPath = $destination } -TrackUsage
                Assert-Equal $run.ExitCode 0 'bridge exit code'
                Assert-Equal $run.Errors '' 'bridge stderr'
                Assert-Equal $run.Output $baseline.Output 'text output when ledger path fails'
            }
            $run = Invoke-BridgeCase -Parameters @{ UsageLogPath = $path } -Environment @{ BRIDGE_TEST_MODE = 'error-with-usage' } -TrackUsage
            [void](Read-BridgeResult $run 23)
            Assert-Equal $run.Output $failure.Output 'failure output when ledger cannot be written'
            Assert-Equal $lock.Length 0 'locked file unchanged'
        } finally { $lock.Dispose() }
    }

    Test-Case 'Concurrent appends share a normalized ledger path and preserve every row' {
        $path = Join-Path $testRoot 'concurrent.jsonl'
        $alternate = [IO.Path]::Combine($testRoot, 'unused\..\CONCURRENT.jsonl')
        $runs = @(1..6 | ForEach-Object {
            $destination = if ($_ % 2) { $path } else { $alternate }
            Start-ScriptCase -Script $bridge -Parameters @{ AsJson = $true; Prompt = 'concurrent'; Model = "model-$_"; UsageLogPath = $destination } `
                -Environment @{ BRIDGE_TEST_MODE = 'multi-usage' } -TrackUsage
        })
        foreach ($run in $runs) { [void](Read-BridgeResult (Complete-ScriptCase $run)) }
        $rows = @([IO.File]::ReadAllLines($path, $utf8) | ForEach-Object { ConvertFrom-Json -InputObject $_ })
        Assert-Equal $rows.Count $runs.Count 'concurrent ledger rows'
        Assert-Equal (($rows.model | Sort-Object) -join ',') 'model-1,model-2,model-3,model-4,model-5,model-6' 'unique concurrent records'
        foreach ($row in $rows) { Assert-Equal $row.input_tokens 3000000000L 'intact concurrent usage count' }
    }

    Test-Case 'Appending after a line without a newline preserves JSONL boundaries' {
        $path = Join-Path $testRoot 'missing-newline.jsonl'
        [IO.File]::WriteAllText($path, '{"previous":true}', $utf8)
        $run = Invoke-BridgeCase -Parameters @{ UsageLogPath = $path } -TrackUsage
        [void](Read-BridgeResult $run)
        $rows = [IO.File]::ReadAllLines($path, $utf8)
        Assert-Equal $rows.Count 2 'ledger line count'
        Assert-Equal $rows[0] '{"previous":true}' 'previous ledger row'
        Assert-Equal (ConvertFrom-Json -InputObject $rows[1]).status 'ok' 'appended ledger row'
    }

    Test-Case 'Ledger mutex contention times out silently and abandoned locks recover' {
        $path = Join-Path $testRoot 'abandoned.jsonl'
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = [BitConverter]::ToString($sha.ComputeHash($utf8.GetBytes($path.ToUpperInvariant()))).Replace('-', '') }
        finally { $sha.Dispose() }
        $name = "Global\codex-partner-usage-$hash"
        $mutex = [Threading.Mutex]::new($false, $name)
        try {
            Assert-True ($mutex.WaitOne(0)) 'Could not acquire the fixture mutex.'
            try {
                $case = Start-ScriptCase -Script $bridge -Parameters @{ Prompt = 'test prompt'; AsJson = $true; UsageLogPath = $path } -TrackUsage
                $deadline = [Diagnostics.Stopwatch]::StartNew()
                while (![IO.File]::Exists($case.ReportFile) -and !$case.Process.HasExited -and $deadline.ElapsedMilliseconds -lt 10000) {
                    Start-Sleep -Milliseconds 20
                }
                Assert-True ([IO.File]::Exists($case.ReportFile)) 'Contended bridge did not reach the mock.'
                Assert-True ($case.Process.WaitForExit(4300)) 'Contended bridge exceeded the ledger lock timeout plus cleanup allowance.'
                [void](Read-BridgeResult (Complete-ScriptCase $case))
                Assert-True (![IO.File]::Exists($path)) 'Contended bridge wrote without the lock.'
            } finally { $mutex.ReleaseMutex() }
            & $mockExe '--abandon-mutex' $name
            Assert-Equal $LASTEXITCODE 0 'mutex fixture exit code'
            $run = Invoke-BridgeCase -Parameters @{ UsageLogPath = $path } -TrackUsage
            [void](Read-BridgeResult $run)
            Assert-Equal (ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path, $utf8))).status 'ok' 'ledger row after abandoned lock'
        } finally { $mutex.Dispose() }
    }

    Test-Case 'Ledger paths reject reparse points both at the leaf and in an ancestor' {
        $backing = Join-Path $testRoot 'ledger junction backing'
        $link = Join-Path $testRoot 'ledger junction'
        [void][IO.Directory]::CreateDirectory($backing)
        [void](New-Item -ItemType Junction -Path $link -Target $backing)
        try {
            Assert-True ([bool]([IO.File]::GetAttributes($link) -band [IO.FileAttributes]::ReparsePoint)) 'Missing junction attribute.'
            foreach ($path in $link, (Join-Path $link 'nested\usage.jsonl')) {
                $run = Invoke-BridgeCase -Parameters @{ UsageLogPath = $path } -TrackUsage
                [void](Read-BridgeResult $run)
            }
            Assert-Equal @(Get-ChildItem -LiteralPath $backing -Force).Count 0 'junction backing directory entries'
        } finally { [IO.Directory]::Delete($link, $false) }
    }

    $queryPath = Join-Path $testRoot 'query.jsonl'
    $alpha = 'Alpha-' + [char]0x4E2D
    $today = [DateTime]::Today
    $fixtures = @(
        @{ days = 0; thread = 'today'; model = 'gpt-6.2-sol'; project = $alpha; input = 1000; cached = 750; output = 100; reasoning = 25 }
        @{ days = -30; thread = 'old'; model = 'other'; project = 'Old'; input = 900; cached = 90; output = 90; reasoning = 9 }
        @{ days = -6; thread = 'week-edge'; model = 'other'; project = 'Week'; input = 200; cached = 100; output = 20; reasoning = 5 }
        @{ days = -1; thread = 'yesterday'; model = 'gpt-6.2-astra'; project = 'Beta'; input = 300; cached = 200; output = 50; reasoning = 20 }
        @{ days = -29; thread = 'month-edge'; model = 'gpt-6.2-sol'; project = 'Month'; input = 400; cached = 200; output = 60; reasoning = 15 }
        @{ days = -7; thread = 'outside-week'; model = 'gpt-6.2-astra'; project = 'Outside'; input = 300; cached = 120; output = 30; reasoning = 9 }
    )
    $fixtureLines = @(foreach ($fixture in $fixtures) {
        ConvertTo-Json -Compress -InputObject @{
            timestamp = $today.AddDays($fixture.days).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            model = $fixture.model; project = $fixture.project; workdir = (Join-Path $testRoot ($fixture.project + 'Workspace'))
            thread_id = $fixture.thread; status = if ($fixture.days -eq -1) { 'error' } else { 'ok' }
            duration_ms = 123; has_usage = $true; cache_write_input_tokens = 8
            input_tokens = $fixture.input; cached_input_tokens = $fixture.cached; output_tokens = $fixture.output; reasoning_output_tokens = $fixture.reasoning
        }
    })
    [IO.File]::WriteAllLines($queryPath, ($fixtureLines + 'broken json' + '{"timestamp":"invalid","status":"ok"}'), $utf8)

    Test-Case 'Usage date windows use inclusive local-day starts' {
        $expected = [ordered]@{ today = 1; week = 3; month = 5; all = 6 }
        foreach ($period in $expected.Keys) {
            $result = Read-UsageResult (Invoke-UsageCase @{ AsJson = $true; Period = $period; UsageLogPath = $queryPath })
            Assert-Equal $result.period $period 'selected period'
            Assert-Equal $result.calls $expected[$period] "$period calls"
            Assert-Equal $result.skipped_lines 2 'invalid ledger lines'
        }
    }

    Test-Case 'Last counts and lists only recent matching records across midnight' {
        $result = Read-UsageResult (Invoke-UsageCase @{ AsJson = $true; Last = 2; UsageLogPath = $queryPath })
        Assert-Equal $result.period 'all' 'implicit period when Last is present'
        Assert-Equal $result.calls 2 'limited call count'
        Assert-Equal $result.succeeded 1 'limited succeeded count'
        Assert-Equal $result.failed 1 'limited failed count'
        Assert-Equal $result.duration_ms 246 'limited summed duration'
        Assert-Equal $result.total_tokens 1450 'limited token sum'
        Assert-Equal ($result.recent.thread_id -join ',') 'today,yesterday' 'recent records by timestamp'
        $todayOnly = Read-UsageResult (Invoke-UsageCase @{ AsJson = $true; Last = 2; Period = 'today'; UsageLogPath = $queryPath })
        Assert-Equal $todayOnly.recent.Count 1 'Last with an explicit period'
    }

    Test-Case 'Usage filters by model, project name, and exact thread while ignoring old workdir' {
        $checks = @(
            @{ filter = @{ Model = 'SOL' }; calls = 2 }, @{ filter = @{ Model = 'gpt-6.2-astra' }; calls = 2 },
            @{ filter = @{ Project = 'alpha' }; calls = 1 }, @{ filter = @{ Project = 'BETAWORKSPACE' }; calls = 0 },
            @{ filter = @{ ThreadId = 'yesterday' }; calls = 1 }, @{ filter = @{ ThreadId = 'yester' }; calls = 0 }
        )
        foreach ($check in $checks) {
            $parameters = @{ AsJson = $true; Period = 'all' } + $check.filter
            $result = Read-UsageResult (Invoke-UsageCase $parameters @{ CODEX_PARTNER_USAGE_LOG = $queryPath })
            Assert-Equal $result.calls $check.calls "filter $($check.filter.Keys)"
        }
    }

    Test-Case 'Usage counts token subsets once and formats compact UTF-8 summaries' {
        $result = Read-UsageResult (Invoke-UsageCase @{ AsJson = $true; UsageLogPath = $queryPath })
        Assert-Equal $result.cached_input_percent 75 'cache rate'
        Assert-Equal $result.reasoning_output_percent 25 'reasoning share'
        Assert-Equal $result.cache_write_input_tokens 8 'cache write field'
        Assert-Equal $result.unbaselined_calls 0 'legacy unbaselined count'
        Assert-Equal $result.total_tokens 1100 'input plus output only'
        Assert-Equal $result.by_model[0].model 'gpt-6.2-sol' 'model group name'
        Assert-Equal $result.by_model[0].total_tokens 1100 'model group tokens'
        $result = Read-UsageResult (Invoke-UsageCase @{ AsJson = $true; Period = 'all'; UsageLogPath = $queryPath })
        Assert-Equal $result.project_count 6 'distinct project count'
        Assert-Equal $result.by_project.Count 5 'top project limit'
        Assert-Equal $result.by_project[0].project $alpha 'top project'
        $text = Invoke-UsageCase @{ Last = 2; UsageLogPath = $queryPath }
        Assert-Equal $text.ExitCode 0 'text query exit code'
        Assert-Equal $text.Errors '' 'text query stderr'
        Assert-True (($text.Output -split '\r?\n') -ccontains 'Calls: 2 (1 ok, 1 error, 2 with usage) | Duration: 246 ms') 'Incorrect usage count for the selected calls.'
        foreach ($part in 'Codex usage (all, all dates)', 'Input:', 'Output:', 'Total:', 'Models:', 'Projects:', 'Recent (2)', $alpha, 'Skipped invalid lines: 2') {
            Assert-True ($text.Output.Contains($part)) "Usage text missing: $part"
        }
        Assert-Equal ($text.Output.TrimEnd() -split '\r?\n').Count 9 'legacy summary line count'
        Assert-True ($text.Output -notmatch 'cumulative') 'Unexpected cumulative note for legacy rows.'
    }

    $mixedPath = Join-Path $testRoot 'mixed-basis.jsonl'
    $row = ConvertFrom-Json $fixtureLines[0]
    $row | Add-Member -NotePropertyName usage_basis -NotePropertyValue 'delta'
    $deltaLine = ConvertTo-Json $row -Compress
    $row.usage_basis = 'thread_cumulative'
    $row.model = 'cumulative-model'
    $row.thread_id = 'resumed'
    $row.project = 'cumulative-project'
    $row.input_tokens = 48000
    $row.output_tokens = 2000
    $row.PSObject.Properties.Remove('has_usage')
    [IO.File]::WriteAllLines($mixedPath, @($fixtureLines[0], $deltaLine, (ConvertTo-Json $row -Compress)), $utf8)

    Test-Case 'Mixed usage keeps legacy and delta totals and groups separate from cumulative snapshots' {
        $result = Read-UsageResult (Invoke-UsageCase @{ UsageLogPath = $mixedPath; Last = 3; AsJson = $true })
        Assert-Equal $result.calls 3 'all matching calls'
        Assert-Equal $result.input_tokens 2000 'delta input'
        Assert-Equal $result.output_tokens 200 'delta output'
        Assert-Equal $result.total_tokens 2200 'delta total'
        Assert-Equal $result.cached_input_percent 75 'delta cache rate'
        Assert-Equal $result.reasoning_output_percent 25 'delta reasoning rate'
        foreach ($group in 'by_model', 'by_project') {
            Assert-Equal $result.$group.Count 2 "all $group entries"
            Assert-Equal $result.$group[0].total_tokens 2200 "delta $group total"
            Assert-Equal $result.$group[1].total_tokens 0 "cumulative-only $group delta tokens"
            Assert-Equal $result.$group[1].calls 1 "cumulative-only $group calls"
        }
        Assert-Equal $result.unbaselined_calls 1 'unbaselined calls'
        Assert-Equal $result.unbaselined_input_tokens 48000 'unbaselined input'
        Assert-Equal $result.unbaselined_cached_input_tokens 750 'unbaselined cached input'
        Assert-Equal $result.unbaselined_output_tokens 2000 'unbaselined output'
        Assert-Equal $result.unbaselined_reasoning_output_tokens 25 'unbaselined reasoning'
        Assert-Equal $result.unbaselined_total_tokens 50000 'unbaselined total'
        Assert-Equal ($result.recent.usage_basis -join ',') 'thread_cumulative,delta,delta' 'recent basis in ledger order'
        $run = Invoke-UsageCase @{ UsageLogPath = $mixedPath; Last = 3 }
        Assert-Equal $run.ExitCode 0 'mixed summary exit'
        $lines = $run.Output.TrimEnd() -split '\r?\n'
        Assert-True ($lines -ccontains ('Unbaselined cumulative (excluded from delta totals): 1 calls | {0:N0} tokens ({1:N0} in / {2:N0} out)' -f 50000,48000,2000)) 'Missing separate cumulative total.'
        Assert-True ($run.Output.Contains((' | Total: {0:N0}' -f 2200))) 'Inflated delta summary.'
        $marked = @($lines -match '\[cumulative\]$')
        Assert-Equal $marked.Count 1 'cumulative marker count'
        Assert-True ($marked[0].Contains('cumulative-model cumulative-project')) 'Wrong recent record marked.'
    }

    Test-Case 'A cumulative-only selection counts the call with zero delta tokens' {
        $options = @{ UsageLogPath = $mixedPath; Last = 1 }
        $result = Read-UsageResult (Invoke-UsageCase ($options + @{ AsJson = $true }))
        Assert-Equal $result.calls 1 'cumulative-only calls'
        Assert-Equal $result.duration_ms 123 'cumulative-only duration'
        Assert-Equal $result.total_tokens 0 'cumulative-only delta tokens'
        Assert-Equal $result.by_model.Count 1 'cumulative-only model count'
        Assert-Equal $result.unbaselined_calls 1 'limited cumulative calls'
        Assert-Equal $result.unbaselined_total_tokens 50000 'limited cumulative tokens'
        Assert-Equal $result.recent.Count 1 'limited recent row count'
        $run = Invoke-UsageCase $options
        Assert-Equal $run.ExitCode 0 'cumulative-only text exit'
        Assert-True ($run.Output.Contains('Unbaselined cumulative') -and $run.Output.Contains('[cumulative]') -and
            !$run.Output.Contains('No matching')) 'Cumulative-only result was hidden.'
        $run = Invoke-UsageCase @{ UsageLogPath = $mixedPath; ThreadId = 'today' }
        Assert-Equal $run.ExitCode 0 'delta-only text exit'
        Assert-Equal ($run.Output.TrimEnd() -split '\r?\n').Count 4 'delta-only summary line count'
        Assert-True ($run.Output -notmatch 'cumulative') 'Excluded snapshot leaked into the delta-only text.'
    }

    Test-Case 'A failed resume without usage counts toward calls and duration without an unbaselined snapshot' {
        $path = Join-Path $testRoot 'failed-resume-summary.jsonl'
        $parameters = @{ UsageLogPath = $path }
        $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ BRIDGE_TEST_MODE = 'usage-100' } -TrackUsage
        $parameters.ThreadId = (Read-BridgeResult $run).thread_id
        $run = Invoke-BridgeCase -Parameters $parameters -Environment @{ BRIDGE_TEST_MODE = 'error' } -TrackUsage
        [void](Read-BridgeResult $run 23)
        $ok, $failedResume = @([IO.File]::ReadAllLines($path, $utf8) | ForEach-Object { ConvertFrom-Json $_ })
        Assert-Equal $failedResume.usage_basis 'thread_cumulative' 'failed resume ledger basis'
        Assert-Equal $failedResume.has_usage $false 'failed resume usage flag'
        $duration = $ok.duration_ms + $failedResume.duration_ms
        $options = @{ UsageLogPath = $path; Last = 2 }
        $result = Read-UsageResult (Invoke-UsageCase ($options + @{ AsJson = $true }))
        foreach ($summary in $result, $result.by_model[0], $result.by_project[0]) {
            Assert-Equal $summary.calls 2 'matching calls'
            Assert-Equal $summary.succeeded 1 'successful calls'
            Assert-Equal $summary.failed 1 'failed calls'
            Assert-Equal $summary.with_usage 1 'calls with usage'
            Assert-Equal $summary.duration_ms $duration 'combined duration'
            Assert-Equal $summary.total_tokens 120 'delta input plus output'
        }
        Assert-Equal $result.unbaselined_calls 0 'unbaselined calls'
        Assert-Equal $result.unbaselined_total_tokens 0 'unbaselined tokens'
        $run = Invoke-UsageCase $options
        Assert-Equal $run.ExitCode 0 'failure summary exit'
        Assert-True (($run.Output -split '\r?\n') -ccontains ('Calls: 2 (1 ok, 1 error, 1 with usage) | Duration: {0:N0} ms' -f $duration)) 'Missing mixed usage count or duration.'
        Assert-True ($run.Output -notmatch 'cumulative') 'Empty usage counted as cumulative.'
    }

    Test-Case 'Usage rejects incomplete timestamps, malformed counters, and impossible subsets' {
        $path = Join-Path $testRoot 'strict.jsonl'
        $fixture = ConvertFrom-Json -InputObject $fixtureLines[0]
        $fixture.timestamp = '2026-02-01T12:34:56.123+08:00'
        $valid = ConvertTo-Json -InputObject $fixture -Compress
        $checks = @(
            @{ field = 'timestamp'; value = '12:34' }, @{ field = 'timestamp'; value = '2026-02-01T12:34:56' },
            @{ field = 'timestamp'; value = '2026-02-31T12:34:56Z' }, @{ field = 'status'; value = 'OK' },
            @{ field = 'status'; value = ('o' + [char]0x00AD + 'k') },
            @{ field = 'cached_input_tokens'; value = 1001 }, @{ field = 'reasoning_output_tokens'; value = 101 },
            @{ field = 'cache_write_input_tokens'; value = -1 }, @{ field = 'input_tokens'; value = '1000' },
            @{ field = 'duration_ms'; value = 0.5 }, @{ field = 'duration_ms'; value = $null },
            @{ field = 'thread_total_output_tokens'; value = -1 }, @{ field = 'usage_basis'; value = 'unknown' }
        )
        $invalid = @(foreach ($check in $checks) {
            $row = ConvertFrom-Json -InputObject $valid
            $row | Add-Member -NotePropertyName $check.field -NotePropertyValue $check.value -Force
            ConvertTo-Json -InputObject $row -Compress
        })
        [IO.File]::WriteAllLines($path, (@($valid) + $invalid), $utf8)
        $result = Read-UsageResult (Invoke-UsageCase @{ UsageLogPath = $path; Period = 'all'; AsJson = $true })
        Assert-Equal $result.calls 1 'valid strict rows'
        Assert-Equal $result.skipped_lines $checks.Count 'skipped invalid strict rows'
        Assert-Equal $result.cached_input_percent 75 'cache rate from valid rows only'
        Assert-Equal $result.reasoning_output_percent 25 'reasoning share from valid rows only'
    }

    Test-Case 'Usage totals and grouped totals remain exact beyond Int64' {
        $path = Join-Path $testRoot 'large-numbers.jsonl'
        $row = ConvertFrom-Json -InputObject $fixtureLines[0]
        $row.input_tokens = [long]::MaxValue
        $row.output_tokens = [long]::MaxValue
        $row.duration_ms = [long]::MaxValue
        $row.cached_input_tokens = [long]::MaxValue
        $row.reasoning_output_tokens = [long]::MaxValue
        $line = ConvertTo-Json -InputObject $row -Compress
        [IO.File]::WriteAllLines($path, @($line, $line), $utf8)
        $result = Read-UsageResult (Invoke-UsageCase @{ UsageLogPath = $path; Period = 'all'; AsJson = $true })
        $sum = [decimal]'18446744073709551614'
        $total = [decimal]'36893488147419103228'
        Assert-Equal $result.calls 2 'large-counter row count'
        Assert-Equal $result.input_tokens $sum 'exact input sum'
        Assert-Equal $result.output_tokens $sum 'exact output sum'
        Assert-Equal $result.duration_ms $sum 'exact duration sum'
        Assert-Equal $result.total_tokens $total 'exact combined sum'
        Assert-Equal $result.by_model[0].total_tokens $total 'exact sum by model'
        Assert-Equal $result.by_project[0].total_tokens $total 'exact sum by project'
        Assert-Equal $result.cached_input_percent 100 'maximum valid cache rate'
        Assert-Equal $result.reasoning_output_percent 100 'maximum valid reasoning share'
    }

    Test-Case 'Missing, empty, and unmatched usage ledgers return friendly zero results' {
        $missing = Join-Path $testRoot 'missing.jsonl'
        $empty = Join-Path $testRoot 'empty.jsonl'
        [IO.File]::WriteAllText($empty, '', $utf8)
        foreach ($path in $missing, $empty) {
            $result = Read-UsageResult (Invoke-UsageCase @{ AsJson = $true; UsageLogPath = $path })
            Assert-Equal $result.ledger_exists ($path -eq $empty) 'ledger presence'
            Assert-Equal $result.calls 0 'empty call count'
            Assert-Equal $result.total_tokens 0 'empty token count'
            Assert-Equal $result.by_model.Count 0 'empty model list'
            Assert-Equal $result.recent.Count 0 'empty recent list'
            $text = Invoke-UsageCase @{ UsageLogPath = $path }
            $message = if ($path -eq $missing) { 'Usage ledger not found.' } else { 'No matching Codex runs.' }
            Assert-Equal $text.ExitCode 0 'empty text query exit code'
            Assert-True ($text.Output.Contains($message)) 'Missing friendly text for empty result.'
        }
        $unmatched = Invoke-UsageCase @{ Model = 'no-such-model'; Period = 'all'; UsageLogPath = $queryPath }
        Assert-Equal $unmatched.ExitCode 0 'unmatched query exit code'
        Assert-True ($unmatched.Output.Contains('No matching Codex runs.')) 'Missing friendly text for unmatched result.'
    }

    Test-Case 'Usage validates period, integer limit, and path with clean errors' {
        $invalid = @(@{ Period = 'year' }, @{ Last = -1 }, @{ Last = 'many' }, @{ Last = '1.5' }, @{ UsageLogPath = ' ' })
        foreach ($parameters in $invalid) {
            $run = Invoke-UsageCase $parameters
            Assert-Equal $run.ExitCode 1 'invalid query exit code'
            Assert-Equal $run.Output '' 'invalid query stdout'
            Assert-True ($run.Errors.StartsWith('Codex usage:') -and $run.Errors.Contains('-' + @($parameters.Keys)[0])) 'Missing clean parameter error.'
        }
    }

    Test-Case 'Install and update only the skill files and ownership marker' {
        $target = Join-Path $testRoot 'target [custom]'
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 "install exit code ($($run.Errors))"
        Assert-True ($run.Output.Contains('installed or updated')) 'Missing installation confirmation.'
        Assert-Equal (@(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count) 5 'four installed files and marker'
        $marker = Join-Path $target $markerName
        Assert-True ([IO.File]::Exists($marker)) 'Missing ownership marker.'
        Assert-Equal (([IO.File]::ReadAllLines($marker)) -join '|') ($managedPaths -join '|') 'ownership manifest'
        foreach ($relativePath in $managedPaths) {
            $destination = Join-Path $target $relativePath
            Assert-SameFile $destination (Join-Path (Split-Path -Parent $skill) $relativePath)
            [IO.File]::WriteAllText($destination, 'older content', $utf8)
        }
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 "update exit code ($($run.Errors))"
        Assert-Equal (@(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count) 5 'four updated files and marker'
        foreach ($relativePath in $managedPaths) {
            Assert-SameFile (Join-Path $target $relativePath) (Join-Path (Split-Path -Parent $skill) $relativePath)
        }
    }

    Test-Case 'Uninstall removes installed files and preserves unrelated content' {
        $target = Join-Path $testRoot 'uninstall target'
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 "install exit code ($($run.Errors))"
        $unrelated = Join-Path $target 'scripts\unrelated.txt'
        [IO.File]::WriteAllText($unrelated, 'preserve', $utf8)
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 0 "uninstall exit code ($($run.Errors))"
        Assert-Equal ([IO.File]::ReadAllText($unrelated)) 'preserve' 'unrelated file content'
        Assert-True (![IO.Directory]::Exists((Join-Path $target 'references'))) 'Empty references directory remained.'
        Assert-Equal (@(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count) 1 'remaining file count'
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 1 'repeated uninstall exit code'
        Assert-True ($run.Errors.Contains('ownership marker') -and [IO.File]::Exists($unrelated)) 'Repeated uninstall did not protect the remaining file.'
    }

    Test-Case 'Legacy upgrade protects unmanaged usage until explicitly forced' {
        $target = Join-Path $testRoot 'legacy upgrade conflict'
        New-LegacyInstallation $target -WithUnmanagedUsage
        $marker = Join-Path $target $markerName
        $usageDestination = Join-Path $target 'scripts\codex-usage.ps1'
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 1 'legacy upgrade with unmanaged usage exit code'
        Assert-True ($run.Errors.Contains('codex-usage.ps1') -and $run.Errors.Contains('-Force')) 'Missing specific Force hint.'
        Assert-Equal ([IO.File]::ReadAllText($marker)) 'gemini-harness-gpt' 'legacy marker after refused upgrade'
        Assert-Equal ([IO.File]::ReadAllText($usageDestination)) 'user-owned usage' 'unmanaged usage remains intact'
        Assert-Equal ([IO.File]::ReadAllText((Join-Path $target 'SKILL.md'))) 'legacy content' 'legacy files remain intact'
        $run = Invoke-InstallerCase @{ TargetDir = $target; Force = $true }
        Assert-Equal $run.ExitCode 0 "forced legacy upgrade exit code ($($run.Errors))"
        Assert-Equal (([IO.File]::ReadAllLines($marker)) -join '|') ($managedPaths -join '|') 'upgraded ownership manifest'
        Assert-SameFile $usageDestination $usageScript
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 0 'upgraded uninstall exit code'
        Assert-True (![IO.Directory]::Exists($target)) 'Upgraded install still has files after uninstall.'
    }

    Test-Case 'Legacy marker upgrades without Force when usage destination is absent' {
        $target = Join-Path $testRoot 'legacy upgrade no conflict'
        New-LegacyInstallation $target
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 "ordinary legacy upgrade exit code ($($run.Errors))"
        Assert-Equal (([IO.File]::ReadAllLines((Join-Path $target $markerName))) -join '|') ($managedPaths -join '|') 'upgraded ownership manifest'
        Assert-SameFile (Join-Path $target 'scripts\codex-usage.ps1') $usageScript
    }

    foreach ($count in 2, 3) {
        Test-Case "Legacy $count-file manifest upgrades to four managed files without Force" {
            $target = Join-Path $testRoot "legacy $count-file upgrade"
            New-LegacyInstallation $target -Manifest $managedPaths[0..($count - 1)]
            $run = Invoke-InstallerCase @{ TargetDir = $target }
            Assert-Equal $run.ExitCode 0 "legacy upgrade exit code ($($run.Errors))"
            Assert-Equal (([IO.File]::ReadAllLines((Join-Path $target $markerName))) -join '|') ($managedPaths -join '|') 'upgraded manifest'
            foreach ($relativePath in $managedPaths) {
                Assert-SameFile (Join-Path $target $relativePath) (Join-Path (Split-Path -Parent $skill) $relativePath)
            }
        }
    }

    foreach ($retry in 'install', 'uninstall') {
        Test-Case "A locked three-file manifest prevents publishing operations.md and permits $retry after unlock" {
            $target = Join-Path $testRoot "locked marker before $retry"
            $marker = Join-Path $target $markerName
            $operations = Join-Path $target 'references\operations.md'
            $legacyPaths = $managedPaths[0..2]
            New-LegacyInstallation $target -Manifest $legacyPaths
            # Allow reading the old manifest but deny the rename needed to replace it.
            $lock = [IO.File]::Open($marker, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
            try {
                $run = Invoke-InstallerCase @{ TargetDir = $target }
                Assert-Equal $run.ExitCode 1 'upgrade exit code with locked marker'
            } finally { $lock.Dispose() }
            Assert-Equal (([IO.File]::ReadAllLines($marker)) -join '|') ($legacyPaths -join '|') 'manifest after failed upgrade'
            Assert-True (![IO.File]::Exists($operations)) 'Failed upgrade published an unclaimed reference.'
            Assert-Equal ([IO.File]::ReadAllText((Join-Path $target 'SKILL.md'))) 'legacy content' 'entry point after failed upgrade'
            if ($retry -eq 'install') {
                $run = Invoke-InstallerCase @{ TargetDir = $target }
                Assert-Equal $run.ExitCode 0 "ordinary retry exit code ($($run.Errors))"
                Assert-SameFile $operations (Join-Path (Split-Path -Parent $skill) 'references\operations.md')
                Assert-Equal (([IO.File]::ReadAllLines($marker)) -join '|') ($managedPaths -join '|') 'manifest after retry'
            }
            $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
            Assert-Equal $run.ExitCode 0 "uninstall exit code ($($run.Errors))"
            Assert-True (![IO.Directory]::Exists($target)) 'Uninstall left installation content behind.'
        }
    }

    Test-Case 'Interrupted uninstall releases deleted paths and a retry preserves a recreated file' {
        $target = Join-Path $testRoot 'interrupted uninstall'
        $marker = Join-Path $target $markerName
        $recreated = Join-Path $target 'scripts\codex-bridge.ps1'
        $blocked = Join-Path $target 'scripts\codex-usage.ps1'
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 "install exit code ($($run.Errors))"
        $lock = [IO.File]::Open($blocked, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
            Assert-Equal $run.ExitCode 1 'interrupted uninstall exit code'
        } finally { $lock.Dispose() }
        Assert-True (![IO.File]::Exists($recreated)) 'First script was not deleted before the interruption.'
        Assert-SameFile $blocked $usageScript
        Assert-Equal (([IO.File]::ReadAllLines($marker)) -join '|') ($managedPaths[2..3] -join '|') 'remaining owned files'
        [IO.File]::WriteAllText($recreated, 'recreated by user', $utf8)
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 0 "uninstall retry exit code ($($run.Errors))"
        Assert-Equal ([IO.File]::ReadAllText($recreated)) 'recreated by user' 'user content after retry'
        Assert-Equal @(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count 1 'only the recreated file remains'
    }

    Test-Case 'Upgrading requires Force to adopt unmanaged operations.md and preserves neighboring references on uninstall' {
        $target = Join-Path $testRoot 'unmanaged reference upgrade'
        $legacyPaths = $managedPaths[0..2]
        New-LegacyInstallation $target -Manifest $legacyPaths
        [void][IO.Directory]::CreateDirectory((Join-Path $target 'references'))
        $operations = Join-Path $target 'references\operations.md'
        $neighbor = Join-Path $target 'references\notes.md'
        [IO.File]::WriteAllText($operations, 'user-owned operations', $utf8)
        [IO.File]::WriteAllText($neighbor, 'keep these notes', $utf8)
        $marker = Join-Path $target $markerName
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 1 'unmanaged reference exit code'
        Assert-True ($run.Errors.Contains('references\operations.md') -and $run.Errors.Contains('-Force')) 'Missing reference conflict or Force hint.'
        Assert-Equal ([IO.File]::ReadAllText($operations)) 'user-owned operations' 'unmanaged reference content'
        Assert-Equal (([IO.File]::ReadAllLines($marker)) -join '|') ($legacyPaths -join '|') 'manifest after refused upgrade'
        foreach ($relativePath in $legacyPaths) {
            Assert-Equal ([IO.File]::ReadAllText((Join-Path $target $relativePath))) 'legacy content' 'file after refused upgrade'
        }
        $run = Invoke-InstallerCase @{ TargetDir = $target; Force = $true }
        Assert-Equal $run.ExitCode 0 "forced reference upgrade exit code ($($run.Errors))"
        Assert-SameFile $operations (Join-Path (Split-Path -Parent $skill) 'references\operations.md')
        Assert-Equal (([IO.File]::ReadAllLines($marker)) -join '|') ($managedPaths -join '|') 'adopted reference manifest'
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 0 'uninstall after adoption exit code'
        Assert-Equal ([IO.File]::ReadAllText($neighbor)) 'keep these notes' 'unrelated reference content'
        Assert-Equal @(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count 1 'only unrelated reference remains'
    }

    Test-Case 'Legacy uninstall deletes only its two managed files and preserves unmanaged usage' {
        $target = Join-Path $testRoot 'legacy uninstall'
        New-LegacyInstallation $target -WithUnmanagedUsage
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 0 "legacy uninstall exit code ($($run.Errors))"
        Assert-Equal @(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count 1 'only the unowned file remains'
        Assert-Equal ([IO.File]::ReadAllText((Join-Path $target 'scripts\codex-usage.ps1'))) 'user-owned usage' 'unmanaged usage remains intact'
    }

    Test-Case 'Installer rejects invalid and duplicate ownership entries' {
        $target = Join-Path $testRoot 'invalid ownership list'
        $external = Join-Path $testRoot 'outside-ownership.jsonl'
        New-LegacyInstallation $target
        [IO.File]::WriteAllText($external, 'preserve', $utf8)
        $lookalike = 'scripts\codex-' + [char]0x00AD + 'usage.ps1'
        $lookalikePath = Join-Path $target $lookalike
        [IO.File]::WriteAllText($lookalikePath, 'also preserve', $utf8)
        foreach ($entry in '..\outside-ownership.jsonl', $lookalike, 'skill.MD') {
            [IO.File]::WriteAllLines((Join-Path $target $markerName), @('SKILL.md', $entry), $utf8)
            $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
            Assert-Equal $run.ExitCode 1 'invalid ownership list exit code'
            Assert-True ($run.Errors.Contains('Invalid Gemini Harness GPT ownership marker')) 'Missing invalid ownership error.'
        }
        Assert-Equal ([IO.File]::ReadAllText($external)) 'preserve' 'external file content'
        Assert-Equal ([IO.File]::ReadAllText($lookalikePath)) 'also preserve' 'lookalike file content'
        Assert-Equal ([IO.File]::ReadAllText((Join-Path $target 'SKILL.md'))) 'legacy content' 'preflight leaves owned files intact'
    }

    Test-Case 'A blocked reference leaves the old SKILL.md intact and only installed scripts are claimed' {
        $target = Join-Path $testRoot 'partial install'
        [void][IO.Directory]::CreateDirectory((Join-Path $target 'references'))
        $entryPoint = Join-Path $target 'SKILL.md'
        [IO.File]::WriteAllText($entryPoint, 'older skill', $utf8)
        $blocked = Join-Path $target 'references\operations.md'
        [IO.File]::WriteAllText($blocked, 'protected during failed install', $utf8)
        $lock = [IO.File]::Open($blocked, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $run = Invoke-InstallerCase @{ TargetDir = $target; Force = $true }
            Assert-Equal $run.ExitCode 1 'partial install exit code'
        } finally { $lock.Dispose() }
        Assert-Equal ([IO.File]::ReadAllText($entryPoint)) 'older skill' 'entry point after failed install'
        Assert-Equal (([IO.File]::ReadAllLines((Join-Path $target $markerName))) -join '|') 'scripts\codex-bridge.ps1|scripts\codex-usage.ps1' 'partial ownership manifest'
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 0 'partial uninstall exit code'
        Assert-Equal ([IO.File]::ReadAllText($blocked)) 'protected during failed install' 'unclaimed file after uninstall'
        Assert-Equal ([IO.File]::ReadAllText($entryPoint)) 'older skill' 'unclaimed entry point after uninstall'
        Assert-True (![IO.Directory]::Exists((Join-Path $target 'scripts'))) 'Partially installed scripts remained.'
    }

    Test-Case 'Unmanaged installations require Force and unmanaged uninstall preserves files and directories' {
        $target = Join-Path $testRoot 'unmanaged target'
        $scripts = Join-Path $target 'scripts'
        [void][IO.Directory]::CreateDirectory($scripts)
        [void][IO.Directory]::CreateDirectory((Join-Path $target 'references'))
        foreach ($relativePath in $managedPaths) {
            $existing = Join-Path $target $relativePath
            [IO.File]::WriteAllText($existing, 'unmanaged content', $utf8)
            $run = Invoke-InstallerCase @{ TargetDir = $target }
            Assert-Equal $run.ExitCode 1 'unmanaged install exit code'
            Assert-True ($run.Errors.Contains('-Force')) 'Missing Force hint.'
            $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true; Force = $true }
            Assert-Equal $run.ExitCode 1 'unmanaged uninstall exit code'
            Assert-True ($run.Errors.Contains('ownership marker')) 'Missing unmanaged uninstall error.'
            Assert-Equal ([IO.File]::ReadAllText($existing)) 'unmanaged content' 'unmanaged file content'
            Assert-True (![IO.File]::Exists((Join-Path $target $markerName))) 'Refused install created an ownership marker.'
            [IO.File]::Delete($existing)
        }
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 1 'unmanaged empty uninstall exit code'
        Assert-True ([IO.Directory]::Exists($scripts)) 'Uninstall removed empty unmanaged directories.'
    }

    Test-Case 'Force takes ownership without changing a hard-linked backing file' {
        $target = Join-Path $testRoot 'forced target'
        [void][IO.Directory]::CreateDirectory((Join-Path $target 'scripts'))
        [void][IO.Directory]::CreateDirectory((Join-Path $target 'references'))
        $backings = @{}
        foreach ($relativePath in $managedPaths) {
            $backing = Join-Path $testRoot ('backing-' + [IO.Path]::GetFileName($relativePath))
            $destination = Join-Path $target $relativePath
            [IO.File]::WriteAllText($backing, 'preserve backing file', $utf8)
            [void](New-Item -ItemType HardLink -Path $destination -Target $backing)
            Assert-Equal ([IO.File]::ReadAllText($destination)) 'preserve backing file' 'hard-linked fixture'
            $backings[$relativePath] = $backing
        }
        $run = Invoke-InstallerCase @{ TargetDir = $target; Force = $true }
        Assert-Equal $run.ExitCode 0 "forced install exit code ($($run.Errors))"
        Assert-True ([IO.File]::Exists((Join-Path $target $markerName))) 'Force did not create the ownership marker.'
        foreach ($relativePath in $managedPaths) {
            Assert-SameFile (Join-Path $target $relativePath) (Join-Path (Split-Path -Parent $skill) $relativePath)
            Assert-Equal ([IO.File]::ReadAllText($backings[$relativePath])) 'preserve backing file' 'hard-linked backing file content'
        }
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 0 "uninstall exit code after adoption ($($run.Errors))"
        Assert-True (![IO.Directory]::Exists($target)) 'Empty managed installation directory remained.'
    }

    Test-Case 'Default install and uninstall leave the external usage ledger intact' {
        $fakeHome = Join-Path $testRoot 'default home'
        $ledger = Join-Path $fakeHome '.gemini\codex-partner\usage.jsonl'
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($ledger))
        [IO.File]::WriteAllText($ledger, '{"history":true}', $utf8)
        $target = Join-Path $fakeHome '.gemini\config\skills\codex-partner'
        $run = Invoke-InstallerCase @{} $fakeHome
        Assert-Equal $run.ExitCode 0 "default install exit code ($($run.Errors))"
        foreach ($relativePath in $managedPaths) {
            Assert-SameFile (Join-Path $target $relativePath) (Join-Path (Split-Path -Parent $skill) $relativePath)
        }
        $run = Invoke-InstallerCase @{ Uninstall = $true } $fakeHome
        Assert-Equal $run.ExitCode 0 "default uninstall exit code ($($run.Errors))"
        Assert-True (![IO.Directory]::Exists($target)) 'Default installation directory remained.'
        Assert-Equal ([IO.File]::ReadAllText($ledger, $utf8)) '{"history":true}' 'external history after uninstall'
    }

    Test-Case 'Root path is rejected by the installer guard before any filesystem mutation' {
        $tokens = $null
        $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($installer, [ref]$tokens, [ref]$parseErrors)
        $entry = $ast.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.TryStatementAst] }
        Assert-Equal ($entry.Body.Statements[0].Right.PipelineElements[0].GetCommandName()) 'Resolve-InstallTarget' 'first installer operation'
        $guard = $ast.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Resolve-InstallTarget'
        }, $false)
        # Execute only the path guard. Never pass a real disk root to the installer entry point.
        . ([scriptblock]::Create($guard.Extent.Text))
        $rootError = ''
        try { [void](Resolve-InstallTarget ([IO.Path]::GetPathRoot($testRoot)) (Split-Path -Parent $skill)) }
        catch { $rootError = $_.Exception.Message }
        Assert-True ($rootError.Contains('filesystem root')) "Missing disk root rejection: $rootError"
    }

    Test-Case 'Installer rejects empty and home paths' {
        $fakeHome = Join-Path $testRoot 'guarded home'
        [void][IO.Directory]::CreateDirectory($fakeHome)
        $sentinel = Join-Path $fakeHome 'SKILL.md'
        [IO.File]::WriteAllText($sentinel, 'preserve', $utf8)
        foreach ($path in '', ' ', $fakeHome, (Join-Path $fakeHome '.')) {
            $run = Invoke-InstallerCase @{ TargetDir = $path; Uninstall = $true } $fakeHome
            Assert-Equal $run.ExitCode 1 "unsafe target exit code ($path)"
            Assert-True ($run.Errors.Contains('-TargetDir')) "Missing unsafe target error for <$path>."
        }
        Assert-Equal ([IO.File]::ReadAllText($sentinel)) 'preserve' 'home sentinel'
    }

    Test-Case 'Installer refuses paths through a junction' {
        $real = Join-Path $testRoot 'junction backing directory'
        $link = Join-Path $testRoot 'junction'
        [void][IO.Directory]::CreateDirectory($real)
        [void](New-Item -ItemType Junction -Path $link -Target $real)
        try {
            Assert-True (([IO.File]::GetAttributes($link) -band [IO.FileAttributes]::ReparsePoint) -ne 0) 'Junction fixture was not a reparse point.'
            $run = Invoke-InstallerCase @{ TargetDir = (Join-Path $link 'skill') }
            Assert-Equal $run.ExitCode 1 'junction target exit code'
            Assert-True ($run.Errors.Contains('reparse point')) "Missing junction target error: $($run.Errors)"
            Assert-True (![IO.Directory]::Exists((Join-Path $real 'skill'))) 'Installer traversed the junction.'
        } finally { [IO.Directory]::Delete($link, $false) }
    }

    Test-Case 'Installer protects a reparse point at the usage script destination' {
        $target = Join-Path $testRoot 'guarded usage installation'
        $backing = Join-Path $testRoot 'guarded usage backing'
        [void][IO.Directory]::CreateDirectory($backing)
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 'initial install exit code'
        $link = Join-Path $target 'scripts\codex-usage.ps1'
        [IO.File]::Delete($link)
        [void](New-Item -ItemType Junction -Path $link -Target $backing)
        try {
            foreach ($uninstall in $false, $true) {
                $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $uninstall }
                Assert-Equal $run.ExitCode 1 'reparse point operation exit code'
                Assert-True ($run.Errors.Contains('reparse point')) 'Expected a reparse point rejection.'
            }
            Assert-SameFile (Join-Path $target 'SKILL.md') $skill
            Assert-True ([IO.File]::Exists((Join-Path $target $markerName))) 'Ownership marker was removed.'
        } finally { [IO.Directory]::Delete($link, $false) }
    }

    Test-Case 'Install and uninstall reject a file or junction in place of the references directory' {
        $target = Join-Path $testRoot 'guarded references'
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 'initial install exit code'
        $references = Join-Path $target 'references'
        [IO.File]::Delete((Join-Path $references 'operations.md'))
        [IO.Directory]::Delete($references, $false)
        $backing = Join-Path $testRoot 'reference junction backing'
        [void][IO.Directory]::CreateDirectory($backing)
        $sentinel = Join-Path $backing 'operations.md'
        [IO.File]::WriteAllText($sentinel, 'keep external reference', $utf8)
        foreach ($kind in 'file', 'junction') {
            if ($kind -eq 'file') {
                [IO.File]::WriteAllText($references, 'user file', $utf8)
                $expectedError = 'Unexpected filesystem item type'
            } else {
                [void](New-Item -ItemType Junction -Path $references -Target $backing)
                $expectedError = 'reparse point'
            }
            try {
                foreach ($uninstall in $false, $true) {
                    $run = Invoke-InstallerCase @{ TargetDir = $target; Force = $true; Uninstall = $uninstall }
                    Assert-Equal $run.ExitCode 1 "$kind operation exit code"
                    Assert-True ($run.Errors.Contains($expectedError)) "Missing $kind rejection."
                    Assert-SameFile (Join-Path $target 'scripts\codex-bridge.ps1') $bridge
                }
            } finally {
                if ($kind -eq 'file') { [IO.File]::Delete($references) }
                else { [IO.Directory]::Delete($references, $false) }
            }
        }
        Assert-Equal ([IO.File]::ReadAllText($sentinel)) 'keep external reference' 'junction backing content'
    }

    Test-Case 'Missing source files are detected before writes' {
        $isolatedInstaller = Join-Path $testRoot 'isolated-install.ps1'
        [IO.File]::Copy($installer, $isolatedInstaller)
        $target = Join-Path $testRoot 'missing source target'
        $run = Invoke-InstallerCase -Parameters @{ TargetDir = $target } -Script $isolatedInstaller
        Assert-Equal $run.ExitCode 1 'missing source exit code'
        Assert-True ($run.Errors.Contains('Required source file is missing')) "Missing source error: $($run.Errors)"
        Assert-True (![IO.Directory]::Exists($target)) 'Installer created the target before checking sources.'
    }
} catch {
    $failed++
    Write-Host "FAIL test setup or execution - $($_.Exception.Message)"
} finally {
    try {
        foreach ($child in $children) {
            try {
                if (!$child.HasExited) {
                    $child.Kill()
                    [void]$child.WaitForExit(5000)
                }
            } finally { $child.Dispose() }
        }
        foreach ($file in $mockReports) {
            if (![IO.File]::Exists($file)) { continue }
            $report = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($file, $utf8))
            foreach ($mockPid in $report.childPid, $report.pid) {
                if (!$mockPid) { continue }
                $process = Get-Process -Id $mockPid -ErrorAction SilentlyContinue
                if ($process -and $process.Path -eq $mockExe) {
                    $process.Kill()
                    [void]$process.WaitForExit(5000)
                }
            }
        }
    } catch {
        $failed++
        Write-Host "FAIL process cleanup - $($_.Exception.Message)"
    } finally {
        try {
            if ([IO.Directory]::Exists($testRoot)) {
                $cleanup = Get-Item -LiteralPath $testRoot -Force
                Assert-Equal ($cleanup.Parent.FullName.TrimEnd('\', '/')) ($tempParent.TrimEnd('\', '/')) 'temporary root parent'
                Assert-True ($cleanup.Name -match '\Acodex-bridge-tests-[0-9a-f]{32}\z' -and
                    !($cleanup.Attributes -band [IO.FileAttributes]::ReparsePoint)) 'Unsafe test cleanup directory.'
                [IO.Directory]::Delete($cleanup.FullName, $true)
            }
        } catch {
            $failed++
            Write-Host "FAIL temporary directory cleanup - $($_.Exception.Message)"
        }
    }
}

Write-Host "$passed passed, $failed failed."
if ($failed) { exit 1 }
exit 0
