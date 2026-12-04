# Runs q4-ladder.ps1 -Mode Long with a second, independent armed monitor as backstop.
# All arguments are passed to the Long run:  run-long.ps1 -Ctx 262144 -Kv q8_0 -Split 18,24 -Label r2
$ErrorActionPreference = 'Stop'
$ladder = Join-Path $PSScriptRoot 'q4-ladder.ps1'
$log = Join-Path $PSScriptRoot 'results\backstop.log'
New-Item -ItemType Directory -Force -Path (Split-Path $log) | Out-Null
$mon = Start-Process powershell.exe -PassThru -WindowStyle Hidden -RedirectStandardOutput $log -ArgumentList @(
    '-NoProfile','-ExecutionPolicy','Bypass','-File',$ladder,'-Mode','Monitor','-Arm','-Seconds','14400','-Label','backstop')
$null = $mon.Handle
try {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ladder -Mode Long @args
    $rc = $LASTEXITCODE
} finally {
    if ($mon.HasExited) { "BACKSTOP ENDED EARLY (exit $($mon.ExitCode)) - run NOT valid:"; Get-Content $log; $rc = 4
        # the Long child has already written its row; mark that row invalid too
        $sum = Join-Path $PSScriptRoot 'results\summary.jsonl'
        if (Test-Path -LiteralPath $sum) {
            $rows = @(Get-Content -LiteralPath $sum)
            if ($rows.Count -and ($rows[-1] | ConvertFrom-Json).run -and (Get-Item -LiteralPath $sum).LastWriteTime -ge $mon.StartTime) {
                $r = $rows[-1] | ConvertFrom-Json; $r.result = "INVALID-BACKSTOP (run result: $($r.result))"
                $rows[-1] = $r | ConvertTo-Json -Compress; Set-Content -LiteralPath $sum -Value $rows
            }
        }
    }
    else { Stop-Process -Id $mon.Id -Force }
}
exit $rc
