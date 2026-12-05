# Compact indexer check on a real server (synthetic text, 32K): answers after (a) a context edit and
# (b) a disk-cache restore across restart must match a fresh evaluation of the same prompt.
$ErrorActionPreference = 'Stop'
$env:QWEN4_BIN = 'qdc'; $env:LLAMA_ARG_FIT = 'off'; $env:LLAMA_KV_STREAM = '1'; $env:LLAMA_KV_STREAM_INDEXER = '1'
Remove-Item Env:QWEN4_API_KEY, Env:LLAMA_KV_STREAM_STAGE, Env:LLAMA_KV_STREAM_STAGE_MAX -ErrorAction SilentlyContinue
$q4 = 'C:\ModelServe\qwen4'; $ladder = Join-Path $PSScriptRoot 'q4-ladder.ps1'
function Stop-Q4 { $o = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$q4\win\stop.ps1"; $rc = $LASTEXITCODE; $o | Where-Object { $_ -match 'flush|save' } | Out-Host; if ($rc -ne 0) { $o | Out-Host; throw "HALT: stop rc=$rc" } }
function Start-Q4 {
    $p = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',"$q4\win\start.ps1",'-Ctx','32768','-CacheRam','2000','-Split','18,24','-Bind','loopback' -RedirectStandardOutput "$PSScriptRoot\results\idx-start.log" -RedirectStandardError "$PSScriptRoot\results\idx-start.err"
    $null = $p.Handle; if (-not $p.WaitForExit(600000) -or $p.ExitCode -ne 0) { throw 'start failed' }
    Select-String -LiteralPath "$q4\logs\server.err.log" -Pattern 'LLAMA_KV_STREAM_INDEXER' | ForEach-Object { $_.Line }
}
function Doc([string]$tag, [string]$edit) {
    $r = New-Object System.Random(([int][char]$tag[0]))
    $l = for ($i = 1; $i -le 1200; $i++) { $c = $r.Next(100000, 999999); if ($edit -and $i -ge 800 -and $i -le 830) { $c = $c -bxor 5555 }; "$tag record $i has code $c." }
    return ($l -join "`n")
}
function Ask([string]$doc, [string]$tag, [bool]$cache, [string]$name) {
    $q = "`nQuestion: list the codes of record 12, record 815 and record 1150.`nAnswer: record 12 has code"
    $body = @{ prompt = ($doc + $q); n_predict = 40; temperature = 0; cache_prompt = $cache; n_probs = 1 } | ConvertTo-Json
    $r = Invoke-RestMethod http://127.0.0.1:8001/completion -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 600
    $lp = ($r.completion_probabilities | ForEach-Object { $_.logprob } | Measure-Object -Sum).Sum
    "{0}: prompt_n={1} cache_n={2} sumlogprob={3:N4} text={4}" -f $name, $r.timings.prompt_n, $r.timings.cache_n, $lp, ($r.content -replace "`n",' ')
}
$mon = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',$ladder,'-Mode','Monitor','-Arm','-Seconds','2400','-Label','backstop' -RedirectStandardOutput "$PSScriptRoot\results\backstop.log"
try {
    Stop-Q4; Start-Q4
    $a = Doc 'alpha' ''; $ae = Doc 'alpha' 'x'; $b = Doc 'bravo' ''; $c = Doc 'charlie' ''
    Ask $a 'alpha' $false 'A fresh'
    Ask $ae 'alpha' $false 'A-edit fresh'
    Ask $a 'alpha' $true 'A cached'
    Ask $ae 'alpha' $true 'A-edit after A (partial reuse)'
    Ask $b 'bravo' $true 'B'; Ask $c 'charlie' $true 'C'
    Stop-Q4; Start-Q4
    Ask $a 'alpha' $true 'A restored from disk'
    Ask $b 'bravo' $true 'B restored'
    Ask $b 'bravo' $false 'B fresh'
} finally { Stop-Q4; if (-not $mon.HasExited) { Stop-Process -Id $mon.Id -Force } else { 'BACKSTOP ENDED EARLY'; Get-Content "$PSScriptRoot\results\backstop.log" } }
