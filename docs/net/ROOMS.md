# 房间目录与快速匹配

一台机器上跑 **1 个目录进程 + N 个房间进程**。目录负责房间列表、排队和端口分配，
房间仍然是原来的 `tools/serve.gd`，没有重构 `GameServer`。

```
client ──HTTP──> directory (TCP 8088) ──spawn──> godot --headless -s tools/serve.gd -- port=2701x room_id=... directory_url=... expected_players=...
client ──UDP/ENet──> room (27016..27020)
```

## 文件

| 文件 | 作用 |
|---|---|
| `tools/directory.gd` | headless 目录：HTTP/1.1 子集、端口池、房间 spawn/回收、排队 |
| `scripts/net/directory_reporter.gd` | 房间侧非阻塞 HTTPClient，心跳 `/internal/room` |
| `scripts/net/directory_client.gd` | 客户端侧异步封装（`HTTPRequest`，可注入 `base_url`） |
| `scenes/room_browser.tscn` / `scripts/ui/room_browser.gd` | 房间列表 / QUICK MATCH / CREATE ROOM / JOIN BY CODE / DIRECT IP |
| `tools/test_directory.gd` | 目录 + 快速匹配 + 回收 + 容量的端到端测试 |

## 目录选项

```bash
godot --headless --path /opt/spirebreak -s tools/directory.gd -- \
  port=8088 public_host=39.102.82.181 ports=27016-27020 cap=4 \
  idle=300 queue_timeout=20 secret=$SPIREBREAK_DIR_SECRET
```

- `public_host` 是唯一对客户端公开的主机名；返回的房间地址永远是 `public_host:room_port`。
- `secret` 默认每次启动随机生成并打印；部署时由 `/etc/spirebreak/directory.env` 提供。
- 状态只在内存里，重启即清空（Phase 4 才做持久化）。
- 日志前缀：`DIR ...`。

## 房间选项（新增）

```bash
godot --headless --path . -s tools/serve.gd -- \
  port=27016 room_id=ab12-1f3e \
  directory_url=http://127.0.0.1:8088 secret=... \
  expected_players=3 autostart_wait=10
```

- `expected_players > 0`：大厅里真人数达到该值，或第一个真人进入后超过 `autostart_wait`
  秒，就走与房主 START 相同的 `_start_match()` 路径自动开局。
- `directory_url` 为空时房间完全照旧，不依赖目录；手工 `--connect=host:port` 不受影响。
- 房间每 2 s 上报 `players/humans/state`；启动后先上报一次 `/internal/room-ready`。
- 日志前缀：`SERVER ...`、`DIRREPORT ...`。

## HTTP API

所有响应 `Content-Type: application/json`，`Access-Control-Allow-Origin: *`，`Connection: close`。
请求体上限 8 KB，单连接超时 5 s，最多 32 个并发连接。

| Method | Path | 说明 |
|---|---|---|
| GET | `/health` | `{"ok":true,"version":1,"rooms":N,"queue":N}` |
| GET | `/rooms` | `{"capacity":4,"rooms":[{"code","host","port","players","humans","state","rss_mb","age_s"}]}` |
| POST | `/rooms` | body `{"name":"..."}` → 201 `{"code","host","port"}`；503 `capacity` / `no_port` |
| POST | `/queue` | body `{"name":"..."}` → 200 `{"ticket":"<32hex>","position":1,"eta_s":20}` |
| GET | `/queue/<ticket>` | `waiting` / `matched`（含 `room`）/ `expired`；未知 ticket → 404 |
| DELETE | `/queue/<ticket>` | 幂等取消，`{"ok":true}` |
| POST | `/internal/room-ready` | `{"room_id","port","secret"}`；secret 错 → 403 |
| POST | `/internal/room` | `{"room_id","port","players","humans","state","secret"}` → `{"ok":true,"reap":bool}` |

- 房间只有收到 `/internal/room-ready` 后才出现在 `/rooms`；10 s 没心跳从列表移除（进程留给回收）。
- 回收：`players == 0` 且 `state` 为 `LOBBY`/`POST_MATCH` 连续超过 `idle` 秒 → kill 并释放端口；
  `PLAYING` 永不回收。
- 队列每秒 tick：满 10 人立即开；否则最早排队者超过 `queue_timeout` 秒时按当前人数
  （至少 1 人，bot 补位）开新房；ticket 匹配后保留 120 s，之后返回 `expired`。
- 容量满时 `/rooms` 返回 503，队列继续等待；端口耗尽返回 `no_port`。

## 房间码如何到达客户端

协议（WELCOME/LOBBY/快照）没有改动。目录匹配/建房时把 `code` 返回给
`scripts/ui/room_browser.gd`，它写入 `NetClient.room_code`；`net_lobby.gd` 只读这个字段
显示 `ROOM <CODE>`。DIRECT IP 路径没有目录，字段为空，界面不显示房间码。
这是 **display-only 元数据**，不参与任何服务端判定，也不会进入网络包。

## 客户端

- 标题页 `PLAY ONLINE` → `room_browser.tscn`。
- 默认目录地址 `http://127.0.0.1:8088`；可用启动参数覆盖：
  `godot --path . -- --directory=http://39.102.82.181:8088`。
- DIRECT IP 仍然进入旧的 `net_lobby.tscn`，手动输入 `host:port` 的路径没有删除。
- 建房/匹配返回后客户端最多重试约 12 s，等房间开始 listen。
