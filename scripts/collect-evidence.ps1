# Tests the whole project and saves proof (text files + screenshots) for the report.
#
# Before running: start Docker Desktop, then "docker compose up -d --build".
# Run:    powershell -ExecutionPolicy Bypass -File scripts\collect-evidence.ps1
# Option: -TestStorage  also deletes the Redis pod in Kubernetes, to prove data survives.

param(
    [string]$OutDir = "docs\evidence",
    [int]$TrafficSeconds = 90,      # minimum; continues until the alert fires (max 4 minutes)
    [switch]$TestStorage
)

Set-Location (Split-Path $PSScriptRoot -Parent)
New-Item -ItemType Directory -Force $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$Temp = Join-Path $env:TEMP ("evidence-" + [guid]::NewGuid())
New-Item -ItemType Directory $Temp | Out-Null
$Api = "http://localhost:8000"
$script:Results = @()

function Add-Result([string]$Name, [bool]$Ok, [string]$Detail = "") {
    $status = if ($Ok) { "PASS" } else { "FAIL" }
    $script:Results += "{0}  {1}  {2}" -f $status, $Name, $Detail
    Write-Host ("  {0}  {1}  {2}" -f $status, $Name, $Detail) -ForegroundColor $(if ($Ok) { "Green" } else { "Red" })
}
function Save-Text([string]$File, $Lines) {
    [IO.File]::WriteAllLines((Join-Path $OutDir $File), [string[]]@($Lines))
}
function Get-Status([string]$Url) { curl.exe -s -m 5 -o NUL -w "%{http_code}" $Url }
function New-Link([string]$Url) {
    Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$Api/shorten" -ContentType "application/json" -Body (@{ url = $Url } | ConvertTo-Json)
}

# ---- 1. Is everything running? ----
Write-Host "`n1. Services"
$pages = [ordered]@{
    "API" = "$Api/health"; "Prometheus" = "http://localhost:9090/-/ready"
    "Grafana" = "http://localhost:3000/api/health"; "Jaeger" = "http://localhost:16686/"
}
foreach ($name in $pages.Keys) { $code = Get-Status $pages[$name]; Add-Result "$name responds" ($code -eq "200") "HTTP $code" }
if ((Get-Status "$Api/health") -ne "200") {
    Write-Host "The API is not running. Start it with: docker compose up -d --build" -ForegroundColor Yellow
    exit 1
}

# ---- 2. Unit tests ----
Write-Host "`n2. Unit tests"
$out = .venv\Scripts\python.exe -m pytest -v
Add-Result "pytest" ($LASTEXITCODE -eq 0) ($out | Select-Object -Last 1)
Save-Text "tests.txt" $out

# ---- 3. API behaviour ----
Write-Host "`n3. API"
$url = "https://example.com/evidence-" + (Get-Date -Format "yyyyMMddHHmmss")
$first = New-Link $url
$second = New-Link $url
$code = ($first.Content | ConvertFrom-Json).code
Add-Result "New URL returns 201" ($first.StatusCode -eq 201) "code $code"
Add-Result "Same URL returns 200 and the same code" (($second.StatusCode -eq 200) -and (($second.Content | ConvertFrom-Json).code -eq $code))
$redirect = curl.exe -s -o NUL -w "%{http_code} %{redirect_url}" "$Api/$code"
Add-Result "Short link redirects" ($redirect -eq "307 $url") $redirect
$stats = Invoke-RestMethod "$Api/stats/$code"
Add-Result "Click was counted" ($stats.clicks -eq 1) "clicks $($stats.clicks)"
Add-Result "Unknown code returns 404" ((Get-Status "$Api/stats/nope99") -eq "404")

# ---- 4. Traffic with deliberate errors, until the alert fires ----
Write-Host "`n4. Traffic (at least $TrafficSeconds seconds, please wait)"
$start = Get-Date; $firing = $false; $n = 0
while ($true) {
    curl.exe -s -o NUL "$Api/$code"
    if (++$n % 8 -eq 0) { curl.exe -s -o NUL "$Api/boom" }
    if ($n % 25 -eq 0) {
        $alerts = (Invoke-RestMethod "http://localhost:9090/api/v1/alerts").data.alerts
        $firing = [bool]($alerts | Where-Object { $_.labels.alertname -eq "HighHttpErrorRate" -and $_.state -eq "firing" })
        $seconds = ((Get-Date) - $start).TotalSeconds
        if (($firing -and $seconds -ge $TrafficSeconds) -or $seconds -ge 240) { break }
    }
    Start-Sleep -Milliseconds 150
}
Add-Result "HighHttpErrorRate alert fires" $firing "$n redirects sent"

# ---- 5. Metrics and logs ----
Write-Host "`n5. Metrics and logs"
curl.exe -s "$Api/metrics" -o (Join-Path $OutDir "metrics.txt")
$target = (Invoke-RestMethod "http://localhost:9090/api/v1/targets").data.activeTargets | Select-Object -First 1
Add-Result "Prometheus reads the API" ($target.health -eq "up") $target.scrapeUrl
$logs = @(docker compose logs api --no-log-prefix --tail 200)
$bad = @($logs | Where-Object { $_ -and $_ -notmatch '^\{.*\}$' })
Add-Result "Every log line is JSON" (($logs.Count -gt 0) -and ($bad.Count -eq 0)) "$($logs.Count) lines, $($bad.Count) plain text"
Save-Text "sample-logs.txt" ($logs | Select-Object -Last 60)

# ---- 6. Kubernetes ----
Write-Host "`n6. Kubernetes"
$ready = kubectl get deployment url-shortener -o "jsonpath={.status.readyReplicas}" --request-timeout=10s
Add-Result "2 app pods ready" ($ready -eq "2") "ready: $ready"
$pvc = kubectl get pvc redis-data -o "jsonpath={.status.phase}" --request-timeout=10s
Add-Result "Redis storage bound" ($pvc -eq "Bound") $pvc
if ($TestStorage) {
    kubectl exec deploy/redis -- redis-cli set evidence-test kept | Out-Null
    Start-Sleep 2
    kubectl delete pod -l app=redis | Out-Null
    kubectl rollout status deployment/redis --timeout=90s | Out-Null
    $value = kubectl exec deploy/redis -- redis-cli get evidence-test
    Add-Result "Data survives a deleted Redis pod" ($value -eq "kept") "value: $value"
    kubectl exec deploy/redis -- redis-cli del evidence-test | Out-Null
}
Save-Text "kubernetes.txt" (kubectl get nodes,deployments,pods,services,pvc -o wide --request-timeout=10s)

# ---- 7. Security reports from the last green pipeline on main ----
Write-Host "`n7. Security reports"
$run = gh run list --branch main --status success --limit 1 --json databaseId,url | ConvertFrom-Json | Select-Object -First 1
if ($run) {
    gh run download $run.databaseId --dir "$Temp\reports"
    Get-ChildItem "$Temp\reports" -Recurse -Filter *.html -ErrorAction SilentlyContinue | Copy-Item -Destination $OutDir -Force
}
foreach ($report in "bandit-report.html", "zap-report.html") { Add-Result $report (Test-Path "$Temp\reports\*\$report") "run $($run.databaseId)" }

# ---- 8. Screenshots ----
Write-Host "`n8. Screenshots"
function Find-Trace([string]$Operation) {
    $now = (Get-Date).ToUniversalTime()
    $query = "query.service_name=url-shortener&query.operation_name=" + [uri]::EscapeDataString($Operation) +
        "&query.start_time_min=" + $now.AddMinutes(-10).ToString("s") + "Z&query.start_time_max=" + $now.ToString("s") + "Z&query.search_depth=1"
    try { (Invoke-RestMethod "http://localhost:16686/api/v3/traces?$query").result.resourceSpans.scopeSpans.spans | Select-Object -First 1 -ExpandProperty traceId } catch { }
}
$local = "file:///" + $OutDir.Replace("\", "/").Replace(" ", "%20")
$shots = [ordered]@{
    "api-docs" = "$Api/docs"
    "prometheus-target-up" = "http://localhost:9090/targets"
    "prometheus-alert-firing" = "http://localhost:9090/alerts"
    "jaeger-traces" = "http://localhost:16686/search?service=url-shortener&limit=20&lookback=1h"
    "jaeger-trace-normal" = "http://localhost:16686/trace/$(Find-Trace 'GET /{code}')"
    "jaeger-trace-error" = "http://localhost:16686/trace/$(Find-Trace 'GET /boom')"
    "bandit-report" = "$local/bandit-report.html"
    "zap-report" = "$local/zap-report.html"
    "pipeline-green" = $run.url
}
$browser = @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe") |
    Where-Object { Test-Path $_ } | Select-Object -First 1
$names = @($shots.Keys)
for ($i = 0; $i -lt $names.Count; $i += 3) {        # 3 at a time, to stay light on memory
    $batch = foreach ($name in $names[$i..([Math]::Min($i + 2, $names.Count - 1))]) {
        $options = "--headless=new --disable-gpu --hide-scrollbars --no-first-run --window-size=1500,950 --virtual-time-budget=12000 " +
            "--user-data-dir=`"$Temp\$name`" --screenshot=`"$Temp\$name.png`" `"$($shots[$name])`""
        Start-Process $browser $options -PassThru -WindowStyle Hidden
    }
    foreach ($process in $batch) { if (-not $process.WaitForExit(45000)) { $process.Kill() } }
}
foreach ($name in $names) {
    $ok = Test-Path "$Temp\$name.png"
    if ($ok) { Copy-Item "$Temp\$name.png" $OutDir -Force }
    Add-Result "$name.png" $ok
}

# ---- Summary ----
Save-Text "summary.txt" (@("Evidence collected on $(Get-Date -Format 'yyyy-MM-dd HH:mm')", "") + $script:Results)
Remove-Item $Temp -Recurse -Force -ErrorAction SilentlyContinue
$failed = @($script:Results | Where-Object { $_ -like "FAIL*" }).Count
Write-Host "`n$($script:Results.Count - $failed) passed, $failed failed. Files are in $OutDir"
Write-Host "Left to do by hand: screenshot your Grafana dashboard (Win+Shift+S) at http://localhost:3000" -ForegroundColor Yellow
exit $failed
