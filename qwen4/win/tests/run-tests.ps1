<#
  qwen4/win/tests/run-tests.ps1  -  behavioural tests for the isolated Qwen4 scripts.

  These exercise the ISOLATION PARSE/GATE behaviour without a GPU and without ever
  launching the REAL server. OS-touching gates run through the documented test seams
  in config.ps1 (QWEN4_TEST_FAKE_LLAMA / QWEN4_TEST_GPU_FREE / QWEN4_TEST_PORT_OWNERS /
  QWEN4_TEST_MODELS_JSON / QWEN4_TEST_SKIP_ASSETS / QWEN4_TEST_CIM_FAIL, all inert
  unless QWEN4_TESTS_RUNNING=1). The lifecycle tests (T26-T31, T39) DO run real native
  processes - but only a compiled TEST FIXTURE (native-fixture.cs), never llama-server.

  EXECUTABLE SCRATCH CONSTRAINT (operator authorization, 2026-12-04): only C:\ModelServe
  is exempt from Norton scans on this box; executable fixtures under Windows TEMP risk
  quarantine. ALL fixture roots (they contain compiled .exe files) therefore live under
  C:\ModelServe\qwen4-test-scratch\<unique> - outside the live C:\ModelServe\qwen4 and
  production win. The suite verifies the base is not a reparse point, creates only its
  own unique child, and cleans ONLY that child. If quarantine/AV interference is
  observed, STOP and report - never work around protection. Model downloads untouched.

      powershell -NoProfile -ExecutionPolicy Bypass -File qwen4\win\tests\run-tests.ps1

  Nothing is written outside the fixture root; production (C:\ModelServe\win, models,
  qwen4\models, ...) is never referenced or modified. Requires Windows PowerShell 5.1
  for the native lifecycle tests (pure/refusal tests also run on PowerShell 7+).
#>
$ErrorActionPreference = 'Stop'
$win  = Split-Path -Parent $PSScriptRoot          # qwen4/win
$fail = 0; $pass = 0; $skip = 0

function Note($m) { Write-Host $m }
function Ok($n)   { $script:pass++; Write-Host ("PASS  {0}" -f $n) -ForegroundColor Green }
function Ko($n, $d) { $script:fail++; Write-Host ("FAIL  {0}: {1}" -f $n, $d) -ForegroundColor Red }
function Sk($n, $d) { $script:skip++; Write-Host ("SKIP  {0}: {1}" -f $n, $d) -ForegroundColor DarkYellow }

# Run a script as a child, capturing stdout+stderr and the exit code.
# EAP lowered for the call: native stderr through 2>&1 under 'Stop' is a terminating
# NativeCommandError on PS 5.1 (the exact trap config.ps1/Get-Q4Native documents) - a
# child refusing with a stderr usage line must be DATA for the test, not a harness crash.
function Run2 {
    param([string]$Script, [string[]]$ScriptArgs)
    $self = Get-Q4SelfShell
    $a = @('-NoProfile', '-NonInteractive')
    if ($env:OS -eq 'Windows_NT') { $a += @('-ExecutionPolicy', 'Bypass') }
    $prev = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $out = & $self ($a + @('-File', $Script)) @ScriptArgs 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    $txt = @($out | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } }) -join "`n"
    return [pscustomobject]@{ Code = $code; Text = $txt }
}

# ---- fixture root (Norton-exempt scratch namespace on Windows; see header) -----
$isWin = ($env:OS -eq 'Windows_NT')
if ($isWin) {
    $scratchBase = 'C:\ModelServe\qwen4-test-scratch'
    if (Test-Path -LiteralPath $scratchBase) {
        $bi = Get-Item -LiteralPath $scratchBase -Force
        if ($bi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { Ko 'fixture' 'scratch base is a reparse point - refusing'; exit 1 }
        if (-not $bi.PSIsContainer) { Ko 'fixture' 'scratch base exists but is not a directory - refusing (possible user work)'; exit 1 }
    } else { New-Item -ItemType Directory -Path $scratchBase | Out-Null }
    $root = Join-Path $scratchBase ('run-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
} else {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('q4tests-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
}
New-Item -ItemType Directory -Force -Path (Join-Path $root 'llama'), (Join-Path $root 'models'),
         (Join-Path $root 'logs'), (Join-Path $root 'dl') | Out-Null
# Compiler/temp placement: EVERY PowerShell process running compilers/tests (harness and
# all children, which inherit) uses TEMP/TMP under the Norton-exempt scratch namespace -
# never Windows TEMP outside C:\ModelServe. Compiled executables only ever land under the
# fixture root (also exempt). See T32.
if ($isWin) {
    $tmpDir = Join-Path $root 'tmp'
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $env:TEMP = $tmpDir; $env:TMP = $tmpDir
}
$env:QWEN4_TESTS_RUNNING = '1'
$env:QWEN4_ROOT = $root

$m1 = Join-Path (Join-Path $root 'models') 'shard-00001.gguf'
$m2 = Join-Path (Join-Path $root 'models') 'shard-00002.gguf'
function Make-Shards {
    Set-Content -LiteralPath $m1 -Value ('a' * 128) -NoNewline -Encoding ASCII
    Set-Content -LiteralPath $m2 -Value ('b' * 64)  -NoNewline -Encoding ASCII
}
Make-Shards
function Shard-Json {
    $h1 = (Get-FileHash -LiteralPath $m1 -Algorithm SHA256).Hash.ToLower()
    $h2 = (Get-FileHash -LiteralPath $m2 -Algorithm SHA256).Hash.ToLower()
    return ('[{{"file":"shard-00001.gguf","size":{0},"sha256":"{1}"}},{{"file":"shard-00002.gguf","size":{2},"sha256":"{3}"}}]' -f `
        (Get-Item $m1).Length, $h1, (Get-Item $m2).Length, $h2)
}
$env:QWEN4_TEST_MODELS_JSON = Shard-Json
$env:QWEN4_TEST_GPU_FREE = '800;700'          # healthy by default; per-test overrides

# config + lifecycle in the harness's own scope, for pure-function tests and helpers
. (Join-Path $win 'config.ps1')
Initialize-Q4Deployment
. (Join-Path $win 'lifecycle.ps1')
if ($isWin -and $script:Q4Root -notlike '*qwen4-test-scratch*') { Ko 'fixture' "fixture root not in the exempt scratch namespace: $($script:Q4Root)"; exit 1 }
if (-not $isWin -and $script:Q4Root -notlike '*q4tests-*') { Ko 'fixture' "QWEN4_ROOT not honoured: $($script:Q4Root)"; exit 1 }

# schema-valid state builder (v1 sentinel schema requires the full key set)
function New-TestState {
    param([hashtable]$Over = @{})
    $s = @{ run_token = (New-Q4RunToken); owner_pid = [int]$PID; owner_ticks = (Get-Q4SelfTicks);
            serve_pid = 0; serve_ticks = [long]0; server_pid = 0; server_ticks = [long]0; port = 8001 }
    foreach ($k in $Over.Keys) { $s[$k] = $Over[$k] }
    return $s
}

# ---------------------------------------------------------------------------
# T1: path isolation
$paths = @($script:Q4Bin, $script:Q4Models, $script:Q4Logs, $script:Q4Dl, $script:Q4PidFile,
           $script:Q4State, $script:Q4Verified, $script:Q4Exe)
$notunder = @($paths | Where-Object { ("" + $_).Replace('\','/') -notlike ($root.Replace('\','/') + '*') })
if ($notunder.Count) { Ko 'T1-under-root' ($notunder -join ' ') } else { Ok 'T1-under-root: every path is inside the fixture root' }
if ($script:Q4Port -eq 8001 -and $script:Q4ApiVar -eq 'QWEN4_API_KEY' -and
    $script:Q4MutexName -eq 'Global\ModelServe-Qwen4-start' -and [int]$script:Q4ExpectedGpus -eq 2) {
    Ok 'T1b-identity constants (8001 / QWEN4_API_KEY / own mutex / 2 GPUs)'
} else { Ko 'T1b-identity' ("port=$($script:Q4Port) key=$($script:Q4ApiVar) mutex=$($script:Q4MutexName)") }

# T1c: production root refused (canonical, even with .. decoration); argv never printed
foreach ($rv in @('C:\ModelServe', 'C:\ModelServe\..\ModelServe', 'C:\ModelServe\win', 'C:\ModelServe\models\qwen4', 'C:\ModelServe\cache\sub')) {
    $env:QWEN4_ROOT = $rv
    $r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
    $env:QWEN4_ROOT = $root
    if ($r.Code -eq 2 -and $r.Text -match 'refusing') { Ok ("T1c-production root refused: {0}" -f $rv) }
    else { Ko ("T1c-" + $rv) ("exit=$($r.Code)") }
}
# T1d: seams refused OUTSIDE tests (root cleared -> default; seam guard must fire)
$prev = $env:QWEN4_TESTS_RUNNING; $env:QWEN4_TESTS_RUNNING = ''
$keepRoot = $env:QWEN4_ROOT; $env:QWEN4_ROOT = ''
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
$env:QWEN4_TESTS_RUNNING = $prev; $env:QWEN4_ROOT = $keepRoot
if ($r.Code -eq 2 -and $r.Text -match 'test seams') { Ok 'T1d-test seams refused outside tests' } else { Ko 'T1d-seam-guard' ("exit=$($r.Code) " + ($r.Text -split "`n")[0]) }
# T1e: QWEN4_ROOT override refused OUTSIDE tests (real boots cannot relocate the root)
$env:QWEN4_TESTS_RUNNING = ''
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
$env:QWEN4_TESTS_RUNNING = $prev
if ($r.Code -eq 2 -and $r.Text -match 'honored only') { Ok 'T1e-QWEN4_ROOT honored only under tests' } else { Ko 'T1e-root-guard' ("exit=$($r.Code) " + ($r.Text -split "`n")[0]) }
# T1f: junction / symlink reparse component detected (skip if we cannot create one)
$lnk = Join-Path $root 'junc'
$made = $false
try {
    if ($env:OS -eq 'Windows_NT') {
        # EAP lowered for the cmd call: 5.1 turns redirected native stderr into a
        # terminating error under Stop (cmd's UNC-cwd banner alone would abort this test).
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $null = & $env:ComSpec /c ('mklink /J "{0}" "{1}"' -f $lnk, $script:Q4Models) 2>$null
        } finally { $ErrorActionPreference = $prevEap }
    } else {
        New-Item -ItemType SymbolicLink -Path $lnk -Target $script:Q4Models -ErrorAction Stop | Out-Null
    }
    if (Test-Path -LiteralPath $lnk) { $made = $true }
} catch { }
if ($made) {
    $off = @(Get-Q4ReparseOffenders -Paths @((Join-Path $lnk 'shard-00001.gguf'), $script:Q4Models))
    if ($off.Count -ge 1 -and (@($off | Where-Object { $_ -ilike "*junc*" }).Count)) { Ok 'T1f-junction component detected in child path' }
    else { Ko 'T1f-junction' ("offenders=[$($off -join ' ')]") }
    try { [System.IO.Directory]::Delete($lnk) } catch { }   # the link itself, no recursion (PS 5.1 junction-removal trap)
} else { Sk 'T1f-junction' 'could not create a junction/symlink here' }
# T1g: plain fixture tree passes the reparse assert
$off = @(Get-Q4ReparseOffenders -Paths @($script:Q4Models, $script:Q4Logs))
if (-not $off.Count) { Ok 'T1g-clean tree passes reparse assert' } else { Ko 'T1g-false-positive' ($off -join ' ') }

# ---------------------------------------------------------------------------
# T2: pure flag matcher (the probe's parsing core, unit-tested without a binary)
$help = "options:`n  -c, --ctx-size N        set context`n  --moe-cache-mib N, --foo`n  --mmap-x something`n"
$cases = @(
    @{ flag = '--ctx-size'; want = $true  },
    @{ flag = '--moe-cache-mib'; want = $true },
    @{ flag = '--mmap'; want = $false },
    @{ flag = '--list-devices'; want = $false }
)
$t2ok = $true
foreach ($c in $cases) {
    $got = Test-Q4HelpHasFlag -HelpText $help -Flag $c.flag
    if ($got -ne $c.want) { $t2ok = $false; Note ("  mismatch: {0} got={1} want={2}" -f $c.flag, $got, $c.want) }
}
if ($t2ok) { Ok 'T2-flag matcher (substring traps excluded)' } else { Ko 'T2-flag' 'see lines above' }

# ---------------------------------------------------------------------------
# T3: serve -DryRun record line and argv guarantees (the config contract)
function Stamp-Shards {
    $es = @()
    foreach ($f in @($m1, $m2)) {
        $it = Get-Item -LiteralPath $f
        $n = [System.IO.Path]::GetFileName($f)
        $h = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash.ToLower()
        $es += @{ file = $n; size = $it.Length; mtime_ticks = $it.LastWriteTimeUtc.Ticks; sha256 = $h }
    }
    Write-Q4VerifiedStamp $es
}
function Clear-Stamp { Remove-Item -LiteralPath $script:Q4Verified -Force -ErrorAction SilentlyContinue }
Stamp-Shards
$env:QWEN4_TEST_MODELS_JSON = Shard-Json
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
$need = @('CTX=32768', 'NP=1', 'SPEC=off', 'DISK=off', 'PORT=8001', 'BIND=127.0.0.1', 'ALIAS=qwen4-35b-a3b',
          '-np 1', '--load-mode mmap', '--spec-type none', '--host 127.0.0.1', '--port 8001', '--jinja', '--alias')
$miss = @($need | Where-Object { $r.Text -notlike ('*' + $_ + '*') })
$forb = @('--cache-disk', '--cache-dir', '--api-key', '-ctkd', 'ngram', '--no-mmap', '--mlock',
          '--spec-draft', '-bs')
$hit  = @($forb | Where-Object { $r.Text -like ('*' + $_ + '*') })
if ($r.Code -eq 0 -and -not $miss.Count -and -not $hit.Count) { Ok 'T3-dryrun record+argv contract' }
else { Ko 'T3-dryrun' ("exit=$($r.Code) missing=[$($miss -join ' ')] forbidden=[$($hit -join ' ')]") }
# T3b: default stays MTP-explicitly-off: exactly --spec-type none, no draft flags, no -bs
if ($r.Text -match '--spec-type none' -and $r.Text -notmatch '--spec-type\s+(?!none)' -and
    $r.Text -notmatch '--spec-draft| -bs(\s|$)') { Ok 'T3b-default MTP explicitly off (no draft passthrough, no -bs)' }
else { Ko 'T3b-spec' 'non-none spec surface in the default dry-run' }
# T3c: -SpecType draft-mtp (b12973 track): flag pair present in the exact position, record
# shows SPEC, nothing else spec-related leaks in; n-max defaults to 2.
$cmdT3 = { param($t) ([regex]::Match($t, '(?m)^cmd: (.*)$')).Groups[1].Value }
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-SpecType', 'draft-mtp')
$cmdM = & $cmdT3 $r.Text
if ($r.Code -eq 0 -and $cmdM -like '*--spec-type draft-mtp --spec-draft-n-max 2 --host *' -and
    $cmdM -notmatch '--spec-draft-(model|hf|p-min)| -bs' -and $r.Text -match 'SPEC=draft-mtp:n2' -and $r.Text -match 'DISK=off') {
    Ok 'T3c-draft-mtp: --spec-type draft-mtp + --spec-draft-n-max 2 in argv, record SPEC=draft-mtp:n2'
} else { Ko 'T3c-draft-mtp' ("exit=$($r.Code) cmd=[$cmdM]") }
# T3d: -SpecNMax override + -BackendSampling (-bs right after the n-max pair)
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-SpecType', 'draft-mtp', '-SpecNMax', '5', '-BackendSampling')
$cmdM2 = & $cmdT3 $r.Text
if ($r.Code -eq 0 -and $cmdM2 -like '*--spec-draft-n-max 5 -bs --host *' -and $r.Text -match 'SPEC=draft-mtp:n5\+bs') {
    Ok 'T3d-draft-mtp n-max 5 + -bs forwarded, record shows +bs suffix'
} else { Ko 'T3d-draft-nmax-bs' ("exit=$($r.Code) cmd=[$cmdM2]") }
# T3e: values outside the sets die before anything is assembled (no cmd line, no record)
$specBad = @( @('-SpecType','mtp'), @('-SpecType','draft-mtp --spec-draft-hf x'), @('-SpecNMax','9'), @('-SpecNMax','0') )
foreach ($c in $specBad) {
    $r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs (@('-DryRun') + $c)
    if ($r.Code -ne 0 -and $r.Text -notmatch 'cmd: ') { Ok ("T3e-refused spec value: {0} {1}" -f $c[0], $c[1]) }
    else { Ko ("T3e-" + $c[0] + $c[1]) ("exit=$($r.Code)") }
}
# T3f: draft-mtp FORCES the qdc disk cache off (untested restore): flags gone, record off,
# loud message. Then -NoCacheDisk+none still identical (T37 covers the none track).
$prevBinT3 = $env:QWEN4_BIN; $env:QWEN4_BIN = 'qdc'
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-SpecType', 'draft-mtp')
$cmdM3 = & $cmdT3 $r.Text
if ($r.Code -eq 0 -and $cmdM3 -notmatch '--cache-disk' -and $r.Text -match 'DISK=off' -and
    $r.Text -match 'FORCED OFF' -and $cmdM3 -like '*--spec-type draft-mtp --spec-draft-n-max 2 *') {
    Ok 'T3f-draft-mtp forces disk cache OFF on qdc (message + no cache-disk flags)'
} else { Ko 'T3f-mtp-cachedisk' ("exit=$($r.Code) cmd=[$cmdM3] msg=$($r.Text -match 'FORCED OFF')") }
$env:QWEN4_BIN = $prevBinT3

# ---------------------------------------------------------------------------
# T4: telemetry fail-closed
$env:GGML_KQNET_PUBLIC_TOKEN = 'dummy-token-never-printed'
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
Remove-Item Env:GGML_KQNET_PUBLIC_TOKEN
if ($r.Code -ne 0 -and $r.Text -match 'GGML_KQNET_PUBLIC_TOKEN' -and $r.Text -notmatch 'dummy-token') {
    Ok 'T4-telemetry token refuses boot, value not printed'
} else { Ko 'T4-telemetry' ("exit=$($r.Code) leaked=$($r.Text -match 'dummy-token')") }

# ---------------------------------------------------------------------------
# T5: bind / auth policy
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-Bind', 'lan')
if ($r.Code -ne 0 -and $r.Text -match 'out of scope') { Ok 'T5a-bind lan keyword refused' } else { Ko 'T5a-bind' "exit=$($r.Code)" }
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-Bind', '10.1.2.3')
if ($r.Code -ne 0 -and $r.Text -match 'QWEN4_API_KEY') { Ok 'T5b-nonloopback without key refused' } else { Ko 'T5b-nokey' "exit=$($r.Code)" }
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-Bind', '0.0.0.0')
if ($r.Code -ne 0 -and $r.Text -match 'QWEN4_API_KEY') { Ok 'T5b-all-interfaces without key refused' } else { Ko 'T5b-all-nokey' "exit=$($r.Code)" }
$env:QWEN4_API_KEY = 'sekret-not-in-argv-9999'
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-Bind', '10.1.2.3')
if ($r.Code -eq 0 -and $r.Text -match 'AUTH=yes' -and $r.Text -notmatch 'sekret-not-in-argv') { Ok 'T5c-nonloopback with env key, secret never in output' }
else { Ko 'T5c-keyflow' ("exit=$($r.Code) auth=$($r.Text -match 'AUTH=yes') leak=$($r.Text -match 'sekret')") }
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-Bind', '0.0.0.0')
if ($r.Code -eq 0 -and $r.Text -match 'AUTH=yes' -and $r.Text -notmatch 'sekret-not-in-argv') { Ok 'T5c-all-interfaces with key' }
else { Ko 'T5c-all-keyflow' ("exit=$($r.Code) auth=$($r.Text -match 'AUTH=yes')") }
$env:LLAMA_API_KEY = 'production-key-1111'
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -eq 0 -and $r.Text -notmatch 'production-key') { Ok 'T5d-production key never surfaces in qwen4 output' }
else { Ko 'T5d-prod-key' ("exit=$($r.Code) leak=$($r.Text -match 'production-key')") }
$env:QWEN4_API_KEY = ''; $env:LLAMA_API_KEY = ''

# ---------------------------------------------------------------------------
# T6: no blind promotion (model manifest + stamp)
Clear-Stamp
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -ne 0 -and $r.Text -match 'not verified') { Ok 'T6a-unverified shards refused' } else { Ko 'T6a-stamp' "exit=$($r.Code)" }
Set-Content -LiteralPath $m1 -Value ('x' * 999) -NoNewline -Encoding ASCII   # wrong size, new mtime
$env:QWEN4_TEST_MODELS_JSON = Shard-Json
Stamp-Shards
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -eq 0) { Ok 'T6b-resized-then-reverified accepted' } else { Ko 'T6b-regrew' ("exit=$($r.Code) " + ($r.Text -split "`n")[0]) }
Set-Content -LiteralPath $m1 -Value ('z' * 128) -NoNewline -Encoding ASCII   # drift without restamp
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -ne 0 -and $r.Text -match 'stale|size') { Ok 'T6c-shard drift after stamping refused' } else { Ko 'T6c-drift' "exit=$($r.Code)" }
Make-Shards; $env:QWEN4_TEST_MODELS_JSON = Shard-Json; Stamp-Shards

# ---------------------------------------------------------------------------
# T7: NO passthrough exists - unknown/forbidden tokens die in the binder, no argv printed
$ptcases = @( @('--api-key','sekret'), @('--cache-disk','C:\x'), @('--spec-type','mtp'),
              @('-np','4'), @('-lm','mlock'), @('--port','8000'), @('-ModelDir','C:\evil'), @('-Bin','C:\evil\x.exe') )
foreach ($c in $ptcases) {
    $r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs (@('-DryRun') + $c)
    if ($r.Code -ne 0 -and $r.Text -notmatch 'cmd: ') { Ok ("T7-rejected (no such knob): {0}" -f $c[0]) }
    else { Ko ("T7-" + $c[0]) ("exit=$($r.Code) assembled=$($r.Text -match 'cmd: ')") }
}
# T7b: value allowlists - every value is data, never a flag or a secret carrier
$valcases = @( @('-Port','8000'), @('-Ngl','999999999'), @('-Split','50;calc'), @('-Alias','--api-key=x'),
               @('-Kv','q8_0 rm'), @('-KvV','a=b'), @('-OvTensor','-ot x=CUDA0'), @('-CacheRam','-1x') )
foreach ($c in $valcases) {
    $r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs (@('-DryRun') + $c)
    if ($r.Code -ne 0 -and $r.Text -notmatch 'cmd: ') { Ok ("T7b-value refused: {0} {1}" -f $c[0], $c[1]) }
    else { Ko ("T7b-" + $c[0]) ("exit=$($r.Code)") }
}
# valid shaped values still work
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-Split', '50,50', '-OvTensor', 'blk.64.*=CUDA1')
if ($r.Code -eq 0 -and $r.Text -match '--tensor-split 50,50' -and $r.Text -match '-ot blk\.64\.\*=CUDA1') { Ok 'T7c-valid Split/OvTensor accepted' }
else { Ko 'T7c-valid' ("exit=$($r.Code)") }
# start.ps1 also refuses port 8000 pre-launch
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun', '-Port', '8000')
if ($r.Code -ne 0 -and $r.Text -match 'production server port') { Ok 'T7d-start refuses production port 8000' } else { Ko 'T7d-start8000' ("exit=$($r.Code)") }

# ---------------------------------------------------------------------------
# T8: start gates (all refuse paths + the clean pass), GPU strictness included
$env:QWEN4_TEST_FAKE_LLAMA = '4242;C:\ModelServe\llama\llama-server.exe;-m C:\ModelServe\models\x.gguf --port 8000'
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -ne 0 -and $r.Text -match 'already running' -and $r.Text -notmatch 'x\.gguf') {
    Ok 'T8a-any llama-server blocks start AND foreign argv is never printed'
} else { Ko 'T8a-live' ("exit=$($r.Code) argvleak=$($r.Text -match 'x\.gguf')") }
$env:QWEN4_TEST_FAKE_LLAMA = ''
$env:QWEN4_TEST_PORT_OWNERS = '7777'
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
$env:QWEN4_TEST_PORT_OWNERS = ''
if ($r.Code -ne 0 -and $r.Text -match 'already listening') { Ok 'T8b-occupied port blocks start' } else { Ko 'T8b-port' "exit=$($r.Code)" }
$env:QWEN4_TEST_GPU_FREE = '800;120'
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -ne 0 -and $r.Text -match 'below the 512 MiB floor') { Ok 'T8c-GPU under 512 MiB blocks start' } else { Ko 'T8c-gpu' "exit=$($r.Code)" }
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun', '-SkipGpuCheck')
if ($r.Code -eq 0 -and $r.Text -match 'overriding the floor') { Ok 'T8d-SkipGpuCheck is a loud, explicit override (also of a breached floor)' } else { Ko 'T8d-skip' "exit=$($r.Code)" }
$env:QWEN4_TEST_GPU_FREE = '800;700;512'          # 3 entries != expected 2 -> untrusted
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -ne 0 -and $r.Text -match 'GPU count|failing closed') { Ok 'T8e-wrong GPU count fails closed' } else { Ko 'T8e-count' "exit=$($r.Code)" }
$env:QWEN4_TEST_GPU_FREE = '800;abc'              # malformed entry -> untrusted
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -ne 0) { Ok 'T8f-malformed GPU reading fails closed' } else { Ko 'T8f-malformed' 'accepted garbage' }
$env:QWEN4_TEST_GPU_FREE = '800;700'
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -eq 0 -and $r.Text -match 'gates passed' -and $r.Text -match 'CTX=32768') { Ok 'T8g-clean dry start passes gates and forwards record' }
else { Ko 'T8g-clean' ("exit=$($r.Code)") }

# ---------------------------------------------------------------------------
# T9: stop identity - never touches anything it cannot prove
$fakePid = (Get-Process -Id $PID).Id
# a) recorded PID is now someone else's (wrong ticks) -> refused, exit 1
Write-Q4State (New-TestState @{ serve_pid = $fakePid; serve_ticks = 1; server_pid = $fakePid; server_ticks = 1 })
$r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
if ($r.Code -ne 0 -and $r.Text -match 'reuse|not touched') { Ok 'T9a-PID-reuse identity refused' } else { Ko 'T9a-reuse' ("exit=$($r.Code) " + ($r.Text -split "`n" | Select-Object -First 3) -join ' / ') }
if (Get-Process -Id $fakePid -ErrorAction SilentlyContinue) { Ok 'T9b-test host process survived' } else { Ko 'T9b-alive' 'harness process was killed!' }
# b) state absent, only a FOREIGN (production-path) llama-server -> report, exit 0, touch nothing
Remove-Item -LiteralPath $script:Q4State -Force
$env:QWEN4_TEST_FAKE_LLAMA = '4242;C:\ModelServe\llama\llama-server.exe;-m C:\ModelServe\models\x.gguf --port 8000 --host 0.0.0.0'
$r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
if ($r.Code -eq 0 -and $r.Text -match 'not running' -and $r.Text -notmatch 'x\.gguf') { Ok 'T9c-foreign server never a target, argv never printed' } else { Ko 'T9c-foreign' ("exit=$($r.Code) leak=$($r.Text -match 'x\.gguf')") }
# c) state absent but processes under our root -> refuse (no adoption guessing)
$env:QWEN4_TEST_FAKE_LLAMA = ("4242;$($script:Q4Bin)/llama-server.exe;-m $($script:Q4Models)/shard-00001.gguf --port 8001 --host 127.0.0.1")
$r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
if ($r.Code -ne 0 -and $r.Text -match 'no server.state') { Ok 'T9d-unrecorded under-root server: refuse, never adopt' } else { Ko 'T9d-adopt' ("exit=$($r.Code)") }
$env:QWEN4_TEST_FAKE_LLAMA = ''
# e) recorded wrapper is a REAL live process, but NOT our serve.ps1 (the harness itself):
#    parentage/image re-verification must refuse, and the harness must survive.
$realTicks = Get-Q4Ticks $fakePid
Write-Q4State (New-TestState @{ serve_pid = $fakePid; serve_ticks = $realTicks; server_pid = $fakePid; server_ticks = $realTicks })
$r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
if ($r.Code -ne 0 -and $r.Text -match 'not our serve\.ps1|not touched' -and (Get-Process -Id $fakePid -ErrorAction SilentlyContinue)) {
    Ok 'T9e-live process failing image/argv re-verification is refused (host survived)'
} else { Ko 'T9e-identity' ("exit=$($r.Code) alive=$(if (Get-Process -Id $fakePid -EA SilentlyContinue) {'y'} else {'N'} )") }
Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
# f) VerifyOnly changes nothing
Write-Q4State (New-TestState @{ serve_pid = $fakePid; serve_ticks = 12345 })
$r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @('-VerifyOnly')
if ($r.Code -eq 0 -and (Test-Path -LiteralPath $script:Q4State)) { Ok 'T9f-VerifyOnly left state untouched' } else { Ko 'T9f-verifyonly' ("exit=$($r.Code)") }
Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
# g) stop refuses while the START mutex is held (same-lock coordination)
$mx = New-Object System.Threading.Mutex($false, $script:Q4MutexName)
$held = $mx.WaitOne(0)
if (-not $held) { Sk 'T9g-mutex' 'could not pre-acquire the named mutex here' }
else {
    $env:QWEN4_TEST_GPU_FREE = '800;700'
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
    if ($r.Code -ne 0 -and $r.Text -match 'is held') { Ok 'T9g-stop waits on the shared start mutex and refuses' } else { Ko 'T9g-mutex' ("exit=$($r.Code)") }
    $mx.ReleaseMutex()
}
$mx.Dispose()

# ---------------------------------------------------------------------------
# T11: launch ownership - a REAL serve boot requires SELF identity in state
# a) no token at all (direct serve.cmd path) -> refused before any exec
$env:QWEN4_TEST_FAKE_LLAMA = ''
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @()
if ($r.Code -eq 5 -and $r.Text -match 'start\.cmd') { Ok 'T11a-direct real serve boot refused (no run token)' }
else { Ko 'T11a-direct' ("exit=$($r.Code) " + ($r.Text -split "`n")[0]) }
# b) valid-shaped token but no state record naming THIS pid -> refused
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-RunToken', ('0' * 32))
if ($r.Code -eq 5 -and $r.Text -match 'does not record THIS process') { Ok 'T11b-token without a self-record refused' }
else { Ko 'T11b-forged' ("exit=$($r.Code)") }
# c) state records a DIFFERENT live pid under the token (copied token) -> self-check fails
$tokC = New-Q4RunToken
Write-Q4State (New-TestState @{ run_token = $tokC; serve_pid = $fakePid; serve_ticks = $realTicks; owner_pid = $fakePid; owner_ticks = $realTicks })
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-RunToken', $tokC)
if ($r.Code -eq 5 -and $r.Text -match 'does not record THIS process') { Ok 'T11c-copied token naming another process refused' }
else { Ko 'T11c-copy' ("exit=$($r.Code)") }
Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
# d) self-record matches, parent matches, but the recorded OWNER identity drifted
#    (wrong ticks => not provably alive) -> conservative refusal. A real serve child is
#    spawned and its own PID/ticks recorded, so the self/parent legs pass and the
#    owner-liveness leg is the one under test. (.NET Process: Start-Process -PassThru
#    with file redirection loses ExitCode on 5.1; pipes are safe for this short child.)
$tokD = New-Q4RunToken
$psiD = New-Object System.Diagnostics.ProcessStartInfo
$psiD.FileName = 'powershell.exe'
$psiD.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path $win 'serve.ps1') + '" -RunToken ' + $tokD
$psiD.UseShellExecute = $false
$psiD.RedirectStandardOutput = $true
$psiD.RedirectStandardError = $true
$sc = [System.Diagnostics.Process]::Start($psiD)
$scTicks = $sc.StartTime.ToUniversalTime().Ticks
Write-Q4State (New-TestState @{ run_token = $tokD; serve_pid = [int]$sc.Id; serve_ticks = $scTicks; owner_pid = [int]$PID; owner_ticks = 1 })
$exited = $sc.WaitForExit(25000)
$dTxt = $(if ($exited) { $sc.StandardOutput.ReadToEnd() + $sc.StandardError.ReadToEnd() } else { '' })
if ($exited -and $sc.ExitCode -eq 5 -and $dTxt -match 'not alive with its recorded identity|not owned') { Ok 'T11d-owner identity drift: boot refused (no unowned server)' }
else { Ko 'T11d-owner' ("exited=$exited code=$(if ($exited) { $sc.ExitCode } else { '?' }) :: " + (($dTxt -split "`n" | Select-Object -First 2) -join ' / ')) }
if (-not $sc.HasExited) { try { $sc.Kill() } catch { } }
$sc.Dispose()
Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
# T16: REAL start -> serve process relationship (regression: the old ancestor check
# could never pass for a normal boot). No -DryRun: this spawns the actual child
# powershell that runs serve.ps1; it passes ownership and dies at the missing-binary
# gate; start reports the early exit and cleans its verified tree via the UNIFIED
# teardown. (The fixture binary is compiled later, for T27+.)
$env:QWEN4_TEST_GPU_FREE = '800;700'; $env:QWEN4_TEST_FAKE_LLAMA = ''; $env:QWEN4_TEST_PORT_OWNERS = ''
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-TimeoutSec', '20')
$ownershipPassed = ($r.Text -match 'llama-server\.exe') -and ($r.Text -notmatch 'does not record THIS process|not launched by a live start|Not booting')
if ($r.Code -ne 0 -and $ownershipPassed) { Ok 'T16-real start->serve chain passes ownership (exits at binary gate, not at token gate)' }
else { Ko 'T16-e2e' ("exit=$($r.Code) passed=$ownershipPassed :: " + (($r.Text -split "`n" | Select-Object -First 6) -join ' / ')) }
if (-not (Test-Path -LiteralPath $script:Q4State)) { Ok 'T16b-failed real boot cleaned its own state (unified teardown, tree provably gone)' }
else { Ko 'T16b-state' 'server.state survived a clean early-exit boot' }

# ---------------------------------------------------------------------------
# T17: deploy DESTINATION guard - a junction at win\ or win\tests would redirect
# copied scripts outside the canonical root. Real junctions, created here.
function New-TestJunction($link, $target) {
    if (Test-Path -LiteralPath $link) { return $false }
    $prevEapJ = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        if ($env:OS -eq 'Windows_NT') { $null = & $env:ComSpec /c ('mklink /J "{0}" "{1}"' -f $link, $target) 2>$null }
        else { New-Item -ItemType SymbolicLink -Path $link -Target $target -ErrorAction SilentlyContinue | Out-Null }
    } finally { $ErrorActionPreference = $prevEapJ }
    return (Test-Path -LiteralPath $link)
}
$root2 = Join-Path $root 't17a'
New-Item -ItemType Directory -Force -Path (Join-Path $root2 'evil') | Out-Null
if (New-TestJunction (Join-Path $root2 'win') (Join-Path $root2 'evil')) {
    $keepR = $env:QWEN4_ROOT; $env:QWEN4_ROOT = $root2
    $r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @('-DryRun')
    if ($r.Code -eq 2 -and $r.Text -match 'compromised|reparse') { Ok 'T17a-junctioned win\ destination: install refuses BEFORE copying' }
    else { Ko 'T17a-dest' ("exit=$($r.Code) " + ($r.Text -split "`n" | Where-Object { $_ -match 'refus|compromis' } | Select-Object -First 1)) }
    $env:QWEN4_ROOT = $keepR
} else { Sk 'T17a' 'cannot create win junction here' }
# tests\ subdir junction, with a real win dir that already holds files
$root3 = Join-Path $root 't17b'
New-Item -ItemType Directory -Force -Path (Join-Path $root3 'win'), (Join-Path $root3 'eviltests') | Out-Null
Set-Content -LiteralPath (Join-Path $root3 'win\keep.txt') -Value 'x' -Encoding ASCII
if (New-TestJunction (Join-Path $root3 'win\tests') (Join-Path $root3 'eviltests')) {
    $keepR = $env:QWEN4_ROOT; $env:QWEN4_ROOT = $root3
    $r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @('-DryRun')
    if ($r.Code -eq 2 -and $r.Text -match 'compromised|reparse') { Ok 'T17b-junctioned win\\tests destination refused (leaf-dir case)' }
    else { Ko 'T17b-dest' ("exit=$($r.Code)") }
    $env:QWEN4_ROOT = $keepR
} else { Sk 'T17b' 'cannot create tests junction here' }
try { [void][System.IO.Directory]::Delete((Join-Path $root2 'win')) } catch { }
try { [void][System.IO.Directory]::Delete((Join-Path $root3 'win\tests')) } catch { }
Remove-Item -Recurse -Force $root2, $root3 -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
# T18: oversize shard -> REFUSE, no resume attempt, no deletion (finding 5)
$env:QWEN4_TEST_SKIP_ASSETS = '1'   # harness-only: install must not fetch real zips
$overPath = Join-Path (Join-Path $root 'models') 'shard-00001.gguf'
Set-Content -LiteralPath $overPath -Value (('q' * 200)) -NoNewline -Encoding ASCII   # 200 > manifest 128
$r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @('-Models', 'shards')
$survived = (Test-Path -LiteralPath $overPath) -and ((Get-Item -LiteralPath $overPath).Length -eq 200)
if ($r.Code -ne 0 -and $r.Text -match 'oversized' -and $r.Text -match 'do NOT delete|BY HAND' -and $r.Text -notmatch 'resuming|would resume' -and $survived) {
    Ok 'T18-oversize shard refused without resume attempt AND without deletion'
} else { Ko 'T18-oversize' ("exit=$($r.Code) survived=$survived resum=$(if ($r.Text -match 'resuming') {'y'} else {'n'})") }
Make-Shards; $env:QWEN4_TEST_MODELS_JSON = Shard-Json; Stamp-Shards

# ---------------------------------------------------------------------------
# T19: remaining-bytes accounting drives real decisions (finding 2)
# complete+partial mix: DryRun shows per-file plans; a genuine file:// resume completes
# a truncated local 'download' end to end.
$src = Join-Path $root 'dl\src1.bin'
$full = [byte[]](1..128)
[System.IO.File]::WriteAllBytes($src, $full)
$hFull = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLower()
$src2 = Join-Path $root 'dl\src2.bin'
[System.IO.File]::WriteAllBytes($src2, [byte[]](91..154))
$hFull2 = (Get-FileHash -LiteralPath $src2 -Algorithm SHA256).Hash.ToLower()
$env:QWEN4_TEST_MODELS_JSON = ('[{{"file":"shard-00001.gguf","size":128,"sha256":"{0}","url":"file:///{1}"}},{{"file":"shard-00002.gguf","size":64,"sha256":"{2}","url":"file:///{3}"}}]' -f $hFull, ($src -replace '\\','/'), $hFull2, ($src2 -replace '\\','/'))
# shard1 = first 64 bytes only (true partial); shard2 absent
[System.IO.File]::WriteAllBytes($m1, [byte[]]($full[0..63]))
Remove-Item -LiteralPath $m2 -Force -ErrorAction SilentlyContinue
Clear-Stamp
# dry plan
$r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @('-DryRun', '-Models', 'shards')
if ($r.Code -eq 0 -and $r.Text -match 'would resume 64 remaining bytes' -and $r.Text -match 'would download') {
    Ok 'T19a-dry plans: partial resumes 64 remaining, absent downloads'
} else { Ko 'T19a-plan' ("exit=$($r.Code) " + ($r.Text -split "`n" | Where-Object { $_ -match 'resume|download' } | Select-Object -First 2) -join ' / ') }
# REAL resume+complete+hash through file:// (curl supports ranged file://)
$prevEap3 = $ErrorActionPreference
$haveCurl = $false
try { $ErrorActionPreference = 'Continue'; $null = & curl.exe --version 2>$null; $haveCurl = ($LASTEXITCODE -eq 0) } catch { } finally { $ErrorActionPreference = $prevEap3 }
if (-not $haveCurl) { Sk 'T19b-real-resume' 'no curl.exe available here' }
else {
    $r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @('-Models', 'shards')
    $okResume = $r.Text -match 'resuming .*remaining 64'
    $okHash = $r.Text -match 'verified ' -and (Get-FileHash -LiteralPath $m1 -Algorithm SHA256).Hash.ToLower() -eq $hFull
    if ($r.Code -eq 0 -and $okResume -and $okHash) { Ok 'T19b-real file:// resume completed shard1 to exact pinned hash' }
    else { Ko 'T19b-resume' ("exit=$($r.Code) resume=$okResume hash=$okHash :: " + (($r.Text -split "`n" | Select-Object -Last 4) -join ' / ')) }
}
# restore the baseline fixture (T15 and later runs assume manifest-size shards + stamp)
Make-Shards; $env:QWEN4_TEST_MODELS_JSON = Shard-Json; Stamp-Shards

# ---------------------------------------------------------------------------
# T20: descendant verdict is FAIL-CLOSED (unreadable/unidentified survivors must not
# disappear from the cleanup scan); the Q4Launch helper is classified too.
$u = @(
    [pscustomobject]@{ Pid = 9001; Name = 'llama-server.exe'; ExePath = (Join-Path $script:Q4Bin 'llama-server.exe'); CommandLine = '' },
    [pscustomobject]@{ Pid = 9002; Name = 'helper.exe';       ExePath = '';                                       CommandLine = '' }
)
$v = Get-Q4DescendantVerdict -Procs $u -RootPath $script:Q4Root
if ($v.Block -and $v.Reasons.Count -ge 2 -and -not $v.KillablePs.Count) { Ok 'T20a-unreadable survivors block; nothing killable' }
else { Ko 'T20a-verdict' ($v.Reasons -join ' / ') }
$u2 = [pscustomobject]@{ Pid = 9003; Name = 'llama-server.exe'; ExePath = 'C:\other\llama-server.exe'; CommandLine = '-m x --port 8001' }
$v2 = Get-Q4DescendantVerdict -Procs @($u2) -RootPath $script:Q4Root
if ($v2.Block) { Ok 'T20b-surviving llama-named process blocks even with readable argv' } else { Ko 'T20b-llama' 'not blocked' }
$u3 = [pscustomobject]@{ Pid = 9004; Name = 'powershell.exe'; ExePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'; CommandLine = "-NoProfile -File C:\x\serve.ps1 $root" }
$v3 = Get-Q4DescendantVerdict -Procs @($u3) -RootPath $script:Q4Root
if (-not $v3.Block -and ($v3.KillablePs -contains 9004)) { Ok 'T20c-own serve child classified killable, not blocking' }
else { Ko 'T20c-child' ("block=$($v3.Block) kill=$($v3.KillablePs -join ',')") }
$u4 = [pscustomobject]@{ Pid = 9005; Name = 'powershell.exe'; ExePath = 'C:\w\powershell.exe'; CommandLine = '-File D:\elsewhere\serve.ps1' }
$v4 = Get-Q4DescendantVerdict -Procs @($u4) -RootPath $script:Q4Root
if ($v4.Block) { Ok 'T20d-serve.ps1 from another root is unattributable -> block' } else { Ko 'T20d-other' 'not blocked' }
$u5 = [pscustomobject]@{ Pid = 9006; Name = 'conhost.exe'; ExePath = 'C:\Windows\System32\conhost.exe'; CommandLine = '' }
$v5 = Get-Q4DescendantVerdict -Procs @($u5, $u3) -RootPath $script:Q4Root
if (-not $v5.Block -and ($v5.KillablePs -contains 9004)) { Ok 'T20e-conhost helper ignored, real child still killable' } else { Ko 'T20e-conhost' ("block=$($v5.Block)") }
$v0 = Get-Q4DescendantVerdict -Procs @() -RootPath $script:Q4Root
if (-not $v0.Block -and -not $v0.KillablePs.Count) { Ok 'T20f-empty survivor set is clean' } else { Ko 'T20f-empty' 'blocked on nothing' }
# Q4Launch.exe helper classification
$u6 = [pscustomobject]@{ Pid = 9007; Name = 'Q4Launch.exe'; ExePath = (Join-Path $script:Q4WinLocal 'Q4Launch.exe'); CommandLine = ('"' + (Join-Path $script:Q4Logs 'launch-x.spec') + '"') }
$v6 = Get-Q4DescendantVerdict -Procs @($u6) -RootPath $script:Q4Root
if (-not $v6.Block -and ($v6.KillablePs -contains 9007)) { Ok 'T20h-own Q4Launch helper classified killable' } else { Ko 'T20h-helper' ("block=$($v6.Block)") }
$u7 = [pscustomobject]@{ Pid = 9008; Name = 'Q4Launch.exe'; ExePath = 'C:\elsewhere\Q4Launch.exe'; CommandLine = 'C:\elsewhere\x.spec' }
$v7 = Get-Q4DescendantVerdict -Procs @($u7) -RootPath $script:Q4Root
if ($v7.Block) { Ok 'T20i-foreign Q4Launch.exe unattributable -> block' } else { Ko 'T20i-foreign-helper' 'not blocked' }
# suspect scan (wrapper-lost path)
$sp1 = [pscustomobject]@{ Pid = 1; ExePath = (Join-Path $script:Q4Bin 'llama-server.exe'); CommandLine = '-m x --port 8001' }
$sp2 = [pscustomobject]@{ Pid = 2; ExePath = 'C:\ModelServe\llama\llama-server.exe';     CommandLine = '-m y --port 8000' }
$sp3 = [pscustomobject]@{ Pid = 3; ExePath = '';                                             CommandLine = '' }
$sp = @(Get-Q4SuspectLlama @(@($sp1, $sp2, $sp3)))
if ($sp.Count -eq 2 -and ($sp.Pid -contains 1) -and ($sp.Pid -contains 3) -and -not ($sp.Pid -contains 2)) {
    Ok 'T20g-suspects: under-root + unreadable flagged, readable FOREIGN ignored'
} else { Ko 'T20g-suspects' ('pids=' + ($sp.Pid -join ',')) }

# ---------------------------------------------------------------------------
# T21: SECOND oversize file refuses BEFORE any transfer (the old in-loop refusal let
# an earlier absent shard download first)
[System.IO.File]::WriteAllBytes($src, [byte[]](1..128))
$hT21a = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLower()
$env:QWEN4_TEST_MODELS_JSON = ('[{{"file":"shard-00001.gguf","size":128,"sha256":"{0}","url":"file:///{1}"}},{{"file":"shard-00002.gguf","size":64,"sha256":"{2}","url":""}}]' -f `
    $hT21a, ($src -replace '\\', '/'), ('f' * 64))
Remove-Item -LiteralPath $m1 -Force -ErrorAction SilentlyContinue                       # absent + downloadable
Set-Content -LiteralPath $m2 -Value (('m' * 200)) -NoNewline -Encoding ASCII            # OVERSIZE (manifest 64)
Clear-Stamp
$r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @('-Models', 'shards')
$untouched = (-not (Test-Path -LiteralPath $m1)) -and (Test-Path -LiteralPath $m2) -and ((Get-Item -LiteralPath $m2).Length -eq 200)
if ($r.Code -ne 0 -and $r.Text -match 'refusing BEFORE any transfer|oversized shard\(s\) detected' -and $untouched) {
    Ok 'T21-oversize second file: refused before the first shard downloaded; files intact'
} else { Ko 'T21-precheck' ("exit=$($r.Code) untouched=$untouched") }
Make-Shards; $env:QWEN4_TEST_MODELS_JSON = Shard-Json; Stamp-Shards

# ---------------------------------------------------------------------------
# T22: zip entry + destination hazards detected BEFORE extraction (zip-slip, absolute,
# reparse at a DLL leaf directory) - and a clean zip passes
if (-not ('System.IO.Compression.ZipFile' -as [type])) {
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
}
function New-TestZip($path, $entries) {
    $fs = [System.IO.File]::Create($path)
    try {
        $za = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
        foreach ($en in $entries) {
            $e = $za.CreateEntry($en)
            $sw = New-Object System.IO.StreamWriter($e.Open())
            $sw.Write('data'); $sw.Dispose()
        }
        $za.Dispose()
    } finally { $fs.Dispose() }
}
$zDir = Join-Path $root 'ztest'
New-Item -ItemType Directory -Force -Path $zDir | Out-Null
New-TestZip (Join-Path $zDir 'slip.zip') @('../evil.txt', 'ggml-cuda.dll')
New-TestZip (Join-Path $zDir 'abs.zip') @('C:/evil.dll')
New-TestZip (Join-Path $zDir 'clean.zip') @('ggml-cuda.dll', 'llama.dll')
$hz1 = @(Get-Q4ExtractHazards -Zip (Join-Path $zDir 'slip.zip') -DestDir $zDir)
$hz2 = @(Get-Q4ExtractHazards -Zip (Join-Path $zDir 'abs.zip') -DestDir $zDir)
$hz3 = @(Get-Q4ExtractHazards -Zip (Join-Path $zDir 'clean.zip') -DestDir $zDir)
if (@($hz1 | Where-Object { $_ -match 'traversal' }).Count) { Ok 'T22a-../ entry flagged traversal' } else { Ko 'T22a-slip' ($hz1 -join ' / ') }
if (@($hz2 | Where-Object { $_ -match 'absolute' }).Count) { Ok 'T22b-drive-absolute entry flagged' } else { Ko 'T22b-abs' ($hz2 -join ' / ') }
if (-not $hz3.Count) { Ok 'T22c-clean zip has no hazards' } else { Ko 'T22c-false' ($hz3 -join ' / ') }
# reparse AT the extract target: junction where a subdir entry would land
$jz = Join-Path $zDir 'destbin'
New-Item -ItemType Directory -Force -Path (Join-Path $zDir 'elsewhere') | Out-Null
if (New-TestJunction (Join-Path $zDir 'sub') (Join-Path $zDir 'elsewhere')) {
    New-TestZip (Join-Path $zDir 'sub.zip') @('sub/ggml-cuda.dll')
    $hz4 = @(Get-Q4ExtractHazards -Zip (Join-Path $zDir 'sub.zip') -DestDir $zDir)
    if (@($hz4 | Where-Object { $_ -match 'reparse' }).Count) { Ok 'T22d-junction at DLL-leaf directory flagged pre-extract' }
    else { Ko 'T22d-reparse' ($hz4 -join ' / ') }
    try { [void][System.IO.Directory]::Delete((Join-Path $zDir 'sub')) } catch { }
} else { Sk 'T22d' 'junction creation failed here' }
Remove-Item -Recurse -Force $zDir -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
# T12: bind resolves in start BEFORE anything launches (and forward is inert on junk)
foreach ($bb in @('lan', 'not-an-ip', '10.1.2.3 x', 'C:\evil')) {
    $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun', '-Bind', $bb)
    if ($r.Code -ne 0 -and $r.Text -match 'nothing was launched or written') { Ok ("T12-bind refused pre-launch: '{0}'" -f $bb) }
    else { Ko ("T12-" + $bb) ("exit=$($r.Code) " + ($r.Text -split "`n")[0]) }
}

# ---------------------------------------------------------------------------
# T13: recorded server fails identity -> stop refuses WITHOUT killing the wrapper
$w = $null
try {
    # a live powershell whose command line mentions serve.ps1 + our root (passes the
    # WRAPPER image/argv test) - and is recorded as the SERVER pid (fails name/argv test)
    $w = Start-Process powershell.exe -ArgumentList @('-NoProfile', '-Command', "Start-Sleep 25 # serve.ps1 $root") -PassThru -WindowStyle Hidden
    $wt = Get-Q4Ticks ([int]$w.Id)
    Write-Q4State (New-TestState @{ serve_pid = $w.Id; serve_ticks = $wt; server_pid = $w.Id; server_ticks = $wt })
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
    $stillUp = [bool](Get-Process -Id $w.Id -ErrorAction SilentlyContinue)
    $noClaim = -not ($r.Text -match 'stopped: wrapper')
    if ($r.Code -ne 0 -and $r.Text -match 'FAILED live identity|NOT killed' -and $stillUp -and $noClaim) {
        Ok 'T13-unproven recorded server: wrapper untouched, no success claim, state kept'
    } else { Ko 'T13-unproven' ("exit=$($r.Code) alive=$stillUp claim=$(-not $noClaim)") }
    Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
} catch { Ko 'T13-setup' $_.Exception.Message }
finally { if ($w) { try { if (-not $w.HasExited) { $w.Kill() } } catch { } } }

# ---------------------------------------------------------------------------
# T14: transfer plan accounting (resume arithmetic)
$tp = @(
    @(-1, 100, 'absent'), @(0, 100, 'absent'), @(50, 100, 'resume'), @(100, 100, 'complete'), @(150, 100, 'oversize')
)
$tpok = $true
foreach ($c in $tp) { $g = Get-Q4TransferPlan -Have $c[0] -Want $c[1]; if ($g -ne $c[2]) { $tpok = $false; Note ("  plan({0},{1})={2} want {3}" -f $c[0], $c[1], $g, $c[2]) } }
if ($tpok) { Ok 'T14-transfer plan distinguishes absent/resume/complete/oversize' } else { Ko 'T14-plan' 'see lines above' }

# ---------------------------------------------------------------------------
# T15: FILE-level junction rejection - the models DIRECTORY replaced by a junction.
$modelsReal = Join-Path $root 'models_real'
$modelsLink = Join-Path $root 'models'
$madeLink = $false
try {
    Move-Item -LiteralPath $script:Q4Models -Destination $modelsReal -ErrorAction Stop
    $prevEap2 = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        if ($env:OS -eq 'Windows_NT') { $null = & $env:ComSpec /c ('mklink /J "{0}" "{1}"' -f $modelsLink, $modelsReal) 2>$null }
        else { New-Item -ItemType SymbolicLink -Path $modelsLink -Target $modelsReal -ErrorAction Stop | Out-Null }
    } finally { $ErrorActionPreference = $prevEap2 }
    if (Test-Path -LiteralPath $modelsLink) { $madeLink = $true }
} catch { }
if ($madeLink) {
    $r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
    if ($r.Code -eq 2 -and $r.Text -match 'reparse') { Ok 'T15-junction at a managed file directory refused before access' }
    else { Ko 'T15-junc-file' ("exit=$($r.Code) " + ($r.Text -split "`n")[0]) }
    try { [System.IO.Directory]::Delete($modelsLink) } catch { }        # the link itself only
    try { Move-Item -LiteralPath $modelsReal -Destination $script:Q4Models } catch { }
    $r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
    if ($r.Code -eq 0) { Ok 'T15b-restored tree passes again (no false-positive lockout)' }
    else { Ko 'T15b-restore' ("exit=$($r.Code) " + ($r.Text -split "`n")[0]) }
} else {
    try { if ((Test-Path -LiteralPath $modelsReal) -and -not (Test-Path -LiteralPath $script:Q4Models)) { Move-Item -LiteralPath $modelsReal -Destination $script:Q4Models } } catch { }
    Sk 'T15-junc-file' 'could not create the models junction here'
}

# ---------------------------------------------------------------------------
# T23: STRICT inventories - a failed CIM query is ambiguous, NEVER "no processes"
if ($isWin) {
    $env:QWEN4_TEST_CIM_FAIL = '1'
    $invF = Get-Q4ProcessInventory
    if (-not $invF.Ok -and $invF.Reason) { Ok 'T23a-inventory reports failure, not an empty list' } else { Ko 'T23a-inv' 'CIM failure seam produced Ok' }
    $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
    if ($r.Code -ne 0 -and $r.Text -match 'inventory unreadable|failing closed') { Ok 'T23b-start refuses on unreadable inventory' } else { Ko 'T23b-start' ("exit=$($r.Code)") }
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
    if ($r.Code -ne 0 -and $r.Text -match 'unreadable') { Ok 'T23c-stop refuses on unreadable inventory (no state, cannot prove absence)' } else { Ko 'T23c-stop' ("exit=$($r.Code)") }
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @('-VerifyOnly')
    if ($r.Code -eq 0 -and $r.Text -match 'UNREADABLE') { Ok 'T23d-VerifyOnly reports the unreadable inventory honestly' } else { Ko 'T23d-verify' ("exit=$($r.Code)") }
    # unified teardown with a valid state but unreadable inventory -> blocked, state kept
    Write-Q4State (New-TestState @{ serve_pid = $fakePid; serve_ticks = $realTicks })
    $rdF = Read-Q4State
    $tF = Invoke-Q4VerifiedTeardown -State $rdF.State
    if ($tF.Result -eq 'blocked' -and (Test-Path -LiteralPath $script:Q4State)) { Ok 'T23e-teardown blocks on unreadable inventory, state preserved' } else { Ko 'T23e-teardown' $tF.Result }
    Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
    $env:QWEN4_TEST_CIM_FAIL = ''
} else { Sk 'T23-CIM' 'Windows-only strict-inventory seams' }

# ---------------------------------------------------------------------------
# T24: state corruption - sentinel schema, atomic writes, NEVER overwrite
$badFiles = @(
    @{ name = 'garbage';  content = "this is not a state file`nrandom bytes" },
    @{ name = 'legacy';   content = "run_token=$((New-Q4RunToken))`nserve_pid=123`nserve_ticks=1`nport=8001" },   # pre-sentinel format
    @{ name = 'truncated'; content = '# qwen4 server.state v1' },
    @{ name = 'dupkey';   content = ("# qwen4 server.state v1`nrun_token=" + ('a' * 32) + "`nrun_token=" + ('b' * 32)) },
    @{ name = 'unknownkey'; content = ("# qwen4 server.state v1`nrun_token=" + ('a' * 32) + "`nlegacy_key=1") },
    @{ name = 'pairing';  content = ("# qwen4 server.state v1`nrun_token=" + ('a' * 32) + "`nowner_pid=0`nowner_ticks=0`nserve_pid=5`nserve_ticks=0`nserver_pid=0`nserver_ticks=0`nport=8001") }
)
foreach ($bf in $badFiles) {
    Set-Content -LiteralPath $script:Q4State -Value $bf.content -Encoding ASCII
    $rd = Read-Q4State
    if ($rd.Status -eq 'corrupt' -and $rd.Reason) { Ok ("T24a-corrupt state detected: {0} ({1})" -f $bf.name, $rd.Reason) }
    else { Ko ("T24a-" + $bf.name) ("status=$($rd.Status)") }
}
# stop refuses and PRESERVES the corrupt file byte-for-byte
Set-Content -LiteralPath $script:Q4State -Value 'legacy garbage state' -Encoding ASCII
$before = (Get-FileHash -LiteralPath $script:Q4State -Algorithm SHA256).Hash
$r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
$after = (Get-FileHash -LiteralPath $script:Q4State -Algorithm SHA256).Hash
if ($r.Code -ne 0 -and $r.Text -match 'CORRUPT|corrupt' -and $before -eq $after) { Ok 'T24b-stop refuses corrupt state, file preserved byte-for-byte' }
else { Ko 'T24b-stop' ("exit=$($r.Code) preserved=$($before -eq $after)") }
# start refuses and NEVER overwrites corrupt state
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-TimeoutSec', '5')
$after2 = (Get-FileHash -LiteralPath $script:Q4State -Algorithm SHA256).Hash
if ($r.Code -ne 0 -and $r.Text -match 'NEVER overwritten' -and $before -eq $after2) { Ok 'T24c-start refuses corrupt state, never overwrites' }
else { Ko 'T24c-start' ("exit=$($r.Code) preserved=$($before -eq $after2)") }
Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
# valid write: sentinel + roundtrip + atomic (no tmp residue)
$sv = New-TestState @{ serve_pid = $fakePid; serve_ticks = $realTicks; server_pid = $fakePid; server_ticks = $realTicks }
Write-Q4State $sv
$rd = Read-Q4State
$tmps = @(Get-ChildItem -LiteralPath $root -Filter 'server.state.tmp-*' -File -ErrorAction SilentlyContinue)
if ($rd.Status -eq 'ok' -and [int]$rd.State['serve_pid'] -eq $fakePid -and -not $tmps.Count) { Ok 'T24d-valid state roundtrips, atomic write leaves no tmp residue' }
else { Ko 'T24d-roundtrip' ("status=$($rd.Status) tmps=$($tmps.Count)") }
# invalid write is refused BEFORE touching disk
$threw = $false
try { Write-Q4State @{ run_token = 'nope' } } catch { $threw = $true }
if ($threw -and $rd.Status -eq 'ok') { Ok 'T24e-invalid state write throws, previous file intact' } else { Ko 'T24e-invalid' "threw=$threw" }
Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
# T25: abandoned mutex - OWNED + conservative recovery + always released
if ($isWin) {
    function New-AbandonedMutex {
        # A child acquires the named mutex and DIES without releasing -> abandoned.
        # The harness keeps its OWN handle open (unowned) across the child's death:
        # with no other handle, the kernel destroys the mutex object at child exit and
        # the next creation would be fresh, not abandoned. Real waiters always hold a
        # handle, which is exactly the situation this reproduces. Caller disposes it.
        # The child runs a -File script: -Command strings lose embedded quotes through
        # Start-Process argument joining (measured: child exited 1, never acquired).
        $keep = New-Object System.Threading.Mutex($false, $script:Q4MutexName)
        $abScript = Join-Path $root 'abandon-holder.ps1'
        # The holder must end up OWNING the mutex and die without releasing. WaitOne can
        # itself throw AbandonedMutexException if a prior holder died - that ALSO leaves
        # this child owning it, so catch it and still hard-exit (the abandonment we test).
        Set-Content -LiteralPath $abScript -Value @(
            "`$m = New-Object System.Threading.Mutex(`$false, '$($script:Q4MutexName)')",
            'try { [void]$m.WaitOne() } catch [System.Threading.AbandonedMutexException] { }',
            '[Environment]::Exit(9)') -Encoding ASCII
        # .NET Process: Start-Process -PassThru misreports ExitCode for a hard
        # [Environment]::Exit child (measured); .NET reads it reliably (9).
        $psiAb = New-Object System.Diagnostics.ProcessStartInfo
        $psiAb.FileName = 'powershell.exe'
        $psiAb.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $abScript + '"'
        $psiAb.UseShellExecute = $false
        $psiAb.RedirectStandardError = $true
        $ab = [System.Diagnostics.Process]::Start($psiAb)
        [void]$ab.WaitForExit(10000)
        $abCode = $ab.ExitCode
        $abErr = $ab.StandardError.ReadToEnd()
        $ab.Dispose()
        if ($abCode -ne 9) { Ko 'T25-setup' "abandon-holder child exited $abCode, want 9 :: $abErr" }
        return $keep
    }
    $keepA = New-AbandonedMutex
    $lA = Enter-Q4Mutex -TimeoutMs 5000
    if ($lA.Held -and $lA.Abandoned) { Ok 'T25a-AbandonedMutexException => OWNED (Held+Abandoned), not a failed wait' }
    else { Ko 'T25a-abandoned' ("held=$($lA.Held) abandoned=$($lA.Abandoned)") }
    Exit-Q4Mutex $lA
    $keepA.Dispose()
    $lB = Enter-Q4Mutex -TimeoutMs 5000
    if ($lB.Held -and -not $lB.Abandoned) { Ok 'T25b-lock released after recovery: next acquisition is clean' }
    else { Ko 'T25b-release' ("held=$($lB.Held) abandoned=$($lB.Abandoned)") }
    Exit-Q4Mutex $lB
    # start under abandonment + existing (stale) state => conservative refusal
    Write-Q4State (New-TestState @{ serve_pid = 999999; serve_ticks = 1 })
    $keepC = New-AbandonedMutex
    $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-TimeoutSec', '5')
    $keepC.Dispose()
    if ($r.Code -ne 0 -and $r.Text -match 'ABANDONED' -and $r.Text -match 'conservative' -and (Test-Path -LiteralPath $script:Q4State)) {
        Ok 'T25c-start under abandoned lock refuses to clear state (conservative), state preserved'
    } else { Ko 'T25c-start' ("exit=$($r.Code) " + ($r.Text -split "`n" | Select-Object -First 2) -join ' / ') }
    # stop under abandonment proceeds with the verified teardown and releases cleanly
    $keepD = New-AbandonedMutex
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
    $keepD.Dispose()
    $lC = Enter-Q4Mutex -TimeoutMs 5000
    $cleanAfter = ($lC.Held -and -not $lC.Abandoned)
    Exit-Q4Mutex $lC
    if ($r.Code -eq 0 -and $r.Text -match 'ABANDONED' -and -not (Test-Path -LiteralPath $script:Q4State) -and $cleanAfter) {
        Ok 'T25d-stop recovers an abandoned lock, tears down verified-dead state, releases cleanly'
    } else { Ko 'T25d-stop' ("exit=$($r.Code) cleanAfter=$cleanAfter") }
    Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
} else { Sk 'T25-mutex' 'Windows-only named-mutex semantics' }

# ---------------------------------------------------------------------------
# T26: Q4Launch helper protocol (REAL exe, fixture child) - identity refusal,
# wrapper-death job-kill before/after resume, exit-code propagation.
$nativeOk = $false
if ($isWin -and $PSVersionTable.PSVersion.Major -ge 5) {
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $htDir = Join-Path $root 'helper-test'
    New-Item -ItemType Directory -Force -Path $htDir | Out-Null
    $prevEapH = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & $csc /nologo /optimize /target:exe /out:"$htDir\fixture.exe" (Get-Q4PlainPath (Join-Path $PSScriptRoot 'native-fixture.cs')) 2>&1 | Out-Null
    $fxRc = $LASTEXITCODE
    $ErrorActionPreference = $prevEapH
    $whyH = Install-Q4Helper -SourceDir $win
    if ($fxRc -eq 0 -and -not $whyH -and (Test-Path -LiteralPath $script:Q4Helper)) { $nativeOk = $true }
    else { Ko 'T26-setup' ("fixture rc=$fxRc helper='$whyH'") }
}
if ($nativeOk) {
    function New-Helperspec($wPid, $wTicks, $tag, $port, $delayMs = 0, $createDelayMs = 0) {
        $spec = Join-Path $htDir "$tag.spec"
        $lines = @('# qwen4 launch spec v1', "wrapper_pid=$wPid", "wrapper_ticks=$wTicks",
            "exe=$htDir\fixture.exe", "workdir=$htDir",
            "out_log=$htDir\$tag.out.log", "err_log=$htDir\$tag.err.log",
            "pub=$htDir\$tag.pub", "event=Local\q4-test-resume-$tag",
            'arg=--host', 'arg=127.0.0.1', 'arg=--port', "arg=$port", 'arg=-m', "arg=$htDir\model dir\shard.gguf")
        if ($delayMs -gt 0) { $lines += "pub_delay_ms=$delayMs" }
        if ($createDelayMs -gt 0) { $lines += "create_delay_ms=$createDelayMs" }
        Set-Content -LiteralPath $spec -Value $lines -Encoding ASCII
        return $spec
    }
    function Start-HelperProc($spec) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:Q4Helper
        $psi.Arguments = '"' + $spec + '"'
        $psi.UseShellExecute = $false
        return [System.Diagnostics.Process]::Start($psi)
    }
    # a) wrong wrapper ticks -> exit 3, nothing created
    $wA = Start-Process powershell.exe -ArgumentList @('-NoProfile','-Command','Start-Sleep 30') -PassThru -WindowStyle Hidden
    $specA = New-Helperspec $wA.Id ($wA.StartTime.ToUniversalTime().Ticks + 1) 'ta' 18099
    $hA = Start-HelperProc $specA
    $rcA = $null; if ($hA.WaitForExit(10000)) { $rcA = $hA.ExitCode }
    if ($rcA -eq 3 -and -not (Test-Path "$htDir\ta.pub")) { Ok 'T26a-helper refuses wrong wrapper ticks (PID-reuse defense), nothing published' }
    else { Ko 'T26a-ticks' ("rc=$rcA") }
    $wA.Kill(); $hA.Dispose(); $wA.Dispose()
    # b) wrapper dies BEFORE resume -> suspended child job-killed, exit 10
    $wB = Start-Process powershell.exe -ArgumentList @('-NoProfile','-Command','Start-Sleep 60') -PassThru -WindowStyle Hidden
    $specB = New-Helperspec $wB.Id $wB.StartTime.ToUniversalTime().Ticks 'tb' 18098
    $hB = Start-HelperProc $specB
    $pubB = $null
    for ($i = 0; $i -lt 100 -and -not $pubB; $i++) { Start-Sleep -Milliseconds 100; $pubB = Read-Q4LaunchPub -Path "$htDir\tb.pub" }
    $wB.Kill(); [void]$wB.WaitForExit(5000)
    $rcB = $null; if ($hB.WaitForExit(10000)) { $rcB = $hB.ExitCode }
    $cB = $null; try { $cB = [System.Diagnostics.Process]::GetProcessById($pubB.Pid) } catch { }
    $cBGone = ($null -eq $cB) -or $cB.HasExited
    if ($pubB.Ok -and $rcB -eq 10 -and $cBGone) { Ok 'T26b-wrapper death before resume: suspended child killed via job (exit 10)' }
    else { Ko 'T26b-pre' ("pub=$($pubB.Ok) rc=$rcB gone=$cBGone") }
    $hB.Dispose(); $wB.Dispose(); if ($cB) { $cB.Dispose() }
    # c) resume, then wrapper dies -> running child job-killed, exit 11; ticks match .NET
    $env:Q4_FIXTURE_ARGV_FILE = "$htDir\tc.argv"
    $wC = Start-Process powershell.exe -ArgumentList @('-NoProfile','-Command','Start-Sleep 60') -PassThru -WindowStyle Hidden
    $specC = New-Helperspec $wC.Id $wC.StartTime.ToUniversalTime().Ticks 'tc' 18097
    $hC = Start-HelperProc $specC
    $pubC = $null
    for ($i = 0; $i -lt 100 -and -not $pubC; $i++) { Start-Sleep -Milliseconds 100; $pubC = Read-Q4LaunchPub -Path "$htDir\tc.pub" }
    $netTicks = 0
    try { $cp = [System.Diagnostics.Process]::GetProcessById($pubC.Pid); $netTicks = $cp.StartTime.ToUniversalTime().Ticks; $cp.Dispose() } catch { }
    $noExecBeforeResume = -not (Test-Path "$htDir\tc.argv")
    $evC = [System.Threading.EventWaitHandle]::OpenExisting('Local\q4-test-resume-tc'); [void]$evC.Set(); $evC.Dispose()
    $ran = $false; for ($i = 0; $i -lt 100 -and -not $ran; $i++) { Start-Sleep -Milliseconds 100; $ran = Test-Path "$htDir\tc.argv" }
    $wC.Kill(); [void]$wC.WaitForExit(5000)
    $rcC = $null; if ($hC.WaitForExit(10000)) { $rcC = $hC.ExitCode }
    $cC = $null; try { $cC = [System.Diagnostics.Process]::GetProcessById($pubC.Pid) } catch { }
    $cCGone = ($null -eq $cC) -or $cC.HasExited
    if ($pubC.Ok -and $netTicks -eq $pubC.Ticks -and $noExecBeforeResume -and $ran -and $rcC -eq 11 -and $cCGone) {
        Ok 'T26c-publish-before-resume proven (handle ticks == .NET ticks); wrapper crash job-kills running child (exit 11)'
    } else { Ko 'T26c-post' ("pub=$($pubC.Ok) ticks=$($netTicks -eq $pubC.Ticks) pre=$noExecBeforeResume ran=$ran rc=$rcC gone=$cCGone") }
    $hC.Dispose(); $wC.Dispose(); if ($cC) { $cC.Dispose() }
    Remove-Item Env:Q4_FIXTURE_ARGV_FILE -ErrorAction SilentlyContinue
    # d) child self-exit -> helper propagates the exact exit code
    $env:Q4_FIXTURE_EXIT_AFTER_MS = '1200'; $env:Q4_FIXTURE_EXIT_CODE = '7'
    $wD = Start-Process powershell.exe -ArgumentList @('-NoProfile','-Command','Start-Sleep 60') -PassThru -WindowStyle Hidden
    $specD = New-Helperspec $wD.Id $wD.StartTime.ToUniversalTime().Ticks 'td' 18096
    $hD = Start-HelperProc $specD
    for ($i = 0; $i -lt 100; $i++) { Start-Sleep -Milliseconds 100; if (Test-Path "$htDir\td.pub") { break } }
    $evD = [System.Threading.EventWaitHandle]::OpenExisting('Local\q4-test-resume-td'); [void]$evD.Set(); $evD.Dispose()
    $rcD = $null; if ($hD.WaitForExit(15000)) { $rcD = $hD.ExitCode }
    if ($rcD -eq 7 -and -not $wD.HasExited) { Ok 'T26d-child exit code propagated exactly; wrapper untouched' }
    else { Ko 'T26d-exit' ("rc=$rcD") }
    $wD.Kill(); $hD.Dispose(); $wD.Dispose()
    Remove-Item Env:Q4_FIXTURE_EXIT_AFTER_MS, Env:Q4_FIXTURE_EXIT_CODE -ErrorAction SilentlyContinue
    # e) INTENTIONALLY DELAYED publication (pub_delay_ms test seam): the resume event is
    #    created 1.5s BEFORE pub appears. The opener polls tightly and opens the event on
    #    FIRST sight of pub - no retry - proving "pub exists => event exists" under a wide
    #    deterministic window (the old pub-first order could not guarantee this).
    $env:Q4_FIXTURE_ARGV_FILE = "$htDir\te.argv"
    $wE = Start-Process powershell.exe -ArgumentList @('-NoProfile','-Command','Start-Sleep 60') -PassThru -WindowStyle Hidden
    $specE = New-Helperspec $wE.Id $wE.StartTime.ToUniversalTime().Ticks 'te' 18095 1500
    $swE = [System.Diagnostics.Stopwatch]::StartNew()
    $hE = Start-HelperProc $specE
    $pubAt = 0; $openOk = $false; $openErr = ''; $evE = $null; $argvAtPub = $true
    while ($swE.ElapsedMilliseconds -lt 15000) {
        if (Test-Path "$htDir\te.pub") {
            $pubAt = $swE.ElapsedMilliseconds
            $argvAtPub = Test-Path "$htDir\te.argv"      # child must still be suspended
            try { $evE = [System.Threading.EventWaitHandle]::OpenExisting('Local\q4-test-resume-te'); $openOk = $true }
            catch { $openErr = $_.Exception.Message }
            break
        }
        Start-Sleep -Milliseconds 20
    }
    $ranE = $false
    if ($openOk) {
        [void]$evE.Set(); $evE.Dispose()
        for ($i = 0; $i -lt 100 -and -not $ranE; $i++) { Start-Sleep -Milliseconds 100; $ranE = Test-Path "$htDir\te.argv" }
    }
    $wE.Kill(); [void]$wE.WaitForExit(5000)
    $rcE = $null; if ($hE.WaitForExit(10000)) { $rcE = $hE.ExitCode }
    if ($openOk -and $pubAt -ge 1400 -and -not $argvAtPub -and $ranE -and $rcE -eq 11) {
        Ok 'T26e-delayed publication: event openable on FIRST sight of pub (no race), child suspended until resume, job-kill intact'
    } else { Ko 'T26e-opener' ("open=$openOk pubAt=$pubAt argvAtPub=$argvAtPub ran=$ranE rc=$rcE err=$openErr") }
    $hE.Dispose(); $wE.Dispose()
    Remove-Item Env:Q4_FIXTURE_ARGV_FILE -ErrorAction SilentlyContinue
    # f) x64 ABI of the COMPLETE documented JOBOBJECT_EXTENDED_LIMIT_INFORMATION:
    #    144 bytes, LimitFlags at offset 16 (mirrors the helper's declaration; the
    #    kill-on-close fixture tests prove kernel acceptance of exactly this struct).
    if ([IntPtr]::Size -eq 8) {
        if (-not ('Q4AbiCheck' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public struct Q4Basic { public long a,b; public uint f; public UIntPtr m1,m2; public uint ap; public UIntPtr aff; public uint pc,sc; }
public struct Q4Io { public ulong a,b,c,d,e,f; }
public struct Q4Ext { public Q4Basic Basic; public Q4Io Io; public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed; }
public static class Q4AbiCheck {
    public static int Size() { return Marshal.SizeOf(typeof(Q4Ext)); }
    public static int FlagsOffset() { return (int)Marshal.OffsetOf(typeof(Q4Ext), "Basic") + (int)Marshal.OffsetOf(typeof(Q4Basic), "f"); }
}
'@
        }
        $szAbi = [Q4AbiCheck]::Size(); $offAbi = [Q4AbiCheck]::FlagsOffset()
        if ($szAbi -eq 144 -and $offAbi -eq 16) { Ok 'T26f-x64 ABI: complete documented job struct = 144 bytes, LimitFlags at offset 16 (no size probing)' }
        else { Ko 'T26f-abi' ("size=$szAbi offset=$offAbi") }
    } else { Sk 'T26f-abi' 'not a 64-bit process' }
    # g) FORCED CRASH exactly at the creation boundary: create_delay_ms stalls the helper
    #    right after CreateProcess - the child exists, SUSPENDED, already in the job via
    #    atomic JOB_LIST assignment. Kill the helper there: the kernel must destroy the
    #    child (kill-on-close). The old post-creation AssignProcessToJobObject gap would
    #    have left a suspended orphan; atomic assignment removes the gap entirely.
    $wG = Start-Process powershell.exe -ArgumentList @('-NoProfile','-Command','Start-Sleep 60') -PassThru -WindowStyle Hidden
    $specG = New-Helperspec $wG.Id $wG.StartTime.ToUniversalTime().Ticks 'tg' 18094 0 2500
    $hG = Start-HelperProc $specG
    # Detect the suspended child by NAME (Get-Process): a suspended process's image path
    # is not yet populated, so CIM ExecutablePath filtering would miss it. Only this
    # test's fixture runs at this point, so name detection is unambiguous.
    $childG = $null
    $swG = [System.Diagnostics.Stopwatch]::StartNew()
    while ($swG.ElapsedMilliseconds -lt 2300 -and -not $childG) {
        $childG = Get-Process -Name fixture -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $childG) { Start-Sleep -Milliseconds 40 }
    }
    $pubAtKill = Test-Path "$htDir\tg.pub"      # must be False: killed BEFORE publication
    $childGone = $false; $wrapperAlive = $false
    if ($childG) {
        $hG.Kill(); [void]$hG.WaitForExit(5000)  # forced crash at the boundary
        $cgPid = [int]$childG.Id
        $swK = [System.Diagnostics.Stopwatch]::StartNew()
        while ($swK.ElapsedMilliseconds -lt 8000) {
            if (-not (Get-Process -Id $cgPid -ErrorAction SilentlyContinue)) { $childGone = $true; break }
            Start-Sleep -Milliseconds 100
        }
        $wrapperAlive = [bool](Get-Process -Id $wG.Id -ErrorAction SilentlyContinue)
    }
    if ($childG -and -not $pubAtKill -and $childGone -and $wrapperAlive) {
        Ok 'T26g-forced helper crash at creation boundary: suspended child job-killed (atomic JOB_LIST), no orphan, wrapper untouched'
    } else { Ko 'T26g-boundary' ("child=$([bool]$childG) pubAtKill=$pubAtKill gone=$childGone wrapperAlive=$wrapperAlive") }
    if (-not $hG.HasExited) { try { $hG.Kill() } catch { } }
    $wG.Kill(); $hG.Dispose(); $wG.Dispose()
} elseif ($isWin) { Sk 'T26-helper' 'helper/fixture compilation unavailable' }
else { Sk 'T26-helper' 'native helper tests require Windows' }

# ---------------------------------------------------------------------------
# T27-T31: FULL REAL CHAIN (start -> serve -> Q4Launch -> fixture "server").
# The fixture is compiled into the fixture root as llama\llama-server.exe; it answers
# the probe surfaces and serves a canned /health. NO real server, NO GPUs, NO models.
$chainOk = $false
if ($nativeOk) {
    $prevEapC = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & $csc /nologo /optimize /target:exe /out:"$($script:Q4Exe)" (Get-Q4PlainPath (Join-Path $PSScriptRoot 'native-fixture.cs')) 2>&1 | Out-Null
    $fxRc2 = $LASTEXITCODE
    $ErrorActionPreference = $prevEapC
    if ($fxRc2 -eq 0 -and (Test-Path -LiteralPath $script:Q4Exe)) { $chainOk = $true } else { Ko 'T27-setup' "fixture compile rc=$fxRc2" }
}
function Wait-StateServerPid([int]$timeoutMs) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        $rd = Read-Q4State
        if ($rd.Status -eq 'ok' -and [int]$rd.State['server_pid'] -gt 0) { return $rd.State }
        Start-Sleep -Milliseconds 200
    }
    return $null
}
function Wait-ProcGone([int]$procId, [int]$timeoutMs) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if (-not $p) { return $true }
        Start-Sleep -Milliseconds 150
    }
    return $false
}
if ($chainOk) {
    # ---- T27: boot to ready, real logs/argv, then verified stop ----------------
    $env:Q4_FIXTURE_ARGV_FILE = Join-Path $root 'chain1.argv'
    $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-Port', '18001', '-TimeoutSec', '90')
    $rd = Read-Q4State
    $bootOk = ($r.Code -eq 0 -and $r.Text -match 'ready' -and $rd.Status -eq 'ok' -and [int]$rd.State['server_pid'] -gt 0)
    if ($bootOk) { Ok 'T27a-full chain boots to ready; native PID published in state' }
    else { Ko 'T27a-boot' ("exit=$($r.Code) :: " + (($r.Text -split "`n" | Select-Object -Last 5) -join ' / ')) }
    if ($bootOk) {
        $argv = @(Get-Content -LiteralPath $env:Q4_FIXTURE_ARGV_FILE -ErrorAction SilentlyContinue)
        $argvOk = ($argv -contains '--port') -and ($argv -contains '18001') -and ($argv -contains '-np') -and ($argv -contains '1') -and
                  ($argv -contains '--load-mode') -and ($argv -contains 'mmap') -and ($argv -contains '--spec-type') -and ($argv -contains 'none') -and
                  ($argv -contains $m1)
        $outL = (Get-Content -LiteralPath (Join-Path $script:Q4Logs 'server.out.log') -Raw -ErrorAction SilentlyContinue)
        $errL = (Get-Content -LiteralPath (Join-Path $script:Q4Logs 'server.err.log') -Raw -ErrorAction SilentlyContinue)
        $logsOk = ($outL -match 'fixture: serving mode on 127\.0\.0\.1:18001') -and ($errL -match 'fixture: stderr log line')
        if ($argvOk -and $logsOk) { Ok 'T27b-real native fixture argv + stdout/stderr logs exactly as assembled (no port policy change)' }
        else { Ko 'T27b-logs' ("argv=$argvOk logs=$logsOk") }
        $srvPid = [int]$rd.State['server_pid']; $wPid = [int]$rd.State['serve_pid']
        $rs = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
        $srvGone = Wait-ProcGone $srvPid 8000
        $wGone = Wait-ProcGone $wPid 8000
        if ($rs.Code -eq 0 -and $rs.Text -match 'stopped: server' -and $rs.Text -notmatch 'flush:' -and $srvGone -and $wGone -and -not (Test-Path -LiteralPath $script:Q4State)) {
            Ok 'T27c-verified stop kills the recorded chain, confirms exits, removes state'
        } else { Ko 'T27c-stop' ("exit=$($rs.Code) srvGone=$srvGone wGone=$wGone :: " + (($rs.Text -split "`n" | Select-Object -First 4) -join ' / ')) }
    }
    Remove-Item Env:Q4_FIXTURE_ARGV_FILE -ErrorAction SilentlyContinue

    # ---- T28: stop DURING the boot window (published, not yet listening) --------
    # The fixture delays its listen; the native PID is already in state (published
    # before resume). A concurrent stop must succeed - the old design could not even
    # see the native process here. A second start must refuse (recorded live boot).
    $env:Q4_FIXTURE_LISTEN_DELAY_MS = '12000'
    # no file redirection: Start-Process -PassThru loses ExitCode under redirection on
    # 5.1 (measured); the hidden console discards output, assertions use state/processes
    $bg = Start-Process powershell.exe -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File', (Join-Path $win 'start.ps1'), '-Port', '18002', '-TimeoutSec', '60') -PassThru -WindowStyle Hidden
    $stPub = Wait-StateServerPid 30000
    if ($stPub) { Ok 'T28a-native PID+ticks published BEFORE readiness (boot window is recorded)' }
    else { Ko 'T28a-publish' 'server_pid never appeared in state during boot' }
    if ($stPub) {
        $r2 = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun', '-Port', '18002')
        if ($r2.Code -ne 0 -and $r2.Text -match 'already recorded running') { Ok 'T28b-concurrent second start refuses (recorded live boot)' }
        else { Ko 'T28b-second' ("exit=$($r2.Code)") }
        $rs = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
        $srvGone = Wait-ProcGone ([int]$stPub['server_pid']) 8000
        $wGone = Wait-ProcGone ([int]$stPub['serve_pid']) 8000
        [void]$bg.WaitForExit(30000)
        $bgCode = $bg.ExitCode
        if ($rs.Code -eq 0 -and $srvGone -and $wGone -and -not (Test-Path -LiteralPath $script:Q4State) -and $bgCode -ne 0) {
            Ok 'T28c-stop during boot wins cleanly; start exits failed without touching the newer state'
        } else { Ko 'T28c-race' ("stop=$($rs.Code) srvGone=$srvGone wGone=$wGone bg=$bgCode state=$(Test-Path -LiteralPath $script:Q4State)") }
    }
    if (-not $bg.HasExited) { try { $bg.Kill() } catch { } }
    $bg.Dispose()
    Remove-Item Env:Q4_FIXTURE_LISTEN_DELAY_MS -ErrorAction SilentlyContinue
    # belt: clear any residue from a failed race case before the next chain test
    $rdRes = Read-Q4State
    if ($rdRes.Status -eq 'ok') { $null = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @() }

    # ---- T29: wrapper CRASH - the job kills the native child, state survives, ----
    # ---- and the next stop verifies gone and cleans ------------------------------
    $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-Port', '18003', '-TimeoutSec', '90')
    $rd = Read-Q4State
    if ($r.Code -eq 0 -and $rd.Status -eq 'ok') {
        $srvPid = [int]$rd.State['server_pid']; $wPid = [int]$rd.State['serve_pid']
        $wp = Get-Process -Id $wPid -ErrorAction SilentlyContinue
        if ($wp) { $wp.Kill(); $wp.WaitForExit(5000) | Out-Null }     # simulate wrapper crash
        $srvGone = Wait-ProcGone $srvPid 10000
        # the helper exits milliseconds after the job-kill; wait for it so the stop's
        # strict scan sees a provably empty tree (it would otherwise refuse, conservatively)
        $helperGone = $false
        $swH = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not $helperGone -and $swH.ElapsedMilliseconds -lt 10000) {
            $invH = Get-Q4ProcessInventory
            $helperGone = ($invH.Ok -and -not @($invH.Procs | Where-Object { $_.Name -ieq 'Q4Launch.exe' -and (Test-Q4PathUnderRoot $_.ExePath) }).Count)
            if (-not $helperGone) { Start-Sleep -Milliseconds 150 }
        }
        $stateKept = (Test-Path -LiteralPath $script:Q4State)
        if ($srvGone -and $stateKept) { Ok 'T29a-wrapper crash: kill-on-close job destroyed the native child; state preserved' }
        else { Ko 'T29a-crash' ("srvGone=$srvGone stateKept=$stateKept") }
        $rs = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
        if ($rs.Code -eq 0 -and -not (Test-Path -LiteralPath $script:Q4State)) { Ok 'T29b-stop after crash verifies gone (no inferred kills) and removes state' }
        else { Ko 'T29b-after' ("exit=$($rs.Code) " + (($rs.Text -split "`n" | Select-Object -First 3) -join ' / ')) }
    } else { Ko 'T29-setup' ("boot exit=$($r.Code)") }

    # ---- T30: native failure paths - early exit and allocation-failure log ------
    $env:Q4_FIXTURE_EXIT_AFTER_MS = '1500'; $env:Q4_FIXTURE_EXIT_CODE = '3'
    $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-Port', '18004', '-TimeoutSec', '45')
    if ($r.Code -ne 0 -and -not (Test-Path -LiteralPath $script:Q4State)) { Ok 'T30a-native early exit: start fails, unified cleanup removes state (tree provably gone)' }
    else { Ko 'T30a-early' ("exit=$($r.Code) state=$(Test-Path -LiteralPath $script:Q4State)") }
    Remove-Item Env:Q4_FIXTURE_EXIT_AFTER_MS, Env:Q4_FIXTURE_EXIT_CODE -ErrorAction SilentlyContinue
    $env:Q4_FIXTURE_FAIL_ALLOC = '1'
    $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-Port', '18005', '-TimeoutSec', '45')
    if ($r.Code -ne 0 -and $r.Text -match 'allocation failure|exited early' -and -not (Test-Path -LiteralPath $script:Q4State)) {
        Ok 'T30b-allocation-failure log aborts the boot with verified cleanup'
    } else { Ko 'T30b-alloc' ("exit=$($r.Code) state=$(Test-Path -LiteralPath $script:Q4State)") }
    Remove-Item Env:Q4_FIXTURE_FAIL_ALLOC -ErrorAction SilentlyContinue

    # ---- T31: install coordination under the same lock --------------------------
    $mxI = New-Object System.Threading.Mutex($false, $script:Q4MutexName)
    if ($mxI.WaitOne(0)) {
        $r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @()
        if ($r.Code -ne 0 -and $r.Text -match 'is held') { Ok 'T31a-install refuses while the shared lock is held' } else { Ko 'T31a-held' ("exit=$($r.Code)") }
        $r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @('-DryRun')
        if ($r.Code -eq 0) { Ok 'T31b-install -DryRun is read-only and proceeds without the lock' } else { Ko 'T31b-dry' ("exit=$($r.Code)") }
        $mxI.ReleaseMutex()
    } else { Sk 'T31a' 'could not pre-acquire the mutex' }
    $mxI.Dispose()
    # live recorded boot -> install refuses
    Write-Q4State (New-TestState @{ serve_pid = $fakePid; serve_ticks = $realTicks })
    $r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @()
    if ($r.Code -ne 0 -and $r.Text -match 'recorded running|stop\.cmd first') { Ok 'T31c-install refuses over a live recorded deployment' } else { Ko 'T31c-live' ("exit=$($r.Code)") }
    Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
    # corrupt state -> install refuses, file preserved
    Set-Content -LiteralPath $script:Q4State -Value 'corrupt legacy' -Encoding ASCII
    $hb = (Get-FileHash -LiteralPath $script:Q4State).Hash
    $r = Run2 -Script (Join-Path $win 'install.ps1') -ScriptArgs @()
    $ha = (Get-FileHash -LiteralPath $script:Q4State).Hash
    if ($r.Code -ne 0 -and $hb -eq $ha) { Ok 'T31d-install refuses over corrupt state, file preserved' } else { Ko 'T31d-corrupt' ("exit=$($r.Code)") }
    Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
} elseif ($isWin) { Sk 'T27-T31-chain' 'native fixture unavailable' }
else { Sk 'T27-T31-chain' 'full-chain tests require Windows' }

# ---------------------------------------------------------------------------
# T32: compiler executable/temp placement - everything under the Norton-exempt namespace
if ($isWin) {
    # a) harness TEMP/TMP (set at suite start) resolve under the exempt scratch base
    $tpH = [System.IO.Path]::GetTempPath()
    if ($tpH.StartsWith($scratchBase, [StringComparison]::OrdinalIgnoreCase)) { Ok 'T32a-harness TEMP/TMP under exempt scratch namespace' }
    else { Ko 'T32a-temp' $tpH }
    # b) a spawned child (compiler/test process) inherits the exempt TEMP
    $prevE = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $tpC = (& powershell.exe -NoProfile -Command '[System.IO.Path]::GetTempPath()') -join ''
    $ErrorActionPreference = $prevE
    if ($tpC.StartsWith($scratchBase, [StringComparison]::OrdinalIgnoreCase)) { Ok 'T32b-child compiler process inherits exempt TEMP' }
    else { Ko 'T32b-child' $tpC }
    # c) positive proof: with TEMP/TMP at a fresh exempt dir, Add-Type + csc confine any
    #    created files there and the compiled exe lands there - never outside
    $csc32 = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $cdir = Join-Path $root ('compile-proof-' + [Guid]::NewGuid().ToString('N').Substring(0,8))
    New-Item -ItemType Directory -Force -Path $cdir | Out-Null
    $oldT = $env:TEMP; $oldM = $env:TMP; $env:TEMP = $cdir; $env:TMP = $cdir
    $bag = New-Object 'System.Collections.Concurrent.ConcurrentBag[string]'
    $w32 = New-Object System.IO.FileSystemWatcher $cdir
    $w32.IncludeSubdirectories = $true; $w32.NotifyFilter = [System.IO.NotifyFilters]::FileName
    Register-ObjectEvent -InputObject $w32 -EventName Created -Action { $Event.MessageData.Add($EventArgs.FullPath) } -MessageData $bag | Out-Null
    $tinyCs = Join-Path $cdir 'tiny.cs'; $tinyExe = Join-Path $cdir 'tiny.exe'
    Set-Content -LiteralPath $tinyCs -Value 'static class Tiny { static void Main() {} }' -Encoding ASCII
    $prevE = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    Add-Type -Name CompProof -Namespace Q4CP -MemberDefinition 'public static int X() { return 1; }'
    & $csc32 /nologo /target:exe "/out:$tinyExe" $tinyCs 2>&1 | Out-Null
    $ErrorActionPreference = $prevE
    Start-Sleep -Milliseconds 400
    $env:TEMP = $oldT; $env:TMP = $oldM
    $outside = @($bag.ToArray() | Where-Object { -not $_.StartsWith($cdir, [StringComparison]::OrdinalIgnoreCase) })
    $exeThere = Test-Path $tinyExe
    if ($exeThere -and -not $outside.Count) { Ok 'T32c-compiler temp/output confined to exempt dir (Add-Type + csc, watcher-verified)' }
    else { Ko 'T32c-confine' ("exe=$exeThere outside=$($outside.Count)") }
    # d) production scoping: Invoke-Q4CompileScoped puts compiler TEMP under the root, restores after
    $scopedTp = Invoke-Q4CompileScoped { [System.IO.Path]::GetTempPath() }
    $restored = ($env:TEMP -eq $oldT)
    if ($scopedTp.StartsWith($script:Q4Root, [StringComparison]::OrdinalIgnoreCase) -and $restored) { Ok 'T32d-Invoke-Q4CompileScoped scopes compiler TEMP under root and restores' }
    else { Ko 'T32d-scope' ("tp=$scopedTp restored=$restored") }
    $w32.Dispose()   # release the watch handle so the fixture root can be removed cleanly
    Remove-Item -Recurse -Force $cdir -ErrorAction SilentlyContinue
} else { Sk 'T32-compiler' 'Windows-only exemption constraint' }

# ---------------------------------------------------------------------------
# T33: UNC / provider-qualified source path regression (coordinator CS2001 finding).
# Running the suite directly from \\wsl.localhost\... made install.ps1's Resolve-Path
# .Path provider-qualify the source dir; that string reached csc.exe literally -> CS2001
# (T18/T19b/T21 failed). Get-Q4PlainPath must strip the prefix so native compiles work
# from UNC. This reproduces the exact bug condition regardless of where the suite runs.
if ($isWin) {
    # a) unit: the provider-qualified form normalizes back to the plain script dir
    $provWin = 'Microsoft.PowerShell.Core\FileSystem::' + $win
    $plainWin = Get-Q4PlainPath $provWin
    if ($plainWin -eq $win -and $plainWin -notmatch 'FileSystem::') { Ok 'T33a-Get-Q4PlainPath strips provider qualification (UNC-safe)' }
    else { Ko 'T33a-plain' ("got=$plainWin want=$win") }
    # b) force a fresh helper compile from a PROVIDER-QUALIFIED source dir (the CS2001
    #    condition). It must compile, not fail - whether $win is local or a real UNC path.
    Remove-Item -LiteralPath $script:Q4Helper, $script:Q4HelperHash -Force -ErrorAction SilentlyContinue
    $why33 = Install-Q4Helper -SourceDir $provWin
    if (-not $why33 -and (Test-Path -LiteralPath $script:Q4Helper)) { Ok 'T33b-helper compiles from provider-qualified source dir (CS2001 regression)' }
    else { Ko 'T33b-compile' ("why=$why33 exe=$(Test-Path -LiteralPath $script:Q4Helper)") }
} else { Sk 'T33-unc' 'Windows-only provider-path semantics' }

# ---------------------------------------------------------------------------
# T34: STRICT port discovery - missing command / failing query are UNREADABLE (refuse),
# a free port is provably empty (Ok), an occupied port is refused. Never "free" on failure.
if ($isWin) {
    $env:QWEN4_TEST_FAKE_LLAMA = ''; $env:QWEN4_TEST_GPU_FREE = '800;700'
    # a) missing Get-NetTCPConnection -> unreadable, prelaunch refuses
    $env:QWEN4_TEST_PORT_NOCMD = '1'
    $poN = Get-Q4PortOwners -Port 18001
    $rN = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
    if (-not $poN.Ok -and $rN.Code -ne 0 -and $rN.Text -match 'unreadable|failing closed') { Ok 'T34a-missing Get-NetTCPConnection: unreadable, start refuses (not "free")' }
    else { Ko 'T34a-nocmd' ("ok=$($poN.Ok) exit=$($rN.Code)") }
    $env:QWEN4_TEST_PORT_NOCMD = ''
    # b) failing query -> unreadable, prelaunch refuses
    $env:QWEN4_TEST_PORT_FAIL = '1'
    $poF = Get-Q4PortOwners -Port 18001
    $rF = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
    if (-not $poF.Ok -and $rF.Code -ne 0 -and $rF.Text -match 'unreadable|failing closed') { Ok 'T34b-failing port query: unreadable, start refuses (not "free")' }
    else { Ko 'T34b-fail' ("ok=$($poF.Ok) exit=$($rF.Code)") }
    $env:QWEN4_TEST_PORT_FAIL = ''
    # c) normal no-listener (REAL query on a free port) -> Ok=true, empty (not unreadable)
    $poFree = Get-Q4PortOwners -Port 18999
    if ($poFree.Ok -and -not $poFree.Owners.Count) { Ok 'T34c-free port: provably no listener (Ok, empty), distinct from unreadable' }
    else { Ko 'T34c-free' ("ok=$($poFree.Ok) owners=$($poFree.Owners.Count) reason=$($poFree.Reason)") }
    # d) occupied listener -> Ok=true with pid; gate refuses, pid only, NO secret echoed
    $env:QWEN4_API_KEY = 'port-secret-never-echoed-7777'
    $env:QWEN4_TEST_PORT_OWNERS = '7777'
    $poOcc = Get-Q4PortOwners -Port 18001
    $rO = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
    if ($poOcc.Ok -and ($poOcc.Owners -contains 7777) -and $rO.Code -ne 0 -and $rO.Text -match 'already listening' -and $rO.Text -match 'pid 7777' -and $rO.Text -notmatch 'port-secret') {
        Ok 'T34d-occupied port: refused, pid only, no secret echoed'
    } else { Ko 'T34d-occupied' ("ok=$($poOcc.Ok) exit=$($rO.Code) leak=$($rO.Text -match 'port-secret')") }
    $env:QWEN4_TEST_PORT_OWNERS = ''; $env:QWEN4_API_KEY = ''
    # e) check reports UNREADABLE honestly on a failing query (read-only)
    $env:QWEN4_TEST_PORT_FAIL = '1'
    $rC = Run2 -Script (Join-Path $win 'check.ps1') -ScriptArgs @()
    if ($rC.Text -match 'UNREADABLE') { Ok 'T34e-check reports unreadable port state honestly (not "nothing on port")' }
    else { Ko 'T34e-check' ("exit=$($rC.Code)") }
    $env:QWEN4_TEST_PORT_FAIL = ''
} else { Sk 'T34-port' 'Windows-only port query semantics' }

# ---------------------------------------------------------------------------
# T35: REAL port classification (review: Get-Q4PortOwners must not read every
# ObjectNotFound as a free port). No seams in the classification path: the real
# provider answers, and a session-local function SHADOWS the cmdlet to throw the
# exact error identities measured on real Windows (2026-12-04, WinPS 5.1):
#   no-match:  ObjectNotFound / CmdletizationQuery_NotFound,Get-NetTCPConnection
#   missing:   ObjectNotFound / CommandNotFoundException (the collision the old
#              category-only catch filed as "free")
# It also opens ONE transient in-process loopback TcpListener (no exe, no service,
# no persistence) so "occupied" and "empty" run through the genuine provider.
if ($isWin) {
    $env:QWEN4_TEST_PORT_OWNERS = ''; $env:QWEN4_TEST_PORT_FAIL = ''; $env:QWEN4_TEST_PORT_NOCMD = ''
    $takenT = @(Get-NetTCPConnection -State Listen | ForEach-Object { [int]$_.LocalPort })
    $tport = 0
    foreach ($c in @(18050..18099)) { if ($takenT -notcontains $c) { $tport = $c; break } }
    if (-not $tport) { Ko 'T35-setup' 'no spare loopback port in 18050..18099' }
    else {
        # b) occupied: real provider, real owner pid
        $listen35 = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $tport)
        try {
            $listen35.Start()
            $poOcc35 = Get-Q4PortOwners -Port $tport
            if ($poOcc35.Ok -and ($poOcc35.Owners -contains [int]$PID)) { Ok 'T35b-occupied (real provider): Ok with the actual owning pid' }
            else { Ko 'T35b-real-occ' ("ok=$($poOcc35.Ok) owners=$($poOcc35.Owners -join ',') pid=$PID") }
        } catch { Ko 'T35b-setup' $_.Exception.Message }
        finally { $listen35.Stop() }
        # c) empty after close: Ok via SUCCESSFUL snapshot + local filter, not an error exemption
        $poE35 = Get-Q4PortOwners -Port $tport
        if ($poE35.Ok -and -not $poE35.Owners.Count -and $poE35.Reason -eq '') { Ok 'T35c-empty (real provider): Ok+empty via snapshot, not via an error exemption' }
        else { Ko 'T35c-real-empty' ("ok=$($poE35.Ok) reason=$($poE35.Reason)") }
        # a) query shape: snapshot must NEVER carry a port filter to the provider
        $script:t35Bound = $null; $script:t35Throw = ''
        function Get-NetTCPConnection {
            [CmdletBinding()]
            param([string]$State, [int]$LocalPort)
            if ($script:t35Throw) {
                if ($script:t35Throw -eq 'nomatch') {
                    $ex = [System.Exception]::new('No matching MSFT_NetTCPConnection objects found by CIM query for instances of the ROOT/StandardCimv2/MSFT_NetTCPConnection class on the  CIM server: SELECT * FROM MSFT_NetTCPConnection  WHERE ((State = 2)). Verify query parameters and retry.')
                    throw [System.Management.Automation.ErrorRecord]::new($ex, 'CmdletizationQuery_NotFound,Get-NetTCPConnection', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'MSFT_NetTCPConnection')
                }
                if ($script:t35Throw -eq 'cmdnotfound') {
                    $ex = [System.Exception]::new("The term 'Get-NetTCPConnection' is not recognized as the name of a cmdlet, function, script file, or operable program.")
                    throw [System.Management.Automation.ErrorRecord]::new($ex, 'CommandNotFoundException', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'Get-NetTCPConnection')
                }
                $ex = [System.UnauthorizedAccessException]::new('Access denied ')
                throw [System.Management.Automation.ErrorRecord]::new($ex, 'HRESULT 0x80070005,Get-NetTCPConnection', [System.Management.Automation.ErrorCategory]::PermissionDenied, 'Get-NetTCPConnection')
            }
            $script:t35Bound = @{ State = $State; LocalPort = $LocalPort }
            return @()
        }
        $poS35 = Get-Q4PortOwners -Port $tport
        if ($poS35.Ok -and -not $script:t35Bound.LocalPort -and $script:t35Bound.State -eq 'Listen') { Ok 'T35a-query shape: unfiltered -State Listen snapshot, no port filter (local filtering only)' }
        else { Ko 'T35a-query-shape' ("ok=$($poS35.Ok) bound=[$($script:t35Bound.State) LocalPort=$($script:t35Bound.LocalPort)]") }
        # d) the MEASURED no-match identity must now be UNREADABLE (old code: "free")
        $script:t35Throw = 'nomatch'
        $poN35 = Get-Q4PortOwners -Port $tport
        if (-not $poN35.Ok -and $poN35.Reason -match 'ObjectNotFound' -and $poN35.Reason -match 'CmdletizationQuery_NotFound') { Ok 'T35d-provider no-match (ObjectNotFound): UNREADABLE, never free' }
        else { Ko 'T35d-nomatch' ("ok=$($poN35.Ok) reason=$($poN35.Reason)") }
        # e) the colliding ObjectNotFound identity (broken/missing cmdlet) -> UNREADABLE
        $script:t35Throw = 'cmdnotfound'
        $poM35 = Get-Q4PortOwners -Port $tport
        if (-not $poM35.Ok -and $poM35.Reason -match 'ObjectNotFound' -and $poM35.Reason -match 'CommandNotFoundException') { Ok 'T35e-CommandNotFound (same ObjectNotFound category): UNREADABLE, not free' }
        else { Ko 'T35e-cmdmissing' ("ok=$($poM35.Ok) reason=$($poM35.Reason)") }
        # f) non-ObjectNotFound provider failure -> UNREADABLE (unchanged behavior, real record)
        $script:t35Throw = 'access'
        $poA35 = Get-Q4PortOwners -Port $tport
        if (-not $poA35.Ok -and $poA35.Reason -match 'PermissionDenied') { Ok 'T35f-access-denied: UNREADABLE' } else { Ko 'T35f-access' ("ok=$($poA35.Ok)") }
        # g) consumer end-to-end WITHOUT seams: a no-match-shaped provider failure makes
        #    the start gate refuse; it must never present the port as free or listening.
        $script:t35Throw = 'nomatch'
        $refG = @(Get-Q4PrelaunchRefusals -Port $tport)
        $script:t35Throw = ''
        Remove-Item Function:Get-NetTCPConnection
        if (@($refG | Where-Object { $_ -match 'state unreadable.*failing closed' }).Count -and -not @($refG | Where-Object { $_ -match 'already listening' }).Count) { Ok 'T35g-start gate on real no-match failure: refuses unreadable, never "free", never "occupied"' }
        else { Ko 'T35g-gate' ($refG -join ' / ') }
    }
} else { Sk 'T35-port-real' 'real-provider port classification requires Windows' }

# ---------------------------------------------------------------------------
# T36: stop no-state attribution (review: an unattributable llama-server -
# unreadable path/argv - must NOT be filed under "foreign"; it is a possible
# server of this tree and refuses, never a success claim). Pure classifier first,
# then the real stop/verify behaviour through the documented FAKE_LLAMA seam.
$apT = @(
    [pscustomobject]@{ Pid = 9101; Name = 'llama-server.exe'; ExePath = (Join-Path $script:Q4Bin 'llama-server.exe'); CommandLine = '-m x --port 8001' },
    [pscustomobject]@{ Pid = 9102; Name = 'llama-server.exe'; ExePath = '';                                       CommandLine = '' },
    [pscustomobject]@{ Pid = 9103; Name = 'llama-server.exe'; ExePath = '';                                       CommandLine = '--port 8001' },
    [pscustomobject]@{ Pid = 9104; Name = 'llama-server.exe'; ExePath = 'C:\ModelServe\llama\llama-server.exe';  CommandLine = '' },
    [pscustomobject]@{ Pid = 9105; Name = 'llama-server.exe'; ExePath = 'C:\ModelServe\llama\llama-server.exe';  CommandLine = '-m y --port 8000' }
)
$attT = Get-Q4LlamaAttribution -Procs $apT
if ($attT.Ours.Count -eq 1 -and $attT.Unattributable.Count -eq 3 -and $attT.Foreign.Count -eq 1 -and
    $attT.Ours[0].Pid -eq 9101 -and $attT.Foreign[0].Pid -eq 9105 -and
    -not (Compare-Object @($attT.Unattributable.Pid) @(9102, 9103, 9104))) {
    Ok 'T36a-attribution unit: under-root=ours; empty path or empty argv=unattributable; readable foreign path+argv=foreign'
} else { Ko 'T36a-attribution' ("ours=$($attT.Ours -join ';') unknown=$($attT.Unattributable.Count) foreign=$($attT.Foreign.Count)") }
if (($attT.Ours.Count + $attT.Unattributable.Count + $attT.Foreign.Count) -eq $apT.Count) { Ok 'T36b-attribution covers every process exactly once' }
else { Ko 'T36b-coverage' 'buckets lost or duplicated processes' }
if ($isWin) {
    Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
    # c) unreadable path, readable argv containing a canary: refuse, no success claim, argv never echoed
    $env:QWEN4_TEST_FAKE_LLAMA = '9102;;-m C:\evil\secret-argv.gguf --port 8001'
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
    if ($r.Code -ne 0 -and $r.Text -match 'unattributable' -and $r.Text -notmatch 'not running' -and $r.Text -notmatch 'secret-argv') { Ok 'T36c-unreadable-path llama: refuses, never claims not-running, argv never echoed' }
    else { Ko 'T36c-nostop-refuse' ("exit=$($r.Code) claim=$($r.Text -match 'not running') leak=$($r.Text -match 'secret-argv')") }
    # d) readable foreign path but UNREADABLE argv: possible server -> refuse, not "foreign"
    $env:QWEN4_TEST_FAKE_LLAMA = '9104;C:\ModelServe\llama\llama-server.exe;'
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
    if ($r.Code -ne 0 -and $r.Text -match 'unattributable' -and $r.Text -notmatch 'not running') { Ok 'T36d-unreadable-argv llama: refused as possible server, never filed foreign' }
    else { Ko 'T36d-argv-unknown' ("exit=$($r.Code) claim=$($r.Text -match 'not running')") }
    # e) readable foreign path AND argv: still provably foreign -> exit 0, reported as such
    $env:QWEN4_TEST_FAKE_LLAMA = '9105;C:\ModelServe\llama\llama-server.exe;-m y --port 8000'
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
    if ($r.Code -eq 0 -and $r.Text -match 'not running' -and $r.Text -match 'provably-foreign' -and $r.Text -notmatch 'unattributable') { Ok 'T36e-provably-foreign llama still passes through (no false refusal)' }
    else { Ko 'T36e-foreign' ("exit=$($r.Code) " + ($r.Text -split "`n" | Select-Object -First 3) -join ' / ') }
    # f) VerifyOnly reports the tri-state honestly
    $env:QWEN4_TEST_FAKE_LLAMA = '9102;;-m C:\evil\secret-argv.gguf --port 8001'
    $r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @('-VerifyOnly')
    if ($r.Code -eq 0 -and $r.Text -match 'unattributable' -and $r.Text -match 'provably foreign' -and $r.Text -notmatch 'secret-argv') { Ok 'T36f-VerifyOnly: unattributable listed separately, never called foreign, argv unechoed' }
    else { Ko 'T36f-verify-tri' ("exit=$($r.Code) leak=$($r.Text -match 'secret-argv')") }
    $env:QWEN4_TEST_FAKE_LLAMA = ''
} else { Sk 'T36-stop-attribution' 'stop behaviour children require Windows mutex semantics' }

# ---------------------------------------------------------------------------
# T37: QWEN4_BIN tracks + qdc disk prompt cache (dry-run argv surface). The default
# track must stay BYTE-IDENTICAL to today's argv; qdc maps to <root>\llama-qdc and
# adds the fork's --cache-disk flags (per-config dir under <root>\cache); any other
# value is refused by every script before anything runs (config Initialize, exit 2).
function Get-DryCmdLine($r) {
    $m = [regex]::Match($r.Text, '(?m)^cmd: (.*)$')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}
$goldCmd = (Join-Path (Join-Path $root 'llama') 'llama-server.exe') + ' ' + (
    '-m {0} -c 32768 -np 1 --load-mode mmap --spec-type none --host 127.0.0.1 --port 8001 --alias qwen4-35b-a3b --jinja -ngl 99 --cache-ram 4096' -f $m1)
Remove-Item Env:LLAMA_ARG_N_CPU_MOE, Env:LLAMA_ARG_KV_OFFLOAD, Env:LLAMA_ARG_MOE_CACHE_MIB -ErrorAction SilentlyContinue
# a) default (unset): golden argv, old record, no cache-disk flags anywhere
$env:QWEN4_BIN = ''
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
$cmdDef = Get-DryCmdLine $r
if ($r.Code -eq 0 -and $cmdDef -eq $goldCmd -and $r.Text -notmatch '--cache-disk' -and $r.Text -match 'DISK=off' -and $r.Text -match 'BIN=fixed') {
    Ok 'T37a-default argv byte-identical to the historical contract (QWEN4_BIN unset)'
} else { Ko 'T37a-default' ("exit=$($r.Code) cmd=[$cmdDef]") }
# b) explicit b12973: same golden line
$env:QWEN4_BIN = 'b12973'
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
if ($r.Code -eq 0 -and (Get-DryCmdLine $r) -eq $goldCmd) { Ok 'T37b-QWEN4_BIN=b12973 explicit: same golden argv' } else { Ko 'T37b-explicit' ("exit=$($r.Code)") }
# c) qdc dry-run: exe under llama-qdc; --cache-disk dir under <root>\cache named by
#    ctx/split/batch-x-ubatch/KV + pin hash; explicit max-size; cache-ram kept (fork needs it)
$env:QWEN4_BIN = 'qdc'; $env:LLAMA_ARG_N_CPU_MOE = '4'
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-Split', '18,24', '-Ubatch', '128', '-Kv', 'q8_0')
$cmdQ = Get-DryCmdLine $r
$dirOk = ($cmdQ.IndexOf((Join-Path $root 'cache'), [StringComparison]::OrdinalIgnoreCase) -ge 0) -and ($cmdQ -match 'q4-ctx32768-18x24-defx128-q8_0-pin[0-9a-f]{8}')
if ($r.Code -eq 0 -and $cmdQ.StartsWith((Join-Path (Join-Path $root 'llama-qdc') 'llama-server.exe'), [StringComparison]::OrdinalIgnoreCase) -and $dirOk -and
    $cmdQ -match '--cache-disk ' -and $cmdQ -match '--cache-disk-max-size 65536' -and $cmdQ -match '--cache-ram 4096' -and
    $r.Text -match 'BIN=qdc' -and $r.Text -match 'DISK=on:q4-ctx32768-18x24-defx128-q8_0-pin') {
    Ok 'T37c-qdc dry-run: llama-qdc exe + per-config --cache-disk dir (ctx/split/ubatch/KV/pin) + max-size'
} else { Ko 'T37c-qdc' ("exit=$($r.Code) cmd=[$cmdQ]") }
$cacheIdQ = ''
$mQ = [regex]::Match($cmdQ, '(?<=pin)[0-9a-f]{8}')
if ($mQ.Success) { $cacheIdQ = $mQ.Value }
if (-not (Test-Path -LiteralPath (Join-Path $root 'cache'))) { Ok 'T37c2-dry-run creates no cache dir' } else { Ko 'T37c2-dir' 'cache root was created during -DryRun' }
# d) ncmoe arrives via LLAMA_ARG_* env (deliberately no serve parameter): it must move the dir
$env:LLAMA_ARG_N_CPU_MOE = '16'
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-Split', '18,24', '-Ubatch', '128', '-Kv', 'q8_0')
$mD = [regex]::Match((Get-DryCmdLine $r), '(?<=pin)[0-9a-f]{8}')
if ($r.Code -eq 0 -and $cacheIdQ -and $mD.Success -and $mD.Value -ne $cacheIdQ) { Ok 'T37d-ncmoe env changes the cache dir (pin hash differs)' }
else { Ko 'T37d-pinhash' ("before=$cacheIdQ after=$(if ($mD.Success) { $mD.Value } else { 'none' }) exit=$($r.Code)") }
$env:LLAMA_ARG_N_CPU_MOE = ''
# e) -NoCacheDisk on qdc: no cache-disk flags at all, record back to off (BIN stays qdc)
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-NoCacheDisk')
if ($r.Code -eq 0 -and (Get-DryCmdLine $r) -notmatch '--cache-disk' -and $r.Text -match 'BIN=qdc' -and $r.Text -match 'DISK=off') { Ok 'T37e-qdc -NoCacheDisk: argv carries no cache-disk flags' } else { Ko 'T37e-nocache' ("exit=$($r.Code)") }
# f) the fork constraint (cache-disk needs cache-ram != 0) is refused explicitly
$r = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun', '-CacheRam', '0')
if ($r.Code -eq 2 -and $r.Text -match 'non-zero RAM cache' -and -not (Get-DryCmdLine $r)) { Ok 'T37f-cache-disk with -CacheRam 0 refused (fork needs cache-ram)' } else { Ko 'T37f-cacheram' ("exit=$($r.Code)") }
# g) start forwards -NoCacheDisk (needs the coexistence gate free; with a real llama-server
#    running this refuses at the gate, same as T8g - recorded honestly either way)
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun', '-NoCacheDisk')
if ($r.Code -eq 0 -and (Get-DryCmdLine $r) -notmatch '--cache-disk') { Ok 'T37g-start -NoCacheDisk forwards to serve' }
else { Ko 'T37g-forward' ("exit=$($r.Code) coexist=$($r.Text -match 'already running')") }
# h) any other QWEN4_BIN value is refused by serve AND start, with nothing assembled
foreach ($bv in @('q4x', 'C:\evil\x.exe', '--cache-disk', 'QDC;calc')) {
    $env:QWEN4_BIN = $bv
    $rs = Run2 -Script (Join-Path $win 'serve.ps1') -ScriptArgs @('-DryRun')
    $rt = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun')
    if ($rs.Code -eq 2 -and $rs.Text -match 'QWEN4_BIN' -and -not (Get-DryCmdLine $rs) -and $rt.Code -ne 0) { Ok ("T37h-QWEN4_BIN refused: '$bv'") }
    else { Ko ("T37h-" + $bv) ("serve=$($rs.Code) start=$($rt.Code)") }
}
$env:QWEN4_BIN = ''
# i) stop attribution works for a qdc-path server even with QWEN4_BIN unset here: the
#    process lives under the root (llama-qdc), so no-state stop must REFUSE as OURS -
#    never file it foreign - and teardown identity is root-based, not track-based.
Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
$env:QWEN4_TEST_FAKE_LLAMA = ("4243;$($script:Q4Root)/llama-qdc/llama-server.exe;-m $($script:Q4Models)/shard-00001.gguf --port 8001 --host 127.0.0.1")
$r = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
if ($r.Code -ne 0 -and $r.Text -match 'no server\.state' -and $r.Text -match 'llama-qdc' -and $r.Text -notmatch 'left running') { Ok 'T37i-qdc server is OURS for stop with QWEN4_BIN unset (refuses, never filed foreign)' }
else { Ko 'T37i-attrib' ("exit=$($r.Code) " + (($r.Text -split "`n" | Select-Object -First 3) -join ' / ')) }
$env:QWEN4_TEST_FAKE_LLAMA = ''
# j) start forwards the MTP knobs to serve. Same either-way honesty as g (a live
#    llama-server on this host refuses at the coexistence gate before serve runs).
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun', '-SpecType', 'draft-mtp', '-SpecNMax', '3', '-BackendSampling')
$cmdJ = [regex]::Match($r.Text, '(?m)^\s*(?:\| )?cmd: (.*)$').Groups[1].Value   # start.ps1 prefixes serve's lines with '  | '
if (($r.Code -eq 0 -and $cmdJ -like '*--spec-type draft-mtp --spec-draft-n-max 3 -bs *') -or $r.Text -match 'already running|already listening') {
    Ok 'T37j-start forwards -SpecType/-SpecNMax/-BackendSampling to serve (or gate refuses honestly)'
} else { Ko 'T37j-mtp-forward' ("exit=$($r.Code) cmd=[$cmdJ]") }
# k) unknown -SpecType dies in start's own binder - nothing is forwarded or assembled
$r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-DryRun', '-SpecType', 'eagle3')
if ($r.Code -ne 0 -and -not (Get-DryCmdLine $r)) { Ok 'T37k-start binder refuses unknown -SpecType' } else { Ko 'T37k-badtype' ("exit=$($r.Code)") }

# ---------------------------------------------------------------------------
# T38: Test-Q4DescendantOf PID-reuse staleness filter (pure unit; the shared
# parentage predicate start/stop/teardown lean on). A real parent is NEVER newer
# than the child that names it, so an edge whose parent is strictly NEWER than
# its child is a reused-PID match (measured: yesterday's NortonUtilitiesUI looked
# like a descendant of a fresh conhost PID) and must NOT count as a descendant.
# Equal or unknown timestamps keep the current behaviour. Get-Q4ProcInfo is
# shadowed with a synthetic table (same technique as T35's provider shadow) so no
# CIM query and no process is touched; the harness's real function is restored.
$origGPI38 = (Get-Item Function:\Get-Q4ProcInfo).ScriptBlock   # the ScriptBlock, not the FunctionInfo: Set-Item with a FunctionInfo value does not reinstate the definition
function Get-Q4ProcInfo {
    param([int]$ProcId)
    $e = $script:t38[$ProcId]
    if ($null -eq $e) { return [pscustomobject]@{ Status = 'gone'; Info = $null } }
    if ($e.fail) { return [pscustomobject]@{ Status = 'unreadable'; Info = $null } }
    $dt = $null
    if ($e.ticks -gt 0) { $dt = [datetime]::new($e.ticks, [System.DateTimeKind]::Utc) }   # Utc Kind: ToUniversalTime().Ticks round-trips exactly
    return [pscustomobject]@{ Status = 'ok'; Info = [pscustomobject]@{ ParentProcessId = $e.parent; CreationDate = $dt } }
}
# 500 (child) names 400 (ancestor). stale: ancestor NEWER than child -> not a descendant.
$script:t38 = @{ 500 = @{ parent = 400; ticks = 1000 }; 400 = @{ parent = 1; ticks = 5000 } }
if ((Test-Q4DescendantOf 500 400) -eq 'no') { Ok 'T38a-stale edge (ancestor newer than child) is NOT a descendant' }
else { Ko 'T38a-stale' (Test-Q4DescendantOf 500 400) }
# real: child NEWER than ancestor -> descendant.
$script:t38 = @{ 500 = @{ parent = 400; ticks = 5000 }; 400 = @{ parent = 1; ticks = 1000 } }
if ((Test-Q4DescendantOf 500 400) -eq 'yes') { Ok 'T38b-real edge (child newer than ancestor) is a descendant' }
else { Ko 'T38b-real' (Test-Q4DescendantOf 500 400) }
# equal timestamps -> descendant (keep current behaviour).
$script:t38 = @{ 500 = @{ parent = 400; ticks = 2000 }; 400 = @{ parent = 1; ticks = 2000 } }
if ((Test-Q4DescendantOf 500 400) -eq 'yes') { Ok 'T38c-equal timestamps keep the descendant verdict' }
else { Ko 'T38c-equal' (Test-Q4DescendantOf 500 400) }
# missing timestamp on the ancestor -> descendant (unknown is not stale).
$script:t38 = @{ 500 = @{ parent = 400; ticks = 5000 }; 400 = @{ parent = 1; ticks = 0 } }
if ((Test-Q4DescendantOf 500 400) -eq 'yes') { Ok 'T38d-unknown ancestor tick keeps the descendant verdict' }
else { Ko 'T38d-missing-anc' (Test-Q4DescendantOf 500 400) }
# missing timestamp on the child -> descendant.
$script:t38 = @{ 500 = @{ parent = 400; ticks = 0 }; 400 = @{ parent = 1; ticks = 1000 } }
if ((Test-Q4DescendantOf 500 400) -eq 'yes') { Ok 'T38e-unknown child tick keeps the descendant verdict' }
else { Ko 'T38e-missing-child' (Test-Q4DescendantOf 500 400) }
# multi-hop: a stale INTERMEDIATE edge (600's parent 500 newer than 600) -> not a descendant
# (proves EVERY hop is checked, not only the final hop to the ancestor).
$script:t38 = @{ 600 = @{ parent = 500; ticks = 6000 }; 500 = @{ parent = 400; ticks = 9000 }; 400 = @{ parent = 1; ticks = 1000 } }
if ((Test-Q4DescendantOf 600 400) -eq 'no') { Ok 'T38f-stale intermediate hop is NOT a descendant' }
else { Ko 'T38f-intermediate' (Test-Q4DescendantOf 600 400) }
# multi-hop: consistent chain (each parent older than its child) -> descendant.
$script:t38 = @{ 600 = @{ parent = 500; ticks = 6000 }; 500 = @{ parent = 400; ticks = 3000 }; 400 = @{ parent = 1; ticks = 1000 } }
if ((Test-Q4DescendantOf 600 400) -eq 'yes') { Ok 'T38g-valid multi-hop chain is a descendant' }
else { Ko 'T38g-chain' (Test-Q4DescendantOf 600 400) }
# ancestor CIM unreadable on the final hop -> 'unreadable' (ambiguous, never a verdict).
$script:t38 = @{ 500 = @{ parent = 400; ticks = 5000 }; 400 = @{ fail = $true } }
if ((Test-Q4DescendantOf 500 400) -eq 'unreadable') { Ok 'T38h-unreadable ancestor on the final hop stays AMBIGUOUS (unreadable)' }
else { Ko 'T38h-unreadable' (Test-Q4DescendantOf 500 400) }
Set-Item Function:\Get-Q4ProcInfo $origGPI38
Remove-Item Variable:\script:t38 -ErrorAction SilentlyContinue

# ---------------------------------------------------------------------------
# T39: graceful qdc stop - dedicated hidden console + Q4Launch 'stop' verb.
# Sender identity and recipient scope are proven directly against a Q4Launch-spawned
# fixture (T39a/b); the flush / timeout / kill-backstop and -Immediate wiring run end
# to end through stop.ps1 against a qdc-PATH fixture chain (T39c/d/e). Windows only;
# all fixtures are the compiled native-fixture.cs under the scratch root - the real
# server is never involved.
if ($nativeOk) {
    $fxB = Join-Path $htDir 'fixture.exe'      # compiled in T26 setup (break surface above)
    # Invoke the sender directly (EAP lowered: 5.1 native-stderr trap; the exit code is
    # the contract, the text is data for the assertions).
    function Invoke-Sender([int]$tPid, [long]$tTicks) {
        $prevE = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $o = & $script:Q4Helper 'stop' "$tPid" "$tTicks" 2>&1
            $code = $LASTEXITCODE
        } finally { $ErrorActionPreference = $prevE }
        $txt = @($o | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { [string]$_ } }) -join ' / '
        return [pscustomobject]@{ Code = $code; Text = $txt }
    }
    # fixture child through the REAL Q4Launch spec path (hidden dedicated console +
    # own process group), resumed and serving.
    function Start-BreakChild {
        param([string]$tag, [string]$marker, [string]$port, [switch]$Ignore)
        $env:Q4_FIXTURE_BREAK_MARKER = $marker
        if ($Ignore) { $env:Q4_FIXTURE_IGNORE_BREAK = '1' } else { Remove-Item Env:Q4_FIXTURE_IGNORE_BREAK -ErrorAction SilentlyContinue }
        $w = Start-Process powershell.exe -ArgumentList @('-NoProfile','-Command','Start-Sleep 120') -PassThru -WindowStyle Hidden
        $spec = New-Helperspec $w.Id $w.StartTime.ToUniversalTime().Ticks $tag $port
        $h = Start-HelperProc $spec
        $pub = $null
        for ($i = 0; $i -lt 100 -and -not $pub; $i++) { Start-Sleep -Milliseconds 100; $pub = Read-Q4LaunchPub -Path (Join-Path $htDir "$tag.pub") }
        if (-not $pub -or -not $pub.Ok) {
            if (-not $h.HasExited) { try { $h.Kill() } catch { } }
            try { if (-not $w.HasExited) { $w.Kill() } } catch { }
            return $null
        }
        $ev = [System.Threading.EventWaitHandle]::OpenExisting("Local\q4-test-resume-$tag"); [void]$ev.Set(); $ev.Dispose()
        Start-Sleep -Milliseconds 400        # child running, attached to its own console
        return @{ w = $w; h = $h; pid = $pub.Pid; ticks = $pub.Ticks }
    }
    function Stop-BreakChild($c) {
        if ($c) {
            if (-not $c.h.HasExited) { try { $c.h.Kill() } catch { } }
            if (-not $c.w.HasExited) { try { $c.w.Kill() } catch { } }
            try { $c.h.Dispose() } catch { }; try { $c.w.Dispose() } catch { }
        }
        Remove-Item Env:Q4_FIXTURE_BREAK_MARKER, Env:Q4_FIXTURE_IGNORE_BREAK -ErrorAction SilentlyContinue
    }
    # a) sender identity: wrong ticks => exit 3, NOTHING sent (child alive, no marker)
    $ca = Start-BreakChild 't39a' (Join-Path $htDir 't39a.break') '18110'
    if (-not $ca) { Ko 'T39a-setup' 'break child not started' }
    else {
        $sa = Invoke-Sender ([int]$ca.pid) ([long]($ca.ticks + 1))
        $aliveA = $false
        try { $pa = [System.Diagnostics.Process]::GetProcessById([int]$ca.pid); $aliveA = -not $pa.HasExited; $pa.Dispose() } catch { }
        if ($sa.Code -eq 3 -and $aliveA -and -not (Test-Path (Join-Path $htDir 't39a.break'))) {
            Ok 'T39a-sender refuses wrong ticks (exit 3): nothing sent, child alive, no marker'
        } else { Ko 'T39a-ticks' ("exit=$($sa.Code) alive=$aliveA") }
        Stop-BreakChild $ca
    }
    # b) recipient scope: ONE CTRL_BREAK with the verified ticks reaches ONLY the
    #    server's own console group. Proof: the fixture writes its marker and exits 0
    #    (helper propagates the code); the SENDER survives with exit 0 (had it received
    #    the event, its default handler would have ended it with 0xC000013A); the WRAPPER
    #    stays alive (different console); an UNRELATED own-console fixture instance (a
    #    second console + group) never sees the event either.
    $markerB = Join-Path $htDir 't39b.break'
    $cb = Start-BreakChild 't39b' $markerB '18111'
    $unMarker = Join-Path $htDir 't39b-unrelated.break'
    $un = $null
    $env:Q4_FIXTURE_BREAK_MARKER = $unMarker; $env:Q4_FIXTURE_IGNORE_BREAK = ''
    $un = Start-Process $fxB -ArgumentList @('--host','127.0.0.1','--port','18112') -PassThru -WindowStyle Hidden
    Remove-Item Env:Q4_FIXTURE_BREAK_MARKER -ErrorAction SilentlyContinue
    if (-not $cb) { Ko 'T39b-setup' 'break child not started' }
    else {
        $sb = Invoke-Sender ([int]$cb.pid) ([long]$cb.ticks)
        $helperExit = $null
        if ($cb.h.WaitForExit(15000)) { $helperExit = $cb.h.ExitCode }
        $wrapperAlive = -not $cb.w.HasExited
        Start-Sleep -Milliseconds 800
        $unAlive = $un -and -not $un.HasExited
        if ($sb.Code -eq 0 -and $helperExit -eq 0 -and (Test-Path $markerB) -and $wrapperAlive -and
            $unAlive -and -not (Test-Path $unMarker)) {
            Ok 'T39b-CTRL_BREAK reaches ONLY the verified server: marker + clean exit 0; sender/wrapper/unrelated console untouched'
        } else { Ko 'T39b-scope' ("send=$($sb.Code) helperExit=$helperExit wrapperAlive=$wrapperAlive un=$unAlive unMarker=$(Test-Path $unMarker)") }
        Stop-BreakChild $cb
    }
    try { if ($un -and -not $un.HasExited) { $un.Kill() } } catch { }
    Remove-Item Env:Q4_FIXTURE_BREAK_MARKER, Env:Q4_FIXTURE_IGNORE_BREAK -ErrorAction SilentlyContinue
    # c/d/e: the FULL chain through stop.ps1 against a qdc-PATH fixture (named
    # llama-server.exe under <root>\llama-qdc so the graceful gate fires; serve -NoVerify
    # skips the fork-commit probe the fixture cannot satisfy).
    $fxQdcDir = Join-Path $root 'llama-qdc'
    New-Item -ItemType Directory -Force -Path $fxQdcDir | Out-Null
    $prevEapX = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    & $csc /nologo /optimize /target:exe /out:"$fxQdcDir\llama-server.exe" (Get-Q4PlainPath (Join-Path $PSScriptRoot 'native-fixture.cs')) 2>&1 | Out-Null
    $fxRc39 = $LASTEXITCODE
    $ErrorActionPreference = $prevEapX
    if ($fxRc39 -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $fxQdcDir 'llama-server.exe'))) {
        Ko 'T39-setup' "qdc fixture compile rc=$fxRc39"
    } else {
        $prevBin = $env:QWEN4_BIN; $prevFlushSeam = $env:QWEN4_TEST_FLUSH_WAIT_MS
        $env:QWEN4_BIN = 'qdc'
        # c) flush CONFIRMED: the fixture self-exits (code 0) on the first CTRL_BREAK;
        #    the default stop must report it, and the kill pass finds nothing to kill.
        $mkC = Join-Path $root 't39c.break'
        Remove-Item -LiteralPath $mkC -Force -ErrorAction SilentlyContinue
        $env:Q4_FIXTURE_BREAK_MARKER = $mkC
        $env:QWEN4_TEST_FLUSH_WAIT_MS = '30000'
        $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-Port', '18010', '-TimeoutSec', '90', '-NoVerify')
        $rd = Read-Q4State
        $srv39c = $(if ($rd.Status -eq 'ok') { [int]$rd.State['server_pid'] } else { 0 })
        if ($r.Code -eq 0 -and $srv39c -gt 0) {
            $rs = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
            $gone39c = Wait-ProcGone $srv39c 8000
            if ($rs.Code -eq 0 -and $rs.Text -match 'flush: CONFIRMED' -and (Test-Path $mkC) -and $gone39c -and
                -not (Test-Path -LiteralPath $script:Q4State)) {
                Ok 'T39c-qdc chain: graceful stop flushed (marker + self-exit), state removed'
            } else { Ko 'T39c-graceful' ("exit=$($rs.Code) gone=$gone39c marker=$(Test-Path $mkC) :: " + (($rs.Text -split "`n" | Select-Object -First 4) -join ' / ')) }
        } else { Ko 'T39c-setup' ("boot exit=$($r.Code) server=$srv39c :: " + (($r.Text -split "`n" | Select-Object -Last 4) -join ' / ')) }
        Remove-Item -LiteralPath $mkC -Force -ErrorAction SilentlyContinue
        # d) child IGNORES the signal: the bounded wait expires, flush is UNCONFIRMED,
        #    and the unchanged verified kill pass completes the stop (state removed).
        $env:Q4_FIXTURE_IGNORE_BREAK = '1'
        $env:QWEN4_TEST_FLUSH_WAIT_MS = '2000'
        $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-Port', '18011', '-TimeoutSec', '90', '-NoVerify')
        $rd = Read-Q4State
        $srv39d = $(if ($rd.Status -eq 'ok') { [int]$rd.State['server_pid'] } else { 0 })
        if ($srv39d -gt 0) {
            $rs = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @()
            $gone39d = Wait-ProcGone $srv39d 8000
            if ($rs.Code -eq 0 -and $rs.Text -match 'flush: UNCONFIRMED' -and $gone39d -and
                -not (Test-Path -LiteralPath $script:Q4State)) {
                Ok 'T39d-signal ignored: UNCONFIRMED after the bounded wait, verified kill backstop completed'
            } else { Ko 'T39d-ignore' ("exit=$($rs.Code) gone=$gone39d :: " + (($rs.Text -split "`n" | Select-Object -First 4) -join ' / ')) }
        } else { Ko 'T39d-setup' ("boot exit=$($r.Code) :: " + (($r.Text -split "`n" | Select-Object -Last 4) -join ' / ')) }
        Remove-Item Env:Q4_FIXTURE_IGNORE_BREAK -ErrorAction SilentlyContinue
        # e) -Immediate (ladder / abort contract): NO CTRL_BREAK is sent even on the
        #    qdc track (marker never written, no flush line), the kill pass alone stops
        #    the verified chain.
        $mkE = Join-Path $root 't39e.break'
        Remove-Item -LiteralPath $mkE -Force -ErrorAction SilentlyContinue
        $env:Q4_FIXTURE_BREAK_MARKER = $mkE
        $env:QWEN4_TEST_FLUSH_WAIT_MS = '30000'
        $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-Port', '18012', '-TimeoutSec', '90', '-NoVerify')
        $rd = Read-Q4State
        $srv39e = $(if ($rd.Status -eq 'ok') { [int]$rd.State['server_pid'] } else { 0 })
        if ($srv39e -gt 0) {
            $rs = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @('-Immediate')
            $gone39e = Wait-ProcGone $srv39e 8000
            if ($rs.Code -eq 0 -and $rs.Text -notmatch 'flush:' -and -not (Test-Path $mkE) -and $gone39e -and
                -not (Test-Path -LiteralPath $script:Q4State)) {
                Ok 'T39e--Immediate: no flush attempt on the qdc track, verified kill only'
            } else { Ko 'T39e-immediate' ("exit=$($rs.Code) marker=$(Test-Path $mkE) :: " + (($rs.Text -split "`n" | Select-Object -First 4) -join ' / ')) }
        } else { Ko 'T39e-setup' ("boot exit=$($r.Code)") }
        Remove-Item -LiteralPath $mkE -Force -ErrorAction SilentlyContinue
        Remove-Item Env:Q4_FIXTURE_BREAK_MARKER -ErrorAction SilentlyContinue
        # f) -Immediate INTERRUPTS a graceful stop that is inside its flush window: a
        #    signal-ignoring fixture + a 180 s seam window would otherwise lock the armed
        #    monitor out of a live server. Background graceful stop; wait until its abort
        #    event exists (proves it is waiting - the event is created before the send);
        #    then stop -Immediate must complete the kill in seconds, and the graceful
        #    holder itself reports 'flush: ABORTED'.
        $env:Q4_FIXTURE_IGNORE_BREAK = '1'
        $env:QWEN4_TEST_FLUSH_WAIT_MS = '180000'
        $r = Run2 -Script (Join-Path $win 'start.ps1') -ScriptArgs @('-Port', '18013', '-TimeoutSec', '90', '-NoVerify')
        $rd = Read-Q4State
        $srv39f = $(if ($rd.Status -eq 'ok') { [int]$rd.State['server_pid'] } else { 0 })
        $tok39f = $(if ($rd.Status -eq 'ok') { "" + $rd.State['run_token'] } else { '' })
        if ($srv39f -gt 0 -and $tok39f -match '^[0-9a-f]{32}$') {
            $bgFLog = Join-Path $root 't39f.graceful.log'
            $bgF = Start-Process powershell.exe -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File', (Join-Path $win 'stop.ps1')) -PassThru -WindowStyle Hidden -RedirectStandardOutput $bgFLog
            $evSeen = $false
            $swF0 = [System.Diagnostics.Stopwatch]::StartNew()
            while ($swF0.ElapsedMilliseconds -lt 30000 -and -not $evSeen) {
                try { $evX = [System.Threading.EventWaitHandle]::OpenExisting("Local\ModelServe-Qwen4-flush-abort-$tok39f"); $evX.Dispose(); $evSeen = $true }
                catch { Start-Sleep -Milliseconds 200 }
            }
            if (-not $evSeen) {
                Ko 'T39f-window' 'graceful stop never entered the flush window (abort event absent for 30 s)'
                $null = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @('-Immediate')   # cleanup only
            }
            else {
                $swF = [System.Diagnostics.Stopwatch]::StartNew()
                $rs = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @('-Immediate')
                $elapsedF = [int]$swF.ElapsedMilliseconds
                $gone39f = Wait-ProcGone $srv39f 8000
                [void]$bgF.WaitForExit(20000)
                $bgOut = "" + (Get-Content -LiteralPath $bgFLog -Raw -ErrorAction SilentlyContinue)
                if ($rs.Code -eq 0 -and $gone39f -and $elapsedF -lt 30000 -and $bgOut -match 'flush: ABORTED') {
                    Ok ("T39f--Immediate interrupts an in-flight flush wait: kill completed in {0} ms (<30 s window was 180 s)" -f $elapsedF)
                } else { Ko 'T39f-abort' ("immediate=$($rs.Code) elapsed=${elapsedF}ms gone=$gone39f bgFlush=$(if ($bgOut -match 'flush: (\S+)') { $matches[1] } else { 'none' }) :: " + (($rs.Text -split "`n" | Select-Object -First 3) -join ' / ')) }
            }
            try { if ($bgF -and -not $bgF.HasExited) { $bgF.Kill() } } catch { }
        } else { Ko 'T39f-setup' ("boot exit=$($r.Code) server=$srv39f") }
        Remove-Item Env:Q4_FIXTURE_IGNORE_BREAK -ErrorAction SilentlyContinue
        # belt: leave nothing of ours recorded for the following sections
        $rdRes = Read-Q4State
        if ($rdRes.Status -eq 'ok') { $null = Run2 -Script (Join-Path $win 'stop.ps1') -ScriptArgs @('-Immediate') }
        $env:QWEN4_BIN = $prevBin
        if ($prevFlushSeam) { $env:QWEN4_TEST_FLUSH_WAIT_MS = $prevFlushSeam } else { Remove-Item Env:QWEN4_TEST_FLUSH_WAIT_MS -ErrorAction SilentlyContinue }
    }
} elseif ($isWin) { Sk 'T39-graceful' 'helper/fixture compilation unavailable' }
else { Sk 'T39-graceful' 'graceful-stop tests require Windows' }

# ---------------------------------------------------------------------------
# T40: own-descendant kill-pass adjudication (real-host PID-reuse fix + the
# ambiguity rule). Pure decision-path test through a session-local SHADOW of
# Get-Q4ProcessInventory (T35/T38 technique) over TWO REAL live processes: a
# verified serve.ps1-wrapper powershell (real CIM identity) and a child whose
# INVENTORY ROW is synthetic - so scan-time CreatedTicks can be (a) unreadable
# (0) => must BLOCK and touch nothing, and (b) valid-but-different => proven
# PID reuse => child counted gone, new owner left ALIVE, teardown proceeds.
# Windows only (needs real CIM wrapper identity).
if ($isWin) {
    $fakeServe = Join-Path $root 't40-child-serve.ps1'
    Set-Content -LiteralPath $fakeServe -Value 'Start-Sleep 300' -Encoding ASCII
    $wT40 = Start-Process powershell.exe -ArgumentList @('-NoProfile','-File', $fakeServe) -PassThru -WindowStyle Hidden
    $xT40 = Start-Process powershell.exe -ArgumentList @('-NoProfile','-File', $fakeServe) -PassThru -WindowStyle Hidden
    Start-Sleep -Milliseconds 600
    $origGPI40 = (Get-Item Function:\Get-Q4ProcessInventory).ScriptBlock   # ScriptBlock, not FunctionInfo (see T38)
    $script:t40W = [int]$wT40.Id; $script:t40X = [int]$xT40.Id; $script:t40Entry = 0; $script:t40Calls = 0
    function Get-Q4ProcessInventory {
        $script:t40Calls++
        if ($script:t40Calls -ge 2) { return @{ Ok = $true; Procs = @(); Reason = '' } }   # final scan: all gone
        $row = [pscustomobject]@{ Pid = $script:t40X; ParentPid = $script:t40W; Name = 'powershell.exe';
            ExePath = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
            CommandLine = ('"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File "{0}"' -f $fakeServe)
            CreatedTicks = $script:t40Entry }
        return @{ Ok = $true; Procs = @($row); Reason = '' }
    }
    $st40 = $null
    $parW = $null
    try { $parW = [int](Get-CimInstance Win32_Process -Filter "ProcessId=$($wT40.Id)" -ErrorAction Stop).ParentProcessId } catch { }
    if ($parW -and $parW -gt 0) {
        $st40 = New-TestState @{ owner_pid = $parW; owner_ticks = (Get-Q4Ticks $parW);
                                 serve_pid = [int]$wT40.Id; serve_ticks = $wT40.StartTime.ToUniversalTime().Ticks;
                                 server_pid = 0; server_ticks = [long]0 }
    } else { $st40 = New-TestState @{ serve_pid = [int]$wT40.Id; serve_ticks = $wT40.StartTime.ToUniversalTime().Ticks;
                                      server_pid = 0; server_ticks = [long]0 } }   # owner fallback = harness pid
    Write-Q4State $st40
    $rd40 = Read-Q4State
    try {
        # a) scan CreatedTicks = 0: identity UNPROVABLE - block, preserve, touch NOTHING
        $script:t40Entry = 0; $script:t40Calls = 0
        $ta = Invoke-Q4VerifiedTeardown -State $rd40.State
        $aAlive = (-not $wT40.HasExited) -and (-not $xT40.HasExited)
        if ($ta.Result -eq 'blocked' -and $ta.Reasons -match 'creation time unreadable' -and $aAlive) {
            Ok 'T40a-unreadable scan row: BLOCKED, state preserved, neither wrapper nor child signalled'
        } else { Ko 'T40a-unreadable' ("result=$($ta.Result) reasons=$($ta.Reasons -join ';') alive=$aAlive") }
        # b) scan row valid but DIFFERENT from the live handle time: proven PID reuse -
        #    old child counts as gone, the new owner is NOT killed, teardown proceeds
        #    (wrapper killed under its held handle, final scan clean) -> exit clean.
        $script:t40Entry = $xT40.StartTime.ToUniversalTime().Ticks + 50000000   # +5 s: valid, clearly different
        $script:t40Calls = 0
        $tb = Invoke-Q4VerifiedTeardown -State $rd40.State
        $xUntouched = -not $xT40.HasExited
        $wKilled = $wT40.WaitForExit(5000)
        if ($tb.Result -eq 'clean' -and ($tb.Stopped -match 'pid reused') -and $xUntouched -and $wKilled) {
            Ok 'T40b-valid-different scan row: proven reuse -> child gone, new owner untouched, teardown clean'
        } else { Ko 'T40b-reuse' ("result=$($tb.Result) stopped=$($tb.Stopped -join ';') xAlive=$xUntouched wGone=$wKilled") }
    } finally {
        Set-Item Function:\Get-Q4ProcessInventory $origGPI40
        try { if (-not $xT40.HasExited) { $xT40.Kill() } } catch { }
        try { if (-not $wT40.HasExited) { $wT40.Kill() } } catch { }
        $xT40.Dispose(); $wT40.Dispose()
        Remove-Item Variable:\script:t40W, Variable:\script:t40X, Variable:\script:t40Entry, Variable:\script:t40Calls -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:Q4State -Force -ErrorAction SilentlyContinue
    }
} else { Sk 'T40-killpass' 'real-CIM wrapper identity requires Windows' }

# ---------------------------------------------------------------------------
# T10: the PINNED manifest itself (checked in a child WITHOUT the test override)
$env:QWEN4_TEST_MODELS_JSON = ''
$r = Run2 -Script (Join-Path $win 'tests\pin-check.ps1') -ScriptArgs @()
if ($r.Code -eq 0) { Ok 'T10-pinned manifests parse (b12973 zips + UD-Q6_K shards)' } else { Ko 'T10-pin' $r.Text }

# ---------------------------------------------------------------------------
Write-Host ("`n{0} passed, {1} failed, {2} skipped" -f $pass, $fail, $skip) -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
# clean ONLY this run's own fixture root (never the scratch base, never anything else);
# retry briefly so async handles (watchers, exiting fixture children) can release first
for ($try = 0; $try -lt 6; $try++) {
    Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
    if (-not (Test-Path -LiteralPath $root)) { break }
    Start-Sleep -Milliseconds 300
}
if ($fail) { exit 1 } else { exit 0 }
