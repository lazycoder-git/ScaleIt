# ============================================================
# ShopEase — 100% Free Local Windows Deployment
# Docker Desktop K8s (kind) + MySQL + Prometheus + Grafana + PPO Scaler
# Local Windows equivalent of stchat_updated.sh (no AWS required)
# ============================================================

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
Push-Location $ProjectRoot
try {

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "   ShopEase — Local Windows Kubernetes Deployment" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "This script deploys:"
Write-Host "  1. Prometheus + Grafana (kube-prometheus-stack via Helm)"
Write-Host "  2. MySQL 8.0 + schema.sql + seed.sql"
Write-Host "  3. ShopEase Flask App + Service + ServiceMonitor (/metrics)"
Write-Host "  4. PPO + Transformer AI Autoscaler (in-cluster RBAC)"
Write-Host ""

# ------------------------------------------------------------
# STEP 0: Check Docker, Kubernetes, and Helm
# ------------------------------------------------------------
Write-Host "Checking Docker Desktop, kubectl, and Helm..." -ForegroundColor Yellow

foreach ($tool in @("docker", "kubectl")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        Write-Host "ERROR: '$tool' not found in PATH." -ForegroundColor Red
        exit 1
    }
}

$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$nodes = kubectl get nodes --no-headers 2>$null
$nodesExit = $LASTEXITCODE
$ErrorActionPreference = $prevEAP
if ($nodesExit -ne 0 -or -not $nodes) {
    Write-Host "ERROR: Local Kubernetes is not running yet!" -ForegroundColor Red
    Write-Host "Please do the following:" -ForegroundColor Yellow
    Write-Host "  1. Start Docker Desktop"
    Write-Host "  2. Go to Settings -> Kubernetes -> Enable Kubernetes"
    Write-Host "  3. Wait until cluster status is Active / Ready"
    exit 1
}

$helmCheck = Get-Command helm -ErrorAction SilentlyContinue
if (-not $helmCheck) {
    Write-Host "WARNING: 'helm' not found in PATH. Install Helm to enable Prometheus + Grafana." -ForegroundColor Yellow
}

Write-Host "Local Kubernetes is ready!" -ForegroundColor Green

# ------------------------------------------------------------
# STEP 1: Build & Load Local Docker Images (No AWS ECR needed)
# ------------------------------------------------------------
Write-Host ""
Write-Host "Building local application image (shopease:latest)..." -ForegroundColor Yellow
docker build -t shopease:latest .
if ($LASTEXITCODE -ne 0) { exit 1 }

Write-Host "Building local scaler image (shopease-scaler:latest)..." -ForegroundColor Yellow
docker build -t shopease-scaler:latest -f windows/Dockerfile.scaler .
if ($LASTEXITCODE -ne 0) { exit 1 }

$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$nodeName = (kubectl get nodes -o jsonpath='{.items[0].metadata.name}' 2>$null)
if ($nodeName) { $nodeName = $nodeName.Trim() }
$hasCtr = $false
if ($nodeName) {
    docker exec $nodeName ctr --version 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { $hasCtr = $true }
}
$ErrorActionPreference = $prevEAP

if ($hasCtr) {
    Write-Host "Loading images into kind node ($nodeName)..." -ForegroundColor Yellow
    cmd /c "docker save shopease:latest | docker exec -i $nodeName ctr --namespace=k8s.io images import -"
    if ($LASTEXITCODE -ne 0) { exit 1 }
    cmd /c "docker save shopease-scaler:latest | docker exec -i $nodeName ctr --namespace=k8s.io images import -"
    if ($LASTEXITCODE -ne 0) { exit 1 }
} else {
    Write-Host "Note: Using local Docker daemon images (no ctr import needed)." -ForegroundColor Yellow
}

Write-Host "Local Docker images ready!" -ForegroundColor Green

# ------------------------------------------------------------
# STEP 2: Install Prometheus + Grafana FIRST (like stchat_updated.sh)
# ------------------------------------------------------------
Write-Host ""
if ($helmCheck) {
    Write-Host "Setting up Prometheus + Grafana (kube-prometheus-stack)..." -ForegroundColor Yellow
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    helm repo add prometheus-community https://prometheus-community.github.io/helm-charts 2>$null
    helm repo update
    $promInstalled = $false
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        Write-Host "Helm install attempt $attempt/3..." -ForegroundColor Yellow
        helm upgrade --install prometheus prometheus-community/kube-prometheus-stack `
            --namespace monitoring --create-namespace `
            --set grafana.enabled=true `
            --set prometheus.prometheusSpec.retention=1h `
            --set kubeControllerManager.enabled=false `
            --set kubeEtcd.enabled=false `
            --set kubeScheduler.enabled=false `
            --set kubeProxy.enabled=false `
            --wait --timeout 10m
        if ($LASTEXITCODE -eq 0) {
            $promInstalled = $true
            break
        }
        if ($attempt -lt 3) {
            Write-Host "Helm install failed; retrying in 10s..." -ForegroundColor Yellow
            Start-Sleep -Seconds 10
            helm repo update
        }
    }
    $ErrorActionPreference = $prevEAP

    if ($promInstalled) {
        kubectl rollout status deployment/prometheus-grafana -n monitoring --timeout=300s
        if (Test-Path "windows\shopease-grafana-dashboard.yaml") {
            Write-Host "Provisioning ShopEase Grafana dashboard..." -ForegroundColor Yellow
            kubectl apply -f windows\shopease-grafana-dashboard.yaml
        }
        Write-Host "Prometheus + Grafana are ready!" -ForegroundColor Green
    } else {
        Write-Host "WARNING: Prometheus/Grafana Helm setup did not complete cleanly." -ForegroundColor Yellow
    }

    # Install metrics-server for kubectl top / native HPA comparisons on kind
    Write-Host "Checking Kubernetes metrics-server..." -ForegroundColor Yellow
    $ErrorActionPreference = 'Continue'
    $msCheck = kubectl get deployment metrics-server -n kube-system 2>$null
    if (-not $msCheck) {
        helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ 2>$null
        helm repo update
        helm upgrade --install metrics-server metrics-server/metrics-server `
            --namespace kube-system `
            --set "args[0]=--kubelet-insecure-tls" `
            --wait --timeout 3m
        if ($LASTEXITCODE -eq 0) {
            Write-Host "metrics-server ready (kubectl top & HPA enabled)!" -ForegroundColor Green
        } else {
            Write-Host "Note: metrics-server optional install skipped; Prometheus cAdvisor handles all scaling." -ForegroundColor Yellow
        }
    } else {
        Write-Host "metrics-server already present." -ForegroundColor Green
    }
    $ErrorActionPreference = $prevEAP
}

# ------------------------------------------------------------
# STEP 3: Deploy MySQL Database + Load schema.sql & seed.sql
# ------------------------------------------------------------
Write-Host ""
Write-Host "Deploying MySQL database..." -ForegroundColor Yellow
kubectl apply -f windows\mysql-deployment.yaml
if ($LASTEXITCODE -ne 0) { exit 1 }

Write-Host "Waiting for MySQL pod to be ready..." -ForegroundColor Yellow
kubectl rollout status deployment/mysql --timeout=180s

$mysqlPod = (kubectl get pod -l app=mysql -o jsonpath='{.items[0].metadata.name}').Trim()

Write-Host "Waiting for MySQL engine to accept application connections..." -ForegroundColor Yellow
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$mysqlReady = $false
for ($i = 1; $i -le 40; $i++) {
    cmd /c "kubectl exec $mysqlPod -- mysql -ushopease -pyourpassword -Nse ""SELECT 1;"" ecommerce 2>nul"
    if ($LASTEXITCODE -eq 0) {
        $mysqlReady = $true
        break
    }
    Start-Sleep -Seconds 3
}

if (-not $mysqlReady) {
    $ErrorActionPreference = $prevEAP
    Write-Host "ERROR: MySQL did not become ready for user 'shopease' on 'ecommerce'." -ForegroundColor Red
    exit 1
}

Write-Host "Loading schema.sql..." -ForegroundColor Yellow
cmd /c "type schema.sql | kubectl exec -i $mysqlPod -- mysql -uroot -ppassword123 ecommerce 2>nul"
if (Test-Path "seed.sql") {
    Write-Host "Seeding sample products (seed.sql)..." -ForegroundColor Yellow
    cmd /c "type seed.sql | kubectl exec -i $mysqlPod -- mysql -uroot -ppassword123 ecommerce 2>nul"
    "UPDATE products SET image_url='/static/powerbank.svg' WHERE name='Fast Charging Power Bank 20,000mAh';" | kubectl exec -i $mysqlPod -- mysql -uroot -ppassword123 ecommerce 2>$null
}
Write-Host "Verifying SQL tables..." -ForegroundColor Yellow
cmd /c "kubectl exec $mysqlPod -- mysql -ushopease -pyourpassword -Nse ""SHOW TABLES FROM ecommerce;"" 2>nul"
$ErrorActionPreference = $prevEAP

Write-Host "MySQL ready with schema and sample products!" -ForegroundColor Green

# ------------------------------------------------------------
# STEP 4: Deploy ShopEase App + Service + ServiceMonitor
# ------------------------------------------------------------
Write-Host ""
Write-Host "Deploying ShopEase Flask Application..." -ForegroundColor Yellow

$localAppYaml = @"
apiVersion: apps/v1
kind: Deployment
metadata:
  name: shopease
spec:
  replicas: 1
  selector:
    matchLabels:
      app: shopease
  template:
    metadata:
      labels:
        app: shopease
    spec:
      containers:
      - name: shopease
        image: shopease:latest
        imagePullPolicy: Never
        ports:
        - containerPort: 5000
        env:
        - name: FLASK_SECRET_KEY
          value: "shopease_secret_key"
        - name: DB_HOST
          value: "mysql-service"
        - name: DB_USER
          value: "shopease"
        - name: DB_PASSWORD
          value: "yourpassword"
        - name: DB_NAME
          value: "ecommerce"
        resources:
          requests:
            cpu: "100m"
            memory: "128Mi"
          limits:
            cpu: "1000m"
            memory: "512Mi"
"@

$localAppYaml | kubectl apply -f -
kubectl apply -f service.yaml

# Match stchat_updated.sh: add label + named port 'http' so ServiceMonitor discovers /metrics
$svcPatchFile = Join-Path $env:TEMP "shopease-svc-patch.json"
@'
{"metadata":{"labels":{"app":"shopease"}},"spec":{"ports":[{"name":"http","port":80,"protocol":"TCP","targetPort":5000}]}}
'@ | Set-Content -Path $svcPatchFile -Encoding Ascii
kubectl patch service shopease-service -n default --type=merge --patch-file "$svcPatchFile"

kubectl rollout restart deployment/shopease
kubectl rollout status deployment/shopease --timeout=180s

$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$endpoints = (kubectl get endpointslices -l kubernetes.io/service-name=shopease-service -o jsonpath='{.items[0].endpoints[*].addresses[*]}' 2>$null)
$ErrorActionPreference = $prevEAP
if ($endpoints) {
    Write-Host "ShopEase endpoints ready: $endpoints" -ForegroundColor Green
}

# Apply ServiceMonitor if Prometheus CRDs are installed
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$smCrd = kubectl get crd servicemonitors.monitoring.coreos.com 2>$null
$ErrorActionPreference = $prevEAP
if ($smCrd -and (Test-Path "shopease-servicemonitor.yaml")) {
    Write-Host "Applying Prometheus ServiceMonitor (shopease-servicemonitor.yaml)..." -ForegroundColor Yellow
    kubectl apply -f shopease-servicemonitor.yaml
}

Write-Host "ShopEase application is running!" -ForegroundColor Green

# ------------------------------------------------------------
# STEP 5: Deploy PPO AI Autoscaler
# ------------------------------------------------------------
Write-Host ""
Write-Host "Deploying PPO AI Autoscaler Pod..." -ForegroundColor Yellow

kubectl apply -f scaler-rbac.yaml

$localScalerYaml = @"
apiVersion: apps/v1
kind: Deployment
metadata:
  name: shopease-scaler
spec:
  replicas: 1
  selector:
    matchLabels:
      app: shopease-scaler
  template:
    metadata:
      labels:
        app: shopease-scaler
    spec:
      serviceAccountName: scaler-sa
      containers:
      - name: scaler
        image: shopease-scaler:latest
        imagePullPolicy: Never
        env:
        - name: PROMETHEUS_URL
          value: "http://prometheus-kube-prometheus-prometheus.monitoring:9090"
        - name: SCALER_PROFILE
          value: "local"
        - name: PPO_CONFIDENCE_THRESHOLD
          value: "0.70"
        - name: PYTHONUNBUFFERED
          value: "1"
        resources:
          requests:
            cpu: "100m"
            memory: "256Mi"
          limits:
            cpu: "500m"
            memory: "1Gi"
"@

$localScalerYaml | kubectl apply -f -
kubectl rollout restart deployment/shopease-scaler
kubectl rollout status deployment/shopease-scaler --timeout=180s

Write-Host "AI Autoscaler deployed and running!" -ForegroundColor Green

# ------------------------------------------------------------
# STEP 6: Summary & Grafana Credentials
# ------------------------------------------------------------
$grafanaPass = "<not installed>"
$prevEAP = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
$b64 = kubectl get secret -n monitoring prometheus-grafana -o jsonpath="{.data.admin-password}" 2>$null
if ($b64) {
    $grafanaPass = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($b64.Trim()))
}
$ErrorActionPreference = $prevEAP

Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "   LOCAL WINDOWS DEPLOYMENT COMPLETE (100% FREE)" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "1. Start ShopEase + Prometheus + Grafana + monitor.html:" -ForegroundColor Yellow
Write-Host "     .\windows\start-monitoring.ps1" -ForegroundColor White
Write-Host ""
Write-Host "   URLs once .\windows\start-monitoring.ps1 is running:" -ForegroundColor Yellow
Write-Host "     ShopEase Web App  : http://localhost:5000" -ForegroundColor Green
Write-Host "     ScaleIt UI        : http://localhost:8888" -ForegroundColor Green
Write-Host "     Prometheus UI     : http://localhost:9090" -ForegroundColor Green
Write-Host "     Grafana UI        : http://localhost:3000" -ForegroundColor Green
Write-Host "       Username        : admin" -ForegroundColor Cyan
Write-Host "       Password        : $grafanaPass" -ForegroundColor Cyan
Write-Host ""
Write-Host "2. Live Terminal Dashboards & Load Testing (new tabs):" -ForegroundColor Yellow
Write-Host "     .\windows\monitor.ps1" -ForegroundColor White
Write-Host "     kubectl logs deployment/shopease-scaler -f" -ForegroundColor White
Write-Host "     .\windows\load-test.ps1" -ForegroundColor White
Write-Host ""
Write-Host "3. Stop & Clean Up Everything:" -ForegroundColor Yellow
Write-Host "     .\windows\stop-local.ps1" -ForegroundColor White
Write-Host "============================================================" -ForegroundColor Cyan
} finally {
    Pop-Location
}
