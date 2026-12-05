# MTP A/B at 32K with the OFFICIAL build, started directly (serve.ps1 forces --spec-type none). Loopback only,
# public repo text as prompts. Runs from C:\ModelServe\q4-ladder\. Stops only the process it started.
param([int]$Ctx = 32768, [int]$Port = 8099, [string]$Arms = 'none,mtp1,mtp2,mtp3',
      [string]$Exe = 'C:\ModelServe\qwen4\llama\llama-server.exe', [string]$Split = '', [int]$Ubatch = 0,
      [switch]$Stream, [int]$FillerLines = 0, [string]$Tag = 'mtp')
$extra = @{ bs1 = '--spec-draft-n-max 1 -bs'; pmin60 = '--spec-draft-p-min 0.6'; pmin75 = '--spec-draft-p-min 0.75'; pmin85 = '--spec-draft-p-min 0.85'; bs = '-bs'; nonebs = '-bs'; pmin75bs = '--spec-draft-p-min 0.75 -bs' }
$ErrorActionPreference = 'Stop'
$env:LLAMA_ARG_FIT = 'off'; $env:LLAMA_ARG_LOG_VERBOSITY = '4'
Remove-Item Env:LLAMA_KV_STREAM, Env:LLAMA_KV_STREAM_STAGE, Env:LLAMA_KV_STREAM_INDEXER, Env:LLAMA_KV_STREAM_STAGE_MAX, Env:LLAMA_QSA_TILE, Env:LLAMA_API_KEY -ErrorAction SilentlyContinue
if ($Stream) { $env:LLAMA_KV_STREAM = '1'; $env:LLAMA_KV_STREAM_STAGE = '1'; $env:LLAMA_KV_STREAM_INDEXER = '1' }
$m = 'C:\ModelServe\qwen4\models\Qwen4-35B-A3B-UD-Q6_K-00001-of-00002.gguf'
$src = $env:QWEN4_REPO   # path of the repo's qwen4 folder (UNC is fine); public text used as prompts
if (-not $src) { throw 'set QWEN4_REPO to the repo qwen4 folder' }
$code = (Get-Content -Raw "$src\win\tests\run-tests.ps1").Substring(0, 80000)
$prose = (Get-Content -Raw "$src\win\README.md")
if ($prose.Length -gt 80000) { $prose = $prose.Substring(0, 80000) }
$codes = "Remember these three codes: code-a1f3e9, code-77bd02, code-5c0e48.`n"
$prompts = [ordered]@{
    code  = $code + "`n`nRewrite the PowerShell function Run2 above with clearer variable names. Output the full function, then repeat the original."
    prose = $prose + "`n`nSummarise the document above in detail, section by section."
    recall = $codes + $prose + "`n`nList the three codes given at the very start, nothing else."
}
if ($FillerLines -gt 0) {
    $sb = New-Object System.Text.StringBuilder; for ($i = 1; $i -le $FillerLines; $i++) { $null = $sb.Append("filler note $i holds plain words for depth.`n") }
    foreach ($k in @($prompts.Keys)) { if ($k -eq 'recall') { $prompts[$k] = $codes + $sb.ToString() + $prose + "`n`nList the three codes given at the very start, nothing else." } else { $prompts[$k] = $sb.ToString() + $prompts[$k] } }
}
function Ask($text, $n) {
    $body = @{ messages = @(@{ role='user'; content=$text }); max_tokens=$n; temperature=0; cache_prompt=$true
               chat_template_kwargs=@{ reasoning_effort='off'; enable_thinking=$false } } | ConvertTo-Json -Depth 6
    Invoke-RestMethod "http://127.0.0.1:$Port/v1/chat/completions" -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 1800
}
function Free { (& nvidia-smi.exe --query-gpu=memory.free --format=csv,noheader,nounits) -join ' / ' }
if (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) { throw "port $Port busy" }
$out = "$PSScriptRoot\results"
foreach ($arm in $Arms.Split(',')) {
    $a = @('-m', $m, '-c', "$Ctx", '-np', '1', '-ngl', '99', '--load-mode', 'mmap', '--host', '127.0.0.1', '--port', "$Port", '--jinja')
    if ($arm -like 'none*') { $a += @('--spec-type', 'none') } elseif ($arm -like 'mtp*') { $a += @('--spec-type', 'draft-mtp', '--spec-draft-n-max', $arm.Substring(3)) } else { $a += @('--spec-type', 'draft-mtp', '--spec-draft-n-max', '2') }
    if ($extra.ContainsKey($arm)) { $a += $extra[$arm].Split(' ') }
    if ($Split) { $a += @('-ts', $Split) }
    if ($Ubatch -gt 0) { $a += @('-ub', "$Ubatch") }
    $p = Start-Process $Exe -ArgumentList $a -PassThru -WindowStyle Hidden -RedirectStandardError "$out\$Tag-$arm.err.log" -RedirectStandardOutput "$out\$Tag-$arm.out.log"
    try {
        $up = $false
        for ($i = 0; $i -lt 600; $i++) { if ($p.HasExited) { break }; try { $null = Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 2; $up = $true; break } catch { Start-Sleep 1 } }
        if (-not $up) { "$arm : server did not start"; continue }
        "$arm : up, free (3080 / 5070 order as listed by nvidia-smi) $(Free)"
        foreach ($k in 'code', 'prose') {
            $null = Ask $prompts[$k] 300
            foreach ($rep in 1..3) {
                $r = Ask $prompts[$k] 300; $t = $r.timings
                "{0} {1} rep{2}: prompt_n={3} cache_n={4} out={5} decode={6:N1} t/s draft={7} accepted={8}" -f $arm, $k, $rep, $t.prompt_n, $t.cache_n, $t.predicted_n, $t.predicted_per_second, $t.draft_n, $t.draft_n_accepted
            }
        }
        $r = Ask $prompts.recall 60
        "$arm recall: " + (([string]$r.choices[0].message.content) -replace "`n", ' ')
        "$arm : free after $(Free)"
        "$arm : reallocs=$(@(Select-String -LiteralPath "$out\$Tag-$arm.err.log" -Pattern 'graph reallocation').Count)"
    } finally { if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit(30000) | Out-Null }; Start-Sleep 5 }
}
