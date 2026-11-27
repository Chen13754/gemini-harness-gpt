#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if ($PSVersionTable.PSEdition -ne 'Desktop' -or $PSVersionTable.PSVersion.Minor -ne 1) {
    & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$repo = Split-Path -Parent $PSScriptRoot
$bridge = Join-Path $repo 'skill\scripts\codex-bridge.ps1'
$installer = Join-Path $repo 'install.ps1'
$skill = Join-Path $repo 'skill\SKILL.md'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$testRoot = [IO.Path]::Combine($tempParent, "codex-bridge-tests-$([Guid]::NewGuid().ToString('N'))")
$markerName = '.gemini-harness-gpt-managed'
$bridgeTemp = Join-Path $testRoot 'bridge temp'
$workingDir = Join-Path $testRoot 'working [dir]'
$runner = Join-Path $testRoot 'invoke-test.ps1'
$mockSource = Join-Path $testRoot 'mock.cs'
$mockExe = Join-Path $testRoot 'codex.exe'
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
        [string] $HomeDirectory
    )

    $id = [Guid]::NewGuid().ToString('N')
    $invocationFile = Join-Path $testRoot "$id.clixml"
    $reportFile = Join-Path $testRoot "$id.json"
    $mockReports.Add($reportFile)
    Export-Clixml -LiteralPath $invocationFile -InputObject @{
        Script = $Script
        Parameters = $Parameters
        Pipeline = $Pipeline
        HomeDirectory = $HomeDirectory
    }

    $process = [Diagnostics.Process]::new()
    $start = $process.StartInfo
    $start.FileName = $windowsPowerShell
    $start.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $runner + '"'
    $start.WorkingDirectory = $workingDir
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $start.EnvironmentVariables['CODEX_EXE_PATH'] = $mockExe
    $start.EnvironmentVariables['BRIDGE_TEST_INVOCATION'] = $invocationFile
    $start.EnvironmentVariables['BRIDGE_TEST_REPORT'] = $reportFile
    $start.EnvironmentVariables['BRIDGE_TEST_MODE'] = 'echo'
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
    $process.StandardInput.Close()
    [pscustomobject]@{
        Process = $process
        Output = $process.StandardOutput.ReadToEndAsync()
        Errors = $process.StandardError.ReadToEndAsync()
        ReportFile = $reportFile
    }
}

function Complete-ScriptCase($case) {
    if (!$case.Process.WaitForExit(45000)) { throw 'Test PowerShell process exceeded 45 seconds.' }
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

function Invoke-BridgeCase([hashtable] $Parameters = @{}, [hashtable] $Environment = @{}, [string[]] $Pipeline) {
    $options = @{ AsJson = $true }
    if (!$Parameters.ContainsKey('PromptFile') -and !$Pipeline) { $options.Prompt = 'test prompt' }
    foreach ($entry in $Parameters.GetEnumerator()) { $options[$entry.Key] = $entry.Value }
    Complete-ScriptCase (Start-ScriptCase -Script $bridge -Parameters $options -Environment $Environment -Pipeline $Pipeline)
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

try {
    [void][IO.Directory]::CreateDirectory($bridgeTemp)
    [void][IO.Directory]::CreateDirectory($workingDir)
    [IO.File]::WriteAllText($runner, @'
$ErrorActionPreference = 'Stop'
$call = Import-Clixml -LiteralPath $env:BRIDGE_TEST_INVOCATION
if ($call.HomeDirectory) { Set-Variable -Name HOME -Value $call.HomeDirectory -Force }
$parameters = $call.Parameters
if ($call.Pipeline) { $call.Pipeline | & $call.Script @parameters }
else { & $call.Script @parameters }
exit $LASTEXITCODE
'@, $utf8)
    [IO.File]::WriteAllText($mockSource, @'
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

internal static class MockCodex
{
    private static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
    private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();

    private static void Emit(object value)
    {
        Console.WriteLine(Json.Serialize(value));
    }

    private static void Reply(string text)
    {
        Emit(new { type = "item.completed", item = new { type = "agent_message", text = text } });
    }

    private static int Main(string[] args)
    {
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
        if (mode == "timeout")
        {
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
                stdin = Convert.ToBase64String(bytes),
                pid = Process.GetCurrentProcess().Id,
                childPid = childPid
            }), Utf8);
        string prompt = Utf8.GetString(bytes);
        Emit(new { type = "thread.started", thread_id = "mock-thread" });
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
    $compilerOutput = & $compiler /nologo /target:exe "/out:$mockExe" /reference:System.Web.Extensions.dll $mockSource 2>&1
    Assert-True ($LASTEXITCODE -eq 0 -and [IO.File]::Exists($mockExe)) "Could not build offline mock: $compilerOutput"

    foreach ($file in $bridge, $installer, $PSCommandPath) {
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
        Assert-InvalidBridge @{ Tier = 'sol' } 'CODEX_PARTNER_DEFAULT_EFFORT' $environment
        Assert-InvalidBridge @{ Tier = 'astra' } 'CODEX_PARTNER_DEFAULT_EFFORT' @{ CODEX_PARTNER_DEFAULT_EFFORT = ' ' }
        $run = Invoke-BridgeCase @{ Tier = 'sol'; ReasoningEffort = 'low' } $environment
        Assert-Equal (Read-BridgeResult $run).reasoning_effort 'low' 'explicit effort'
        $run = Invoke-BridgeCase @{} $environment
        Assert-Equal (Read-BridgeResult $run).reasoning_effort 'default' 'effort without a tier'
        Assert-True ($run.Report.arguments -cnotcontains '-c') 'Passed a reasoning override without a tier.'
    }

    Test-Case 'Invalid tier, effort, and timeout return structured errors' {
        Assert-InvalidBridge @{ Tier = 'unknown' } '-Tier'
        Assert-InvalidBridge @{ ReasoningEffort = 'unknown' } '-ReasoningEffort'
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
    Test-Case 'UTF-8 pipeline input and reply file priority' {
        $run = Invoke-BridgeCase -Pipeline $lines
        $json = Read-BridgeResult $run
        Assert-Equal $run.Report.stdin ([Convert]::ToBase64String($utf8.GetBytes($text))) 'raw stdin bytes'
        Assert-Equal $json.reply $text 'reply file text'
        Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Reply file was not removed.'
    }

    Test-Case 'UTF-8 prompt file preserves line breaks, quotes and trailing newline' {
        $promptFile = Join-Path $testRoot 'input [prompt].txt'
        $prompt = $text + [Environment]::NewLine
        [IO.File]::WriteAllText($promptFile, $prompt, $utf8)
        $run = Invoke-BridgeCase @{ PromptFile = $promptFile }
        Assert-Equal $run.Report.stdin ([Convert]::ToBase64String($utf8.GetBytes($prompt))) 'raw stdin bytes'
        Assert-Equal (Read-BridgeResult $run).reply $prompt 'reply text'
        Assert-InvalidBridge @{ PromptFile = $promptFile; Prompt = 'another prompt' } 'Supply only one'
    }

    Test-Case 'JSONL fallback uses only the last agent message' {
        $run = Invoke-BridgeCase @{ Prompt = $text } @{ BRIDGE_TEST_MODE = 'fallback' }
        Assert-Equal (Read-BridgeResult $run).reply $text 'JSONL fallback text'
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
        $run = Invoke-BridgeCase @{ AsJson = $false; Prompt = $text }
        Assert-Equal $run.ExitCode 0 'plain text success exit code'
        Assert-True ($run.Output.StartsWith('STATUS: ok') -and $run.Output.Contains("--- REPLY ---" + [Environment]::NewLine + $text)) 'Invalid text success envelope.'
        $run = Invoke-BridgeCase @{ AsJson = $false; Tier = 'invalid' }
        Assert-Equal $run.ExitCode 1 'plain text failure exit code'
        Assert-True ($run.Output.StartsWith('STATUS: error') -and $run.Output.Contains("--- ERROR ---" + [Environment]::NewLine + 'Use -Tier')) 'Invalid text error envelope.'
    }

    Test-Case 'Streams over 12 MB of JSONL and returns only the final reply' {
        $run = Invoke-BridgeCase @{ Prompt = 'volume reply' } @{ BRIDGE_TEST_MODE = 'volume' }
        Assert-Equal (Read-BridgeResult $run).reply 'volume reply' 'large-stream final reply'
        Assert-True ($run.Output.Length -lt 512) 'Large-stream output included mock tool logs.'
    }

    Test-Case 'Concurrent calls isolate prompts, replies, and temporary files' {
        $environment = @{ BRIDGE_TEST_MODE = 'parallel' }
        $first = Start-ScriptCase $bridge @{ Prompt = 'first reply'; AsJson = $true } $environment
        $second = Start-ScriptCase $bridge @{ Prompt = 'second reply'; AsJson = $true } $environment
        $runs = @((Complete-ScriptCase $first), (Complete-ScriptCase $second))
        Assert-Equal (Read-BridgeResult $runs[0]).reply 'first reply' 'first concurrent reply'
        Assert-Equal (Read-BridgeResult $runs[1]).reply 'second reply' 'second concurrent reply'
        Assert-True ($runs[0].Report.outputFile -ne $runs[1].Report.outputFile) 'Concurrent reply paths collided.'
        foreach ($run in $runs) {
            Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Concurrent reply file was not removed.'
        }
    }

    Test-Case 'Timeout kills the mock process tree and removes its output file' {
        $run = Invoke-BridgeCase @{ TimeoutSeconds = 3 } @{ BRIDGE_TEST_MODE = 'timeout' }
        $json = Read-BridgeResult $run 1
        Assert-True ($json.error.Contains('timed out after 3 second')) "Unexpected timeout error: $($json.error)"
        Assert-True ($null -ne $run.Report -and $run.Report.childPid -gt 0) 'Mock did not spawn its child before timeout.'
        Assert-True (!(Get-Process -Id $run.Report.pid -ErrorAction SilentlyContinue)) 'Mock process survived the timeout.'
        Assert-True (!(Get-Process -Id $run.Report.childPid -ErrorAction SilentlyContinue)) 'Mock descendant survived the timeout.'
        Assert-True (![IO.File]::Exists($run.Report.outputFile)) 'Timed-out reply file was not removed.'
        Assert-Equal (@(Get-ChildItem -LiteralPath $bridgeTemp -Force).Count) 0 'temporary file count'
    }
    Test-Case 'Install and update only the skill files and ownership marker' {
        $target = Join-Path $testRoot 'target [custom]'
        $installedSkill = Join-Path $target 'SKILL.md'
        $installedBridge = Join-Path $target 'scripts\codex-bridge.ps1'
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 "install exit code ($($run.Errors))"
        Assert-True ($run.Output.Contains('installed or updated')) 'Missing installation confirmation.'
        Assert-Equal (@(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count) 3 'installed file count'
        $marker = Join-Path $target $markerName
        Assert-True ([IO.File]::Exists($marker)) 'Missing ownership marker.'
        Assert-SameFile $installedSkill $skill
        Assert-SameFile $installedBridge $bridge
        Assert-Equal (@(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count) 3 'updated file count'
        [IO.File]::WriteAllText($installedSkill, 'older skill', $utf8)
        [IO.File]::WriteAllText($installedBridge, 'older bridge', $utf8)
        $run = Invoke-InstallerCase @{ TargetDir = $target }
        Assert-Equal $run.ExitCode 0 "update exit code ($($run.Errors))"
        Assert-SameFile $installedSkill $skill
        Assert-SameFile $installedBridge $bridge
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
        Assert-Equal (@(Get-ChildItem -LiteralPath $target -Recurse -Force -File).Count) 1 'remaining file count'
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 1 'repeated uninstall exit code'
        Assert-True ($run.Errors.Contains('ownership marker') -and [IO.File]::Exists($unrelated)) 'Repeated uninstall did not protect the remaining file.'
    }

    Test-Case 'Unmanaged installations require Force and unmanaged uninstall preserves files and directories' {
        $target = Join-Path $testRoot 'unmanaged target'
        $scripts = Join-Path $target 'scripts'
        [void][IO.Directory]::CreateDirectory($scripts)
        foreach ($relativePath in 'SKILL.md', 'scripts\codex-bridge.ps1') {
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
        [void][IO.Directory]::CreateDirectory($target)
        $backing = Join-Path $testRoot 'hard link backing.txt'
        $destination = Join-Path $target 'SKILL.md'
        [IO.File]::WriteAllText($backing, 'preserve backing file', $utf8)
        [void](New-Item -ItemType HardLink -Path $destination -Target $backing)
        Assert-Equal ([IO.File]::ReadAllText($destination)) 'preserve backing file' 'hard-linked fixture'
        $run = Invoke-InstallerCase @{ TargetDir = $target; Force = $true }
        Assert-Equal $run.ExitCode 0 "forced install exit code ($($run.Errors))"
        Assert-SameFile $destination $skill
        Assert-SameFile (Join-Path $target 'scripts\codex-bridge.ps1') $bridge
        Assert-True ([IO.File]::Exists((Join-Path $target $markerName))) 'Force did not create the ownership marker.'
        Assert-Equal ([IO.File]::ReadAllText($backing)) 'preserve backing file' 'hard-linked backing file content'
        $run = Invoke-InstallerCase @{ TargetDir = $target; Uninstall = $true }
        Assert-Equal $run.ExitCode 0 "uninstall exit code after adoption ($($run.Errors))"
        Assert-True (![IO.Directory]::Exists($target)) 'Empty managed installation directory remained.'
    }

    Test-Case 'Default installer target is relative to an isolated fake home' {
        $fakeHome = Join-Path $testRoot 'default home'
        [void][IO.Directory]::CreateDirectory($fakeHome)
        $target = Join-Path $fakeHome '.gemini\config\skills\codex-partner'
        $run = Invoke-InstallerCase @{} $fakeHome
        Assert-Equal $run.ExitCode 0 "default install exit code ($($run.Errors))"
        Assert-SameFile (Join-Path $target 'SKILL.md') $skill
        Assert-SameFile (Join-Path $target 'scripts\codex-bridge.ps1') $bridge
        $run = Invoke-InstallerCase @{ Uninstall = $true } $fakeHome
        Assert-Equal $run.ExitCode 0 "default uninstall exit code ($($run.Errors))"
        Assert-True (![IO.Directory]::Exists($target)) 'Default installation directory remained.'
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
