# Infra-Patrol

[![CI](https://github.com/stoicneko/infra-patrol/actions/workflows/ci.yml/badge.svg)](https://github.com/stoicneko/infra-patrol/actions/workflows/ci.yml)

面向生产主机与 Kubernetes 集群的一体化巡检与诊断工具集：通过**无 Agent SSH 批量巡检（Bash）**与**集群状态诊断 CLI（Go + client-go）**输出统一 JSON Schema 报告，并自动关联可执行的排障 Runbook 命令。

---

## 架构概览

```mermaid
flowchart LR
    A["host-patrol/patrol.sh<br/>(Bash 并发 SSH + collector.sh)"] -->|Unified JSON| C["patrol-all.sh<br/>(jq 聚合 & Runbook 富化)"]
    B["k8s-diag scan --all<br/>(Go + client-go + cobra)"] -->|Unified JSON| C
    D["runbook/index.json<br/>(15 类故障可执行命令映射)"] --> C
    C --> E["Markdown / JSON 巡检报告"]
```

### 核心模块

- **`host-patrol/`**：无 Agent 远程主机巡检。远端仅需基础 Linux 工具与 Bash（无需 `jq`），通过 `collector.sh` 输出 `key=value` 指标；控制端 `patrol.sh` 支持并发控制、不可达主机容错（`HOST_SSH_UNREACHABLE`）、阈值评估及 `--mock` / `--local` 模式。
- **`k8s-diag/`**：基于 `client-go` 与 `cobra` 的集群诊断 CLI，覆盖 Node 就绪/压力状态、Pod 异常（`Pending` / `CrashLoopBackOff` / `ImagePullBackOff` / `OOMKilled` / 高重启）、无 Requests/Limits 的 Workload 以及 `Warning` 事件聚合，内置 `--mock` Fake Clientset 以便离线测试与演示。
- **`runbook/`**：`index.json` 与 `troubleshooting-runbook.md` 将每个诊断告警码映射到标准化的排障命令（如 `lsof +L1`、`ss -tanp`、`kubectl logs --previous`）。
- **`patrol-all.sh`**：串联双层巡检结果，通过 `jq` 合并统计并在 `WARN`/`CRIT` Finding 中注入 `runbook_commands`。

---

## 统一报告 Schema

`host-patrol/patrol.sh --format json` 与 `k8s-diag scan -o json` 共用同一结构，以 [schema/report.schema.json](schema/report.schema.json) 为唯一事实来源：shell 测试会用它校验 host-patrol、k8s-diag 与 patrol-all 的全部 JSON 输出（含 SSH 不可达、K8s API 不可达这类合成结果），并确认每个 WARN/CRIT 的 `runbook_id` 都能在 `runbook/index.json` 中找到。字段改动必须先改 schema。

```json
{
  "source": "host-patrol | k8s-diag",
  "generated_at": "2026-12-05T17:00:00Z",
  "summary": { "ok": 0, "warn": 0, "crit": 0 },
  "findings": [
    {
      "layer": "host | k8s",
      "target": "db-01 | default/worker-crash",
      "category": "cpu_load | memory | disk | inode | zombie | tcp_state | port | node | pod | workload_resources | event | api",
      "severity": "OK | WARN | CRIT",
      "code": "HOST_INODE_HIGH | K8S_POD_CRASHLOOP | ...",
      "message": "concise factual detail",
      "runbook_id": "RB-HOST-INODE | RB-K8S-POD-CRASHLOOP | ..."
    }
  ]
}
```

---

## 快速开始

### 前置依赖
- Go 1.22+
- Bash 4+、`jq`、`awk`、`openssh-client`

### 构建与测试

```bash
# 构建 k8s-diag 二进制至 bin/k8s-diag
make build

# 运行 Go 单元测试与 Shell 自动化测试
make test
```

### 一键离线演示（Mock 模式）

```bash
# 输出融合 Host + K8s + Runbook 命令的 Markdown 巡检报告
./patrol-all.sh --mock

# 输出 JSON 并保存到文件
./patrol-all.sh --mock --format json --out reports/mock-patrol.json
```

### 真实环境运行

```bash
# 1. 复制并编辑主机清单与阈值配置
cp configs/hosts.example.conf configs/hosts.conf
cp configs/thresholds.example.conf configs/thresholds.conf

# 2. 单独执行主机巡检
bash host-patrol/patrol.sh --hosts configs/hosts.conf --thresholds configs/thresholds.conf --concurrency 10

# 3. 单独执行 K8s 诊断
./bin/k8s-diag scan --all --kubeconfig ~/.kube/config -o table

# 4. 联合巡检并生成报告
./patrol-all.sh --hosts configs/hosts.conf --thresholds configs/thresholds.conf --out reports/daily-patrol.md

# 5. 用于 cron 告警或 CI 门禁：存在 CRIT 时退出码为 2（报告照常输出）
./patrol-all.sh --hosts configs/hosts.conf --fail-on crit --out reports/daily-patrol.md || echo "patrol found CRIT"
```

- **阈值文件只当数据解析**：只接受已知的 `KEY=数字` 行（`LOAD_PER_CORE_*` 可为小数），其他内容一律忽略并在 stderr 警告，不会被 `source` 执行。
- **Runbook 命令自动填参**：K8s 结果的 `<namespace>`、`<pod-name>`、`<node-name>` 占位符会按 finding 的 target 填成实际名称，报告里的命令可直接复制执行。
- **退出码**：`0` 正常；`1` 参数或运行错误；`2` 存在不低于 `--fail-on` 级别的结果。
- **最小权限**：[deploy/rbac.yaml](deploy/rbac.yaml) 为 k8s-diag 提供只读 ServiceAccount，权限恰好覆盖它发出的 6 次 LIST（nodes / pods / events / deployments / statefulsets / daemonsets），不含 secrets 与任何写权限：

```bash
kubectl apply -f deploy/rbac.yaml
kubectl auth can-i --list --as=system:serviceaccount:infra-patrol:k8s-diag
```

[deploy/verify-rbac.sh](deploy/verify-rbac.sh) 可在任意集群上一键核对：只读权限齐全、secrets 与所有写操作被拒绝，并以该 ServiceAccount 身份完整跑一遍 `k8s-diag scan --all`。CI 的 `kind-rbac` 任务会在注入故障的 kind 集群上执行它。

---

## 真机实测结果（脱敏）

2 台 Docker SSH 容器 + 双节点 kind 集群，注入 [`k8s-diag/testdata/fault-injection.yaml`](k8s-diag/testdata/fault-injection.yaml) 后执行 `patrol-all.sh`，合并输出 20 条结果（`OK=3 | WARN=14 | CRIT=3`）。节选：

| Severity | Layer | Target | Code | Runbook | Message |
| --- | --- | --- | --- | --- | --- |
| OK | host | `ssh-node-01` | `HOST_OK` | - | all host checks healthy (load1m=0.56, mem=28%, disk=1%, inode=1%) |
| CRIT | host | `ssh-node-02` | `HOST_PORT_DOWN` | `RB-HOST-PORT` | required port(s) down: 8080 |
| CRIT | k8s | `patrol-demo/crashloop-pod` | `K8S_POD_CRASHLOOP` | `RB-K8S-POD-CRASHLOOP` | container crasher terminated with Error (exit=1, restarts=4) |
| CRIT | k8s | `patrol-demo/oom-pod` | `K8S_POD_OOMKILLED` | `RB-K8S-POD-OOM` | container mem-hog terminated with OOMKilled (restarts=1) |
| WARN | k8s | `patrol-demo/pending-pod` | `K8S_POD_PENDING` | `RB-K8S-POD-PENDING` | pod Pending (Unschedulable: 0/2 nodes are available: 1 Insufficient cpu, 1 Insufficient memory, ...) |
| WARN | k8s | `patrol-demo/Deployment/unbounded-app` | `K8S_WORKLOAD_NO_RESOURCES` | `RB-K8S-RESOURCES` | container app missing requests.cpu, requests.memory, limits.cpu, limits.memory |

每条非 OK 结果按 `runbook_id` 自动附带排障命令，例如：

````markdown
### [CRIT] `patrol-demo/oom-pod` — `K8S_POD_OOMKILLED` (RB-K8S-POD-OOM)
**Kubernetes Container OOMKilled (Exit Code 137)**

```bash
kubectl describe pod <pod-name> -n <namespace> | grep -A8 -i 'Last State'
kubectl logs <pod-name> -n <namespace> --previous --tail=100
kubectl top pod <pod-name> -n <namespace> --containers
```
````

---

## 延伸文档

- [验证与演练指南（Docker SSH 实验 + Kubeadm 故障注入）](docs/verification-guide.md)
- [生产故障排查 Runbook](runbook/troubleshooting-runbook.md)
