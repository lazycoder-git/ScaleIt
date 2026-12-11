# ============================================================
# ShopEase — AWS Full Deployment
# MySQL/SQL + EKS + PPO Scaler + Prometheus/Grafana
# PowerShell version for Windows
# ============================================================

$ErrorActionPreference = 'Stop'
$ProjectRoot = Split-Path -Parent $PSScriptRoot
Set-Location $ProjectRoot

$REGION             = "ap-south-1"
$ACCOUNT_ID         = "217266131527"

$ECR_APP            = "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/shopease"
$ECR_SCALER         = "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/shopease-scaler"

$CLUSTER_NAME       = "shopease-cluster"
$NODEGROUP_NAME     = "shopease-nodes"

$MYSQL_ROOT_PASSWORD = "rootpassword"
$MYSQL_DATABASE      = "ecommerce"
$MYSQL_USER          = "shopease"
$MYSQL_PASSWORD      = "yourpassword"

Write-Host "============================================================"
Write-Host "        🚀 ShopEase AWS Deployment"
Write-Host "============================================================"
Write-Host ""
Write-Host "Architecture:"
Write-Host "  AWS Load Balancer"
Write-Host "        |"
Write-Host "  Amazon EKS"
Write-Host "        |"
Write-Host "  ShopEase Flask"
Write-Host "        |"
Write-Host "  MySQL / SQL Database"
Write-Host "        |"
Write-Host "  Prometheus -> Monitor.html"
Write-Host "        |"
Write-Host "  PPO + Transformer Scaler"
Write-Host ""
Write-Host "WARNING: AWS billing starts when EKS resources are created."
Write-Host "============================================================"

# ============================================================
# STEP 0 — Required tools/files
# ============================================================

Write-Host ""
Write-Host "🔎 Step 0: Checking required tools and files..."

foreach ($cmd in @("aws", "docker", "eksctl", "kubectl", "helm")) {
    if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
        Write-Host "❌ Required command not found: $cmd"
        exit 1
    }
}

$requiredFiles = @(
    "app.py", "Dockerfile", "deployment.yaml", "service.yaml",
    "windows\scaler.py", "windows\train_ppo_agent.py", "windows\Dockerfile.scaler", "windows\scaler-deployment.yaml",
    "scaler-rbac.yaml", "schema.sql"
)
foreach ($file in $requiredFiles) {
    if (-not (Test-Path $file)) {
        Write-Host "❌ Required project file not found: $file"
        exit 1
    }
}

Write-Host "✅ Tools and project files found."

# ============================================================
# STEP 1 — AWS credentials
# ============================================================

Write-Host ""
Write-Host "🔐 Step 1: Checking AWS credentials..."
aws sts get-caller-identity
Write-Host "✅ AWS credentials are working."

# ============================================================
# STEP 2 — ECR login
# ============================================================

Write-Host ""
Write-Host "📦 Step 2: Logging in to ECR..."

$ecrPassword = aws ecr get-login-password --region $REGION
docker login --username AWS --password $ecrPassword "${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"

Write-Host "✅ ECR login successful."

# ============================================================
# STEP 3 — Create ECR repositories if required
# ============================================================

Write-Host ""
Write-Host "📦 Step 3: Checking ECR repositories..."

foreach ($repo in @("shopease", "shopease-scaler")) {
    $repoExists = aws ecr describe-repositories --repository-names $repo --region $REGION 2>&1
    if ($LASTEXITCODE -eq 0) {
        Write-Host "✅ ECR repository '$repo' already exists."
    } else {
        aws ecr create-repository --repository-name $repo --region $REGION | Out-Null
        Write-Host "✅ Created ECR repository '$repo'."
    }
}

# ============================================================
# STEP 4 — Build ShopEase image
# ============================================================

Write-Host ""
Write-Host "🐳 Step 4: Building ShopEase application image..."

docker build --no-cache -t shopease:latest .

Write-Host "✅ ShopEase image built."

# ============================================================
# STEP 5 — Verify SQL/MySQL dependency
# ============================================================

Write-Host ""
Write-Host "🔎 Step 5: Verifying MySQL dependency..."

docker run --rm shopease:latest pip show mysql-connector-python

Write-Host "✅ MySQL dependency verified."

# ============================================================
# STEP 6 — Push ShopEase image
# ============================================================

Write-Host ""
Write-Host "📤 Step 6: Pushing ShopEase image to ECR..."

docker tag shopease:latest "${ECR_APP}:latest"
docker push "${ECR_APP}:latest"

Write-Host "✅ ShopEase image pushed."

# ============================================================
# STEP 7 — Build PPO scaler image
# ============================================================

Write-Host ""
Write-Host "🤖 Step 7: Building PPO scaler image..."

docker build --no-cache -t shopease-scaler:latest -f windows/Dockerfile.scaler .

Write-Host "✅ PPO scaler image built."

# ============================================================
# STEP 8 — Push PPO scaler image
# ============================================================

Write-Host ""
Write-Host "📤 Step 8: Pushing PPO scaler image..."

docker tag shopease-scaler:latest "${ECR_SCALER}:latest"
docker push "${ECR_SCALER}:latest"

Write-Host "✅ PPO scaler image pushed."

# ============================================================
# STEP 9 — Create EKS cluster
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "☸️  Step 9: Creating EKS cluster"
Write-Host "============================================================"
Write-Host "Cluster: $CLUSTER_NAME"
Write-Host "Region : $REGION"
Write-Host "Nodes  : 2 x t3.medium"
Write-Host ""

$clusterCheck = aws eks describe-cluster --name $CLUSTER_NAME --region $REGION 2>&1
if ($LASTEXITCODE -eq 0) {
    Write-Host "✅ EKS cluster already exists."
} else {
    eksctl create cluster `
        --name $CLUSTER_NAME `
        --region $REGION `
        --nodegroup-name $NODEGROUP_NAME `
        --node-type t3.medium `
        --nodes 2 `
        --nodes-min 1 `
        --nodes-max 4 `
        --managed

    Write-Host "✅ EKS cluster created."
}

# ============================================================
# STEP 10 — Configure kubectl
# ============================================================

Write-Host ""
Write-Host "🔗 Step 10: Configuring kubectl..."

aws eks update-kubeconfig --region $REGION --name $CLUSTER_NAME

Write-Host "✅ kubectl configured."

kubectl get nodes

kubectl wait --for=condition=Ready nodes --all --timeout=300s

Write-Host "✅ All nodes are Ready."

# ============================================================
# STEP 11 — Install Prometheus + Grafana FIRST
# ============================================================

Write-Host ""
Write-Host "📊 Step 11: Installing/upgrading Prometheus + Grafana..."

helm repo add prometheus-community https://prometheus-community.github.io/helm-charts 2>&1 | Out-Null

helm repo update

$PROM_INSTALLED = $false
for ($attempt = 1; $attempt -le 5; $attempt++) {
    Write-Host "Helm installation attempt $attempt/5..."
    helm upgrade --install prometheus prometheus-community/kube-prometheus-stack `
        --namespace monitoring `
        --create-namespace `
        --set grafana.enabled=true `
        --set prometheus.prometheusSpec.retention=1h `
        --wait `
        --timeout 10m
    if ($LASTEXITCODE -eq 0) {
        $PROM_INSTALLED = $true
        break
    }
    if ($attempt -lt 5) {
        Write-Host "⚠️ Prometheus download/install failed. Retrying in 15 seconds..."
        Start-Sleep -Seconds 15
        helm repo update 2>&1 | Out-Null
    }
}

if (-not $PROM_INSTALLED) {
    Write-Host "❌ Prometheus + Grafana could not be installed after 5 attempts."
    exit 1
}

Write-Host "✅ Prometheus + Grafana installed."

kubectl rollout status deployment/prometheus-grafana -n monitoring --timeout=300s

if (Test-Path "windows\shopease-grafana-dashboard.yaml") {
    Write-Host "Provisioning ShopEase Grafana dashboard..."
    kubectl apply -f windows\shopease-grafana-dashboard.yaml
}

# ============================================================
# STEP 12 — Deploy MySQL / SQL database
# ============================================================

Write-Host ""
Write-Host "🗄️ Step 12: Deploying MySQL / SQL database..."

$mysqlYaml = @"
apiVersion: apps/v1
kind: Deployment
metadata:
  name: mysql
  namespace: default
spec:
  replicas: 1
  selector:
    matchLabels:
      app: mysql
  template:
    metadata:
      labels:
        app: mysql
    spec:
      containers:
      - name: mysql
        image: mysql:8.0
        ports:
        - containerPort: 3306
        env:
        - name: MYSQL_ROOT_PASSWORD
          value: "$MYSQL_ROOT_PASSWORD"
        - name: MYSQL_DATABASE
          value: "$MYSQL_DATABASE"
        - name: MYSQL_USER
          value: "$MYSQL_USER"
        - name: MYSQL_PASSWORD
          value: "$MYSQL_PASSWORD"
        resources:
          requests:
            cpu: "100m"
            memory: "256Mi"
          limits:
            cpu: "500m"
            memory: "512Mi"
---
apiVersion: v1
kind: Service
metadata:
  name: mysql-service
  namespace: default
spec:
  selector:
    app: mysql
  ports:
  - name: mysql
    port: 3306
    targetPort: 3306
  type: ClusterIP
"@
$mysqlYamlPath = "$env:TEMP\mysql-shopease.yaml"
$mysqlYaml | Set-Content $mysqlYamlPath

kubectl apply -f $mysqlYamlPath

kubectl rollout status deployment/mysql --timeout=300s

Write-Host "✅ MySQL pod is ready."

# ============================================================
# Wait for the FINAL MySQL server
# ============================================================

$MYSQL_POD   = ""
$MYSQL_READY = $false

Write-Host "Waiting for MySQL to become fully ready..."

for ($i = 1; $i -le 60; $i++) {
    $MYSQL_POD = kubectl get pod -l app=mysql -o jsonpath='{.items[0].metadata.name}' 2>$null
    if ($MYSQL_POD) {
        kubectl exec $MYSQL_POD -- mysql "-u${MYSQL_USER}" "-p${MYSQL_PASSWORD}" -Nse "SELECT 1;" $MYSQL_DATABASE 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $MYSQL_READY = $true
            Write-Host "✅ MySQL is fully ready."
            Write-Host "   Pod: $MYSQL_POD"
            Write-Host "   Database: $MYSQL_DATABASE"
            Write-Host "   User: $MYSQL_USER"
            break
        }
    }
    Write-Host "Waiting for MySQL to become ready... ($i/60)"
    Start-Sleep -Seconds 5
}

# ============================================================
# Final MySQL readiness validation
# ============================================================

if (-not $MYSQL_POD) {
    Write-Host "❌ MySQL pod was not found."
    exit 1
}

if (-not $MYSQL_READY) {
    Write-Host "❌ MySQL did not become ready."
    Write-Host ""
    Write-Host "MySQL pod status:"
    kubectl get pod $MYSQL_POD -o wide 2>$null
    Write-Host ""
    Write-Host "MySQL logs:"
    kubectl logs $MYSQL_POD --tail=100 2>$null
    exit 1
}

# ============================================================
# Verify database exists
# ============================================================

kubectl exec $MYSQL_POD -- mysql "-u${MYSQL_USER}" "-p${MYSQL_PASSWORD}" -Nse "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='${MYSQL_DATABASE}';" 2>$null | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Host "❌ Database '$MYSQL_DATABASE' could not be accessed."
    kubectl logs $MYSQL_POD --tail=100 2>$null
    exit 1
}

Write-Host "✅ Database '$MYSQL_DATABASE' is accessible."

# ============================================================
# Verify MySQL service
# ============================================================

kubectl get service mysql-service 2>$null | Out-Null
if ($LASTEXITCODE -eq 0) {
    Write-Host "✅ MySQL service 'mysql-service' is available."
} else {
    Write-Host "❌ MySQL service 'mysql-service' was not found."
    exit 1
}

Write-Host "✅ Step 12 completed successfully."

# ============================================================
# STEP 13 — Load schema.sql into MySQL
# ============================================================

Write-Host ""
Write-Host "📚 Step 13: Loading schema.sql into SQL database..."

Get-Content schema.sql | kubectl exec -i $MYSQL_POD -- mysql -uroot "-p${MYSQL_ROOT_PASSWORD}" $MYSQL_DATABASE
if ($LASTEXITCODE -ne 0) {
    Write-Host "❌ schema.sql could not be loaded using MySQL root."
    Write-Host "MySQL logs:"
    kubectl logs $MYSQL_POD --tail=100 2>$null
    exit 1
}

Write-Host "✅ schema.sql loaded successfully."
if (Test-Path "seed.sql") {
    Write-Host "🌱 Seeding sample products (seed.sql)..."
    Get-Content seed.sql | kubectl exec -i $MYSQL_POD -- mysql -uroot "-p${MYSQL_ROOT_PASSWORD}" $MYSQL_DATABASE
}
Write-Host ""
Write-Host "🔎 Checking SQL tables..."
kubectl exec $MYSQL_POD -- mysql "-u${MYSQL_USER}" "-p${MYSQL_PASSWORD}" -Nse "SHOW TABLES FROM ${MYSQL_DATABASE};"

# ============================================================
# STEP 14 — Deploy ShopEase Flask application
# ============================================================

Write-Host ""
Write-Host "🌐 Step 14: Deploying ShopEase application..."

kubectl apply -f deployment.yaml

Write-Host "✅ deployment.yaml applied."

kubectl rollout restart deployment/shopease 2>$null | Out-Null

kubectl rollout status deployment/shopease --timeout=300s

Write-Host "✅ ShopEase Deployment successfully rolled out."

# ============================================================
# STEP 15 — Create/configure ShopEase LoadBalancer Service
# ============================================================

Write-Host ""
Write-Host "🌐 Step 15: Creating ShopEase Service..."

kubectl apply -f service.yaml

$svcPatchFile = Join-Path $env:TEMP "shopease-svc-patch.json"
@'
{"metadata":{"labels":{"app":"shopease"}},"spec":{"ports":[{"name":"http","port":80,"protocol":"TCP","targetPort":5000}]}}
'@ | Set-Content -Path $svcPatchFile -Encoding Ascii
kubectl patch service shopease-service -n default --type=merge --patch-file "$svcPatchFile"

Write-Host "✅ ShopEase Service configured."

kubectl get service shopease-service -n default --show-labels

# ============================================================
# STEP 16 — Verify application pod/endpoints
# ============================================================

Write-Host ""
Write-Host "🔎 Step 16: Verifying ShopEase Pods..."

kubectl wait --for=condition=Ready pods -l app=shopease --timeout=180s

kubectl get pods -l app=shopease -o wide

$ENDPOINTS = kubectl get endpoints shopease-service -o jsonpath='{.subsets[*].addresses[*].ip}' 2>$null

if (-not $ENDPOINTS) {
    Write-Host "❌ ShopEase Service has no endpoints."
    exit 1
}

Write-Host "✅ ShopEase endpoints: $ENDPOINTS"

# ============================================================
# STEP 17 — Configure Prometheus ServiceMonitor
# ============================================================

Write-Host ""
Write-Host "📈 Step 17: Configuring ShopEase Prometheus ServiceMonitor..."

# Note: single-quoted here-string — no variable expansion needed (this is static YAML)
$smYaml = @'
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: shopease
  namespace: monitoring
  labels:
    release: prometheus
spec:
  namespaceSelector:
    matchNames:
      - default
  selector:
    matchLabels:
      app: shopease
  endpoints:
    - port: http
      path: /metrics
      interval: 5s
'@
$smYamlPath = "$env:TEMP\shopease-servicemonitor.yaml"
$smYaml | Set-Content $smYamlPath

kubectl apply -f $smYamlPath

Write-Host "✅ ShopEase ServiceMonitor configured."

# Give Prometheus a few seconds to discover the target.
Start-Sleep -Seconds 10

# ============================================================
# STEP 18 — Verify Flask metrics are being scraped
# ============================================================

Write-Host ""
Write-Host "🔎 Step 18: Verifying Prometheus Flask metrics..."

kubectl get servicemonitor shopease -n monitoring

# Start Prometheus port-forward; reuse an existing process on port 9090.
$port9090InUse = netstat -ano | Select-String ":9090 "
if ($port9090InUse) {
    Write-Host "ℹ️ Port 9090 is already in use; keeping the existing process."
} else {
    $pfLogOut = "$env:TEMP\shopease-prometheus-port-forward.out.log"
    $pfLogErr = "$env:TEMP\shopease-prometheus-port-forward.err.log"
    $pfJob = Start-Process -FilePath "kubectl" `
        -ArgumentList "port-forward", "-n", "monitoring", "svc/prometheus-kube-prometheus-prometheus", "9090:9090" `
        -RedirectStandardOutput $pfLogOut `
        -RedirectStandardError $pfLogErr `
        -PassThru -WindowStyle Hidden
    $pfJob.Id | Set-Content "$env:TEMP\shopease-prometheus-port-forward.pid"
    Start-Sleep -Seconds 5
}

$TARGET_OK        = $false
$targetsJsonPath  = "$env:TEMP\shopease-targets.json"

for ($i = 1; $i -le 12; $i++) {
    try {
        Invoke-RestMethod -Uri 'http://localhost:9090/api/v1/targets' -TimeoutSec 5 |
            ConvertTo-Json -Depth 10 | Set-Content $targetsJsonPath

        $targetsData = Get-Content $targetsJsonPath | ConvertFrom-Json
        $activeTargets = $targetsData.data.activeTargets
        $found = $activeTargets | Where-Object {
            $_.labels.job -eq 'shopease-service' -and $_.health -eq 'up'
        }
        if ($found) {
            $TARGET_OK = $true
            break
        }
    } catch {
        # Prometheus not reachable yet
    }
    Write-Host "Waiting for Prometheus to discover shopease-service... ($i/12)"
    Start-Sleep -Seconds 5
}

if ($TARGET_OK) {
    Write-Host "✅ Prometheus is scraping ShopEase."
} else {
    Write-Host "⚠️ ShopEase target is not UP yet. Showing matching targets:"
    if (Test-Path $targetsJsonPath) {
        $targetsData = Get-Content $targetsJsonPath | ConvertFrom-Json
        foreach ($t in $targetsData.data.activeTargets) {
            $labelsStr = $t.labels | ConvertTo-Json -Compress
            if ($labelsStr -match 'shopease' -or $t.scrapeUrl -match 'shopease') {
                Write-Host "labels: $labelsStr"
                Write-Host "health: $($t.health)"
                Write-Host "url:    $($t.scrapeUrl)"
                Write-Host "error:  $($t.lastError)"
            }
        }
    }
}

# ============================================================
# STEP 19 — Deploy PPO scaler
# ============================================================

Write-Host ""
Write-Host "🤖 Step 19: Deploying PPO Transformer scaler..."

kubectl apply -f scaler-rbac.yaml
kubectl apply -f windows\scaler-deployment.yaml

kubectl rollout status deployment/shopease-scaler --timeout=300s

Write-Host "✅ PPO scaler is running."

# ============================================================
# STEP 20 — Wait for AWS LoadBalancer
# ============================================================

Write-Host ""
Write-Host "🌐 Step 20: Waiting for AWS Load Balancer..."

$PUBLIC_URL = ""

for ($i = 1; $i -le 40; $i++) {
    $PUBLIC_URL = kubectl get service shopease-service -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>$null
    if ($PUBLIC_URL) { break }
    Write-Host "Waiting for Load Balancer... ($i/40)"
    Start-Sleep -Seconds 10
}

if (-not $PUBLIC_URL) {
    Write-Host "❌ Load Balancer hostname was not assigned."
    kubectl get service shopease-service
    exit 1
}

Write-Host "✅ Load Balancer created."

# ============================================================
# STEP 21 — Final verification
# ============================================================

Write-Host ""
Write-Host "🔎 Step 21: Final verification..."

Write-Host ""
Write-Host "Pods:"
kubectl get pods -o wide

Write-Host ""
Write-Host "ShopEase Deployment:"
kubectl get deployment shopease

Write-Host ""
Write-Host "MySQL Deployment:"
kubectl get deployment mysql

Write-Host ""
Write-Host "ShopEase Service:"
kubectl get service shopease-service

Write-Host ""
Write-Host "MySQL Service:"
kubectl get service mysql-service

Write-Host ""
Write-Host "ServiceMonitor:"
kubectl get servicemonitor shopease -n monitoring

Write-Host ""
Write-Host "Scaler logs:"
kubectl logs deployment/shopease-scaler --tail=12 2>$null

# ============================================================
# STEP 22 — Grafana password
# ============================================================

$grafanaB64 = kubectl get secret --namespace monitoring prometheus-grafana -o jsonpath="{.data.admin-password}"
$GRAFANA_PASSWORD = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($grafanaB64))

# ============================================================
# STEP 23 — Prepare Prometheus for monitor.html
# ============================================================

Write-Host ""
Write-Host "📊 Step 23: Preparing Prometheus for monitor.html..."

$port9090InUse = netstat -ano | Select-String ":9090 "
if ($port9090InUse) {
    Write-Host "✅ Prometheus is available at http://localhost:9090"
} else {
    $pfLogOut = "$env:TEMP\shopease-prometheus-port-forward.out.log"
    $pfLogErr = "$env:TEMP\shopease-prometheus-port-forward.err.log"
    $pfJob = Start-Process -FilePath "kubectl" `
        -ArgumentList "port-forward", "-n", "monitoring", "svc/prometheus-kube-prometheus-prometheus", "9090:9090" `
        -RedirectStandardOutput $pfLogOut `
        -RedirectStandardError $pfLogErr `
        -PassThru -WindowStyle Hidden
    $pfJob.Id | Set-Content "$env:TEMP\shopease-prometheus-port-forward.pid"
    Start-Sleep -Seconds 3
    Write-Host "✅ Prometheus available at http://localhost:9090"
}

# ============================================================
# STEP 24 — Verify request rate and latency queries
# ============================================================

Write-Host ""
Write-Host "📈 Step 24: Checking request rate and latency metrics..."

$REQUEST_RATE = "0"
$AVG_LATENCY  = "0"

$rpsJsonPath     = "$env:TEMP\shopease-rps.json"
$latencyJsonPath = "$env:TEMP\shopease-latency.json"

try {
    $rpsUrl = 'http://localhost:9090/api/v1/query?query=sum(rate(flask_http_request_total%7Bjob%3D%22shopease-service%22%7D%5B1m%5D))'
    $rpsResult = Invoke-RestMethod -Uri $rpsUrl -TimeoutSec 5
    $rpsData = $rpsResult.data.result
    if ($rpsData -and $rpsData.Count -gt 0) {
        $REQUEST_RATE = $rpsData[0].value[1]
    }
} catch {
    # Prometheus unavailable or no data
}

try {
    $latUrl = 'http://localhost:9090/api/v1/query?query=(sum(rate(flask_http_request_duration_seconds_sum%7Bjob%3D%22shopease-service%22%7D%5B1m%5D))%20%2F%20sum(rate(flask_http_request_duration_seconds_count%7Bjob%3D%22shopease-service%22%7D%5B1m%5D)))%20*%201000'
    $latResult = Invoke-RestMethod -Uri $latUrl -TimeoutSec 5
    $latData = $latResult.data.result
    if ($latData -and $latData.Count -gt 0) {
        $AVG_LATENCY = $latData[0].value[1]
    }
} catch {
    # Prometheus unavailable or no data
}

Write-Host "Request rate: $REQUEST_RATE req/s"
Write-Host "Average latency: $AVG_LATENCY ms"

# ============================================================
# FINAL
# ============================================================

Write-Host ""
Write-Host "============================================================"
Write-Host "       ✅ SHOP EASE DEPLOYMENT COMPLETED"
Write-Host "============================================================"
Write-Host ""
Write-Host "🌐 ShopEase:"
Write-Host "   http://$PUBLIC_URL"
Write-Host ""
Write-Host "🗄️ SQL:"
Write-Host "   MySQL service: mysql-service:3306"
Write-Host "   Database: $MYSQL_DATABASE"
Write-Host "   User: $MYSQL_USER"
Write-Host "   schema.sql: loaded"
Write-Host ""
Write-Host "🤖 PPO:"
Write-Host "   deployment/shopease-scaler"
Write-Host "   kubectl logs deployment/shopease-scaler -f"
Write-Host ""
Write-Host "📊 Monitor.html:"
Write-Host "   Open: monitor.html"
Write-Host "   Prometheus: http://localhost:9090"
Write-Host ""
Write-Host "📈 Request rate:"
Write-Host '   sum(rate(flask_http_request_total{job="shopease-service"}[1m]))'
Write-Host ""
Write-Host "📈 Average latency:"
Write-Host '   (sum(rate(flask_http_request_duration_seconds_sum{job="shopease-service"}[1m])) / sum(rate(flask_http_request_duration_seconds_count{job="shopease-service"}[1m]))) * 1000'
Write-Host ""
Write-Host "📊 Grafana:"
Write-Host "   kubectl port-forward -n monitoring svc/prometheus-grafana 3000:80"
Write-Host "   Username: admin"
Write-Host "   Password: $GRAFANA_PASSWORD"
Write-Host ""
Write-Host "🔥 Load test (Windows PowerShell or Siege):"
Write-Host "   .\windows\load-test.ps1 -Threads 200 -DurationSeconds 180 -Url `"http://$PUBLIC_URL/`""
Write-Host "   siege -c 200 -t 3m http://$PUBLIC_URL"
Write-Host ""
Write-Host "⚠️ IMPORTANT: Delete AWS resources after the demo:"
Write-Host "   .\windows\delchat.ps1"
Write-Host ""
Write-Host "============================================================"
