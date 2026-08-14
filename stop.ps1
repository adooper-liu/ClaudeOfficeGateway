param()

$ROOT = $PSScriptRoot
$logFile = "$ROOT\logs\service.log"
"$(Get-Date -Format u) === Stopping service from stop.ps1 ===" | Out-File -FilePath $logFile -Append -Encoding utf8

# 1. Stop Nginx first
Get-Process -Name nginx -ErrorAction SilentlyContinue | ForEach-Object {
    "Stopping nginx PID=$($_.Id)" | Out-File -FilePath $logFile -Append -Encoding utf8
    $_.CloseMainWindow() | Out-Null
    Start-Sleep -Seconds 2
    if (-not $_.HasExited) { Stop-Process -Id $_.Id -Force }
}

# 2. Stop LiteLLM (litellm.exe runs under python, look for python processes on port 8000)
#    and the injector (uvicorn/python on port 8100).
# NOTE: do NOT name this variable $pid — it shadows PowerShell's read-only
# automatic $PID variable and silently fails to assign, which meant this
# block never actually resolved/killed the real target process.
Get-NetTCPConnection -LocalPort 8000, 8100 -ErrorAction SilentlyContinue | ForEach-Object OwningProcess | Select-Object -Unique | ForEach-Object {
    $targetPid = $_
    $p = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
    if ($p) {
        "Stopping process on 8000/8100, PID=$targetPid (process: $($p.ProcessName))" | Out-File -FilePath $logFile -Append -Encoding utf8
        Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue
    }
}

"$(Get-Date -Format u) === Stopped ===" | Out-File -FilePath $logFile -Append -Encoding utf8