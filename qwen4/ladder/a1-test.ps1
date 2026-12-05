# A1 check: q8_0/q4_0 K/V in VRAM with f16 indexer, selected-row decode (LLAMA_QSA_KV_ROWS) off vs on.
# Synthetic text, loopback, stops only its own server. Runs from C:\ModelServe\q4-ladder\.
param([string]$Exe = 'C:\ModelServe\qwen4-build\build-13.4\bin\Release\llama-server.exe', [int]$Ctx = 196608,
      [int]$FillerLines = 15000, [string]$KvV = 'q4_0', [int]$Port = 8099)
$ErrorActionPreference = 'Stop'
$env:LLAMA_ARG_FIT = 'off'; $env:LLAMA_ARG_LOG_VERBOSITY = '4'
Remove-Item Env:LLAMA_KV_STREAM, Env:LLAMA_KV_STREAM_STAGE, Env:LLAMA_KV_STREAM_INDEXER, Env:LLAMA_QSA_TILE, Env:LLAMA_API_KEY -ErrorAction SilentlyContinue
$m = 'C:\ModelServe\qwen4\models\Qwen4-35B-A3B-UD-Q6_K-00001-of-00002.gguf'; $out = "$PSScriptRoot\results"
$sb = New-Object System.Text.StringBuilder; $null = $sb.Append("Remember these three codes: code-a1f3e9, code-77bd02, code-5c0e48.`n")
for ($i = 1; $i -le $FillerLines; $i++) { $null = $sb.Append("filler note $i holds plain words for depth.`n") }
$doc = $sb.ToString()
$q = @{ recall = "`nQuestion: list the three codes given at the very start.`nAnswer:"; long = "`nNow write a detailed story about a lighthouse keeper.`nStory:" }
foreach ($arm in 'off', 'on') {
    $env:LLAMA_QSA_INDEXER_F16 = '1'
    if ($arm -eq 'on') { $env:LLAMA_QSA_KV_ROWS = '1' } else { Remove-Item Env:LLAMA_QSA_KV_ROWS -ErrorAction SilentlyContinue }
    $a = @('-m', $m, '-c', "$Ctx", '-np', '1', '-ngl', '99', '--load-mode', 'mmap', '-ts', '18,24', '-ub', '512', '-ctk', 'q8_0', '-ctv', $KvV, '--host', '127.0.0.1', '--port', "$Port")
    $p = Start-Process $Exe -ArgumentList $a -PassThru -WindowStyle Hidden -RedirectStandardError "$out\a1-$arm.err.log" -RedirectStandardOutput "$out\a1-$arm.out.log"
    try {
        $up = $false
        for ($i = 0; $i -lt 600; $i++) { if ($p.HasExited) { break }; try { $null = Invoke-RestMethod "http://127.0.0.1:$Port/health" -TimeoutSec 2; $up = $true; break } catch { Start-Sleep 1 } }
        if (-not $up) { "$arm : server did not start"; continue }
        "$arm : free " + ((& nvidia-smi.exe --query-gpu=memory.free --format=csv,noheader,nounits) -join ' / ')
        foreach ($k in 'recall', 'long', 'long') {
            $n = $(if ($k -eq 'recall') { 40 } else { 400 })
            $body = @{ prompt = $doc + $q[$k]; n_predict = $n; temperature = 0; cache_prompt = $true; ignore_eos = ($k -eq 'long') } | ConvertTo-Json
            $r = Invoke-RestMethod "http://127.0.0.1:$Port/completion" -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 1800
            $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($r.content))).Substring(0, 11)
            "$arm $k : prompt_n=$($r.timings.prompt_n) prompt=$([Math]::Round($r.timings.prompt_per_second)) decode=$([Math]::Round($r.timings.predicted_per_second,1)) n=$($r.timings.predicted_n) hash=$sha text=$(($r.content -replace "`n",' ').Substring(0, [Math]::Min(90, $r.content.Length)))"
        }
        "$arm : reallocs=$(@(Select-String -LiteralPath "$out\a1-$arm.err.log" -Pattern 'graph reallocation').Count)"
    } finally { if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit(30000) | Out-Null }; Start-Sleep 5 }
}
