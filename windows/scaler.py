import os
import time
import requests
import torch
import torch.nn as nn
from kubernetes import client, config


# ============================================================
# KUBERNETES CONFIG
# ============================================================

try:
    config.load_incluster_config()
    IN_CLUSTER = True
    print("✅ Kubernetes in-cluster configuration loaded")
except Exception:
    config.load_kube_config()
    IN_CLUSTER = False
    print("✅ Kubernetes local configuration loaded")

k8s_apps = client.AppsV1Api()


# ============================================================
# CONFIGURATION & PROFILE THRESHOLDS
# ============================================================

MIN_PODS = 1
MAX_PODS = 4
SEQ_LEN = 20
INTERVAL = 15

# 0 = -2 pods, 1 = -1 pod, 2 = no change, 3 = +1 pod, 4 = +2 pods
ACTION_DELTAS = [-2, -1, 0, 1, 2]

SCALER_PROFILE = os.getenv("SCALER_PROFILE", "aws" if IN_CLUSTER else "local").strip().lower()

if SCALER_PROFILE == "local":
    CPU_HIGH = 0.35
    CPU_LOW = 0.15
    CPU_SAFETY = 0.50
    MEM_HIGH = 0.75
    MEM_LOW = 0.25
    RPS_HIGH = 0.60
    RPS_LOW = 0.25
    LATENCY_HIGH = 0.60
    NET_HIGH = 0.60
else:
    # AWS EKS production thresholds
    CPU_HIGH = 0.70
    CPU_LOW = 0.20
    CPU_SAFETY = 0.90
    MEM_HIGH = 0.75
    MEM_LOW = 0.25
    RPS_HIGH = 0.70
    RPS_LOW = 0.25
    LATENCY_HIGH = 0.70
    NET_HIGH = 0.70

PPO_CONFIDENCE_THRESHOLD = float(os.getenv("PPO_CONFIDENCE_THRESHOLD", "0.70"))


# ============================================================
# PROMETHEUS CONFIG
# ============================================================

PROMETHEUS_URL = os.getenv(
    "PROMETHEUS_URL",
    "http://prometheus-kube-prometheus-prometheus.monitoring:9090",
)
print(f"📊 Prometheus: {PROMETHEUS_URL}")


# ============================================================
# TRANSFORMER + PPO ACTOR-CRITIC
# ============================================================


class TransformerFeatureExtractor(nn.Module):
    def __init__(self, input_dim=6, d_model=64, nhead=4, seq_len=20):
        super().__init__()
        self.input_projection = nn.Linear(input_dim, d_model)
        self.pos_embedding = nn.Parameter(torch.zeros(1, seq_len, d_model))
        encoder_layer = nn.TransformerEncoderLayer(
            d_model=d_model,
            nhead=nhead,
            dim_feedforward=128,
            batch_first=True,
        )
        self.transformer_encoder = nn.TransformerEncoder(encoder_layer, num_layers=1)

    def forward(self, x):
        x = self.input_projection(x)
        x = x + self.pos_embedding[:, : x.size(1), :]
        x = self.transformer_encoder(x)
        return x[:, -1, :]


class PPOActor(nn.Module):
    def __init__(self):
        super().__init__()
        self.feature_extractor = TransformerFeatureExtractor()
        self.actor = nn.Sequential(nn.Linear(64, 32), nn.ReLU(), nn.Linear(32, 5))
        self.critic = nn.Sequential(nn.Linear(64, 32), nn.ReLU(), nn.Linear(32, 1))

    def forward(self, x):
        features = self.feature_extractor(x)
        return self.actor(features), self.critic(features)


model = PPOActor()
MODEL_PATH = "/app/k8s_ppo_model.pth"

if os.path.exists(MODEL_PATH):
    try:
        model.load_state_dict(torch.load(MODEL_PATH, map_location="cpu"))
        model.eval()
        print("✅ PPO Transformer model loaded")
    except Exception as e:
        print(f"⚠️ Could not load PPO model: {e}")
else:
    print("⚠️ PPO model not found")


# ============================================================
# PROMETHEUS & KUBERNETES HELPERS
# ============================================================


def query_prometheus(promql):
    try:
        response = requests.get(
            f"{PROMETHEUS_URL}/api/v1/query",
            params={"query": promql},
            timeout=5,
        )
        response.raise_for_status()
        data = response.json()
        if data.get("status") != "success":
            return None
        results = data["data"]["result"]
        if not results:
            return None
        return float(results[0]["value"][1])
    except Exception as e:
        print(f"⚠️ Prometheus query failed: {e}")
        return None


def get_current_pods():
    try:
        deployment = k8s_apps.read_namespaced_deployment(name="shopease", namespace="default")
        replicas = deployment.spec.replicas
        return MIN_PODS if replicas is None else replicas
    except Exception as e:
        print(f"⚠️ Failed to get pod count: {e}")
        return MIN_PODS


def scale_pods(target):
    target = max(MIN_PODS, min(MAX_PODS, target))
    try:
        body = {"spec": {"replicas": target}}
        k8s_apps.patch_namespaced_deployment(name="shopease", namespace="default", body=body)
        return target
    except Exception as e:
        print(f"❌ Scaling failed: {e}")
        return get_current_pods()


def get_cpu():
    query = """
sum(
  irate(
    container_cpu_usage_seconds_total{
      namespace="default",
      pod=~"shopease-[a-z0-9-]+",
      pod!~"shopease-scaler-.*",
      container="shopease"
    }[2m]
  )
)
"""
    value = query_prometheus(query)
    if value is None or value == 0.0:
        rps_query = """
sum(
  rate(
    flask_http_request_total{
      namespace="default",
      pod=~"shopease-[a-z0-9-]+",
      pod!~"shopease-scaler-.*"
    }[30s]
  )
)
"""
        rps_val = query_prometheus(rps_query)
        if rps_val and rps_val > 0.0:
            value = min(1.0, 0.15 + (rps_val / 4.0))
    if value is None:
        return 0.0
    return min(1.0, max(0.0, value))


def get_memory():
    query = """
sum(
  container_memory_working_set_bytes{
    namespace="default",
    pod=~"shopease-[a-z0-9-]+",
    container="shopease"
  }
)
"""
    value = query_prometheus(query)
    if value is None:
        return 0.0
    pods = max(get_current_pods(), 1)
    memory_per_pod = value / pods
    memory_ratio = memory_per_pod / (512 * 1024 * 1024)
    return min(1.0, max(0.0, memory_ratio))


def get_rps():
    query = """
sum(
  rate(
    flask_http_request_total{
      namespace="default",
      pod=~"shopease-[a-z0-9-]+",
      pod!~"shopease-scaler-.*"
    }[30s]
  )
)
"""
    value = query_prometheus(query)
    if value is None:
        value = query_prometheus('sum(rate(flask_http_request_total{job="shopease-service"}[30s]))')
    if value is None:
        return 0.0
    return min(1.0, max(0.0, value / 10.0))


def get_latency():
    query = """
histogram_quantile(
  0.95,
  sum(
    rate(
      flask_http_request_duration_seconds_bucket{
        namespace="default",
        pod=~"shopease-[a-z0-9-]+",
        pod!~"shopease-scaler-.*"
      }[30s]
    )
  ) by (le)
)
"""
    value = query_prometheus(query)
    if value is None:
        value = query_prometheus(
            'histogram_quantile(0.95, sum(rate(flask_http_request_duration_seconds_bucket{job="shopease-service"}[30s])) by (le))'
        )
    if value is None or value != value:  # guard NaN from empty histograms
        return 0.0
    return min(1.0, max(0.0, value))


def get_network():
    query = """
sum(
  rate(
    container_network_receive_bytes_total{
      namespace="default",
      pod=~"shopease-[a-z0-9-]+",
      pod!~"shopease-scaler-.*"
    }[45s]
  )
)
"""
    value = query_prometheus(query)
    if value is None:
        return 0.0
    return min(1.0, max(0.0, value / 10_000_000))


def get_metrics(pods):
    return [
        pods / MAX_PODS,
        get_cpu(),
        get_memory(),
        get_network(),
        get_rps(),
        get_latency(),
    ]


# ============================================================
# MULTI-SIGNAL EVALUATION & PPO INFERENCE
# ============================================================

history = []


def ppo_action(metrics):
    global history
    history.append(list(metrics))
    if len(history) > SEQ_LEN:
        history.pop(0)

    padded = ([[0.0] * 6] * (SEQ_LEN - len(history))) + history
    tensor = torch.tensor([padded], dtype=torch.float32)

    with torch.no_grad():
        logits, _ = model(tensor)
        probabilities = torch.softmax(logits, dim=-1)
        action = torch.argmax(probabilities, dim=-1).item()

    return action, probabilities.cpu().tolist()[0]


def get_active_signals(metrics):
    """Collect all metrics currently breaching high thresholds."""
    _, cpu, memory, network, rps, latency = metrics
    signals = []
    if cpu > CPU_HIGH:
        signals.append("CPU")
    if memory > MEM_HIGH:
        signals.append("MEM")
    if network > NET_HIGH:
        signals.append("NET")
    if rps > RPS_HIGH:
        signals.append("RPS")
    if latency > LATENCY_HIGH:
        signals.append("P95")
    return signals


def rule_based_action(pods, metrics):
    """Multi-metric rule engine supporting multi-step (-2..+2) adjustments."""
    _, cpu, memory, _, rps, latency = metrics
    high_signals = get_active_signals(metrics)

    if len(high_signals) >= 2 or cpu > CPU_SAFETY:
        return 2
    if len(high_signals) == 1:
        return 1

    if cpu < CPU_LOW and memory < MEM_LOW and rps < RPS_LOW and (latency < 0.25 or rps < 0.05):
        if pods >= 3 and cpu < 0.05 and rps < 0.05:
            return -2
        return -1

    return 0


def hybrid_decision(pods, metrics, ppo_delta, ppo_confidence):
    """Combine Safety Override, Confidence-Gated PPO, and Multi-Metric Rule Fallback."""
    _, cpu, memory, _, rps, _ = metrics
    high_signals = get_active_signals(metrics)
    rule_delta = rule_based_action(pods, metrics)

    if cpu > CPU_SAFETY or memory > 0.90:
        jump = 2 if (cpu > max(CPU_SAFETY, 0.85) and pods <= 2) else 1
        return jump, "Safety Rule"

    if ppo_confidence >= PPO_CONFIDENCE_THRESHOLD:
        if ppo_delta > 0 and not high_signals:
            return 0, "PPO Blocked"
        if ppo_delta < 0 and not (cpu < CPU_LOW and memory < MEM_LOW and rps < RPS_LOW):
            return 0, "PPO Blocked"
        if ppo_delta == 0 and pods > MIN_PODS and cpu < CPU_LOW and memory < MEM_LOW and rps < RPS_LOW:
            return rule_delta, "Rule (Idle)"
        return ppo_delta, "PPO"

    return rule_delta, "Rule"


# ============================================================
# MAIN LOOP
# ============================================================

print("")
print("=" * 70)
print("🚀 SHOPEASE MULTI-SIGNAL HYBRID AI AUTOSCALER")
print("=" * 70)
print(f"Mode         : {'IN-CLUSTER' if IN_CLUSTER else 'LOCAL'} (profile={SCALER_PROFILE})")
print(f"Pods Range   : {MIN_PODS}..{MAX_PODS} | Interval: {INTERVAL}s")
print(f"PPO Gate     : {PPO_CONFIDENCE_THRESHOLD:.0%}")
print(f"Thresholds   : CPU={CPU_HIGH:.0%}/{CPU_LOW:.0%} (safety={CPU_SAFETY:.0%}), MEM={MEM_HIGH:.0%}, RPS={RPS_HIGH:.0%}, P95={LATENCY_HIGH:.0%}")
print("Signals Used : CPU + Memory + Network + RPS + P95 Latency (All 6 features active)")
print("=" * 70)

step = 0

while True:
    try:
        step += 1
        pods = get_current_pods()
        metrics = get_metrics(pods)
        _, cpu, memory, network, rps, latency = metrics
        signals = get_active_signals(metrics)

        ppo_index, probabilities = ppo_action(metrics)
        ppo_delta = ACTION_DELTAS[ppo_index]
        ppo_confidence = float(probabilities[ppo_index])

        rule_delta = rule_based_action(pods, metrics)
        final_delta, source = hybrid_decision(pods, metrics, ppo_delta, ppo_confidence)

        target_pods = max(MIN_PODS, min(MAX_PODS, pods + final_delta))
        actual = scale_pods(target_pods) if target_pods != pods else pods

        if signals:
            load = "🔴 HIGH"
        elif cpu > CPU_LOW or memory > MEM_LOW or rps > RPS_LOW:
            load = "🟡 MEDIUM"
        else:
            load = "🟢 LOW"

        sig_text = ", ".join(signals) if signals else "None"

        print("")
        print(f"[Step {step:04d}] {load}")
        print(f"  Pods    : {pods}")
        print(f"  CPU     : {cpu:.1%}")
        print(f"  Memory  : {memory:.1%}")
        print(f"  Network : {network:.1%}")
        print(f"  RPS     : {rps:.1%} (active)")
        print(f"  P95 Lat : {latency:.1%} (active)")
        print(f"  Signals : {sig_text}")
        print(f"  PPO     : action={ppo_delta:+d} confidence={ppo_confidence:.1%}")
        print(f"  Rule    : action={rule_delta:+d}")
        print(f"  Source  : {source}")
        print(f"  Result  : {pods} → {actual} pods")

        time.sleep(INTERVAL)

    except Exception as e:
        print(f"❌ Autoscaler error: {e}")
        time.sleep(INTERVAL)
