# ============================================================
# ScaleIt / ShopEase — Windows Monitoring & Control Server
# Exposes ShopEase (:5000), Prometheus (:9090), Grafana (:3000),
# and ScaleIt Dashboard + REST API (:8888) on localhost.
# Press Ctrl + C to stop cleanly.
# ============================================================

$ErrorActionPreference = 'Continue'
$projectRoot = Split-Path -Parent $PSScriptRoot
$monitorHtmlPath = Join-Path $PSScriptRoot "monitor.html"

$pfState = [hashtable]::Synchronized(@{
    Stop    = $false
    Entries = (New-Object System.Collections.ArrayList)
})

function Test-PortListening {
    param([int]$Port)
    $match = netstat -ano | Select-String ":$Port\s+.*LISTENING"
    return [bool]$match
}

function Start-PortForwardProcess {
    param([hashtable]$Entry)
    $outFile = Join-Path $env:TEMP "shopease-pf-$($Entry.LocalPort).out.log"
    $errFile = Join-Path $env:TEMP "shopease-pf-$($Entry.LocalPort).err.log"
    $proc = Start-Process -FilePath "kubectl" `
        -ArgumentList "port-forward", "-n", $Entry.Namespace, $Entry.Target, "$($Entry.LocalPort):$($Entry.RemotePort)" `
        -RedirectStandardOutput $outFile `
        -RedirectStandardError $errFile `
        -PassThru -WindowStyle Hidden
    $Entry.Proc = $proc
    return $proc
}

function Start-PortForwardIfFree {
    param(
        [string]$Namespace,
        [string]$Target,
        [int]$LocalPort,
        [int]$RemotePort,
        [string]$Label
    )
    if (Test-PortListening -Port $LocalPort) {
        Write-Host "  [reuse] $Label already listening on http://localhost:$LocalPort" -ForegroundColor DarkYellow
        return
    }
    $entry = [hashtable]::Synchronized(@{
        Namespace  = $Namespace
        Target     = $Target
        LocalPort  = $LocalPort
        RemotePort = $RemotePort
        Label      = $Label
        Managed    = $true
        Proc       = $null
    })
    $proc = Start-PortForwardProcess -Entry $entry
    [void]$pfState.Entries.Add($entry)
    Write-Host "  [started] $Label -> http://localhost:$LocalPort (PID $($proc.Id))" -ForegroundColor Green
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "   ScaleIt - Self-Healing Infrastructure Platform" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "Starting Kubernetes port-forwards..." -ForegroundColor Yellow

Start-PortForwardIfFree -Namespace "default" -Target "svc/shopease-service" -LocalPort 5000 -RemotePort 80 -Label "ShopEase Storefront"

$promSvc = kubectl get svc -n monitoring prometheus-kube-prometheus-prometheus -o name 2>$null
if ($promSvc) {
    Start-PortForwardIfFree -Namespace "monitoring" -Target "svc/prometheus-kube-prometheus-prometheus" -LocalPort 9090 -RemotePort 9090 -Label "Prometheus UI"
} else {
    Write-Host "  [skip] Prometheus service not found in 'monitoring' namespace" -ForegroundColor Yellow
}

$grafSvc = kubectl get svc -n monitoring prometheus-grafana -o name 2>$null
if ($grafSvc) {
    Start-PortForwardIfFree -Namespace "monitoring" -Target "svc/prometheus-grafana" -LocalPort 3000 -RemotePort 80 -Label "Grafana UI"
} else {
    Write-Host "  [skip] Grafana service not found in 'monitoring' namespace" -ForegroundColor Yellow
}

Start-Sleep -Seconds 2

$grafanaPass = "<not found>"
$b64 = kubectl get secret -n monitoring prometheus-grafana -o jsonpath="{.data.admin-password}" 2>$null
if ($b64) {
    try {
        $grafanaPass = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($b64.Trim()))
    } catch {}
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  ScaleIt UI     : http://localhost:8888" -ForegroundColor Green
Write-Host "  ShopEase App   : http://localhost:5000" -ForegroundColor Green
Write-Host "  Prometheus     : http://localhost:9090" -ForegroundColor Green
Write-Host "  Grafana Home   : http://localhost:3000  (admin / $grafanaPass)" -ForegroundColor Green
Write-Host "  Grafana Dash   : http://localhost:3000/d/shopease-autoscaler" -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "Press Ctrl + C in this window to stop all port-forwards." -ForegroundColor Yellow

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:8888/")
$listenerStarted = $false

$loadState = [hashtable]::Synchronized(@{
    Running    = $false
    Stop       = $false
    Threads    = 0
    Duration   = 0
    Ok         = [long]0
    Fail       = [long]0
    StartedAt  = $null
    EndedAt    = $null
    Pool       = $null
    Tasks      = @()
    Latencies  = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[double]')
})

$scalerConfig = [hashtable]::Synchronized(@{
    MinReplicas = 1
    MaxReplicas = 4
    TargetCpu   = 35
    Enabled     = $true
})

function Stop-BrowserLoadTest {
    if (-not $loadState.Running -and -not $loadState.Pool) { return }
    $loadState.Stop = $true
    foreach ($t in $loadState.Tasks) {
        try { $null = $t.Pipe.EndInvoke($t.Async) } catch {}
        try { $t.Pipe.Dispose() } catch {}
    }
    if ($loadState.Pool) {
        try { $loadState.Pool.Close() } catch {}
        try { $loadState.Pool.Dispose() } catch {}
    }
    $loadState.Tasks = @()
    $loadState.Pool = $null
    $loadState.Running = $false
    if (-not $loadState.EndedAt) { $loadState.EndedAt = Get-Date }
}

function Reset-BrowserLoadTest {
    Stop-BrowserLoadTest
    $loadState.Ok = [long]0
    $loadState.Fail = [long]0
    $loadState.Threads = 0
    $loadState.Duration = 0
    $loadState.StartedAt = $null
    $loadState.EndedAt = $null
    $loadState.Latencies = New-Object 'System.Collections.Concurrent.ConcurrentQueue[double]'
}

function Start-BrowserLoadTest {
    param([int]$Threads = 50, [int]$Duration = 0)
    if ($loadState.Running) { return }
    $Threads = [Math]::Max(1, [Math]::Min(200, $Threads))
    $loadState.Stop = $false
    $loadState.Ok = [long]0
    $loadState.Fail = [long]0
    $loadState.Threads = $Threads
    $loadState.Duration = $Duration
    $loadState.StartedAt = Get-Date
    $loadState.EndedAt = $null
    $loadState.Latencies = New-Object 'System.Collections.Concurrent.ConcurrentQueue[double]'

    $pool = [runspacefactory]::CreateRunspacePool(1, $Threads)
    $pool.Open()
    $sb = {
        param($target, $st, $durSec)
        $client = New-Object System.Net.WebClient
        $sw = New-Object System.Diagnostics.Stopwatch
        $runWatch = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not $st.Stop) {
            if ($durSec -gt 0 -and $runWatch.Elapsed.TotalSeconds -ge $durSec) {
                $st.Stop = $true
                $st.Running = $false
                $st.EndedAt = Get-Date
                break
            }
            $sw.Restart()
            try {
                $null = $client.DownloadString($target)
                $sw.Stop()
                $st.Latencies.Enqueue($sw.Elapsed.TotalMilliseconds)
                [System.Threading.Monitor]::Enter($st)
                try { $st.Ok++ } finally { [System.Threading.Monitor]::Exit($st) }
            } catch {
                $sw.Stop()
                [System.Threading.Monitor]::Enter($st)
                try { $st.Fail++ } finally { [System.Threading.Monitor]::Exit($st) }
                Start-Sleep -Milliseconds 50
            }
        }
        $client.Dispose()
    }
    $tasks = @()
    for ($i = 0; $i -lt $Threads; $i++) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        $null = $ps.AddScript($sb).AddArgument("http://localhost:5000/").AddArgument($loadState).AddArgument($Duration)
        $tasks += [PSCustomObject]@{ Pipe = $ps; Async = $ps.BeginInvoke() }
    }
    $loadState.Pool = $pool
    $loadState.Tasks = $tasks
    $loadState.Running = $true
}

function Get-LoadTestSummary {
    if ($loadState.Running -and $loadState.Duration -gt 0 -and $loadState.StartedAt) {
        if (((Get-Date) - $loadState.StartedAt).TotalSeconds -ge $loadState.Duration) {
            Stop-BrowserLoadTest
        }
    } elseif (-not $loadState.Running -and $loadState.Pool) {
        Stop-BrowserLoadTest
    }
    $ok = $loadState.Ok
    $fail = $loadState.Fail
    $tot = $ok + $fail
    $endTime = if ($loadState.Running -or -not $loadState.EndedAt) { Get-Date } else { $loadState.EndedAt }
    $elapsed = if ($loadState.StartedAt) { [Math]::Max(0.1, ($endTime - $loadState.StartedAt).TotalSeconds) } else { 0.0 }
    $avail = if ($tot -gt 0) { ($ok / $tot) * 100.0 } else { 100.0 }
    $errRate = if ($tot -gt 0) { ($fail / $tot) * 100.0 } else { 0.0 }
    $rps = if ($elapsed -gt 0) { $ok / $elapsed } else { 0.0 }
    $arr = $loadState.Latencies.ToArray()
    $meanMs = 0.0; $p95Ms = 0.0
    if ($arr.Length -gt 0) {
        [Array]::Sort($arr)
        $sum = 0.0; foreach ($v in $arr) { $sum += $v }
        $meanMs = $sum / $arr.Length
        $p95Ms = $arr[[Math]::Min($arr.Length - 1, [int][Math]::Floor(0.95 * $arr.Length))]
    }
    return @{
        running      = $loadState.Running
        threads      = $loadState.Threads
        duration     = $loadState.Duration
        ok           = $ok
        fail         = $fail
        total        = $tot
        availability = [Math]::Round($avail, 2)
        errorRate    = [Math]::Round($errRate, 2)
        rps          = [Math]::Round($rps, 2)
        meanMs       = [Math]::Round($meanMs, 1)
        p95Ms        = [Math]::Round($p95Ms, 1)
        elapsed      = [Math]::Round($elapsed, 1)
    } | ConvertTo-Json -Compress
}

function Send-JsonResponse {
    param($Res, [string]$Json, [int]$Code = 200)
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Json)
        $Res.ContentType = "application/json; charset=utf-8"
        $Res.Headers.Add("Access-Control-Allow-Origin", "*")
        $Res.StatusCode = $Code
        $Res.OutputStream.Write($bytes, 0, $bytes.Length)
    } catch {}
}

function Get-QueryParam {
    param([string]$RawUrl, [string]$Key, [string]$Default = "")
    if ($RawUrl -match "[?&]${Key}=([^&]+)") {
        return [uri]::UnescapeDataString($Matches[1])
    }
    return $Default
}

try {
    # Auto-reconnect port-forwards if a backing pod is killed during fault-injection / self-healing
    $pfWatcher = [powershell]::Create()
    $null = $pfWatcher.AddScript({
        param($state)
        while (-not $state.Stop) {
            foreach ($entry in @($state.Entries)) {
                if ($state.Stop) { break }
                if (-not $entry.Managed) { continue }
                $exited = ($null -eq $entry.Proc) -or $entry.Proc.HasExited
                if ($exited) {
                    $outFile = Join-Path $env:TEMP "shopease-pf-$($entry.LocalPort).out.log"
                    $errFile = Join-Path $env:TEMP "shopease-pf-$($entry.LocalPort).err.log"
                    try {
                        $proc = Start-Process -FilePath "kubectl" `
                            -ArgumentList "port-forward", "-n", $entry.Namespace, $entry.Target, "$($entry.LocalPort):$($entry.RemotePort)" `
                            -RedirectStandardOutput $outFile `
                            -RedirectStandardError $errFile `
                            -PassThru -WindowStyle Hidden
                        $entry.Proc = $proc
                    } catch {}
                }
            }
            Start-Sleep -Milliseconds 1200
        }
    }).AddArgument($pfState)
    $pfWatcherAsync = $pfWatcher.BeginInvoke()

    $listener.Start()
    $listenerStarted = $true
    $webClient = New-Object System.Net.WebClient
    Write-Host "Opening http://localhost:8888 in your browser..." -ForegroundColor Green
    Start-Process "http://localhost:8888"

    while ($listener.IsListening) {
        $context = $listener.GetContext()
        $req = $context.Request
        $res = $context.Response
        try {
            $pathAndQuery = $req.RawUrl
            $pathOnly = ($pathAndQuery -split '\?')[0]

            if ($pathOnly -eq "/" -or $pathOnly -eq "/monitor.html") {
                if (Test-Path $monitorHtmlPath) {
                    $bytes = [System.IO.File]::ReadAllBytes($monitorHtmlPath)
                    $res.ContentType = "text/html; charset=utf-8"
                    $res.StatusCode = 200
                    $res.OutputStream.Write($bytes, 0, $bytes.Length)
                } else {
                    $res.StatusCode = 404
                }
            } elseif ($pathOnly -eq "/api/load-test/start") {
                $t = [int](Get-QueryParam $pathAndQuery "threads" "50")
                $d = [int](Get-QueryParam $pathAndQuery "duration" "0")
                Start-BrowserLoadTest -Threads $t -Duration $d
                Send-JsonResponse -Res $res -Json (Get-LoadTestSummary)
            } elseif ($pathOnly -eq "/api/load-test/stop") {
                Stop-BrowserLoadTest
                Send-JsonResponse -Res $res -Json (Get-LoadTestSummary)
            } elseif ($pathOnly -eq "/api/load-test/reset") {
                Reset-BrowserLoadTest
                Send-JsonResponse -Res $res -Json (Get-LoadTestSummary)
            } elseif ($pathOnly -eq "/api/load-test/status") {
                Send-JsonResponse -Res $res -Json (Get-LoadTestSummary)
            } elseif ($pathOnly -eq "/api/scaler-logs") {
                $rawLogs = kubectl logs deployment/shopease-scaler --tail=80 2>$null
                Send-JsonResponse -Res $res -Json (@{ ok = [bool]$rawLogs; lines = @($rawLogs) } | ConvertTo-Json -Compress)
            } elseif ($pathOnly -eq "/api/pod-logs") {
                $podName = Get-QueryParam $pathAndQuery "pod" ""
                $ns = Get-QueryParam $pathAndQuery "ns" "default"
                $tail = Get-QueryParam $pathAndQuery "tail" "80"
                if ($podName -match '^[a-z0-9-]+$' -and $ns -match '^[a-z0-9-]+$') {
                    $logs = kubectl logs $podName -n $ns --tail=$tail 2>&1
                    Send-JsonResponse -Res $res -Json (@{ ok = ($LASTEXITCODE -eq 0); lines = @($logs | ForEach-Object { $_.ToString() }) } | ConvertTo-Json -Compress)
                } else {
                    Send-JsonResponse -Res $res -Json '{"ok":false,"lines":["Invalid pod or namespace"]}' -Code 400
                }
            } elseif ($pathOnly -eq "/api/pods/fault-inject") {
                $podName = Get-QueryParam $pathAndQuery "pod" ""
                $ns = Get-QueryParam $pathAndQuery "ns" "default"
                if ($podName -match '^[a-z0-9-]+$' -and $ns -match '^[a-z0-9-]+$') {
                    $out = kubectl delete pod $podName -n $ns --wait=false 2>&1
                    Send-JsonResponse -Res $res -Json (@{ ok = ($LASTEXITCODE -eq 0); message = ($out | Out-String).Trim() } | ConvertTo-Json -Compress)
                } else {
                    Send-JsonResponse -Res $res -Json '{"ok":false,"message":"Invalid pod name"}' -Code 400
                }
            } elseif ($pathOnly -eq "/api/scaling/config") {
                $minR = [int](Get-QueryParam $pathAndQuery "min" "$($scalerConfig.MinReplicas)")
                $maxR = [int](Get-QueryParam $pathAndQuery "max" "$($scalerConfig.MaxReplicas)")
                $tgt = [int](Get-QueryParam $pathAndQuery "targetCpu" "$($scalerConfig.TargetCpu)")
                $ena = (Get-QueryParam $pathAndQuery "enabled" "$($scalerConfig.Enabled)")
                $scalerConfig.MinReplicas = [Math]::Max(1, [Math]::Min(10, $minR))
                $scalerConfig.MaxReplicas = [Math]::Max($scalerConfig.MinReplicas, [Math]::Min(10, $maxR))
                $scalerConfig.TargetCpu = [Math]::Max(10, [Math]::Min(95, $tgt))
                $scalerConfig.Enabled = ($ena -eq "true" -or $ena -eq "True" -or $ena -eq "1")
                $targetScale = if ($scalerConfig.Enabled) { 1 } else { 0 }
                kubectl scale deployment/shopease-scaler --replicas=$targetScale 2>$null | Out-Null
                Send-JsonResponse -Res $res -Json (@{ ok = $true; config = $scalerConfig } | ConvertTo-Json -Depth 4 -Compress)
            } elseif ($pathOnly -eq "/api/events") {
                $evJson = kubectl get events -A --sort-by=.lastTimestamp -o json 2>$null
                $evList = @()
                if ($evJson) {
                    try {
                        $parsedEv = $evJson | ConvertFrom-Json
                        $items = $parsedEv.items | Select-Object -Last 60
                        [Array]::Reverse($items)
                        foreach ($e in $items) {
                            $ts = if ($e.lastTimestamp) { $e.lastTimestamp } elseif ($e.eventTime) { $e.eventTime } else { $e.metadata.creationTimestamp }
                            $evList += @{
                                timestamp = [string]$ts
                                type      = [string]$e.type
                                reason    = [string]$e.reason
                                resource  = [string]("$($e.involvedObject.kind)/$($e.involvedObject.name)")
                                namespace = [string]$e.metadata.namespace
                                message   = [string]$e.message
                            }
                        }
                    } catch {}
                }
                Send-JsonResponse -Res $res -Json (@{ ok = [bool]$evJson; events = $evList } | ConvertTo-Json -Depth 5 -Compress)
            } elseif ($pathOnly -eq "/api/cluster-info") {
                $ctx = (kubectl config current-context 2>$null)
                $elb = (kubectl get svc shopease-service -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>$null)
                $nodesJson = (kubectl get nodes -o json 2>$null)
                $podsJson = (kubectl get pods -A -o json 2>$null)
                $depJson = (kubectl get deployment shopease -o json 2>$null)
                $k8sVer = ""
                $nodeList = @()
                $healthyNodes = 0
                if ($nodesJson) {
                    try {
                        $parsed = $nodesJson | ConvertFrom-Json
                        foreach ($n in $parsed.items) {
                            $readyCond = $n.status.conditions | Where-Object { $_.type -eq 'Ready' } | Select-Object -First 1
                            $isReady = ($readyCond -and $readyCond.status -eq 'True')
                            if ($isReady) { $healthyNodes++ }
                            if (-not $k8sVer) { $k8sVer = $n.status.nodeInfo.kubeletVersion }
                            $nodeList += @{
                                name     = $n.metadata.name
                                ready    = $isReady
                                instance = $n.metadata.labels.'node.kubernetes.io/instance-type'
                                zone     = $n.metadata.labels.'topology.kubernetes.io/zone'
                                kubelet  = $n.status.nodeInfo.kubeletVersion
                                cpuCap   = $n.status.capacity.cpu
                                memCap   = $n.status.capacity.memory
                            }
                        }
                    } catch {}
                }
                $allPods = @()
                if ($podsJson) {
                    try {
                        $parsedPods = $podsJson | ConvertFrom-Json
                        foreach ($p in $parsedPods.items) {
                            $cs = $p.status.containerStatuses | Select-Object -First 1
                            $restarts = if ($cs) { [int]$cs.restartCount } else { 0 }
                            $ready = if ($cs) { [bool]$cs.ready } else { $false }
                            $reason = $p.status.phase
                            if ($cs -and $cs.state.waiting -and $cs.state.waiting.reason) { $reason = $cs.state.waiting.reason }
                            $allPods += @{
                                name      = $p.metadata.name
                                namespace = $p.metadata.namespace
                                phase     = $p.status.phase
                                status    = $reason
                                ready     = $ready
                                restarts  = $restarts
                                node      = $p.spec.nodeName
                                start     = $p.status.startTime
                            }
                        }
                    } catch {}
                }
                $depInfo = @{ replicas = 0; readyReplicas = 0; desiredReplicas = 0 }
                if ($depJson) {
                    try {
                        $dObj = $depJson | ConvertFrom-Json
                        $depInfo.desiredReplicas = [int]$dObj.spec.replicas
                        $depInfo.replicas = [int]$dObj.status.replicas
                        $depInfo.readyReplicas = [int]$dObj.status.readyReplicas
                    } catch {}
                }
                $info = @{
                    live         = [bool]$nodesJson
                    context      = [string]$ctx
                    elbHost      = [string]$elb
                    k8sVersion   = [string]$k8sVer
                    isAws        = ([string]$ctx -match 'eks|amazonaws' -or [bool]$elb)
                    healthyNodes = $healthyNodes
                    nodes        = $nodeList
                    pods         = $allPods
                    deployment   = $depInfo
                    scalerConfig = $scalerConfig
                } | ConvertTo-Json -Depth 7 -Compress
                Send-JsonResponse -Res $res -Json $info
            } elseif ($pathAndQuery.StartsWith("/api/")) {
                $targetUrl = "http://localhost:9090" + $pathAndQuery
                $jsonBytes = $webClient.DownloadData($targetUrl)
                $res.ContentType = "application/json; charset=utf-8"
                $res.Headers.Add("Access-Control-Allow-Origin", "*")
                $res.StatusCode = 200
                $res.OutputStream.Write($jsonBytes, 0, $jsonBytes.Length)
            } else {
                $res.StatusCode = 404
            }
        } catch {
            Send-JsonResponse -Res $res -Json '{"status":"error","error":"Backend or Prometheus unreachable"}' -Code 502
        } finally {
            try { $res.OutputStream.Close() } catch {}
        }
    }
} finally {
    Write-Host "`nStopping load generator, monitor server and port-forwards..." -ForegroundColor Yellow
    $pfState.Stop = $true
    if ($pfWatcher) {
        try { $null = $pfWatcher.EndInvoke($pfWatcherAsync) } catch {}
        try { $pfWatcher.Dispose() } catch {}
    }
    Stop-BrowserLoadTest
    if ($listenerStarted) {
        $listener.Stop()
        $listener.Close()
    }
    foreach ($entry in @($pfState.Entries)) {
        if ($entry.Proc -and -not $entry.Proc.HasExited) {
            Stop-Process -Id $entry.Proc.Id -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Host "Stopped cleanly." -ForegroundColor Green
}
