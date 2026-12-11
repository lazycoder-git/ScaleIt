# ShopEase — Windows Scripts & Enhanced Configs Folder

All Windows-specific PowerShell scripts, Windows container/deployment overrides, and multi-signal PPO enhancements live inside this `windows/` folder so **none of the root Linux files (`stchat_updated.sh`, `scaler.py`, `Dockerfile.scaler`, `mysql-deployment.yaml`, `scaler-deployment.yaml`, `monitor.html`) are modified**.

## Contents

### Windows Multi-Signal AI & Manifest Overrides
- **`scaler.py`** — Multi-signal (`CPU + Memory + Network + RPS + P95 Latency`) & multi-step (`-2..+2`) autoscaler supporting `SCALER_PROFILE=aws|local`.
- **`train_ppo_agent.py`** — Offline PPO + Transformer trainer (`200` episodes × `100` steps) generating high-confidence `k8s_ppo_model.pth`.
- **`Dockerfile.scaler`** — Builds `shopease-scaler:latest` from `windows/train_ppo_agent.py` + `windows/scaler.py`.
- **`mysql-deployment.yaml`** — MySQL 8.0 deployment with CPU/Memory resource requests & limits.
- **`scaler-deployment.yaml`** — AWS scaler deployment manifest (`SCALER_PROFILE=aws`, `PPO_CONFIDENCE_THRESHOLD=0.70`).
- **`shopease-grafana-dashboard.yaml`** — Auto-provisioned Grafana ConfigMap (`ShopEase AI Autoscaler Live Dashboard`).
- **`monitor.html`** — Browser monitor supporting automatic `:8888` same-origin Prometheus proxy.

### Local Free Environment (Docker Desktop Kubernetes)
- **`deploy-local.ps1`** — Builds images (using `windows/Dockerfile.scaler`), imports into `kind`, installs Prometheus + Grafana + `shopease-grafana-dashboard.yaml` + `metrics-server`, deploys `windows/mysql-deployment.yaml` (`schema.sql` + `seed.sql`), Flask app + `ServiceMonitor`, and the PPO AI autoscaler (`SCALER_PROFILE=local`).
- **`start-monitoring.ps1`** — Starts local port-forwards for ShopEase (`:5000`), Prometheus (`:9090`), Grafana (`:3000`), and serves `windows/monitor.html` (`:8888`).
- **`monitor.ps1`** — Live terminal autoscaling dashboard.
- **`load-test.ps1`** — Multi-threaded PowerShell HTTP load generator with Siege-style Availability %, throughput, and Mean/P95 latency report.
- **`stop-local.ps1`** — Stops port-forwards and cleans up local Kubernetes workloads and Helm releases.

### AWS EKS PowerShell Equivalents
- **`deploy.ps1`** — Windows PowerShell AWS EKS + ECR + ELB deployment (uses `windows/Dockerfile.scaler` and `windows/scaler-deployment.yaml`).
- **`clean.ps1`** / **`delchat.ps1`** — AWS EKS cleanup scripts.

## Quick Start (Administrator PowerShell from Project Root)
```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope Process
cd C:\Users\GHOST\Documents\Pod-scaling-using-AI-version-2

.\windows\deploy-local.ps1        # Local Docker Desktop stack
.\windows\start-monitoring.ps1    # Tab 1: :5000, :8888, :9090, :3000
.\windows\monitor.ps1             # Tab 2: terminal pod dashboard
kubectl logs deployment/shopease-scaler -f   # Tab 3: AI scaler logs
.\windows\load-test.ps1           # Tab 4: load test + Siege stats
```
