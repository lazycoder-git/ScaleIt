# ScaleIt — Self-Healing Cloud Application using Kubernetes Auto Scaling (Windows)

> B.E. Final Year Project | Dept. of CSE | Cambridge Institute of Technology | VTU 2026–27

**ScaleIt** pairs **ShopEase** (a containerized Flask + MySQL 8.0 e-commerce web app on Kubernetes) with an in-cluster **Hybrid PPO + Transformer AI Autoscaler**, **Prometheus**, **Grafana**, and the **ScaleIt Control Plane** (`http://localhost:8888`) built for Windows (Docker Desktop `kind` local cluster and AWS EKS).

---

## Architecture

```
Shoppers / Load Generator (Timed or Continuous)
        │
        ▼  HTTP (:80 -> :5000)
ShopEase Kubernetes Service (LoadBalancer)
        │
        ▼
ShopEase Flask + Gunicorn Pods (1..4 Self-Healing Replicas) ──► MySQL 8.0 Pod (:3306)
        │
        ├──► /metrics scraped every 5s by Prometheus (+ cAdvisor CPU/Mem/Network)
        │          │
        │          ├──► Grafana (:3000/d/shopease-autoscaler)
        │          ├──► ScaleIt UI (:8888 — Live K8s, IST Events, Fault Injection, Load Test)
        │          └──► PPO + Transformer Autoscaler (windows/scaler.py, polls every 15s)
        │                     │
        │                     └──► Confidence Gate (τ=0.70) + Safety/Idle Rules ──► K8s AppsV1Api Patch
```

---

## Project Structure (Windows Runnable Edition)

```
ScaleIt/
├── app.py                          # ShopEase Flask web app + /metrics exporter
├── Dockerfile                      # ShopEase app container image
├── requirements.txt                # Python dependencies
├── schema.sql                      # MySQL database schema
├── seed.sql                        # Sample product catalog (incl. local SVG fallback)
├── deployment.yaml                 # Base ShopEase deployment manifest (for AWS EKS)
├── service.yaml                    # ShopEase LoadBalancer Kubernetes service
├── scaler-rbac.yaml                # ServiceAccount, ClusterRole & Binding for AI scaler
├── shopease-servicemonitor.yaml    # Prometheus 5s /metrics scrape config
├── static/
│   └── powerbank.svg               # Offline SVG graphic for Power Bank product
├── templates/                      # ShopEase Jinja2 HTML views
└── windows/
    ├── deploy-local.ps1            # 1-command local Docker Desktop Kubernetes deployment
    ├── start-monitoring.ps1        # Starts :5000, :8888 (ScaleIt), :9090, :3000 + load API
    ├── stop-local.ps1              # Cleans up local Kubernetes stack
    ├── monitor.html                # ScaleIt UI (Overview, Pods, Auto Scaling, Self-Healing, Load, IST Logs)
    ├── monitor.ps1                 # Live PowerShell terminal pod monitor
    ├── load-test.ps1               # Multi-threaded PowerShell HTTP load generator
    ├── scaler.py                   # Multi-signal PPO + Transformer hybrid autoscaler
    ├── train_ppo_agent.py          # Offline PPO + Transformer trainer (200 episodes x 100 steps)
    ├── Dockerfile.scaler           # Builds shopease-scaler:latest from windows/ scaler & trainer
    ├── shopease-grafana-dashboard.yaml  # Provisioned 11-panel Grafana ConfigMap
    ├── mysql-deployment.yaml       # MySQL 8.0 Kubernetes deployment + Service
    ├── scaler-deployment.yaml      # AWS EKS autoscaler Deployment manifest
    ├── deploy.ps1                  # AWS EKS + ECR + ELB PowerShell deployment
    └── clean.ps1 / delchat.ps1     # AWS EKS resource cleanup scripts
```

---

## Tech Stack

| Layer | Technology |
| :--- | :--- |
| **Application** | Python 3.11, Flask, Gunicorn, `prometheus_flask_exporter` |
| **Database** | MySQL 8.0 (in-cluster Kubernetes Deployment) |
| **AI Autoscaler** | PyTorch (CPU), Transformer Encoder (`20 × 6` window) + PPO Actor-Critic (`{-2..+2}`), Confidence Gate `τ = 0.70` + Multi-Signal & Safety Rules |
| **Observability** | Prometheus (`ServiceMonitor` 5s), Grafana (11-panel dashboard), **ScaleIt** (`:8888`, IST timestamps) |
| **Orchestration** | Kubernetes (`Docker Desktop kind` local profile or `AWS EKS` production profile) |
| **Automation** | Windows PowerShell 5.1, Docker, `kubectl`, Helm v3 |

---

## Quick Start (Windows — Free Local Kubernetes)

**Prerequisites:** Docker Desktop (with Kubernetes enabled), `kubectl`, and Helm installed.

Open **Administrator PowerShell**:

```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope Process
git clone https://github.com/lazycoder-git/ScaleIt.git
cd ScaleIt
kubectl config use-context docker-desktop

# 1. Build images, install Prometheus/Grafana, MySQL, ShopEase, and AI Autoscaler
.\windows\deploy-local.ps1

# 2. Launch ScaleIt Control Plane (:8888) + port-forwards (:5000, :9090, :3000)
.\windows\start-monitoring.ps1
```

Once running, open:
- **ScaleIt UI:** `http://localhost:8888`
- **ShopEase Storefront:** `http://localhost:5000`
- **Prometheus UI:** `http://localhost:9090`
- **Grafana Dashboard:** `http://localhost:3000/d/shopease-autoscaler` *(login `admin` / password printed in terminal)*

Optional live scaler logs in another PowerShell tab:
```powershell
kubectl logs deployment/shopease-scaler -f
```

To tear down the local deployment:
```powershell
.\windows\stop-local.ps1
```
