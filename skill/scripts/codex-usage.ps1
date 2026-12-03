#requires -Version 5.1
param(
    [string] $Period = 'today',
    # Parse inside the error handler so a malformed limit uses the same error format.
    [string] $Last = '0',
    [string] $Model,
    [string] $Project,
    [string] $ThreadId,
    [string] $UsageLogPath,
    [switch] $AsJson
)

$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
$invariant = [Globalization.CultureInfo]::InvariantCulture
$tokenFields = 'input_tokens', 'cached_input_tokens', 'cache_write_input_tokens', 'output_tokens', 'reasoning_output_tokens'
$counterFields = @('duration_ms') + $tokenFields
$threadCounterFields = @($tokenFields | ForEach-Object { "thread_total_$_" })
$timestampPattern = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})\z'
$jsonOptions = @{}
if ($PSVersionTable.PSVersion -ge [version]'7.5') { $jsonOptions.DateKind = 'String' }

function Test-UsageInteger($value) {
    ($value -is [int] -or $value -is [long]) -and $value -ge 0
}

function Measure-Usage($rows, [string] $TokenBasis = 'delta') {
    $summary = [ordered]@{ calls = 0; succeeded = 0; failed = 0; with_usage = 0 }
    foreach ($field in $counterFields) { $summary[$field] = [decimal]0 }
    foreach ($row in $rows) {
        $summary.calls++
        if ($row.status -eq 'ok') { $summary.succeeded++ } else { $summary.failed++ }
        if ($row.has_usage -eq $true) { $summary.with_usage++ }
        $summary.duration_ms += $row.duration_ms
        if ($row.usage_basis -ceq $TokenBasis) {
            foreach ($field in $tokenFields) { $summary[$field] += $row.$field }
        }
    }
    $summary.total_tokens = $summary.input_tokens + $summary.output_tokens
    $summary.cached_input_percent = 0
    $summary.reasoning_output_percent = 0
    if ($summary.input_tokens) {
        $summary.cached_input_percent = [Math]::Round(100 * $summary.cached_input_tokens / $summary.input_tokens, 1)
    }
    if ($summary.output_tokens) {
        $summary.reasoning_output_percent = [Math]::Round(100 * $summary.reasoning_output_tokens / $summary.output_tokens, 1)
    }
    $summary
}

function Group-Usage($rows, [string] $field) {
    $rows | Group-Object -Property $field | ForEach-Object {
        $group = [ordered]@{ $field = $_.Name }
        foreach ($entry in (Measure-Usage $_.Group).GetEnumerator()) { $group[$entry.Key] = $entry.Value }
        [pscustomobject]$group
    } | Sort-Object @{ Expression = 'total_tokens'; Descending = $true }, $field
}

function Format-UsageGroups($groups, [string] $field) {
    ($groups | ForEach-Object { '{0}: {1:N0} tokens / {2} calls' -f $_.$field, $_.total_tokens, $_.calls }) -join ' | '
}

try {
    if ($args.Count) { throw "Unknown argument: $($args[0])" }
    if ($Period -notin 'today', 'week', 'month', 'all') { throw 'Use -Period today, week, month, or all.' }
    $Period = $Period.ToLowerInvariant()
    $limit = 0
    if (![int]::TryParse($Last, [Globalization.NumberStyles]::Integer, $invariant, [ref]$limit) -or $limit -lt 0) {
        throw '-Last must be zero or a positive integer.'
    }
    if ($PSBoundParameters.ContainsKey('Last') -and !$PSBoundParameters.ContainsKey('Period')) { $Period = 'all' }

    if (!$PSBoundParameters.ContainsKey('UsageLogPath')) {
        $UsageLogPath = $env:CODEX_PARTNER_USAGE_LOG
        if ([string]::IsNullOrWhiteSpace($UsageLogPath) -or $UsageLogPath.Trim() -in 'off', 'none', 'false', '0') {
            $UsageLogPath = Join-Path $HOME '.gemini\codex-partner\usage.jsonl'
        }
    }
    if ([string]::IsNullOrWhiteSpace($UsageLogPath)) { throw '-UsageLogPath requires a non-empty filesystem file path.' }
    $provider = $drive = $null
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($UsageLogPath, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') { throw '-UsageLogPath must use the FileSystem provider.' }

    $today = [DateTime]::Today
    $firstDay = switch ($Period) {
        'today' { $today }
        'week'  { $today.AddDays(-6) }
        'month' { $today.AddDays(-29) }
    }
    $start = $end = $null
    $range = 'all dates'
    if ($null -ne $firstDay) {
        $start = [DateTimeOffset]$firstDay
        $end = [DateTimeOffset]$today.AddDays(1)
        $range = 'local {0:yyyy-MM-dd}' -f $firstDay
        if ($firstDay -ne $today) { $range += ' through {0:yyyy-MM-dd}' -f $today }
    }

    $file = $null
    try { $file = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { }
    $ledgerExists = $null -ne $file
    $matchedRows = [Collections.Generic.List[object]]::new()
    $skipped = 0
    $lineNumber = 0
    if ($ledgerExists) {
        try {
            $reader = [IO.StreamReader]::new($file, $utf8)
            try {
                while ($null -ne ($line = $reader.ReadLine())) {
                    $lineNumber++
                    try {
                        if (!$line.TrimStart().StartsWith('{')) { throw 'Expected a JSON object.' }
                        $row = ConvertFrom-Json -InputObject $line @jsonOptions
                        $timestamp = $row.timestamp
                        if ($timestamp -is [DateTime]) {
                            # Older PowerShell 7 versions deserialize ISO strings eagerly.
                            $document = [System.Text.Json.JsonDocument]::Parse($line, [System.Text.Json.JsonDocumentOptions]::new())
                            try { $timestamp = $document.RootElement.GetProperty('timestamp').GetString() }
                            finally { $document.Dispose() }
                        }
                        $instant = [DateTimeOffset]::MinValue
                        if ($timestamp -isnot [string] -or $timestamp -cnotmatch $timestampPattern -or
                            ![DateTimeOffset]::TryParse($timestamp, $invariant, [Globalization.DateTimeStyles]::None, [ref]$instant)) {
                            throw 'Invalid timestamp.'
                        }
                        if ($row.status -isnot [string] -or $row.status -cnotmatch '\A(ok|error)\z') { throw 'Invalid status.' }
                        $basis = 'delta'
                        if ($row.PSObject.Properties['usage_basis']) {
                            $basis = $row.usage_basis
                            if ($basis -isnot [string] -or $basis -cnotmatch '\A(delta|thread_cumulative)\z') { throw 'Invalid usage_basis.' }
                        }
                        $entry = [ordered]@{
                            time = $instant
                            line = $lineNumber
                            model = [string]$row.model
                            project = [string]$row.project
                            status = $row.status
                            has_usage = $row.has_usage
                            usage_basis = $basis
                            thread_id = [string]$row.thread_id
                        }
                        foreach ($field in $counterFields) {
                            if (!(Test-UsageInteger $row.$field)) { throw "Invalid $field." }
                            $entry[$field] = [long]$row.$field
                        }
                        foreach ($field in $threadCounterFields) {
                            if ($row.PSObject.Properties[$field] -and !(Test-UsageInteger $row.$field)) { throw "Invalid $field." }
                        }
                        if ($entry.cached_input_tokens -gt $entry.input_tokens -or $entry.reasoning_output_tokens -gt $entry.output_tokens) {
                            throw 'Token subset exceeds its total.'
                        }
                        $entry.unbaselined = $basis -ceq 'thread_cumulative' -and
                            ($entry.has_usage -eq $true -or $entry.input_tokens -gt 0 -or $entry.output_tokens -gt 0)
                    } catch {
                        $skipped++
                        continue
                    }
                    $ignoreCase = [StringComparison]::OrdinalIgnoreCase
                    if (($null -ne $start -and ($instant -lt $start -or $instant -ge $end)) -or
                        ($Model -and $entry.model.IndexOf($Model, $ignoreCase) -lt 0) -or
                        ($Project -and $entry.project.IndexOf($Project, $ignoreCase) -lt 0) -or
                        ($PSBoundParameters.ContainsKey('ThreadId') -and
                            ![string]::Equals($entry.thread_id, $ThreadId, [StringComparison]::Ordinal))) { continue }
                    $matchedRows.Add([pscustomobject]$entry)
                }
            } finally { $reader.Dispose() }
        } finally { $file.Dispose() }
    }

    $rows = $matchedRows.ToArray()
    if ($limit -gt 0) { $rows = @($rows | Sort-Object time, line -Descending | Select-Object -First $limit) }
    $summary = Measure-Usage $rows
    $unbaselined = Measure-Usage ($rows.Where({ $_.unbaselined })) -TokenBasis 'thread_cumulative'
    $projects = @(Group-Usage $rows 'project')
    $result = [ordered]@{
        period = $Period
        start_date = if ($null -ne $start) { $start.ToString('yyyy-MM-dd', $invariant) } else { $null }
        end_date = if ($null -ne $start) { $today.ToString('yyyy-MM-dd', $invariant) } else { $null }
        last = $limit
        ledger_exists = $ledgerExists
    }
    foreach ($entry in $summary.GetEnumerator()) { $result[$entry.Key] = $entry.Value }
    $result.unbaselined_calls = $unbaselined.calls
    foreach ($field in ($tokenFields + 'total_tokens')) { $result["unbaselined_$field"] = $unbaselined[$field] }
    $result.skipped_lines = $skipped
    $result.by_model = @(Group-Usage $rows 'model')
    $result.project_count = $projects.Count
    $result.by_project = @($projects | Select-Object -First 5)
    $result.recent = @(
        if ($limit -gt 0) {
            foreach ($row in $rows) {
                [ordered]@{
                    local_time = $row.time.ToLocalTime().ToString("yyyy-MM-dd'T'HH:mm:sszzz", $invariant)
                    model = $row.model
                    project = $row.project
                    thread_id = $row.thread_id
                    usage_basis = $row.usage_basis
                    unbaselined = $row.unbaselined
                    input_tokens = $row.input_tokens
                    output_tokens = $row.output_tokens
                    duration_ms = $row.duration_ms
                    status = $row.status
                }
            }
        }
    )

    if ($AsJson) {
        $outputText = ConvertTo-Json -InputObject $result -Depth 5 -Compress
    } else {
        $lines = @("Codex usage ($Period, $range)")
        if (!$ledgerExists) { $lines += 'Usage ledger not found.' }
        elseif (!$rows.Count) { $lines += 'No matching Codex runs.' }
        if ($summary.calls) {
            $lines += 'Calls: {0} ({1} ok, {2} error, {3} with usage) | Duration: {4:N0} ms' -f
                $summary.calls, $summary.succeeded, $summary.failed, $summary.with_usage, $summary.duration_ms
            $lines += 'Input: {0:N0} (cached {1:N0} / {2:F1}%) | Output: {3:N0} (reasoning {4:N0} / {5:F1}%) | Total: {6:N0}' -f
                $summary.input_tokens, $summary.cached_input_tokens, $summary.cached_input_percent,
                $summary.output_tokens, $summary.reasoning_output_tokens, $summary.reasoning_output_percent, $summary.total_tokens
            $lines += 'Models: ' + (Format-UsageGroups $result.by_model 'model')
            if ($result.project_count -gt 1) { $lines += 'Projects: ' + (Format-UsageGroups $result.by_project 'project') }
        }
        if ($unbaselined.calls) {
            $lines += 'Unbaselined cumulative (excluded from delta totals): {0} calls | {1:N0} tokens ({2:N0} in / {3:N0} out)' -f
                $unbaselined.calls, $unbaselined.total_tokens, $unbaselined.input_tokens, $unbaselined.output_tokens
        }
        if ($result.recent.Count) {
            $lines += "Recent ($($result.recent.Count))"
            foreach ($row in $result.recent) {
                $marker = if ($row.unbaselined) { ' [cumulative]' } else { '' }
                $lines += '{0} {1} {2} {3:N0} in / {4:N0} out {5:N0} ms {6}{7}' -f $row.local_time.Substring(0, 19).Replace('T', ' '),
                    $row.model, $row.project, $row.input_tokens, $row.output_tokens, $row.duration_ms, $row.status, $marker
            }
        }
        if ($skipped) { $lines += "Skipped invalid lines: $skipped" }
        $outputText = $lines -join [Environment]::NewLine
    }
} catch {
    [Console]::Error.WriteLine("Codex usage: $($_.Exception.Message)")
    exit 1
}

# Match the bridge's UTF-8 output when ConsoleHost writes to a redirected pipe.
if ($Host.Name -eq 'ConsoleHost' -and [Console]::IsOutputRedirected -and
    (!$MyInvocation.Line -or $MyInvocation.PipelinePosition -eq $MyInvocation.PipelineLength)) {
    $consoleLock = [string]::Intern('codex-bridge.console-encoding')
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
exit 0
