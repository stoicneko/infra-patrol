# Infra-Patrol Troubleshooting Runbook

本手册与 `runbook/index.json` 中的 `runbook_id` 一一对应，覆盖主机层（Host）与 Kubernetes 集群层常见故障的定位与处置命令。

---

## 1. 主机层（Host）排障指南

### `RB-HOST-INODE`：Inode 使用率过高
大量小文件（如 PHP session、临时缓存、未清理的队列文件）会耗尽文件系统 Inode，即使 `df -h` 显示仍有剩余磁盘空间，也会导致无法创建新文件。
```bash
df -Pi -x tmpfs -x devtmpfs -x squashfs
# 按目录统计文件数量排行
find /var -xdev -printf '%h\n' 2>/dev/null | sort | uniq -c | sort -rn | head -n 20
```

### `RB-HOST-DELETED-FD` & `RB-HOST-DISK`：磁盘空间满与已删除未释放文件句柄
日志轮转或进程未关闭已删除文件句柄时，`rm` 无法立刻释放空间。
```bash
df -Ph -x tmpfs -x devtmpfs -x squashfs
du -xh --max-depth=2 /var 2>/dev/null | sort -rh | head -n 20
# 定位已被删除但仍被进程占用的句柄
lsof +L1 2>/dev/null | sort -k7 -rn | head -n 30
```
处置方式：确认对应进程后执行优雅重载（如 `systemctl reload nginx` 或发送 `USR1` 信号）或重启服务释放 FD，切勿在生产直接 `kill -9` 有状态数据库。

### `RB-HOST-ZOMBIE`：僵尸进程堆积
子进程退出后父进程未调用 `wait()`/`waitpid()` 回收状态。
```bash
ps -eo pid,ppid,stat,user,comm | awk '$3 ~ /^Z/'
# 查看僵尸进程的父进程（PPID）
ps -fp <PPID>
```
处置方式：`kill -9` 无法杀死 `Z` 状态进程；需向父进程发送 `SIGCHLD`（`kill -s SIGCHLD <PPID>`）或修复/重启父进程。

### `RB-HOST-TCP-CLOSE-WAIT`：CLOSE-WAIT 连接泄漏
被动关闭连接方未及时调用 `close()`，通常是应用程序 Socket/HTTP Client 连接未关闭或线程阻塞导致。
```bash
ss -tanp state close-wait | head -n 40
# 按进程聚合 CLOSE-WAIT 数量
ss -tanp state close-wait | awk -F'users:\\(\\(' 'NF>1 {print $2}' | sort | uniq -c | sort -rn
```

### `RB-HOST-TCP-TIME-WAIT`：TIME-WAIT 连接堆积
大量短连接导致主动关闭方停留在 `TIME_WAIT`（默认 2MSL）。
```bash
ss -tan state time-wait | awk 'NR>1 {print $4}' | sort | uniq -c | sort -rn | head -n 20
sysctl net.ipv4.tcp_tw_reuse net.ipv4.ip_local_port_range
```
排查重点：优先检查上游客户端/网关是否开启 HTTP Keep-Alive 或连接池，其次再评估 `ip_local_port_range` 与 `tcp_tw_reuse`。

### `RB-HOST-PORT`：关键监听端口离线或 SSH 不可达
```bash
ss -lntp
systemctl --failed --no-pager
journalctl -xe --no-pager -n 50
```

### `RB-HOST-CPU` & `RB-HOST-MEM`：CPU 负载与内存压力
```bash
uptime && vmstat 1 5
ps -eo pid,ppid,pcpu,pmem,stat,comm --sort=-pcpu | head -n 20
free -m
ps -eo pid,ppid,pmem,rss,comm --sort=-rss | head -n 20
dmesg -T | grep -iE 'oom|killed process' | tail -n 20
```

---

## 2. Kubernetes 集群层排障指南

### `RB-K8S-NODE`：Node NotReady 或资源压力
```bash
kubectl get nodes -o wide
kubectl describe node <node-name> | sed -n '/Conditions:/,/Addresses:/p'
kubectl top nodes
# 在目标节点检查 kubelet 与容器运行时
systemctl status kubelet containerd
journalctl -u kubelet -n 80 --no-pager
```

### `RB-K8S-POD-PENDING`：Pod 调度失败（Pending）
常见原因：节点 CPU/Memory 不足、Taint/Toleration 不匹配、NodeSelector/Affinity 不满足、PVC 未绑定。
```bash
kubectl get pods -A --field-selector=status.phase=Pending -o wide
kubectl describe pod <pod-name> -n <namespace> | sed -n '/Events:/,$p'
```

### `RB-K8S-POD-CRASHLOOP`：CrashLoopBackOff / ImagePullBackOff
```bash
kubectl describe pod <pod-name> -n <namespace>
# 查看上一次崩溃退出前的容器日志
kubectl logs <pod-name> -n <namespace> --previous --tail=100
kubectl get events -n <namespace> --field-selector involvedObject.name=<pod-name>
```

### `RB-K8S-POD-NOTREADY`：容器 Running 但长期未 Ready
```bash
# 查看 Readiness 探针配置与探测失败事件
kubectl describe pod <pod-name> -n <namespace> | grep -A10 -iE 'Readiness|Events'
# 未 Ready 的 Pod 不会出现在 Service Endpoints 中，流量不会打到它
kubectl get endpoints -n <namespace>
kubectl logs <pod-name> -n <namespace> --tail=100
```

### `RB-K8S-POD-OOM`：容器 OOMKilled（Exit Code 137）
容器内存超出 `resources.limits.memory` 被内核 cgroup OOM Killer 终止。
```bash
kubectl describe pod <pod-name> -n <namespace> | grep -A8 -i 'Last State'
kubectl logs <pod-name> -n <namespace> --previous --tail=100
kubectl top pod <pod-name> -n <namespace> --containers
```
处置方式：核查应用堆内存上限（如 JVM `-Xmx` 应低于容器 limit 70%~80%）或适当提升 `limits.memory`。

### `RB-K8S-RESOURCES`：Workload 缺失 Requests / Limits
未配置 Requests 会导致调度器低估节点负载，未配置 Limits 会引发单 Pod 内存泄漏拖垮整台 Node。
```bash
kubectl get deploy,sts,ds -A -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name,REQ:.spec.template.spec.containers[*].resources.requests,LIM:.spec.template.spec.containers[*].resources.limits
```

### `RB-K8S-EVENTS`：集群 Warning 事件聚合排查
```bash
kubectl get events -A --field-selector type=Warning --sort-by='.lastTimestamp' | tail -n 30
```
