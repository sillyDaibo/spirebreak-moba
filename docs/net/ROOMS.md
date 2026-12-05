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
| `scenes/room_browser.tscn` / `scripts/ui/room_browser.gd` | 房间列表 / QUICK MATCH / PARTY / CREATE ROOM / JOIN BY CODE / DIRECT IP |
| `scripts/net/join_ticket.gd` | 目录与房间共享的 HMAC join_ticket 编解码 / 校验 |
| `tools/test_directory.gd` | 目录 + 快速匹配 + 回收 + 容量的端到端测试 |
| `tools/test_party.gd` | 组队、成组匹配、分队、join_ticket、老客户端回归、10 人整局 |

## 目录选项

```bash
godot --headless --path /opt/spirebreak -s tools/directory.gd -- \
  port=8088 public_host=39.102.82.181 ports=27016-27020 cap=4 \
  idle=300 queue_timeout=20 party_ttl=900 secret=$SPIREBREAK_DIR_SECRET
```

- `public_host` 是唯一对客户端公开的主机名；返回的房间地址永远是 `public_host:room_port`。
- `secret` 默认每次启动随机生成并打印；部署时由 `/etc/spirebreak/directory.env` 提供。
  它同时用于 `/internal/*` 和 join_ticket 的 HMAC。
- `party_ttl=900`：队伍 15 分钟没有任何活动自动解散。`GET /parties/<code>` 也算活动
  （客户端每 2 s 轮询），所以只有崩溃/退出的队伍会到期。
- `tiebreak=0` / `sudden_death=0`：可选地透传给房间（0 = 使用 `match_config.tres`），
  主要给测试和调参用。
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
| GET | `/health` | `{"ok":true,"version":1,"rooms":N,"queue":<排队人数>,"parties":N}` |
| GET | `/rooms` | `{"capacity":4,"rooms":[{"code","host","port","players","humans","state","rss_mb","age_s"}]}` |
| POST | `/rooms` | body `{"name":"..."}` → 201 `{"code","host","port"}`；503 `capacity` / `no_port` |
| POST | `/queue` | body `{"name":"...","client_id":"..."}` → 200 `{"ticket":"<32hex>","position":1,"eta_s":20}` |
| GET | `/queue/<ticket>` | `waiting` / `matched`（含 `room`、`team`、`join_ticket`）/ `expired`；未知 ticket → 404 |
| DELETE | `/queue/<ticket>` | 幂等取消，`{"ok":true}` |
| POST | `/parties` | body `{"name":"..","client_id":".."}` → 200 `{"code","member_id","leader":true,"members":[{"id","name"}]}` |
| POST | `/parties/join` | body `{"code":"..","name":"..","client_id":".."}` → 200 `{"code","member_id","leader":false,"members":[..]}`；满 5 人 `409 party_full`，重复 `409 already_member` |
| GET | `/parties/<code>` | `{"code","members":[..],"leader_id","queued","state":"IDLE\|QUEUED\|MATCHED","room":{...}\|null}`；带 `?client_id=` 时额外返回该成员的 `leader`、`team`、`join_ticket` |
| DELETE | `/parties/<code>/members/<client_id>` | 离开；队长离开转给最早成员，空队解散，`{"ok":true}` |
| POST | `/parties/<code>/queue` | body `{"client_id":".."}`，仅队长 → 200 `{"ticket":"..","state":"QUEUED"}`；非队长 403，已匹配 409 |
| DELETE | `/parties/<code>/queue` | 取消排队，`{"ok":true}` |
| POST | `/internal/room-ready` | `{"room_id","port","secret"}`；secret 错 → 403 |
| POST | `/internal/room` | `{"room_id","port","players","humans","state","secret"}` → `{"ok":true,"reap":bool}` |

- 房间只有收到 `/internal/room-ready` 后才出现在 `/rooms`；10 s 没心跳从列表移除（进程留给回收）。
- 回收：`players == 0` 且 `state` 为 `LOBBY`/`POST_MATCH` 连续超过 `idle` 秒 → kill 并释放端口；
  `PLAYING` 永不回收。
- 队列每秒 tick。排队元素是 **组**：solo 是 1 人组，队伍是 2–5 人组，绝不拆队。
  按入队时间从旧到新累计，人数不超过 10；下一组放不下就跳过它继续看后面的组。
  累计满 10，或最早一组等待超过 `queue_timeout` 秒时开房；至少 1 组。
- 组内所有成员进入同一房间。`GET /queue/<ticket>` 的 solo 匹配结果和
  `GET /parties/<code>?client_id=...` 的每个成员都拿到自己的 `team` 与 `join_ticket`。
- 房间码/队伍码匹配后，排队 ticket 保留 120 s 轮询；join_ticket 本身 30 分钟过期。
- 容量满时 `/rooms` 返回 503，队列继续等待；端口耗尽返回 `no_port`。

### 分队规则

1. 把本轮选中的组按人数从大到小排序（同人数按入队时间）。
2. 依次放入当前人数较少的一队；若该队放不下（会超过 5），改放另一队。
3. 两队都放不下时，这一组留在队列里，下一轮再试。
4. 先把已入选的组全部尝试分队，再按实际分到的人数开房；因此 10 人房一定是 5/5，
   而发生“4+4+2”这种无法同时平衡的组合时，放不下的组不会拆，房间人数可能少于 10。
5. solo 和 party 走同一段代码（solo 只是 size=1 的组），没有第二套队列。

### 身份

客户端首次启动生成 32 hex `client_id`，存进 `user://settings.cfg` 的 `[net] client_id`，
所有 party / queue 请求都带上。Phase 4 用账号 id 替换它时保持字段名不变。

## join_ticket（让房间尊重分队）

目录与所有房间共享 `secret`。每名被匹配的玩家得到一张独立 ticket：

```
payload = room_id|client_id|team|exp          # exp = unix 秒，30 分钟后过期
ticket  = base64url(payload + "|" + hex(hmac_sha256(secret, payload)))
```

- `scripts/net/join_ticket.gd` 同时被目录和房间使用；base64 为 URL-safe、无 `=` 填充。
- 房间在 HELLO 之前收到 `JOIN(0x25)`，校验 HMAC、房间 id、过期时间和 team∈{0,1}。
  通过则把该 peer 的预分配 team 记下，只在对应半区（slot 0–4 / 5–9）选空 slot。
  半区满时会等待（最多 5 s，期间其他 peer 可以换位）；仍满则 `REJECT 1 (FULL)`。
- 校验失败 → `REJECT 5 (bad ticket)` 并断开；篡改 team、篡改签名、过期都不会让服务端崩溃。
- 没有 JOIN 的旧客户端完全不受影响：照旧自由选边（先到先得）和自动分队。
- `JOIN` 包格式：`u8 0x25, u8 version, u16 len (LE), len x UTF-8 bytes`。
  `NetProtocol.encode_join/decode_join` 是唯一编解码入口。

## 房间码如何到达客户端

匹配/建房返回的 `code` 写入 `NetClient.room_code`；`net_lobby.gd` 只读这个字段显示
`ROOM <CODE>`。DIRECT IP 路径没有目录，字段为空，界面不显示房间码。
这是 **display-only 元数据**，不参与任何服务端判定。房间实际的分队由 `JOIN` 和
WELCOME 分配的 slot 决定。

## 客户端

- 标题页 `PLAY ONLINE` → `room_browser.tscn`。
- 默认目录地址 `http://127.0.0.1:8088`；可用启动参数覆盖：
  `godot --path . -- --directory=http://39.102.82.181:8088`。
- DIRECT IP 仍然进入旧的 `net_lobby.tscn`，手动输入 `host:port` 的路径没有删除。
- 建房/匹配返回后客户端最多重试约 12 s，等房间开始 listen。
- **PARTY 区域**：未组队时 `CREATE PARTY` / `JOIN PARTY`（4 位码，可 COPY）；
  已组队时显示成员列表、`LEAVE`，队长额外有 `QUEUE AS PARTY` / `CANCEL`。
  队伍状态每 2 s 拉一次 `GET /parties/<code>?client_id=...`。
- 匹配成功后调用和 solo 相同的 `_begin_join()`，额外把 `team` 与 `join_ticket` 写进
  `NetClient`；`NetClient` 在连接建立后、HELLO 之前自动发送 JOIN。
- 断线/回菜单：`room_browser._exit_tree()` 尽力发送一次
  `DELETE /parties/<code>/members/<client_id>`（HTTP 请求可能来不及完成）。没有发出去的
  情况由 `party_ttl`（默认 15 分钟）兜底解散；不做持久化在线状态。
