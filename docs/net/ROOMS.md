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
| `scripts/net/directory_reporter.gd` | 房间侧非阻塞 HTTPClient，心跳 `/internal/room` + 结算 `/internal/result` |
| `scripts/net/directory_client.gd` | 客户端侧异步封装（`HTTPRequest`，可注入 `base_url`，自动带 Bearer） |
| `scripts/net/crypto.gd` | PBKDF2-HMAC-SHA256 / HMAC-SHA256（纯 GDScript，可单测） |
| `scenes/room_browser.tscn` / `scripts/ui/room_browser.gd` | 房间列表 / QUICK MATCH / PARTY / CREATE ROOM / JOIN BY CODE / DIRECT IP / 账号 / TOP 20 |
| `scripts/net/join_ticket.gd` | 目录与房间共享的 HMAC join_ticket 编解码 / 校验 |
| `tools/test_directory.gd` | 目录 + 快速匹配 + 回收 + 容量的端到端测试 |
| `tools/test_respawn.gd` | 注册表持久化、kill -9 重拉、目录 adopt/重启、崩溃循环、orphan 超时 |
| `tools/test_party.gd` | 组队、成组匹配、分队、join_ticket、老客户端回归、10 人整局 |
| `tools/test_accounts.gd` | 注册/登录/安全、MMR、历史、重启、损坏文件、MMR 撮合、游客、10 人整局 |

## 目录选项

```bash
godot --headless --path /opt/spirebreak -s tools/directory.gd -- \
  port=8088 public_host=39.102.82.181 ports=27016-27020 cap=4 \
  idle=300 queue_timeout=20 party_ttl=900 secret=$SPIREBREAK_DIR_SECRET \
  data=/var/lib/spirebreak/directory.json
```

- `public_host` 是唯一对客户端公开的主机名；返回的房间地址永远是 `public_host:room_port`。
- `secret` 默认每次启动随机生成并打印；部署时由 `/etc/spirebreak/directory.env` 提供。
  它同时用于 `/internal/*`、join_ticket 的 HMAC 和账号 session。
- `party_ttl=900`：队伍 15 分钟没有任何活动自动解散。`GET /parties/<code>` 也算活动
  （客户端每 2 s 轮询），所以只有崩溃/退出的队伍会到期。
- `checkpoint_dir=`：房间检查点目录；目录进程会把它原样传给每个房间，目录与房间无需分别
  配置。为空（默认）时房间不写检查点，也就不支持崩溃重拉。
- `checkpoint_interval=2.0`：传给房间的检查点写盘周期（秒）。测试会用 0.5。
- `room_stale=6`：超过该秒数没有 `/internal/room` 心跳就视为失联；失联房间的进程若仍
  存活会先被 kill，再从检查点重拉。
- `orphan_timeout=60`：恢复出来的 `PLAYING` 房间连续该秒数没有任何真人（心跳
  `humans==0`）就被杀掉、删除检查点并释放端口，避免纯 bot 局长期占内存。
- `queue_timeout=20`：最早等待组超过该秒数后强制开局（人数可以少于 10）。
- `autostart_wait=10`：快速匹配房间在第一个真人进入后等多久仍不满 `expected_players`
  就自动开局。
- `data=user://directory.json`：账号 / MMR / 历史 / session 的 JSON 文件；详见“数据文件”。
- `auth_ip_per_min=10` / `auth_user_per_s=1` / `auth_max_fail=5` / `auth_lock_s=60`：
  认证限速与锁定时长（生产默认值，测试可覆盖）。
- `tiebreak=0` / `sudden_death=0`：可选地透传给房间（0 = 使用 `match_config.tres`），
  主要给测试和调参用。
- 房间进程注册表会随账号数据持久化到 `--data`；queue、party、ticket 仍在内存。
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
- `checkpoint_dir=`：开启对局检查点，写入 `<checkpoint_dir>/<room_id>.json`；为空（默认）
  完全关闭。仅在显式配置时启用，单机 LOCAL 与大厅行为不变。
- `checkpoint_interval=2.0`：检查点写盘周期（秒，最小 0.1）。测试会用更小的值。
- `restore=auto|0`：`auto`（默认）启动时若发现本房间的检查点就恢复同一局；`0` 强制从
  大厅开始（检查点文件保留，下一局会覆盖）。
- 日志前缀：`SERVER ...`、`DIRREPORT ...`。

## 房间注册表与崩溃重拉

目录的 `--data` JSON 在账号之外新增 `rooms`，与账号共用同一次原子写（临时文件 +
rename），因此目录自己的进程被 SIGKILL 也不会丢房间记录：

```json
{"version": 1, "accounts": {}, "sessions": {},
 "rooms": {
   "ab12-1f3e": {
     "code": "ab12", "port": 27016, "pid": 4242,
     "expected_players": 3, "autostart_wait": 10.0, "auto_start": true,
     "name": "quick match", "created_at": 1796450000,
     "checkpoint_dir": "/var/lib/spirebreak/rooms", "restored": false
   }
 }}
```

- `POST /internal/room`（heartbeat）与 `/internal/room-ready` 都会刷新注册表里的
  `pid/port/code`；spawn / ready / 回收 / 判 dead 时立即落盘。
- `/rooms` 的每项额外带 `status`：`spawning`、`adopting`、`live`。它只是可观测字段，
  客户端不需要依赖。

### 状态机

```
spawning ──ready──> live ──heartbeat>room_stale──> stale ──respawn──> respawning ──ready──> live
    │                 │                                                        │
    │                 └──idle(lobby,0 players)──> (removed)                    └──timeout──> dead
    └──spawn timeout──> stale ...                                    (4 crashes / port conflict / no checkpoint)

adopting ──heartbeat<=6s──> live
    └──no heartbeat──> stale (kill pid, then respawn or drop)
```

- **目录启动**：`_load_data()` 读出 `rooms` 后执行 `_recover_rooms()`：
  - 进程仍存活（`kill -0` 且非 zombie）→ 进入 `adopting`，等最多 6 s 的 heartbeat；
    确认前 `ready=false`、不展示、也**不会再 spawn**。确认后转 `live`，`/rooms` 恢复展示。
  - 进程已死且 `<checkpoint_dir>/<room_id>.json` 存在 → 用原 `room_id`、原 `port`、原
    `code`、注册表里的 `expected_players/autostart_wait` 重新 spawn，`restore=auto`。
  - 进程已死且没有检查点 → 从注册表删除。
  - 原端口被别的进程占用（绑定探测失败）→ 记 error，房间不恢复，也**不抢端口**。
  - 启动日志：`DIR recover rooms=.. adopted=.. respawned=.. dropped=..`。
- **崩溃重拉**：heartbeat 超过 `room_stale` 秒视为失联；若 pid 仍存活先 `OS.kill`，再按
  上面的规则从检查点重拉。只对 `PLAYING`、注册表 `restored=true` 或磁盘上仍有检查点的
  房间执行；没有检查点的 LOBBY 空房仍按 `idle` 回收。
- **崩溃循环保护**：60 s 内连续崩溃 4 次（即完成 3 次重拉后仍然崩）→ 标记 `dead`、
  kill 进程、释放端口、从 `/rooms` 和注册表删除，并打印 `DIRECTORY ... marked dead` error。
- **orphan 超时**：恢复出来的房间若 `orphan_timeout` 秒内没有任何真人（心跳
  `humans==0` 且 `state=PLAYING`）→ kill、删除检查点、释放端口、删除注册表项。
- 重拉/adopt 都不会在同一端口上再起一个重复进程：adopt 路径在确认前只等待心跳，重拉前
  先确认旧 pid 已死且端口可绑定。

## 对局检查点与进程重启恢复

房间进程每 `checkpoint_interval` 秒把整局权威状态原子写到
`<checkpoint_dir>/<room_id>.json`（临时文件 + rename，目录不存在会自动创建）。写盘失败只
`push_warning`，不会阻塞 tick。文件顶层：

```json
{"version": 1, "room_id": "ab12-1f3e", "state": "PLAYING", "saved_at": 1796450000,
 "arena": {"time": 123.4, "net_tick": 7404, "units": [...], "projectiles": [...], ...},
 "server": {"slots": [...], "tokens": {...}, "dawn_ids": [...], "dusk_ids": [...], ...}}
```

- **周期与丢失窗口**：默认 2 s，进程被 SIGKILL/断电时丢失最近 0–2 s 的模拟。
- **恢复流程**：进程启动 → 绑定端口 → 若 `restore=auto` 且文件存在 → 读取校验 →
  按检查点里的 lineup 新建 Arena（`_ready` 重建地图/兵线/建筑）→ 覆盖动态状态 →
  直接进入 `PLAYING`，**不重发 MATCH_START**。所有 slot 的 `peer=0`、
  `disconnected_at=now`（重新开始 grace），token 继续有效；英雄先交给 BotBrain 代打。
- **客户端**：已连着的客户端在 30 s grace 内用原 token `RESUME`，服务端回
  `RESUME_OK`，继续收到快照，比赛照常打到结束。客户端进程本身重启（Arena 丢失）仍
  **不支持**。
- **已保存**：比赛计时/胜利条件、击杀/推塔数、兵线波次与前线、英雄（等级/经验/金币/
  蓝量/装备/技能等级与 CD/复活/回城/冲刺/状态）、兵线小兵、野怪与营地刷新计时、
  建筑血量/目标/攻击计时、飞行中的投射物、金币/经验累计、喷泉/神龛 CD 等。
- **不恢复**：`AreaFx`（Sky Volley / Star Snare / Night Bloom / 墙 / Spring Chorus 等）
  是短时视觉 + 立即结算效果，丢失可接受；英雄 `timers` 里的 Callable 子效果
  （Twin Fang 第二段、Hundred Petals 连击）和投射物/冲刺的 `on_hit` 回调无法序列化，
  恢复后按普通移动/伤害继续；`aim_preview` 等纯 UI 状态不保存。
- **清理**：`MATCH_OVER` 或回到 `LOBBY` 时删除检查点。文件损坏、版本不符、解析异常：
  记 `SERVER checkpoint restore failed ...` error 日志，删除坏文件，降级回 `LOBBY`，
  不崩溃。
- 跨机器迁移和回放不在范围内；检查点格式 `version=1`，字段变化时递增并拒绝旧文件。

## HTTP API

所有响应 `Content-Type: application/json`，`Access-Control-Allow-Origin: *`，`Connection: close`。
请求体上限 8 KB，单连接超时 5 s，最多 32 个并发连接。

| Method | Path | 说明 |
|---|---|---|
| GET | `/health` | `{"ok":true,"version":1,"rooms":N,"queue":<排队人数>,"parties":N}` |
| GET | `/auth/salt?user=<name>` | `{"salt":"<32hex>"}`；不存在的名字也返回稳定的派生盐 |
| GET | `/auth/challenge` | `{"nonce":"<32hex>","expires_at":<unix>}`；一次性，默认 60 s |
| POST | `/auth/register` | body `{"user","k_hex","nonce","proof"}` → 201 `{account,session,expires_at}`；`409 user_taken` / `400 weak` / `401 bad_credentials` |
| POST | `/auth/login` | 同上 → 200 `{account,session,expires_at}`；`401 bad_credentials` / `429 locked` / `429 rate_limited` |
| GET | `/auth/me` | Bearer → `{"account":{id,name,mmr,wins,losses}}`；无/坏 token → 401 |
| GET | `/leaderboard?limit=20` | `{"players":[{rank,name,mmr,wins,losses}]}`，按 MMR、胜场、名字排序 |
| GET | `/history` | Bearer → `{"matches":[{ts,winner,team,mmr_before,mmr_after,delta,room}]}`，最近 20 场，新在前 |
| GET | `/rooms` | `{"capacity":4,"rooms":[{"code","host","port","players","humans","state","status","rss_mb","age_s"}]}`；`status=spawning\|adopting\|live` |
| POST | `/rooms` | body `{"name":"..."}` → 201 `{"code","host","port"}`；503 `capacity` / `no_port` |
| POST | `/queue` | body `{"name":"...","client_id":"..."}`，可带 Bearer → 200 `{"ticket":"<32hex>","position":1,"eta_s":20}` |
| GET | `/queue/<ticket>` | `waiting` / `matched`（含 `room`、`team`、`join_ticket`）/ `expired`；未知 ticket → 404 |
| DELETE | `/queue/<ticket>` | 幂等取消，`{"ok":true}` |
| POST | `/parties` | body `{"name":"..","client_id":".."}`，可带 Bearer → 200 `{"code","member_id","leader":true,"members":[{"id","name"}]}` |
| POST | `/parties/join` | body `{"code":"..","name":"..","client_id":".."}`，可带 Bearer → 200 `{"code","member_id","leader":false,"members":[..]}`；满 5 人 `409 party_full`，重复 `409 already_member` |
| GET | `/parties/<code>` | `{"code","members":[..],"leader_id","queued","state":"IDLE\|QUEUED\|MATCHED","room":{...}\|null}`；带 `?client_id=` 时额外返回该成员的 `leader`、`team`、`join_ticket` |
| DELETE | `/parties/<code>/members/<client_id>` | 离开；队长离开转给最早成员，空队解散，`{"ok":true}` |
| POST | `/parties/<code>/queue` | body `{"client_id":".."}`，仅队长 → 200 `{"ticket":"..","state":"QUEUED"}`；非队长 403，已匹配 409 |
| DELETE | `/parties/<code>/queue` | 取消排队，`{"ok":true}` |
| POST | `/internal/room-ready` | `{"room_id","port","secret"}`；secret 错 → 403 |
| POST | `/internal/room` | `{"room_id","port","players","humans","state","secret"}` → `{"ok":true,"reap":bool}` |
| POST | `/internal/result` | `{"room_id","secret","winner":0\|1,"players":[{"key","team"}],"duration_s":N}` → `{"ok":true,"updated":N,"mmr":[{"key","before","after"}]}`；同一报告重复提交返回 `"duplicate":true` 且不再改分 |

- 房间只有收到 `/internal/room-ready` 后才出现在 `/rooms`；超过 `room_stale` 秒没心跳从
  列表移除（随后会尝试重拉或回收）。adopt 中的房间要等一次 heartbeat 才重新展示。
- 回收：`players == 0` 且 `state` 为 `LOBBY`/`POST_MATCH` 连续超过 `idle` 秒 → kill 并释放端口；
  `PLAYING` 永不按空闲回收（但恢复出来的无真人房间受 `orphan_timeout` 约束）。
- 队列每秒 tick。排队元素是 **组**：solo 是 1 人组，队伍是 2–5 人组，绝不拆队。
  以最早入队的组为 **MMR 锚点**，只挑选平均分满足
  `|group_mmr - anchor_mmr| <= 100 + 100 * floor(wait_s / 10)`（上限 1000）的组；
  再按入队顺序累计，人数不超过 10。组平均分 = 成员平均（登录玩家用账号 MMR，
  游客用 1000）。窗内凑满 10 立即开房；锚点等待超过 `queue_timeout` 秒则强制开房，
  因此低分组不会被无限跳过。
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
所有 party / queue 请求都带上。登录后，`Authorization: Bearer <session>` 让目录用
账号身份代替设备身份：

- 排队成员的 `player_key`：登录玩家 `a:<account_id>`，游客 `g:<client_id>`。
- solo 和 party 的所有成员都会记录自己的 `key` 与 `mmr`；party 只在队长入队时组队，
  但每个成员的身份在创建/加入队伍时就已绑定。
- join_ticket 和房间 slot 保存同一个 `player_key`；结算只更新 `a:` 开头的账号，
  `g:` 游客永远不落库、不写历史。
- 目录里 party 成员仍用 `client_id` 寻址（`/parties/<code>/members/<client_id>`），
  账号只是附加身份，所以断线/换账号不会破坏现有的 party API。

## 账号、认证与安全边界

目录走 **明文 HTTP**，所以密码原文和任何可直接重放的密码等价物都不能上网。认证采用
challenge-response：

1. 客户端 `GET /auth/salt?user=<name>`，服务端对不存在的用户也返回
   `salt = sha256("spirebreak-salt-v1:" + lower(name))[0:32]`。盐只由用户名决定，
   因此同一名字永远得到同一个盐，且无法用该接口枚举“用户是否存在”。
2. 客户端本地计算
   `k = PBKDF2-HMAC-SHA256(password, "spirebreak:" + lower(name) + ":" + salt, 20000, 32)`。
   `k` 本身不上网；注册/登录只发送 `k_hex` 和 `proof = HMAC-SHA256(k, nonce)`。
3. `GET /auth/challenge` 下发一次性 nonce（默认 60 s 有效，用后立即作废）。
4. 注册：服务端用收到的 `k_hex` 验证 proof 后保存 `k_hex`（verifier）与该用户的
   确定性盐。登录：服务端用保存的 verifier 验证同一个 proof。
5. `session = hex(HMAC-SHA256(dir_secret, "sess|account_id|exp"))`，14 天有效；
   服务端同时持久化 session 表，所以目录重启不会强制所有人重新登录。每个受保护
   请求用 `Authorization: Bearer <session>`，无效/过期/被篡改 → 401。
6. 限速（内存态）：同一 IP 每分钟 10 次认证请求；同一用户名每秒 1 次；连续 5 次
   错误密码锁定该用户名 60 s（`429 locked`）。

用户名 3–16 位 `[a-z0-9_]`，大小写不敏感唯一；密码至少 6 位（客户端检查，服务端只能
看到派生值）。失败的 proof、重放 nonce、过期 nonce、篡改 session 都返回 401。

**安全边界（必须明确）**：这是 MVP。目录是明文 HTTP，服务器保存的是
password-equivalent verifier（拿到 `k_hex` 可以直接伪造登录，只是仍需先付出一次
PBKDF2 才能从密码得到它）；客户端把 14 天 Bearer session 明文存在
`user://settings.cfg`，设备被拿走等同于被登录。公网正式运营必须加 TLS 反向代理
（HTTPS/WSS），并配合备份、审计和更严格的限速；不要把这个实现当成“已经安全”。

## MMR 与历史

- 初始 MMR 1000；Elo K=32；按队伍平均分计算。
  `expected = 1 / (1 + 10^((avg_loser - avg_winner)/400))`，
  `delta = round(32 * (1 - expected))`。
- 赢家每个已登录账号 `+delta`，输家每个已登录账号 `-delta`；游客不参与结算
  （平均分里按 1000 计算，但不改分、不写历史）。
- 每个账号维护 `wins` / `losses` 与最近 20 场历史（新在前）：
  `{ts, winner, team, mmr_before, mmr_after, delta, room}`；`delta` 对该账号带符号
  （输家为负），`room` 通常是玩家看到的
  4 位房间码（目录已经不认识的房间保留 room_id）。
- 房间在 `match_finished` 后向目录上报 `/internal/result`。目录按
  `room_id + 排序后的 player_key 批次` 生成幂等签名：同一房间、同一批玩家的重复上报
  只返回上次结果（`duplicate:true`），MMR 只变一次。同一房间换人再来一局会正常结算；
  完全相同的一批人重赛会被当作重复（MVP 取舍）。
- 房间日志会打印 `ACCT reported=N mmr=a:...:before->after ...`。

## 数据文件

`--data=<path>`（默认 `user://directory.json`，部署为
`/var/lib/spirebreak/directory.json`）。JSON 结构：

```json
{
  "version": 1,
  "accounts": {
    "<account_id>": {
      "id": "...", "name": "alice", "mmr": 1016, "wins": 1, "losses": 0,
      "salt": "<32hex>", "k_hex": "<64hex>", "created_at": 1796450000,
      "history": [{"ts": 1796450100, "winner": 0, "team": 0,
                   "mmr_before": 1000, "mmr_after": 1016, "delta": 16, "room": "ab12"}]
    }
  },
  "sessions": {"<session>": {"account_id": "...", "exp": 1797660000}}
}
```

- 写入是原子的：先写 `<path>.tmp`，flush 后 rename 覆盖正式文件。
- 有变更后最多 2 s 落盘；另外每 30 s 兜底保存。正常退出/`duration` 到期也会保存；
  进程被 SIGKILL 或断电时最多丢失最近约 2 s 的账号变更。
- 启动时 JSON 解析失败或结构不符：把原文件改名为 `<path>.corrupt-<ts>`，打印
  `DIRECTORY data corrupt` 错误日志，并以空库启动（不崩溃）。
- party / queue / room / ticket 仍然只在内存，重启即清空。

## join_ticket（让房间尊重分队）

目录与所有房间共享 `secret`。每名被匹配的玩家得到一张独立 ticket：

```
payload = room_id|player_key|team|exp       # player_key = a:<account_id> 或 g:<client_id>
ticket  = base64url(payload + "|" + hex(hmac_sha256(secret, payload)))
```

- `exp` = unix 秒，30 分钟后过期。`player_key` 中的 `|` 已被规范化逻辑去掉，安全。
- 房间把 `player_key` 存到 slot，比赛结束随 `/internal/result` 回传；游客 key 不会
  被目录更新。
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
- **账号 UI**：右上角按钮显示 `Guest` 或 `Name · 1234 MMR`，点击打开登录/注册面板。
  `Guest: MMR not saved` 提示游客仍可玩但不会保存分数。`TOP 20` 显示排行榜。
- **登录状态持久化**：`user://settings.cfg` 的 `[net] session` / `[net] account_name`
  保存 14 天 session；启动时 `GET /auth/me` 校验，401 就清掉回 Guest。
- 密码在客户端用 `scripts/net/crypto.gd` 的 PBKDF2 派生，原文永不存盘、不上网。
  实测 20,000 次迭代约 0.1 s（远超 1.5 s 预算前就已达标，见测试输出 `BENCH`）。
- 所有 `DirectoryClient` 请求在登录后自动带 `Authorization: Bearer`；游客请求不带。
