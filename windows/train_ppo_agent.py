"""
Offline PPO + Transformer Training Script for ShopEase Kubernetes Autoscaler.

Trains the exact PPOActor + TransformerFeatureExtractor architecture used by
scaler.py across all 6 operational metrics:
    [pods/4, cpu, memory, network, rps, p95_latency]
and 5 discrete scaling actions:
    [-2, -1, 0, +1, +2]

Run inside the scaler container (or any Python environment with PyTorch):
    python3 train_ppo_agent.py
"""

import os
import random
import torch
import torch.nn as nn
import torch.optim as optim

MIN_PODS = 1
MAX_PODS = 4
SEQ_LEN = 20
ACTION_DELTAS = [-2, -1, 0, 1, 2]

EPISODES = int(os.getenv("PPO_EPISODES", "200"))
STEPS_PER_EPISODE = 100
LR = 5e-4
GAMMA = 0.99
GAE_LAMBDA = 0.95
EPS_CLIP = 0.2
PPO_EPOCHS = 5
ENTROPY_COEF = 0.002
VALUE_COEF = 0.5
MODEL_OUT = "k8s_ppo_model.pth"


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


class K8sScalingEnv:
    """Simulated multi-metric Kubernetes scaling environment."""

    def __init__(self):
        self.pods = 1
        self.step_idx = 0
        self.regime = 0
        self.history = []

    def reset(self):
        self.pods = random.choice([1, 2])
        self.step_idx = 0
        self.regime = random.choice([0, 1, 2, 3])
        self.history = []
        return self._observe(self._sample_demand())

    def _sample_demand(self):
        # Cycle through idle, moderate, burst spike, and sustained high regimes
        if self.step_idx % 20 == 0:
            self.regime = random.choices([0, 1, 2, 3], weights=[0.30, 0.30, 0.25, 0.15])[0]

        if self.regime == 0:  # Low / idle
            base = random.uniform(0.03, 0.14)
            mem = random.uniform(0.08, 0.20)
            net = random.uniform(0.00, 0.05)
            rps = random.uniform(0.00, 0.10)
        elif self.regime == 1:  # Medium steady
            base = random.uniform(0.35, 0.65)
            mem = random.uniform(0.25, 0.55)
            net = random.uniform(0.10, 0.35)
            rps = random.uniform(0.25, 0.55)
        elif self.regime == 2:  # High load
            base = random.uniform(0.95, 1.85)
            mem = random.uniform(0.40, 0.80)
            net = random.uniform(0.35, 0.75)
            rps = random.uniform(0.60, 1.00)
        else:  # Flash spike (needs +2 jump)
            base = random.uniform(1.85, 3.20)
            mem = random.uniform(0.55, 0.95)
            net = random.uniform(0.60, 1.00)
            rps = random.uniform(0.80, 1.00)
        return base, mem, net, rps

    def _observe(self, demand):
        base_cpu, mem_base, net, rps = demand
        cpu = min(1.0, max(0.0, base_cpu / max(1, self.pods * 0.75)))
        mem = min(1.0, max(0.0, mem_base / max(1.0, self.pods * 0.5)))
        lat = min(1.0, max(0.01, (cpu * 0.6 + rps * 0.4) / max(1, self.pods * 0.5)))
        vec = [self.pods / MAX_PODS, cpu, mem, net, rps, lat]
        self.history.append(vec)
        if len(self.history) > SEQ_LEN:
            self.history.pop(0)
        padded = [[0.0] * 6] * (SEQ_LEN - len(self.history)) + list(self.history)
        return padded, vec

    def step(self, action_idx):
        delta = ACTION_DELTAS[action_idx]
        prev_pods = self.pods
        self.pods = max(MIN_PODS, min(MAX_PODS, prev_pods + delta))
        self.step_idx += 1

        demand = self._sample_demand()
        state, vec = self._observe(demand)
        _, cpu, mem, net, rps, lat = vec

        # Multi-metric reward shaping for decisive scaling actions
        reward = 0.0
        high_pressure = (cpu > 0.70 or mem > 0.75 or (rps > 0.70 and lat > 0.60))
        extreme_pressure = (cpu > 0.88 and rps > 0.75)
        idle = (cpu < 0.18 and mem < 0.25 and rps < 0.15)

        if extreme_pressure and prev_pods <= 2:
            reward += 2.0 if delta == 2 else (0.5 if delta == 1 else -2.0)
        elif high_pressure and prev_pods < MAX_PODS:
            reward += 1.5 if delta == 1 else (-1.5 if delta <= 0 else 0.3)
        elif idle and prev_pods > MIN_PODS:
            if prev_pods >= 3 and cpu < 0.08 and delta == -2:
                reward += 1.8
            elif delta == -1:
                reward += 1.5
            else:
                reward -= 1.5
        elif not high_pressure and not idle:
            reward += 1.2 if delta == 0 else -0.8
        else:
            # At boundary (already MIN_PODS when idle, or MAX_PODS when overloaded)
            reward += 1.0 if delta == 0 else -0.6

        # Penalize oscillating or clipped impossible moves
        if (prev_pods == MIN_PODS and delta < 0) or (prev_pods == MAX_PODS and delta > 0):
            reward -= 0.7

        return state, reward


def compute_gae(rewards, values, next_value):
    advantages = []
    gae = 0.0
    vals = values + [next_value]
    for t in reversed(range(len(rewards))):
        delta = rewards[t] + GAMMA * vals[t + 1] - vals[t]
        gae = delta + GAMMA * GAE_LAMBDA * gae
        advantages.insert(0, gae)
    returns = [adv + val for adv, val in zip(advantages, values)]
    return advantages, returns


def train():
    torch.manual_seed(42)
    random.seed(42)

    model = PPOActor()
    optimizer = optim.Adam(model.parameters(), lr=LR)
    env = K8sScalingEnv()

    print(f"Training PPO+Transformer for {EPISODES} episodes x {STEPS_PER_EPISODE} steps...")

    for ep in range(1, EPISODES + 1):
        state, _ = env.reset()
        states, actions, log_probs, rewards, values = [], [], [], [], []

        for _ in range(STEPS_PER_EPISODE):
            x = torch.tensor([state], dtype=torch.float32)
            with torch.no_grad():
                logits, value = model(x)
                dist = torch.distributions.Categorical(logits=logits)
                action = dist.sample()
                log_prob = dist.log_prob(action)

            next_state, reward = env.step(action.item())
            states.append(state)
            actions.append(action.item())
            log_probs.append(log_prob.item())
            rewards.append(reward)
            values.append(value.item())
            state = next_state

        with torch.no_grad():
            _, next_val = model(torch.tensor([state], dtype=torch.float32))
        advantages, returns = compute_gae(rewards, values, next_val.item())

        states_t = torch.tensor(states, dtype=torch.float32)
        actions_t = torch.tensor(actions, dtype=torch.long)
        old_lp_t = torch.tensor(log_probs, dtype=torch.float32)
        adv_t = torch.tensor(advantages, dtype=torch.float32)
        adv_t = (adv_t - adv_t.mean()) / (adv_t.std() + 1e-8)
        ret_t = torch.tensor(returns, dtype=torch.float32)

        for _ in range(PPO_EPOCHS):
            logits, vals = model(states_t)
            dist = torch.distributions.Categorical(logits=logits)
            new_lp = dist.log_prob(actions_t)
            entropy = dist.entropy().mean()

            ratio = torch.exp(new_lp - old_lp_t)
            surr1 = ratio * adv_t
            surr2 = torch.clamp(ratio, 1.0 - EPS_CLIP, 1.0 + EPS_CLIP) * adv_t
            actor_loss = -torch.min(surr1, surr2).mean()
            critic_loss = nn.MSELoss()(vals.squeeze(-1), ret_t)
            loss = actor_loss + VALUE_COEF * critic_loss - ENTROPY_COEF * entropy

            optimizer.zero_grad()
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 0.5)
            optimizer.step()

        if ep % 50 == 0 or ep == 1:
            avg_rew = sum(rewards) / len(rewards)
            with torch.no_grad():
                probs = torch.softmax(model(states_t)[0], dim=-1)
                avg_conf = probs.max(dim=-1).values.mean().item()
            print(f"[Episode {ep:03d}/{EPISODES}] avg_reward={avg_rew:+.3f} avg_confidence={avg_conf:.1%}")

    torch.save(model.state_dict(), MODEL_OUT)
    print(f"Saved trained weights to {MODEL_OUT} ({os.path.getsize(MODEL_OUT)} bytes)")


if __name__ == "__main__":
    train()
