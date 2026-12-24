param()
$ErrorActionPreference = 'Stop'

$root   = Split-Path -Parent $MyInvocation.MyCommand.Path      # .../scripts
$source = Join-Path (Split-Path -Parent $root) 'config\strata-qwen4-35b-a3b-gsq-rco-iq3_xxs.json'
$target = Join-Path $env:LOCALAPPDATA 'Strata\install\strata-qwen4-35b-a3b-gsq-rco-iq3_xxs.json'

if (-not (Test-Path -LiteralPath $source)) { throw "Stable config not found: $source" }
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
if (Test-Path -LiteralPath $target) {
    Copy-Item -LiteralPath $target -Destination "$target.bak-before-restore-$stamp" -Force
}
Copy-Item -LiteralPath $source -Destination $target -Force

# Expand %LOCALAPPDATA% placeholders so the shipped config works on any machine.
$text = [IO.File]::ReadAllText($target)
$text = $text.Replace('%LOCALAPPDATA%', $env:LOCALAPPDATA)
[IO.File]::WriteAllText($target, $text, (New-Object System.Text.UTF8Encoding($false)))

$null = Get-Content -LiteralPath $target -Raw | ConvertFrom-Json
Write-Host "Restored run config: $target"
Write-Host "Previous config backup: $target.bak-before-restore-$stamp"
