param([switch]$NoRestart)
$ErrorActionPreference = 'Stop'

$anchor = 'g["usable"], g["problem"] = False, "integrated graphics: Strata uses the NVIDIA card in this computer"'
$marker = 'Strata uses the discrete AMD card in this computer'
$block = @'
        if any(g.get("usable") and not g.get("uma") for g in amd):
            for g in amd:                             # an integrated Radeon beside a discrete Radeon: the engine runs on the discrete card (0.2.41 local fix: keep the iGPU out of the Qwen4 fit and engine check)
                if g.get("uma") and g.get("usable"):
                    g["usable"], g["problem"] = False, "integrated graphics: Strata uses the discrete AMD card in this computer"
'@

$targets = @()
$programControl = Join-Path $env:LOCALAPPDATA 'Programs\Strata\control\tools\strata_mcp.py'
if (Test-Path -LiteralPath $programControl) { $targets += $programControl }
$components = Join-Path $env:LOCALAPPDATA 'Strata\components\control'
if (Test-Path -LiteralPath $components) {
    $active = $null
    try {
        $pointer = Get-Content -LiteralPath (Join-Path $components 'active.json') -Raw | ConvertFrom-Json
        if ($pointer.folder) { $active = Join-Path $components $pointer.folder }
    } catch { }
    if (-not $active -or -not (Test-Path -LiteralPath $active)) {
        $active = Get-ChildItem -LiteralPath $components -Directory |
            Sort-Object { [version]($_.Name -replace '[^0-9.].*$', '') } -Descending |
            Select-Object -First 1 -ExpandProperty FullName
    }
    if ($active) {
        $p = Join-Path $active 'tools\strata_mcp.py'
        if (Test-Path -LiteralPath $p) { $targets += $p }
    }
}

$seen = @{}
$changed = 0
$py = Join-Path $env:LOCALAPPDATA 'Programs\Strata\control\python\python.exe'
foreach ($target in $targets) {
    $full = [IO.Path]::GetFullPath($target)
    if ($seen.ContainsKey($full)) { continue }
    $seen[$full] = $true
    $text = [IO.File]::ReadAllText($full)
    if ($text.Contains($marker)) {
        Write-Host "Already patched: $full"
        continue
    }
    $pos = $text.IndexOf($anchor)
    if ($pos -lt 0) {
        Write-Warning "Anchor not found (Strata code changed); skipped: $full"
        continue
    }
    $nl = $text.IndexOf("`n", $pos)
    if ($nl -lt 0) {
        Write-Warning "No newline after anchor; skipped: $full"
        continue
    }
    Copy-Item -LiteralPath $full -Destination "$full.bak-before-igpu-fix" -Force
    $new = $text.Substring(0, $nl + 1) + $block + "`r`n" + $text.Substring($nl + 1)
    [IO.File]::WriteAllText($full, $new, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $py) {
        & $py -m py_compile $full
        if ($LASTEXITCODE -ne 0) { throw "Python compile failed: $full" }
    }
    $changed++
    Write-Host "Patched: $full"
}

if ($changed -eq 0) { Write-Host 'No Control files needed patching.' }
if (-not $NoRestart) {
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name='python.exe'" |
            Where-Object { $_.CommandLine -match 'strata_mcp\.py' }
        foreach ($proc in $procs) {
            Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue
            Write-Host "Stopped Control process $($proc.ProcessId); Strata restarts it on the next request."
        }
    } catch {
        Write-Warning "Could not restart the Control process automatically; close and reopen Strata."
    }
}
Write-Host 'Done.'
