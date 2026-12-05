# Disk prompt cache check on the qdc build: do prompts evicted from the RAM cache reach disk and get
# reused after a (hard) stop and restart? Synthetic prompts only. Runs from C:\ModelServe\q4-ladder\.
$ErrorActionPreference = 'Stop'
$env:QWEN4_BIN = 'qdc'; $env:LLAMA_ARG_FIT = 'off'
Remove-Item Env:QWEN4_API_KEY, Env:LLAMA_KV_STREAM, Env:LLAMA_KV_STREAM_STAGE -ErrorAction SilentlyContinue
$q4 = 'C:\ModelServe\qwen4'
$ladder = Join-Path $PSScriptRoot 'q4-ladder.ps1'
function Stop-Q4 { $o = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$q4\win\stop.ps1"; $rc = $LASTEXITCODE; $o | Where-Object { $_ -match 'flush|save' } | Out-Host; if ($rc -ne 0) { throw 'HALT: stop refused' } }
function Start-Q4 {
    $p = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',"$q4\win\start.ps1",'-Ctx','32768','-CacheRam','800','-Bind','loopback' -RedirectStandardOutput "$PSScriptRoot\results\disk-start.log" -RedirectStandardError "$PSScriptRoot\results\disk-start.err"
    $null = $p.Handle; if (-not $p.WaitForExit(600000) -or $p.ExitCode -ne 0) { throw 'start failed' }
}
function Ask([string]$tag) {
    $words = (1..1500 | ForEach-Object { "$tag item $_ colour blue." }) -join ' '
    $body = @{ model='qwen4-35b-a3b'; max_tokens=32; temperature=0; cache_prompt=$true
               messages=@(@{ role='user'; content="$words Reply with the word done." })
               chat_template_kwargs=@{ reasoning_effort='off'; enable_thinking=$false } } | ConvertTo-Json -Depth 6
    $r = Invoke-RestMethod http://127.0.0.1:8001/v1/chat/completions -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 600
    "{0}: prompt_n={1} cache_n={2} reply={3}" -f $tag, $r.timings.prompt_n, $r.timings.cache_n, ([string]$r.choices[0].message.content).Trim()
}
function Show-Cache { Get-ChildItem "$q4\cache" -Directory | Where-Object Name -like 'q4-ctx32768-*' | ForEach-Object { $f = @(Get-ChildItem $_.FullName -File); "cache $($_.Name): files=$($f.Count) bytes=$(($f | Measure-Object Length -Sum).Sum)" } }
$mon = Start-Process powershell.exe -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File',$ladder,'-Mode','Monitor','-Arm','-Seconds','1800','-Label','backstop' -RedirectStandardOutput "$PSScriptRoot\results\backstop.log"
try {
    Stop-Q4; Start-Q4
    Ask 'alpha'; Ask 'bravo'; Ask 'charlie'
    Start-Sleep -Seconds 10; Show-Cache
    Stop-Q4; Show-Cache; Start-Q4
    Ask 'charlie'; Ask 'bravo'; Ask 'alpha'
    Select-String -LiteralPath "$q4\logs\server.err.log" -Pattern 'disk prompt cache|disk cache|restored|from disk' | Select-Object -Last 6 | ForEach-Object { $_.Line }
} finally { Stop-Q4; if (-not $mon.HasExited) { Stop-Process -Id $mon.Id -Force } else { 'BACKSTOP ENDED EARLY'; Get-Content "$PSScriptRoot\results\backstop.log" } }
