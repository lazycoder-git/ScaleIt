# ============================================================
# ShopEase — Stop & Clean Local Kubernetes Deployment
# ============================================================

$ErrorActionPreference = 'Continue'

Write-Host "🛑 Stopping and cleaning up all ShopEase local workloads..." -ForegroundColor Yellow

# Delete ShopEase deployments, services, and ServiceMonitor
Write-Host "Deleting application, ServiceMonitor & scaler..." -ForegroundColor Yellow
kubectl delete deployment shopease 2>$null
kubectl delete service shopease-service 2>$null
kubectl delete servicemonitor shopease -n monitoring 2>$null
kubectl delete configmap shopease-grafana-dashboard -n monitoring 2>$null
kubectl delete deployment shopease-scaler 2>$null
kubectl delete clusterrolebinding scaler-binding 2>$null
kubectl delete clusterrole scaler-role 2>$null
kubectl delete serviceaccount scaler-sa 2>$null

# Delete MySQL
Write-Host "Deleting MySQL..." -ForegroundColor Yellow
kubectl delete deployment mysql 2>$null
kubectl delete service mysql-service 2>$null

# Uninstall Prometheus & metrics-server via Helm if installed
$helmCheck = Get-Command helm -ErrorAction SilentlyContinue
if ($helmCheck) {
    Write-Host "Uninstalling Prometheus, Grafana & metrics-server..." -ForegroundColor Yellow
    helm uninstall metrics-server -n kube-system 2>$null
    helm uninstall prometheus -n monitoring 2>$null
    kubectl delete namespace monitoring 2>$null
}

# Stop any lingering background kubectl port-forward processes (PS 5.1 compatible)
Get-CimInstance Win32_Process -Filter "Name='kubectl.exe'" 2>$null |
    Where-Object { $_.CommandLine -like "*port-forward*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Write-Host "============================================================" -ForegroundColor Green
Write-Host "✅ All ShopEase pods, databases, and services are stopped!" -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor Green
