# ============================================================
# ShopEase — Real-time Pod Scaling Monitor (PowerShell)
# Run this during demo to show scaling visually
# ============================================================

$PrevCount = 0

Clear-Host
Write-Host "╔══════════════════════════════════════════════════════╗" -ForegroundColor Cyan
Write-Host "║     ShopEase — Live Pod Autoscaling Monitor          ║" -ForegroundColor Cyan
Write-Host "║     PPO + Transformer | Local K8s | Prometheus       ║" -ForegroundColor Cyan
Write-Host "╚══════════════════════════════════════════════════════╝" -ForegroundColor Cyan
Write-Host ""

while ($true) {
    # Get current pod count
    try {
        $PodCount = [int](kubectl get deployment shopease -o jsonpath='{.spec.replicas}' 2>$null)
    } catch {
        $PodCount = 0
    }
    if (-not $PodCount) { $PodCount = 0 }

    # Get pod details (raw lines)
    try {
        $PodsRaw = kubectl get pods -l app=shopease --no-headers 2>$null
    } catch {
        $PodsRaw = ""
    }

    # Get CPU from metrics server — sum up millicores (fallback to Prometheus localhost:9090)
    try {
        $CpuLines = kubectl top pods -l app=shopease --no-headers 2>$null
        $CpuTotal = 0
        foreach ($line in $CpuLines) {
            if ($line -match '\S+\s+(\d+)m') {
                $CpuTotal += [int]$Matches[1]
            }
        }
        $Cpu = if ($CpuTotal -gt 0) { $CpuTotal } else { $null }
    } catch {
        $Cpu = $null
    }
    if ($null -eq $Cpu) {
        try {
            $q = [uri]::EscapeDataString('sum(rate(container_cpu_usage_seconds_total{namespace="default",pod=~"shopease-[a-z0-9-]+",container="shopease"}[2m]))*1000')
            $resp = Invoke-RestMethod -Uri "http://localhost:9090/api/v1/query?query=$q" -TimeoutSec 2 -ErrorAction Stop
            if ($resp.data.result.Count -gt 0) {
                $Cpu = [int][Math]::Round([double]$resp.data.result[0].value[1])
            }
        } catch {}
    }

    # Get scaler last decision
    try {
        $LastLog = kubectl logs -l app=shopease-scaler --tail=5 2>$null | Select-String "Result"
    } catch {
        $LastLog = $null
    }

    # Clear screen and redraw header
    Clear-Host
    Write-Host "╔══════════════════════════════════════════════════════╗" -ForegroundColor Cyan
    Write-Host "║     ShopEase — Live Pod Autoscaling Monitor          ║" -ForegroundColor Cyan
    Write-Host "╚══════════════════════════════════════════════════════╝" -ForegroundColor Cyan
    Write-Host ""

    # Timestamp
    Write-Host ("🕐 " + (Get-Date -Format 'HH:mm:ss')) -ForegroundColor Blue
    Write-Host ""

    # Pod count with scaling direction
    Write-Host "📦 ACTIVE PODS:" -ForegroundColor White
    if ($PodCount -gt $PrevCount) {
        Write-Host ("  ▲ SCALING UP!   $PrevCount → $PodCount pods") -ForegroundColor Green
    } elseif ($PodCount -lt $PrevCount) {
        Write-Host ("  ▼ SCALING DOWN! $PrevCount → $PodCount pods") -ForegroundColor Red
    } else {
        Write-Host ("  → STABLE: $PodCount pods") -ForegroundColor Yellow
    }

    # Visual pod representation
    Write-Host ""
    $podLine = "  "
    for ($i = 1; $i -le $PodCount; $i++) {
        $podLine += "[POD $i ✓] "
    }
    Write-Host $podLine -ForegroundColor Green
    Write-Host ""

    # Pod details
    Write-Host "📋 POD STATUS:" -ForegroundColor White
    if ($PodsRaw) {
        foreach ($line in $PodsRaw) {
            if ($line.Trim() -eq "") { continue }
            $parts = $line -split '\s+'
            $name   = if ($parts.Count -gt 0) { $parts[0] } else { "" }
            $status = if ($parts.Count -gt 2) { $parts[2] } else { "" }
            $age    = if ($parts.Count -gt 4) { $parts[4] } else { "" }
            if ($status -eq "Running") {
                Write-Host "  " -NoNewline
                Write-Host "✓" -ForegroundColor Green -NoNewline
                Write-Host " $name | $status | Age: $age"
            } else {
                Write-Host "  " -NoNewline
                Write-Host "⟳" -ForegroundColor Yellow -NoNewline
                Write-Host " $name | $status | Age: $age"
            }
        }
    }
    Write-Host ""

    # CPU bar chart
    if ($null -ne $Cpu -and $Cpu -gt 0) {
        Write-Host "📊 CPU USAGE: ${Cpu}m millicores" -ForegroundColor White
        $barLength = [Math]::Min([int]($Cpu / 10), 20)   # cap bar at 20 chars
        Write-Host "  [" -NoNewline
        for ($i = 1; $i -le $barLength; $i++) {
            if ($i -lt 5) {
                Write-Host "█" -ForegroundColor Green -NoNewline
            } elseif ($i -lt 8) {
                Write-Host "█" -ForegroundColor Yellow -NoNewline
            } else {
                Write-Host "█" -ForegroundColor Red -NoNewline
            }
        }
        Write-Host "]"
    }
    Write-Host ""

    # Last scaler decision
    Write-Host "🤖 LAST SCALER DECISION:" -ForegroundColor White
    if ($LastLog) {
        foreach ($entry in $LastLog) {
            $lineText = $entry.ToString()
            if ($lineText -match '→') {
                if ($PodCount -gt $PrevCount) {
                    Write-Host "  $lineText" -ForegroundColor Green
                } elseif ($PodCount -lt $PrevCount) {
                    Write-Host "  $lineText" -ForegroundColor Red
                } else {
                    Write-Host "  $lineText" -ForegroundColor Yellow
                }
            }
        }
    } else {
        Write-Host "  Waiting for scaler decisions..." -ForegroundColor Yellow
    }

    Write-Host ""
    Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Blue
    Write-Host "  Refreshing every 5 seconds... Press Ctrl+C to stop"
    Write-Host "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" -ForegroundColor Blue

    $PrevCount = $PodCount
    Start-Sleep -Seconds 5
}
