# ============================================================
# ShopEase — Multi-Threaded Load Generator (Siege Equivalent)
# Measures Availability %, Throughput (req/s), Successful /
# Failed transactions, and Mean / P95 response latency.
# ============================================================

param(
    [int]$Threads = 25,
    [int]$DurationSeconds = 0,   # 0 = run until Ctrl + C
    [string]$Url = "http://localhost:5000/"
)

$durationLabel = if ($DurationSeconds -gt 0) { "${DurationSeconds}s" } else { "continuous (Ctrl+C to stop)" }
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  ShopEase — Multi-Threaded HTTP Load Generator" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  Target URL  : $Url" -ForegroundColor White
Write-Host "  Concurrency : $Threads parallel threads" -ForegroundColor White
Write-Host "  Duration    : $durationLabel" -ForegroundColor White
Write-Host ""

$stats = [hashtable]::Synchronized(@{
    Ok   = [long]0
    Fail = [long]0
    Stop = $false
})
$latencies = New-Object 'System.Collections.Concurrent.ConcurrentQueue[double]'

$runspacePool = [runspacefactory]::CreateRunspacePool(1, $Threads)
$runspacePool.Open()

$scriptBlock = {
    param($target, $sharedStats, $latQueue)
    $client = New-Object System.Net.WebClient
    $sw = New-Object System.Diagnostics.Stopwatch
    while (-not $sharedStats.Stop) {
        $sw.Restart()
        try {
            $null = $client.DownloadString($target)
            $sw.Stop()
            $latQueue.Enqueue($sw.Elapsed.TotalMilliseconds)
            [System.Threading.Monitor]::Enter($sharedStats)
            try { $sharedStats.Ok++ } finally { [System.Threading.Monitor]::Exit($sharedStats) }
        } catch {
            $sw.Stop()
            [System.Threading.Monitor]::Enter($sharedStats)
            try { $sharedStats.Fail++ } finally { [System.Threading.Monitor]::Exit($sharedStats) }
            Start-Sleep -Milliseconds 50
        }
    }
    $client.Dispose()
}

$tasks = @()
for ($i = 0; $i -lt $Threads; $i++) {
    $ps = [powershell]::Create()
    $ps.RunspacePool = $runspacePool
    $null = $ps.AddScript($scriptBlock).AddArgument($Url).AddArgument($stats).AddArgument($latencies)
    $tasks += [PSCustomObject]@{
        Pipe  = $ps
        Async = $ps.BeginInvoke()
    }
}

$totalTimer = [System.Diagnostics.Stopwatch]::StartNew()

try {
    while ($true) {
        Start-Sleep -Seconds 5
        $elapsed = [Math]::Max(0.1, $totalTimer.Elapsed.TotalSeconds)
        $ok = $stats.Ok
        $fail = $stats.Fail
        $tot = $ok + $fail
        $avail = if ($tot -gt 0) { [Math]::Round(($ok / $tot) * 100, 2) } else { 0.0 }
        $rps = [Math]::Round($ok / $elapsed, 2)
        Write-Host ("[{0,5:N0}s] OK={1}  Failed={2}  Avail={3:N2}%  Rate={4:N1} req/s" -f $elapsed, $ok, $fail, $avail, $rps) -ForegroundColor Gray

        if ($DurationSeconds -gt 0 -and $elapsed -ge $DurationSeconds) {
            break
        }
    }
} finally {
    $stats.Stop = $true
    $totalTimer.Stop()
    Write-Host "`nStopping worker threads and compiling report..." -ForegroundColor Yellow

    foreach ($t in $tasks) {
        try { $null = $t.Pipe.EndInvoke($t.Async) } catch {}
        $t.Pipe.Dispose()
    }
    $runspacePool.Close()
    $runspacePool.Dispose()

    $elapsedSec = [Math]::Max(0.01, $totalTimer.Elapsed.TotalSeconds)
    $ok = $stats.Ok
    $fail = $stats.Fail
    $total = $ok + $fail
    $availability = if ($total -gt 0) { ($ok / $total) * 100.0 } else { 0.0 }
    $throughput = $ok / $elapsedSec

    $latList = $latencies.ToArray()
    $meanMs = 0.0
    $p95Ms = 0.0
    if ($latList.Length -gt 0) {
        [Array]::Sort($latList)
        $sum = 0.0
        foreach ($v in $latList) { $sum += $v }
        $meanMs = $sum / $latList.Length
        $p95Idx = [Math]::Min($latList.Length - 1, [int][Math]::Floor(0.95 * $latList.Length))
        $p95Ms = $latList[$p95Idx]
    }

    Write-Host ""
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host "  LOAD TEST SUMMARY (Siege-Equivalent Metrics)" -ForegroundColor Cyan
    Write-Host "============================================================" -ForegroundColor Cyan
    Write-Host ("  Transactions       : {0} hits ({1} OK, {2} failed)" -f $total, $ok, $fail) -ForegroundColor White
    Write-Host ("  Availability       : {0:N2}%" -f $availability) -ForegroundColor Green
    Write-Host ("  Elapsed time       : {0:N2} secs" -f $elapsedSec) -ForegroundColor White
    Write-Host ("  Transaction rate   : {0:N2} trans/sec" -f $throughput) -ForegroundColor Green
    Write-Host ("  Response time avg  : {0:N2} ms" -f $meanMs) -ForegroundColor White
    Write-Host ("  Response time P95  : {0:N2} ms" -f $p95Ms) -ForegroundColor Yellow
    Write-Host ("  Concurrency        : {0} threads" -f $Threads) -ForegroundColor White
    Write-Host "============================================================" -ForegroundColor Cyan
}
