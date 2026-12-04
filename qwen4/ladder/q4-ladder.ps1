# Attended Qwen4 context ladder. Uses the deployed start/stop scripts unchanged.
# Source: qwen4/ladder/ in the repo. Running copy: C:\ModelServe\q4-ladder\
#   -Mode Monitor   watch only (add -Arm to really stop on a breach)
#   -Mode Rung      stop, start at -Ctx [-Split] [-OvTensor], idle, 2+2 smoke, stop
#   -Mode Long      as Rung, then one near-capacity prompt (-FillPct) with 3 needles; server always stopped at end
#   -Mode Restore   start the baseline: 32K, default split, 0.0.0.0, API key from User env
param(
    [ValidateSet('Monitor','Rung','Restore','Long')][string]$Mode = 'Monitor',
    [int]$Ctx = 32768, [string]$Split, [string]$OvTensor, [string]$Label = 'default',
    [int]$AbortMiB = 400, [int]$WarnMiB = 512, [int]$StaleSec = 10,
    [int]$Seconds = 15, [switch]$Arm, [string]$Smi = 'nvidia-smi.exe',
    # forwarded to start.ps1: Kv/KvV allowlist f16|bf16|q8_0|q4_0|q4_1, Ubatch 0=unset (1..65536)
    [string]$Kv, [string]$KvV, [int]$Ubatch = 0,
    # llama.cpp env args (LLAMA_ARG_*), -1/off = unset; removed first so nothing leaks in from the parent
    [ValidateRange(-1,2147483647)][int]$Ncmoe = -1, [ValidateRange(-1,2147483647)][int]$MoeCacheMib = -1,
    [switch]$NoKvOffload, [ValidateRange(50,99)][int]$FillPct = 95
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Net.Http
$q4 = 'C:\ModelServe\qwen4'
$out = 'C:\ModelServe\q4-ladder\results'
New-Item -ItemType Directory -Force -Path $out | Out-Null
$gpus = [ordered]@{ 'RTX 5070 Ti' = 'ti5070'; 'RTX 3080' = 'r3080' }   # matched by name, not index
$run = '{0}-{1}-{2}' -f (Get-Date -Format 'MMdd-HHmmss'), $Label, $Ctx
$csv = Join-Path $out "$run.csv"
$script:min = @{}; $script:warns = 0; $script:lastGood = Get-Date; $script:phase = 'init'

function Read-Gpu {
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Smi
        $psi.Arguments = '--query-gpu=name,memory.free --format=csv,noheader,nounits'
        $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $t = $p.StandardOutput.ReadToEndAsync()
        if (-not $p.WaitForExit(4000)) { $p.Kill(); return $null }
        if ($p.ExitCode -ne 0) { return $null }
        $r = @{}
        foreach ($line in ($t.Result -split "`n")) {
            $f = $line.Trim() -split ',\s*'
            if ($f.Count -ne 2 -or $f[1] -notmatch '^\d+$') { continue }
            foreach ($n in $gpus.Keys) { if ($f[0] -like "*$n") { $r[$gpus[$n]] = [int]$f[1] } }
        }
        if ($r.Count -ne 2) { return $null }
        return $r
    } catch { return $null }
}

# One sample. Returns $null when fine, otherwise the abort reason.
function Test-Sample {
    $s = Read-Gpu
    if (-not $s) {
        if (((Get-Date) - $script:lastGood).TotalSeconds -ge $StaleSec) { return 'NO-TELEMETRY' }
        return $null
    }
    $script:lastGood = Get-Date
    Add-Content -LiteralPath $csv -Value ('{0},{1},{2},{3}' -f (Get-Date -Format o), $script:phase, $s.ti5070, $s.r3080)
    foreach ($k in 'ti5070','r3080') {
        $key = "$($script:phase).$k"
        if (-not $script:min.ContainsKey($key) -or $s[$k] -lt $script:min[$key]) { $script:min[$key] = $s[$k] }
        if ($s[$k] -lt $AbortMiB) { return "LOW-VRAM $k=$($s[$k])" }
        if ($s[$k] -lt $WarnMiB) { $script:warns++ }
    }
    return $null
}

function Invoke-Stop {
    for ($i = 1; $i -le 3; $i++) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$q4\win\stop.ps1" *> (Join-Path $out "$run.stop.log")
        if ($LASTEXITCODE -eq 0) { return }
        Start-Sleep -Seconds 5
    }
    throw "HALT: stop.ps1 refused (exit $LASTEXITCODE). Resolve by hand; see $run.stop.log"
}

# start.ps1 runs as a separate process so sampling continues while the model loads.
function Start-Watched([string[]]$extra) {
    $a = @('-NoProfile','-ExecutionPolicy','Bypass','-File',"$q4\win\start.ps1") + $extra
    $p = Start-Process powershell.exe -ArgumentList $a -PassThru -WindowStyle Hidden `
         -RedirectStandardOutput (Join-Path $out "$run.start.log") -RedirectStandardError (Join-Path $out "$run.start.err")
    $null = $p.Handle
    $script:lastGood = Get-Date
    while (-not $p.HasExited) {
        $why = Test-Sample
        if ($why) { Invoke-Stop; $null = $p.WaitForExit(60000); return $why }
        Start-Sleep -Milliseconds 700
    }
    if ($p.ExitCode -ne 0) { return "START-FAILED exit $($p.ExitCode)" }
    return $null
}

function Watch-For([int]$sec) {
    $end = (Get-Date).AddSeconds($sec); $script:lastGood = Get-Date
    while ((Get-Date) -lt $end) { $why = Test-Sample; if ($why) { return $why }; Start-Sleep -Milliseconds 700 }
    return $null
}

function Invoke-Smoke {
    $c = New-Object System.Net.Http.HttpClient
    $c.Timeout = [TimeSpan]::FromSeconds(300)
    $body = '{"model":"qwen4-35b-a3b","messages":[{"role":"user","content":"What is 2 + 2? Answer with the number."}],"max_tokens":64,"temperature":0,"cache_prompt":false,"chat_template_kwargs":{"reasoning_effort":"off","enable_thinking":false}}'
    $content = New-Object System.Net.Http.StringContent($body, [Text.Encoding]::UTF8, 'application/json')
    $t = $c.PostAsync('http://127.0.0.1:8001/v1/chat/completions', $content)
    $script:lastGood = Get-Date
    while (-not $t.IsCompleted) { $why = Test-Sample; if ($why) { return @{ abort = $why } }; Start-Sleep -Milliseconds 300 }
    $why = Test-Sample
    if ($why) { return @{ abort = $why } }
    if ($t.IsFaulted -or -not $t.Result.IsSuccessStatusCode) { return @{ abort = 'SMOKE-HTTP-FAILED' } }
    $j = $t.Result.Content.ReadAsStringAsync().Result | ConvertFrom-Json
    return @{ answer = ([string]$j.choices[0].message.content).Trim(); timings = $j.timings }
}

# Generic POST returning the parsed JSON (raw text with -Raw); $null on failure. -Watch samples
# VRAM for the whole request (the long probe: up to 2 h) and sets $script:httpAbort to the
# reason when aborting, so the caller can tell an abort from a plain failure. A timed-out task
# is Canceled, not Faulted - both are failures here.
$script:httpAbort = $null
function Get-Http([string]$url, $body, [int]$timeoutSec, [switch]$Watch, [switch]$Raw) {
    $script:httpAbort = $null
    $c = New-Object System.Net.Http.HttpClient
    $c.Timeout = [TimeSpan]::FromSeconds($timeoutSec)
    $content = New-Object System.Net.Http.StringContent($body, [Text.Encoding]::UTF8, 'application/json')
    $t = $c.PostAsync($url, $content)
    while (-not $t.IsCompleted) {
        if ($Watch) { $script:httpAbort = Test-Sample; if ($script:httpAbort) { break } }
        Start-Sleep -Milliseconds 300
    }
    if ($script:httpAbort) { return $null }   # request abandoned; the run stops in the finally
    if ($t.IsFaulted -or $t.IsCanceled -or -not $t.Result.IsSuccessStatusCode) { return $null }
    $s = $t.Result.Content.ReadAsStringAsync().Result
    if ($Watch) { $script:httpAbort = Test-Sample; if ($script:httpAbort) { return $null } }
    if ($Raw) { return $s }
    try { return $s | ConvertFrom-Json } catch { return $s }
}

# Chat body as raw text; $content must already be a JSON-quoted string (ConvertTo-JsonText).
# The long prompt is MBs; ConvertTo-Json on it in PS 5.1 is slow and has a string length limit.
function New-ChatBody([string]$content, [int]$maxTok, [bool]$cache) {
    return '{"model":"qwen4-35b-a3b","messages":[{"role":"user","content":' + $content +
           '}],"max_tokens":' + $maxTok + ',"temperature":0,"cache_prompt":' + $(if ($cache) { 'true' } else { 'false' }) +
           ',"chat_template_kwargs":{"reasoning_effort":"off","enable_thinking":false}}'
}

# JSON string literal for our payloads, whose metacharacters are only \, " and newlines
# (filler alphabet is letters/digits/space/hyphen/period). Escape exactly those - NOT
# regex::Escape, which emits invalid '\ ' sequences, and NOT raw newlines, which the
# server's strict JSON parser rejects.
function ConvertTo-JsonText([string]$s) {
    $s = $s.Replace('\','\\').Replace('"','\"')
    return '"' + $s.Replace("`r`n",'\n').Replace("`r",'\n').Replace("`n",'\n').Replace("`t",'\t') + '"'
}

# Number of tokens a text maps to (b12973 /tokenize contract, verified in tools/server/
# server-context.cpp post_tokenize): POST {"content":...} (add_special=false default, so no
# BOS is counted), response {"tokens":[...]} - plain ints, no count fields. The full text is
# measured in ~200 KB chunks split on line boundaries (server max_length applies per request);
# the count is the commas inside the tokens array, so multi-MB bodies never go through
# ConvertFrom-Json (PS 5.1 size limit). -1 if any chunk fails; $script:httpAbort carries an abort.
function Get-Tokens([string]$text, [switch]$Watch) {
    $total = 0
    $at = 0
    while ($at -lt $text.Length) {
        $end = [Math]::Min($text.Length, $at + 200000)
        if ($end -lt $text.Length) {
            $nl = $text.IndexOf("`n", $end)             # always chunk on a line boundary
            if ($nl -lt 0) { return -1 }
            $end = $nl + 1
        }
        $r = Get-Http 'http://127.0.0.1:8001/tokenize' ('{"content":' + (ConvertTo-JsonText $text.Substring($at, $end - $at)) + '}') 30 -Watch:$Watch -Raw
        if (-not $r) { return -1 }
        $i0 = $r.IndexOf('[')
        $i1 = $r.IndexOf(']', $i0 + 1)
        if ($i0 -lt 0 -or $i1 -lt 0) { return -1 }
        $body = $r.Substring($i0 + 1, $i1 - $i0 - 1).Trim()
        if ($body -eq '') { $total += 0 } else { $total += $body.Length - $body.Replace(',', '').Length + 1 }
        $at = $end
    }
    return $total
}

# Build the synthetic near-capacity document: distinct numbered filler lines with a random
# per-run salt (no cache reuse), one needle line at ~10/50/90% depth, then a question asking
# to list the three code words. Calibrate via /tokenize so the full chat prompt lands near
# -FillPct% of $Ctx minus the output allowance (measured template overhead, scale loop).
# Returns an abort reason (VRAM breach while monitoring calibration) or $null; on success
# sets $script:long, which stays $null if /tokenize was unusable (-> CALIBRATE-FAILED).
$script:long = $null
function New-LongProbe([int]$ctx, [double]$target) {
    $salt = [guid]::NewGuid().ToString('N').Substring(0,8)
    $n1 = 'code-' + [guid]::NewGuid().ToString('N').Substring(0,6)
    $n2 = 'code-' + [guid]::NewGuid().ToString('N').Substring(0,6)
    $n3 = 'code-' + [guid]::NewGuid().ToString('N').Substring(0,6)
    $tpl = 'filler $S $N line with several plain words for context probing.'
    $tplTok = [double](Get-Tokens ($tpl.Replace('$S',$salt) + "`n" + $tpl.Replace('$S',$salt).Replace('$N','0001')) -Watch) / 2
    if ($script:httpAbort) { return $script:httpAbort }
    if ($tplTok -le 0) { $tplTok = 14 }
    $per = [Math]::Max(10, [Math]::Ceiling($tplTok * 1.25))
    $n = [Math]::Max(30, [int][Math]::Ceiling($target / $per) + 6)
    $q = 'Question: list the three code words that appeared above, one per line, exactly as written.'
    $ov = 0
    $cTok = -1
    for ($pass = 0; $pass -lt 3; $pass++) {
        $w = Test-Sample                       # real sample between passes, not a reset
        if ($w) { return $w }
        $sb = New-Object System.Text.StringBuilder ([int]($n * $per * 5) + 1024)   # capacity avoids O(n^2) regrowth
        for ($i = 1; $i -le $n; $i++) {
            if ($i -eq [int]($n * 0.10)) { $null = $sb.Append("IMPORTANT CODE WORD ONE: $n1`n") }
            if ($i -eq [int]($n * 0.50)) { $null = $sb.Append("IMPORTANT CODE WORD TWO: $n2`n") }
            if ($i -eq [int]($n * 0.90)) { $null = $sb.Append("IMPORTANT CODE WORD THREE: $n3`n") }
            $null = $sb.Append(($tpl.Replace('$S',$salt).Replace('$N',$i) + "`n"))
        }
        $content = $sb.ToString() + $q
        $cTok = Get-Tokens $content -Watch
        if ($script:httpAbort) { return $script:httpAbort }
        if ($cTok -le 0) { $ov = 40; break }   # /tokenize failed: assume typical template overhead
        $qTok = Get-Tokens ($q + "`n") -Watch  # the templated request has only the question on the completion side
        if ($script:httpAbort) { return $script:httpAbort }
        $ov = $(if ($qTok -gt 0) { $qTok } else { 30 }) + 20   # +20: BOS + chat markers around the prompt
        $total = $cTok + $ov
        $err = ($target - $total) / [Math]::Max(1, $tplTok)   # lines to add (positive) or drop (negative)
        if ([Math]::Abs($total - $target) -le 0.01 * $target) { break }
        $n = [Math]::Max(10, $n + [int]$err + 1)
    }
    if ($cTok -le 0) { return $null }   # /tokenize unusable -> $script:long stays $null
    $script:long = [ordered]@{ salt = $salt; n1 = $n1; n2 = $n2; n3 = $n3; lines = $n; calibrated = [int]($cTok + $ov); chars = $content.Length; raw = $content }
    return $null
}

# One near-capacity chat, VRAM-sampled for the whole request (2 h client timeout). Returns an
# abort/fail reason or $null; the run's finally block stops the server on every path.
function Invoke-LongProbe([bool]$truncate) {
    $r = Get-Http 'http://127.0.0.1:8001/v1/chat/completions' (New-ChatBody $script:long.jsonContent 200 $false) 7200 -Watch
    if (-not $r) { if ($script:httpAbort) { return $script:httpAbort }; return 'LONG-HTTP-FAILED' }
    $w = Test-Sample
    if ($w) { return $w }
    if ($truncate) {
        if (Test-Path -LiteralPath "$q4\logs\server.err.log") {
            $tr = @(Select-String -LiteralPath "$q4\logs\server.err.log" -Pattern 'other slot|context.*full' | Select-Object -Last 1)
            if ($tr) { return ('LONG-TRUNCATED-AT-START ' + $tr[0].Line.Trim()) }
        }
        return 'LONG-TRUNCATED-AT-START'
    }
    $script:long.answer = ([string]$r.choices[0].message.content).Trim()
    $script:long.finish = [string]$r.choices[0].finish_reason
    $script:long.promptN = $r.timings.prompt_n
    $script:long.cacheN = $r.timings.cache_n
    $script:long.promptTps = $r.timings.prompt_per_second
    $script:long.decodeTps = $r.timings.predicted_per_second
    $found = 0
    foreach ($k in 'n1','n2','n3') { if ($script:long.answer -like ('*' + $script:long[$k] + '*')) { $found++ } }
    $script:long.found = $found
    $errLog = "$q4\logs\server.err.log"
    if (Test-Path -LiteralPath $errLog) {
        $m = Select-String -LiteralPath $errLog -Pattern 'graph splits' | Select-Object -Last 1
        if ($m) { $script:long.graphSplits = $m.Line.Trim() }
    }
    return $null
}

if ($Mode -eq 'Monitor') {
    $script:phase = 'monitor'
    $why = Watch-For $Seconds
    "monitor: result=$(if ($why) { $why } else { 'OK' }) warns=$($script:warns) min5070Ti=$($script:min['monitor.ti5070']) min3080=$($script:min['monitor.r3080'])"
    if ($why -and $Arm) { Invoke-Stop; 'armed: stop.ps1 succeeded' } elseif ($why) { 'not armed: would stop' }
    if ($why) { exit 3 }
    exit 0
}

if ($Mode -eq 'Restore') {
    Remove-Item Env:LLAMA_ARG_FIT, Env:LLAMA_ARG_LOG_VERBOSITY -ErrorAction SilentlyContinue
    Remove-Item Env:LLAMA_ARG_N_CPU_MOE, Env:LLAMA_ARG_MOE_CACHE_MIB, Env:LLAMA_ARG_KV_OFFLOAD -ErrorAction SilentlyContinue
    $env:QWEN4_API_KEY = [Environment]::GetEnvironmentVariable('LLAMA_API_KEY','User')
    if (-not $env:QWEN4_API_KEY) { throw 'no API key in User environment' }
    $script:phase = 'restore'
    $why = Start-Watched @('-Bind','0.0.0.0')
    if ($why) { "restore: FAILED $why"; exit 1 }
    $c = New-Object System.Net.Http.HttpClient
    $anon = [int]$c.GetAsync('http://127.0.0.1:8001/v1/models').Result.StatusCode
    $c.DefaultRequestHeaders.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $env:QWEN4_API_KEY)
    $auth = [int]$c.GetAsync('http://127.0.0.1:8001/v1/models').Result.StatusCode
    Remove-Item Env:QWEN4_API_KEY
    "restore: unauthenticated=$anon authenticated=$auth"
    if ($anon -ne 401 -or $auth -ne 200) { exit 1 }
    exit 0
}

# ---- Rung / Long ------------------------------------------------------------
Remove-Item Env:QWEN4_API_KEY -ErrorAction SilentlyContinue
$env:LLAMA_ARG_FIT = 'off'
$env:LLAMA_ARG_LOG_VERBOSITY = '4'
Remove-Item Env:LLAMA_ARG_N_CPU_MOE, Env:LLAMA_ARG_MOE_CACHE_MIB, Env:LLAMA_ARG_KV_OFFLOAD -ErrorAction SilentlyContinue
if ($Ncmoe -ge 0) { $env:LLAMA_ARG_N_CPU_MOE = "$Ncmoe" }
if ($MoeCacheMib -ge 0) { $env:LLAMA_ARG_MOE_CACHE_MIB = "$MoeCacheMib" }
if ($NoKvOffload) { $env:LLAMA_ARG_KV_OFFLOAD = '0' }
if ($Mode -eq 'Long') {
    # max_tokens plus margin comes off the fill target; refuse settings that could not pass 85%
    $target = [Math]::Floor($Ctx * $FillPct / 100) - 2600
    if ($target -lt 0.87 * $Ctx) { "refusing: FillPct/Ctx too small for a Long run (target=$target ctx=$Ctx)"; exit 2 }
}
$since = Get-Date; $smoke = $null; $slot = $null; $loadSec = $null; $why = $null
try {
    Invoke-Stop
    Start-Sleep -Seconds 5
    $script:phase = 'before'; $why = Watch-For 5
    if (-not $why) {
        $startArgs = @('-Ctx',"$Ctx",'-Bind','loopback')
        if ($Split) { $startArgs += @('-Split',$Split) }
        if ($OvTensor) { $startArgs += @('-OvTensor',$OvTensor) }
        if ($Kv) { $startArgs += @('-Kv',$Kv) }
        if ($KvV) { $startArgs += @('-KvV',$KvV) }
        if ($Ubatch -gt 0) { $startArgs += @('-Ubatch',"$Ubatch") }
        $script:phase = 'load'; $t0 = Get-Date
        $why = Start-Watched $startArgs
        $loadSec = [int]((Get-Date) - $t0).TotalSeconds
    }
    if (-not $why) {
        $m = Select-String -LiteralPath "$q4\logs\server.err.log" -Pattern 'n_ctx_slot = (\d+)' | Select-Object -First 1
        if ($m) { $slot = [int]$m.Matches[0].Groups[1].Value }
        if ($slot -ne $Ctx) { $why = "CTX-MISMATCH n_ctx_slot=$slot" }
    }
    if (-not $why) { $script:phase = 'idle'; $why = Watch-For 20 }
    if (-not $why) {
        $script:phase = 'smoke'; $smoke = Invoke-Smoke
        if ($smoke.abort) { $why = $smoke.abort } elseif ($smoke.answer -notmatch '\b4\b') { $why = 'SMOKE-WRONG-ANSWER' }
    }
    if (-not $why -and $Mode -eq 'Long') {
        # calibration uses /tokenize on the idle server, monitored like every other request
        $script:phase = 'calibrate'
        if ($target -gt 0) {
            $ab = New-LongProbe $Ctx $target
            if ($ab) { $why = $ab }   # VRAM breach during calibration
            elseif (-not $script:long) { $why = 'CALIBRATE-FAILED (no usable /tokenize measurement)' }
            else { $script:long.jsonContent = ConvertTo-JsonText $script:long.raw }
        }
    }
    if (-not $why -and $Mode -eq 'Long') {
        $script:phase = 'long'
        $n = $script:long.calibrated; $pct = 100 * $n / $Ctx
        # the prompt starts out of the slot window only in a deliberate truncation probe
        if ($pct -gt 100) { $why = Invoke-LongProbe $true }
        else {
            $why = Invoke-LongProbe $false
            if (-not $why) {
                if ($script:long.finish -eq 'length') { $why = 'LONG-OUTPUT-TRUNCATED' }
                elseif ($script:long.found -lt 3) { $why = "NEEDLES-FOUND=$($script:long.found)/3" }
                elseif ($script:long.promptN -le 0) { $why = 'LONG-NO-PROMPT-N' }
                elseif ([Math]::Abs($script:long.promptN + [int]$script:long.cacheN - $n) -gt 0.02 * $n) { $why = "PROMPT-N-OFF calibrated=$n prompt_n=$($script:long.promptN) cache_n=$($script:long.cacheN)" }
                elseif ($script:long.promptN + [int]$script:long.cacheN -lt 0.85 * $Ctx) { $why = "PROMPT-N-LOW prompt_n=$($script:long.promptN) cache_n=$($script:long.cacheN) ctx=$Ctx" }
            }
        }
    }
} catch {
    $why = 'LADDER-EXCEPTION: ' + $_.Exception.Message   # FAIL row still recorded, server stopped below
} finally {
    # The FINAL stop must never lose this run's row. Invoke-Stop throws on a repeated
    # refusal; capturing it here (rather than letting it escape the finally) keeps the
    # result/metrics recordable and reports the stop failure honestly as stopError.
    $script:stopErr = $null
    try { Invoke-Stop } catch { $script:stopErr = $_.Exception.Message }   # Rung and Long always end with the server stopped
}
$stopLogFile = Join-Path $out "$run.stop.log"
try {
    if (Test-Path -LiteralPath "$q4\logs\server.err.log") { Copy-Item "$q4\logs\server.err.log" (Join-Path $out "$run.server.err.log") }
} catch { }   # a failed log copy must NOT prevent writing the summary row
$events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = $since; ProviderName = 'nvlddmkm','Display' } -ErrorAction SilentlyContinue)
$row = [ordered]@{
    run = $run; layout = $Label; ctx = $Ctx; split = "$Split"; ot = "$OvTensor"
    kv = "$Kv"; kvv = "$KvV"; ubatch = $Ubatch; ncmoe = $Ncmoe; moeCacheMib = $MoeCacheMib; noKvOffload = [bool]$NoKvOffload
    result = $(if ($why) { $why } else { 'PASS' }); loadSec = $loadSec; slot = $slot; warns = $script:warns
    gpuEvents = $events.Count; answer = "$($smoke.answer)"
    promptTps = $smoke.timings.prompt_per_second; decodeTps = $smoke.timings.predicted_per_second
    stopError = "$($script:stopErr)"
}
if ($Mode -eq 'Long') {
    $row.fillPct = $FillPct; $row.calibrated = $script:long.calibrated; $row.lines = $script:long.lines
    $row.needle = ($script:long.n1, $script:long.n2, $script:long.n3 -join ' ')
    if ($null -ne $script:long.promptN) {
        $row.promptN = $script:long.promptN; $row.cacheN = $script:long.cacheN
        $row.fillPctReal = [Math]::Round(100 * ($script:long.promptN + [int]$script:long.cacheN) / $Ctx, 1)
        $row.longPromptTps = $script:long.promptTps; $row.longDecodeTps = $script:long.decodeTps
        $row.needlesFound = $script:long.found; $row.finish = $script:long.finish
    }
    if ($script:long.graphSplits) { $row.graphSplits = $script:long.graphSplits }
}
foreach ($ph in 'before','load','idle','smoke','calibrate','long') { foreach ($k in 'ti5070','r3080') { $row["${ph}_$k"] = $script:min["$ph.$k"] } }
if ($script:stopErr) { $why = "STOP-FAILED (run result: $($row.result))"; $row.result = $why }   # never a clean PASS
$json = $row | ConvertTo-Json -Compress
Add-Content -LiteralPath (Join-Path $out 'summary.jsonl') -Value $json
$json
if ($script:stopErr) { Write-Host ("HALT: {0} - see {1}" -f $script:stopErr, $stopLogFile); exit 1 }
if ($why) { exit 1 }
exit 0
