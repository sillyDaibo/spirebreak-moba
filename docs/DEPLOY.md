# 部署手册（Spirebreak 专用服务器）

本文覆盖从零部署、日常更新、回滚、日志、故障排查、压测和资源基线。
目标机：Ubuntu 24.04 / 2 vCPU / 约 1.6 GB RAM，无显示器，Godot 必须 `--headless`。

- 目录端口：**8088/tcp（HTTP）**
- 房间端口：**27016-27020/udp（ENet）**；手工直连仍可用 27015/udp
- 应用目录：`/opt/spirebreak`
- Godot：`/opt/godot/godot`（官方 4.7.2 Linux x86_64 构建）
- 服务单元：`/etc/systemd/system/spirebreak-server.service`（单房间/手工直连）
  和 `/etc/systemd/system/spirebreak-directory.service`（目录 + 快速匹配）
- 目录密钥：`/etc/spirebreak/directory.env` 里的 `SPIREBREAK_DIR_SECRET`
- 部署包：`dist/spirebreak-server.tar.gz`（源码 + `.import` 元数据，不含 `.godot/`）
- 目录/队列 API 与房间码细节：`docs/net/ROOMS.md`

> 目标机上的 `8080`、`7890-7893`、`8317`、`9999` 属于其他服务，部署脚本不会碰它们。
> 不要修改防火墙/sshd，也不要在目标机上做 `apt upgrade`。

---

## 1. 一次性准备

### 1.1 部署机（本仓库所在机器）

需要：`bash`、`ssh`、`scp`、`rsync`、`tar`、`gzip`、`curl`，以及到目标机的 SSH 免密登录。

```bash
ssh -o BatchMode=yes root@39.102.82.181 true   # 应先成功
```

### 1.2 目标机

只需要能通过 SSH 写入 `/opt`，并且有 `python3`（Ubuntu 24.04 自带）。
**目标机不需要外网**：Godot 压缩包在部署机下载后通过 `scp` 上传。
如果目标机有 `unzip` 就用 `unzip` 解压，没有就用 `python3 -m zipfile`；本次部署未安装任何 apt 包。

端口检查（应无输出）：

```bash
ss -lunp | grep ':27015 ' || echo "27015/udp free"
```

若目标机安全组未放行 `27015/udp`，联系云平台放行；不要在本机改防火墙规则。

### 1.3 Godot 版本

固定使用 `4.7.2` 官方 Linux x86_64 构建：

```text
https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_linux.x86_64.zip
```

`tools/deploy.sh` 会优先在部署机缓存/下载该 zip，再上传到 `/opt/godot` 解压安装。
如果部署机也无法访问 GitHub，先在任意联网机器下载，然后：

```bash
GODOT_ZIP=/path/to/Godot_v4.7.2-stable_linux.x86_64.zip tools/deploy.sh
```

> 不要直接 scp Arch/发行版打包的 `godot` 二进制；它的 glibc/依赖可能与 Ubuntu 24.04 不兼容。
> 官方构建已验证可在本目标机运行。若坚持用其他二进制，替换 `/opt/godot/godot` 后用
> `/opt/godot/godot --version` 自检。

---

## 2. 首次部署

```bash
# 在仓库根目录
tools/export_server.sh                 # 可选：先单独检查部署包
tools/deploy.sh
```

`deploy.sh` 依次做：

1. SSH 连通性检查，打印目标机 `free -m` / `df -h`。
2. `export_server.sh` 生成 `dist/spirebreak-server.tar.gz`（本次约 2.7 MB）。
3. 本地解包到 `dist/server-root/`。
4. 检查 `/opt/godot/godot --version`；缺失或版本不符时安装 4.7.2。
5. `rsync -az --delete` 到 `/opt/spirebreak`，保留服务端生成的
   `.godot/`、`.local/`、`.config/`、`.cache/`。
6. 首次 `godot --headless --path /opt/spirebreak --import`（生成 `.godot/`）。
7. 安装并 `systemctl enable spirebreak-server.service` 和
   `spirebreak-directory.service`（两个 unit 都带 `ConditionPathExists`，入口缺失时跳过）。
8. 首次安装目录时生成 `/etc/spirebreak/directory.env`（随机 16 字节 secret，权限 600）；
   已存在则保留，不覆盖。
9. 如果 `tools/serve.gd` / `tools/directory.gd` 已存在，分别 `systemctl restart`；
   否则只安装 unit、不启动。
10. 输出两个服务的 `is-active`、`ss` 监听、目录 `/health`、journal 尾部、`free -m`、`df -h`。

常用参数：

```bash
tools/deploy.sh --skip-godot      # 复用目标机现有 /opt/godot/godot
tools/deploy.sh --skip-import     # 只同步文件，不重新导入（不建议首次使用）
tools/deploy.sh --no-restart      # 只部署，不碰 systemd
tools/deploy.sh --force-start     # 跳过 deploy 的 serve.gd 检查（unit 条件仍可能跳过）
tools/deploy.sh --smoke           # 部署后跑一次 sim_match（seed=1, limit=600）
```

幂等性：连续执行两次是安全的。第二次会跳过 Godot 安装，rsync 只传变化文件，
`--import` 很快完成。实测第二次耗时约 **14.4 s**。

### 2.1 本次实际部署结果

```text
[deploy] godot: 4.7.2.stable.official.ed1daf0bf
[deploy] rsyncing project to /opt/spirebreak
[deploy] importing resources (first run builds /opt/spirebreak/.godot)
[deploy] tools/serve.gd absent: unit installed+enabled, service not started
[deploy] service: inactive (enabled)
[deploy] udp 27015: not listening          # 预期：B 的 serve.gd 尚未合入
```

目标机目录：

```text
140M  /opt/godot            # Godot 可执行文件
6.5M  /opt/spirebreak       # 代码 + 资源
2.5M  /opt/spirebreak/.godot
```

### 2.2 目录服务与快速匹配

`spirebreak-directory.service` 监听 **8088/tcp**，每个房间是一个独立的
`tools/serve.gd` 子进程（端口池 **27016-27020/udp**，默认最多 4 个房间）。
云安全组需要放行 `8088/tcp` 和 `27016-27020/udp`；本机不改防火墙。

```bash
systemctl status spirebreak-directory.service
journalctl -u spirebreak-directory.service -n 50 --no-pager
curl -s http://127.0.0.1:8088/health
curl -s http://127.0.0.1:8088/rooms
```

- 目录 unit 用 `KillMode=control-group`，停止服务会一起停掉它 spawn 的房间进程。
- **部署/重启对局不会丢**：`systemctl restart spirebreak-directory.service` 会同时停掉目录和
  所有房间，中断约 **2–5 秒**；新目录读取 `/var/lib/spirebreak/directory.json` 里的房间注册表，
  用同一 `room_id`、同一端口、同一检查点把比赛重新拉起。客户端在这几秒内显示重连，随后用
  原 token `RESUME` 回到原局（默认 30 s grace）。
- 公网地址由 unit 里的 `SPIREBREAK_DIR_PUBLIC_HOST` 决定（默认 `39.102.82.181`）；
  返回给客户端的永远是 `public_host:房间端口`。
- 改 secret：编辑 `/etc/spirebreak/directory.env` 后
  `systemctl restart spirebreak-directory.service`。房间会用检查点恢复并重新向新目录心跳。
- **队列不持久化**：目录重启后内存里的 ticket/队伍失效，客户端轮询 `/queue/<ticket>` 得到
  404 时会回到 IDLE 并提示 “Directory restarted — please queue again”，重新排队即可。
- 客户端默认目录 `http://127.0.0.1:8088`。公网构建可用
  `-- --directory=http://39.102.82.181:8088`（Web 用 `#directory=http://...`）覆盖。
- 日志前缀：目录 `DIR`，房间 `SERVER`，房间心跳 `DIRREPORT`。

### 2.3 账号 / 天梯数据（备份与恢复）

账号、MMR、胜负和最近 20 场历史保存在目录主机的
**`/var/lib/spirebreak/directory.json`**（systemd `StateDirectory=spirebreak` 创建）。
写入是原子的（临时文件 + rename），部署脚本只 `mkdir -p` 并保留已有文件，**不会清空**。
同一个文件里的 `rooms` 是房间注册表，用于目录重启后 adopt/respawn 比赛。

对局检查点保存在 **`/var/lib/spirebreak/rooms/<room_id>.json`**。目录 unit 通过
`checkpoint_dir=/var/lib/spirebreak/rooms` 把同一路径传给每个房间；`tools/deploy.sh`
只确保目录存在（`0700`），**从不删除已有检查点**。

- 备份：账号数据是权威数据，建议每次更新前备份 `directory.json`。检查点只是当前对局的
  临时状态，可随目录一起热备份：`cp -a /var/lib/spirebreak/rooms /path/to/backup/`。
- 清理：正常情况下 `MATCH_OVER`/回到大厅后房间会自己删除检查点；目录在 orphan 超时、
  无进程且无检查点、崩溃循环判 dead 时也会清理。不要手工删除正在对局的检查点，否则该局
  无法在重启后恢复。
- 队列/队伍不落盘：目录重启后 ticket 失效，需要重新排队（客户端会收到 404 提示）。

备份（建议每次更新/改 secret 前都做一次）：

```bash
# 在目标机上
systemctl stop spirebreak-directory.service
cp -a /var/lib/spirebreak/directory.json \
      /var/lib/spirebreak/directory-$(date +%Y%m%d-%H%M%S).json
systemctl start spirebreak-directory.service
# 也可以直接热备份：原子 rename 保证读到的要么是旧文件要么是新文件
cp -a /var/lib/spirebreak/directory.json /root/directory-backup.json
```

恢复：

```bash
systemctl stop spirebreak-directory.service
cp -a /root/directory-backup.json /var/lib/spirebreak/directory.json
chmod 644 /var/lib/spirebreak/directory.json
systemctl start spirebreak-directory.service
curl -s http://127.0.0.1:8088/health
journalctl -u spirebreak-directory.service -n 20 --no-pager   # 看 data loaded accounts=...
```

- 文件损坏时目录不会崩溃：启动会把它改名为 `directory.json.corrupt-<ts>`，打印
  `DIRECTORY data corrupt Backup=...`，以空库启动。恢复时先停服务，再把备份复制回去。
- 替换 `SPIREBREAK_DIR_SECRET` 会让所有 session 失效（玩家需重新登录），但账号和
  MMR 不受影响（salt 只由用户名决定）。因此改 secret 不需要重建数据库。
- 回滚代码不会动 `/var/lib/spirebreak/`；旧的 `directory.json` 继续可用。

---

## 3. 日常更新

```bash
# 拉取目标版本后
tools/deploy.sh
```

- 代码同步使用 `rsync --delete`，但排除了 `.godot/`、`.local/`、`.config/`、`.cache/`。
- 若只改了 GDScript/资源，`--import` 会自动刷新。
- 服务端进程由 systemd 管理；`deploy.sh` 在 `tools/serve.gd` 存在时会自动 `restart`。
- 更新完确认：

```bash
ssh root@39.102.82.181 'systemctl status spirebreak-server --no-pager'
ssh root@39.102.82.181 'journalctl -u spirebreak-server -n 50 --no-pager'
ssh root@39.102.82.181 'ss -lunp | grep ":27015 "'
```

### 3.1 跳过自动启动

```bash
tools/deploy.sh --no-restart
ssh root@39.102.82.181 'systemctl restart spirebreak-server'
```

---

## 4. 回滚

代码以 git 为准，服务器不做原地版本管理。回滚步骤：

```bash
# 1. 找到上一个可用版本
git log --oneline --decorate -10

# 2. 在部署机上切到旧版本（或从旧 worktree 执行）
git checkout <old-sha>

# 3. 重新部署；deploy.sh 会用旧代码覆盖 /opt/spirebreak
tools/deploy.sh

# 4. 验证
ssh root@39.102.82.181 'journalctl -u spirebreak-server -n 30 --no-pager'
```

注意：

- `rsync --delete` 会删除 `/opt/spirebreak` 下旧版本有、新版本没有的文件，这是预期行为；
  它不会删除 `.godot/` 缓存。
- 如果要保留当前部署包做离线回滚，部署前手动复制：
  `cp dist/spirebreak-server.tar.gz dist/spirebreak-server-$(date +%Y%m%d-%H%M).tar.gz`。
  服务器端没有历史 tar 包，回滚仍建议走 git。
- Godot 版本回滚：`GODOT_VERSION=4.7.2` 重新部署，或手动替换 `/opt/godot/godot`。
- 回滚后若出现脚本类缓存不一致：`ssh root@... 'rm -rf /opt/spirebreak/.godot'`，再
  `tools/deploy.sh`。该删除仅限 `/opt/spirebreak/.godot`。

---

## 5. 日志与运行状态

```bash
# 实时日志
ssh root@39.102.82.181 'journalctl -u spirebreak-server -f -o cat'

# 最近 200 行
ssh root@39.102.82.181 'journalctl -u spirebreak-server -n 200 --no-pager'

# 服务状态 / 是否开机自启
ssh root@39.102.82.181 'systemctl status spirebreak-server --no-pager'
ssh root@39.102.82.181 'systemctl is-enabled spirebreak-server'

# 端口与进程
ssh root@39.102.82.181 'ss -lunp | grep ":27015 "; pgrep -a godot'

# 资源
ssh root@39.102.82.181 'free -m; df -h /; ps -o pid,rss,pcpu,etime,cmd -C godot'
```

unit 的关键配置：

```ini
WorkingDirectory=/opt/spirebreak
ExecStart=/opt/godot/godot --headless --path /opt/spirebreak -s tools/serve.gd -- port=27015
ConditionPathExists=/opt/spirebreak/tools/serve.gd
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal
```

unit 还设置了 `HOME`、`XDG_DATA_HOME`、`XDG_CONFIG_HOME` 到 `/opt/spirebreak` 下，
避免 Godot 往 `/root` 写用户数据。`GODOT_SILENCE_ROOT_WARNING=1` 关闭 root 运行提示。

### 5.1 对局检查点与进程重启恢复

生产目录 unit 默认打开检查点（`checkpoint_dir=/var/lib/spirebreak/rooms`），所以房间进程
被 SIGKILL / 目录重启后可以在同一端口恢复同一局。独立 `spirebreak-server.service`
默认仍关闭；需要时显式加参数：

```ini
ExecStart=/opt/godot/godot --headless --path /opt/spirebreak -s tools/serve.gd -- \
  port=27015 room_id=standalone checkpoint_dir=/var/lib/spirebreak/rooms \
  checkpoint_interval=2.0 restore=auto
```

- `checkpoint_dir` 为空 = 关闭（独立 server 默认）；目录会自动创建。
- 每 `checkpoint_interval`（默认 2 s）原子写
  `/var/lib/spirebreak/rooms/<room_id>.json`（临时文件 + rename）。
- 目录进程会把 `checkpoint_dir` / `checkpoint_interval` 原样传给它的每个房间，因此目录与
  房间的检查点路径永远一致；`room_id` 不同则文件互不覆盖。
- `restore=auto`：启动时若文件存在且 `version`/`room_id` 匹配，直接恢复为 `PLAYING`，
  **不重发 MATCH_START**；`restore=0` 强制从大厅开始。
- 恢复后所有 slot 的 `peer=0`、`disconnected_at=now`，token 保留；客户端在 30 s grace
  内用原 token `RESUME` 即可继续，英雄在重连前由 BotBrain 代打。
- 丢失窗口最多约一个写盘周期（默认 0–2 s 模拟）；`AreaFx` 与依赖 Callable 的技能
  子效果不恢复；客户端进程重启仍不支持。
- 文件损坏/版本不符会打印 `SERVER checkpoint restore failed ...` error、删除坏文件并回到
  大厅，不会崩溃。`MATCH_OVER` 或回到大厅时检查点自动删除。
- 目录管理时：房间崩溃会自动重拉；目录重启会 adopt 存活房间或从检查点 respawn 已死房间；
  无真人回来的恢复局在 `orphan_timeout`（默认 60 s）后被杀并清理。
  详见 `docs/net/ROOMS.md` 的“房间注册表与崩溃重拉”。
- 回归测试：`godot --headless --path . -s tools/test_checkpoint.gd`（房间侧）和
  `godot --headless --path . -s tools/test_respawn.gd`（目录注册表/重拉/adopt/orphan）。

---

## 6. 压测工具

`tools/load_test.gd` 在**一个 Godot headless 进程**里模拟 N 个独立 ENet 客户端：

```bash
# 在本机（或任意装了 Godot 4.7.2 的机器）
godot --headless --path . -s tools/load_test.gd -- \
  clients=10 host=39.102.82.181 port=27015 duration=60 rate=20 timeout=10
```

参数：

| 参数 | 默认 | 含义 |
|---|---|---|
| `clients` | `10` | 模拟客户端数量 |
| `host` | `127.0.0.1` | 服务器地址 |
| `port` | `27015` | 服务器 UDP 端口 |
| `duration` | `30` | 压测时长（秒） |
| `rate` | `20` | 每个客户端发包频率（Hz） |
| `timeout` | `10` | 单客户端连接超时（秒） |
| `min-success` | `1.0` | 低于此连接成功率时进程退出码为 1 |
| `transport` | `api` | `api` = `MultiplayerAPI.send_bytes()`/`peer_packet`；`raw` = 直接 `peer.put_packet()`/`get_packet()` |

输出包含：

- `connected / failed / disconnected`、连接成功率；
- 连接耗时 `min/avg/p95/max`（毫秒）；
- ENet RTT `min/avg/p95/max`（毫秒，`ENetPacketPeer.PEER_ROUND_TRIP_TIME`）；
- 收发字节数、包数、收到的快照数、发送错误数。

示例（本机 echo 服务器，10 客户端）：

```text
LOADTEST summary clients=10 attempts=10 connected=10 failed=0 disconnected=0 success=100.0%
LOADTEST connect_ms min=7.0 avg=7.0 p95=7.0 max=7.0
LOADTEST rtt_ms samples=190 min=6.0 avg=6.0 p95=6.0 max=6.0
LOADTEST traffic tx=9100B (910 pkt) rx=6480B (810 pkt) snapshots=810 send_errors=0 duration=5.0s
```

当前限制（等 B/C 完成后收紧）：

- 命令包是 `MOVE` 桩（`u8 type=1, u8 seq, u32 tick, i16 dx, i16 dy`，见
  `docs/net/NETWORK_PLAN.md` §5），TODO 在文件头标注。
- 快照只校验 `magic/version/tick/count`，未解 22 字节实体记录。
- 没有大厅/选英雄握手；只验证连接、收发和 RTT。
- 默认 `transport=api` 与 Godot 客户端一致（`SceneMultiplayer` 会加 1 字节 RAW 头）。
  如果 B 的服务端直接 `peer.get_packet()` 读原始 ENet 包，用
  `transport=raw`；该模式也会识别 `0x03 + snapshot` 前缀。
- 若 B 后续增加 ping 消息，应优先用协议内 RTT 替换 ENet 统计。

**端到端 10 客户端压测要等 B 的 `tools/serve.gd` 合入后执行。**

---

## 7. 资源基线

### 7.1 目标机整机

部署前：

```text
Mem:  total 1613  used 532  free 411  buff/cache 853  available 1080
Swap: total 2047  used 0
/   40G  17G used  21G avail  46%
```

部署后（Godot + 源码 + .godot）：

```text
Mem:  total 1613  used 528  free 692  buff/cache 575  available 1084
Swap: total 2047  used 0
/   40G  18G used  21G avail  47%
```

占用：`/opt/godot` 140 MB，`/opt/spirebreak` 6.5 MB（含 `.godot` 2.5 MB）。

### 7.2 单局 headless 模拟（现有 `tools/sim_match.gd`）

命令：

```bash
cd /opt/spirebreak
/usr/bin/time -v env GODOT_SILENCE_ROOT_WARNING=1 \
  XDG_DATA_HOME=/opt/spirebreak/.local/share \
  XDG_CONFIG_HOME=/opt/spirebreak/.config \
  /opt/godot/godot --headless --path /opt/spirebreak --fixed-fps 60 \
  -s tools/sim_match.gd -- seed=1 limit=1100 hero=random
```

结果：

```text
RESULT seed=1 winner=DAWN reason="Dusk Heartspire destroyed" time=578s (9:38)
       kills=16-10 buildings_destroyed=3-2 waves=23 max_creeps=17 wall=22.3s
User time (seconds): 23.02
System time (seconds): 0.11
Percent of CPU this job got: 97%
Elapsed (wall clock) time: 0:23.69
Maximum resident set size (kbytes): 141068     # ≈ 138 MiB
Swaps: 0
```

结论：

- 单局模拟约 22–24 s 墙钟，占 1 个核的约 97%，峰值 RSS 约 **138 MiB**。
- 目标机 1.6 GB 内存足够跑一个权威服务器；正式服务目标 `< 300 MB RSS`、`< 0.3 core`
  （见 `NETWORK_PLAN.md` §9/§10）。
- 无 swap 换入换出。

---

## 8. 常见问题

### 8.1 `service: inactive (enabled)`，日志说找不到 `tools/serve.gd`

正常。B workstream 尚未合入。unit 已安装并 enable，但 `deploy.sh` 不会启动它；
unit 还有 `ConditionPathExists=/opt/spirebreak/tools/serve.gd`，所以开机也不会重启循环。
B 合入后重新 `tools/deploy.sh`，脚本检测到 `tools/serve.gd` 会自动 `restart`。
`--force-start` 只跳过 deploy 脚本的存在性检查；若文件确实不存在，systemd 的
`ConditionPathExists` 仍会跳过启动。

### 8.2 服务反复重启

```bash
ssh root@39.102.82.181 'journalctl -u spirebreak-server -n 100 --no-pager'
```

常见原因：`tools/serve.gd` 解析错误、`-s tools/serve.gd` 入口参数不一致、端口被占。
修复后 `systemctl restart spirebreak-server`。

### 8.3 Godot 启动报 `GLIBC_... not found` 或 `cannot execute`

`/opt/godot/godot` 不是官方构建或架构不对。用官方 zip 重装：

```bash
GODOT_ZIP=/path/to/Godot_v4.7.2-stable_linux.x86_64.zip tools/deploy.sh --skip-import
```

### 8.4 部署机下载不了 Godot

目标机本身没有外网（本次验证：`curl https://github.com` 超时）。在联网机器下载 zip，
用 `GODOT_ZIP=/path/to/...zip tools/deploy.sh`。脚本会把 zip 上传到 `/opt/godot` 并在
目标机用 `unzip`/`python3 -m zipfile` 解压，不依赖目标机外网。

### 8.5 `--import` 失败

```bash
ssh root@39.102.82.181 'cd /opt/spirebreak && \
  /opt/godot/godot --headless --path /opt/spirebreak --import'
```

若仍失败，清理**仅限本项目的**导入缓存后重试：

```bash
ssh root@39.102.82.181 'rm -rf /opt/spirebreak/.godot'
tools/deploy.sh
```

### 8.6 27015/udp 被占用

```bash
ssh root@39.102.82.181 'ss -lunp | grep ":27015 "'
```

不要动 `8080`、`7890-7893`、`8317`、`9999` 上的服务。确认是残留的 `godot` 进程后再处理：

```bash
ssh root@39.102.82.181 'pgrep -a godot'
```

### 8.7 内存不足 / OOM

```bash
ssh root@39.102.82.181 'free -m; dmesg -T | grep -i oom | tail'
```

目标机已有 2 GB swap。单局模拟峰值约 138 MiB；若 5v5 正式服务超过 300 MB，
先看是否有快照/日志累积，再考虑降低 tick 或加内存。

### 8.8 外部连不上

- 本机确认服务在监听：`ss -lunp | grep 27015`
- 云安全组放行 **UDP 27015**（不是 TCP）。
- 本手册不修改防火墙；不要在目标机上 `ufw`/`iptables` 乱动，先确认安全组。

---

## 9. 部署包内容

`tools/export_server.sh` 生成 `dist/spirebreak-server.tar.gz`，排除：

- `.git/`、`.godot/`、`dist/`
- `docs/index.*`（37 MB WebAssembly 等网页构建）
- `preview-*.png*`、`shots-*`
- `android/`、`icon-drafts/`
- `*.apk`、`*.aab`、`*.zip`

保留 `docs/net/` 契约、全部 `scripts/`、`data/`、`scenes/`、`tools/`、`audio/`、`assets/icon/`，
以及 `deploy/spirebreak-server.service`、`deploy/spirebreak-directory.service`、
`deploy/directory.env.example`。导出脚本会逐项校验这三个部署资产确实在包里。
本次包大小 **2.66 MB**（未压缩 3.4 MB），远低于 40 MB 上限。脚本会拒绝包含被排除目录的包，
并在超过 `MAX_MB` 时报错。

---

## 10. 待 B/C 完成后的验证

- [ ] B 合入 `tools/serve.gd` 后：`tools/deploy.sh`，确认 `active (running)`、`27015/udp` 监听。
- [ ] `systemctl restart` 后服务能重新监听；journal 有每局 tick/带宽统计。
- [ ] `tools/load_test.gd --clients=10` 从外部连入，成功率 100%，跑完一整局。
- [ ] 服务端 CPU `< 0.3 core`、RSS `< 300 MB`（用 `ps -o pcpu,rss` / `systemd-cgtop`）。
- [ ] 若 B 的 `--server` 入口/参数与 unit 不一致，只改 unit 的 `ExecStart`（并同步本文件）。
- [ ] C 的客户端连入同一地址，完成移动/攻击/技能/买装备/结算。
- [ ] 若协议增加 ping，`load_test.gd` 改用协议 RTT；若快照记录定稿，补全解码。
- [ ] 断线重连、观察 10 客户端同时在线时的内存曲线（MVP 不要求重连）。
