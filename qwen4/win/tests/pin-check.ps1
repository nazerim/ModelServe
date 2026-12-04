<#
  qwen4/win/tests/pin-check.ps1  -  assert the PINNED manifest in config.ps1 parses to
  sane, complete values, without the test override (run with QWEN4_TEST_MODELS_JSON unset).
  This is not a checksum of the binaries (that is install.ps1's job against these values);
  it catches manifest-editing mistakes: wrong lengths, missing fields, non-official hosts.
#>
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'config.ps1')
Initialize-Q4Deployment

$bad = @()
if ($script:Q4Build -ne 'b12973') { $bad += "build pin is $($script:Q4Build), not b12973" }
if ($script:Q4Assets.Count -ne 2) { $bad += "expected 2 pinned assets, got $($script:Q4Assets.Count)" }
foreach ($a in $script:Q4Assets) {
    if ("" + $a.Sha256 -notmatch '^[0-9a-f]{64}$') { $bad += "asset $($a.File): sha256 not 64-hex" }
    if ([long]$a.Size -le 0) { $bad += "asset $($a.File): bad size" }
    if ("" + $a.Url -notmatch '^https://github\.com/ggml-org/llama\.cpp/releases/download/b12973/') { $bad += "asset $($a.File): url not official" }
}
if ($script:Q4ModelFiles.Count -ne 2) { $bad += "expected 2 UD-Q6_K shards, got $($script:Q4ModelFiles.Count)" }
$total = [long]0
foreach ($m in $script:Q4ModelFiles) {
    if ("" + $m.Sha256 -notmatch '^[0-9a-f]{64}$') { $bad += "model $($m.File): sha256 not 64-hex" }
    if ([long]$m.Size -le 0) { $bad += "model $($m.File): bad size" }
    if ("" + $m.Url -notmatch '^https://huggingface\.co/unsloth/Qwen4-35B-A3B-GGUF/resolve/main/UD-Q6_K/') { $bad += "model $($m.File): url not the pinned repo path" }
    $total += [long]$m.Size
}
if ($total -ne 50947469600) { $bad += ("shard total {0} != 50947469600 (47.45 GiB)" -f $total) }
if ($script:Q4Port -ne 8001) { $bad += "port must be 8001" }
if ($script:Q4ExpectedGpus -ne 2) { $bad += "expected GPU count must be 2 (this box)" }
if ($script:Q4Defaults.Ctx -ne 32768) { $bad += "default ctx must be 32768" }
if ($script:Q4Defaults.Np -ne 1) { $bad += "default slots must be 1" }
if ($script:Q4Defaults.Spec -ne 'none') { $bad += "default spec must be none" }
if ($script:Q4Defaults.GpuFloorMiB -ne 512) { $bad += "GPU floor must be 512 MiB" }

# Surface check on serve.ps1: the knobs the review required gone must STAY gone,
# and the ownership knob must EXIST with its strict shape.
$cmd = Get-Command (Join-Path (Split-Path -Parent $PSScriptRoot) 'serve.ps1')
foreach ($p in @('ExtraArgs','ModelDir','Bin','Npred','Spec','CacheDir','CacheMax','NoCacheDir','Track','ServerLog')) {
    if ($cmd.Parameters.Keys -contains $p) { $bad += "serve.ps1 exposes banned parameter -$p" }
}
if (-not $cmd.Parameters.Keys -contains 'RunToken') { $bad += 'serve.ps1 lost the RunToken ownership parameter' }

if ($bad.Count) { $bad | ForEach-Object { Write-Host ("BAD: " + $_) -ForegroundColor Red }; exit 1 }
Write-Host ("pin manifest ok: build {0}, {1} assets, {2} shards, total {3:N0} bytes" -f $script:Q4Build, $script:Q4Assets.Count, $script:Q4ModelFiles.Count, $total)
exit 0
