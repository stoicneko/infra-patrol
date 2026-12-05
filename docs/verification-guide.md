# Infra-Patrol 验证与演练指南

本文档提供离线测试、Docker SSH 批量巡检实验以及真实 Kubernetes（kubeadm/kind）故障注入的完整验证步骤。

---

## 1. 离线单元测试与语法校验

```bash
# 检查所有 .sh 脚本语法（bash -n）、CRLF 零残留、--mock 与 --local 输出契约
make test-shell

# 运行 k8s-diag Go 单元测试（Nodes / Pods / Workloads / Events / Render）
make test-go
```

---

## 2. Docker SSH 批量巡检实验

使用 `host-patrol/docker-compose.yml` 启动两台轻量 SSH 容器（端口 `2221` 与 `2222`）验证并发 SSH 采集与异常容错：

```bash
# 启动 SSH 测试容器
docker compose -f host-patrol/docker-compose.yml up -d

# 配置免密公钥或使用 ssh-copy-id（默认用户 ops / 密码 patrolpass）
ssh-copy-id -p 2221 ops@127.0.0.1
ssh-copy-id -p 2222 ops@127.0.0.1
```

创建测试清单 `/tmp/docker-hosts.conf`（刻意加入一台不可达主机验证 `HOST_SSH_UNREACHABLE` 容错）：

```text
ssh-node-01 127.0.0.1 2221 ops ~/.ssh/id_ed25519 2222
ssh-node-02 127.0.0.1 2222 ops ~/.ssh/id_ed25519 2222,9999
dead-node   127.0.0.1 2299 ops ~/.ssh/id_ed25519 22
```

运行巡检并验证：

```bash
bash host-patrol/patrol.sh --hosts /tmp/docker-hosts.conf --concurrency 3 --format table
```

预期结果：
- `ssh-node-01`、`ssh-node-02` 正常返回指标；
- `ssh-node-02` 报告 `9999` 端口离线（`HOST_PORT_DOWN`）；
- `dead-node` 报告 `HOST_SSH_UNREACHABLE`（`CRIT`），且不会中断整批巡检。

清理容器：

```bash
docker compose -f host-patrol/docker-compose.yml down
```

---

## 3. Kubernetes 故障注入验证（kubeadm / kind）

`k8s-diag/testdata/fault-injection.yaml` 会在 `patrol-demo` 命名空间创建四类典型故障：
- `pending-pod`：请求 `999` 核 CPU 与 `999Gi` 内存，触发调度失败（`K8S_POD_PENDING`）及 `FailedScheduling` Warning 事件；
- `crashloop-pod`：启动即 `exit 1`，触发 `K8S_POD_CRASHLOOP` 与 `BackOff` 事件；
- `oom-pod`：申请 128Mi 内存但 `limits.memory=32Mi`，触发 `K8S_POD_OOMKILLED`；
- `unbounded-app`：未配置 `resources.requests/limits` 的 Deployment，触发 `K8S_WORKLOAD_NO_RESOURCES`。

### 验证步骤

```bash
# 1. 下发故障注入清单
kubectl apply -f k8s-diag/testdata/fault-injection.yaml

# 2. 等待约 30~60 秒让 CrashLoopBackOff 与 OOMKilled 状态稳定
kubectl get pods -n patrol-demo

# 3. 运行 k8s-diag 扫描 patrol-demo 命名空间
./bin/k8s-diag scan --all -n patrol-demo -o table
./bin/k8s-diag scan --all -n patrol-demo -o json | jq '.summary'

# 4. 运行一体化巡检（本地主机 + 真实集群）并输出 Markdown 报告
./patrol-all.sh --local-host -n patrol-demo --out reports/k8s-verify.md

# 5. 验证完成后清理测试命名空间
kubectl delete -f k8s-diag/testdata/fault-injection.yaml
```
