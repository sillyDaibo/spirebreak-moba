# 网络化改造计划（5v5 MVP）

> 目标：把当前单机 MOBA 改造成 **1 个权威服务器 + 最多 10 个 Godot 客户端** 的 5v5 联机游戏，
> 空位由现有 `BotBrain` 填充，最终部署到 2C2G / Ubuntu 24.04 的机器上。
>
> 本文是各 workstream 之间的**契约**。实现可以自由发挥，但这里的枚举、包格式、API 签名和
> 文件归属不要随意改；确需改动，先改本文并在 PR 描述里说明。

---

## 1. 范围

### MVP 必须做到
- 10 个玩家通过 IP 直连同一个服务器，选英雄，打完一整局（推掉 Heartspire 或时间到）。
- 服务端权威：客户端不运行 `Arena._step()`，不信任任何客户端状态。
- 空位自动用 `BotBrain` 补齐。
- 客户端有插值，操作可用（允许 ~100ms 延迟）。
- 打完能回大厅/重开。
- 比赛中掉线后 30 秒内可用 session token 回到原局（见 7.6）。

### MVP 明确不做
- 账号、匹配、排行榜、数据库
- 客户端预测 / 回滚（仅本地英雄移动预测，见 6.0；技能、伤害和回滚不做）
- Delta 压缩、兴趣管理、视野裁剪
- 观战、回放、反作弊系统（只依赖服务端权威）
- **确定性/帧同步**：MVP 客户端不跑模拟，所以不需要跨端确定性。现有全局 RNG 保持不动，
  避免行为漂移；等以后做 lockstep 再收敛。

---

## 2. 架构

```
┌────────────── Client (Godot, 有窗口) ──────────────┐
│ 输入 (键鼠/触屏)                                    │
│   └─> Command 打包 ──(ENet unreliable, 20Hz)──┐     │
│                                              │     │
│  Arena (mode=CLIENT)                         │     │
│   ├─ 不 _step()，只被快照 hydrate            │     │
│   └─ WorldView 每帧读取，渲染 3D             │     │
│  Snapshot <──(ENet unreliable, 20Hz)─────────┘     │
└────────────────────────────────────────────────────┘
                     ▲   │
                     │   ▼
┌────────────── Server (Godot --headless) ───────────┐
│  ENetMultiplayerPeer (UDP)                         │
│  Room                                               │
│   ├─ Arena (mode=SERVER)，固定 30Hz                 │
│   ├─ 每个玩家的 Command 队列 -> Hero.apply_command  │
│   ├─ 空位 BotBrain                                  │
│   └─ 20Hz 广播 Snapshot                             │
│  事件：MATCH_START / MATCH_OVER / KILL / FX      │
└────────────────────────────────────────────────────┘
```

### 核心原则
1. **服务端唯一权威**。客户端永远不推进模拟。
2. **复用 `Arena` 作为状态容器**。`WorldView` 不需要知道网络的存在。
3. **输入复用 `Hero` 现有 API**。网络命令最终调用 `command_move` / `command_attack` /
   `cast` / `use_item` / `start_recall` / `cast_heal` / `buy`，和 `BotBrain` 完全同一条路径。
4. **MVP 默认只做插值；本地英雄移动预测是唯一例外**（见 6.0，不做技能/伤害预测和回滚）。

---

## 3. 模式

新增 `scripts/net/net_mode.gd`：

```gdscript
class_name NetMode
enum Mode { LOCAL = 0, SERVER = 1, CLIENT = 2 }
```

`Arena.mode: int = NetMode.Mode.LOCAL`。

| 模式 | `_ready()` 行为 | `_physics_process()` 行为 |
|---|---|---|
| `LOCAL` | 和现在完全一致 | `_step()`，完全一致 |
| `SERVER` | 和 LOCAL 一样生成 lineup / 建筑 / 野怪 | `_step()`，但玩家英雄的输入来自命令队列 |
| `CLIENT` | **不生成英雄/建筑/野怪**（建筑由快照创建） | **不 `_step()`**，只做插值 |

`Arena.headless` 仍然表示“有没有屏幕”，和 `mode` 正交：
- SERVER 通常 `headless=true`。
- CLIENT 一定 `headless=false`。

---

## 4. 实体与 net_id

- `Unit` 增加 `net_id: int = 0`。
- 服务端 spawn 时按全局递增分配，**同一局内唯一**。
- 客户端维护 `arena.by_net_id: Dictionary[int, Unit]`。
- 快照出现未知 `net_id` → 客户端按 `kind` 创建对应节点并 `setup`。
- 连续 **5 帧**（约 250ms）未出现在快照里 → 删除节点。
- 英雄的 `data_id` 用 `HeroData.id` 在 roster 里的下标（`u8`），客户端据此恢复模型。

---

## 5. 命令协议（Client → Server）

- 传输：ENet，**unreliable**，客户端 20Hz 发送。
- 每条命令：`u8 type, u8 seq, u32 tick, payload`（小端）。
- 服务端每 tick 消费队列，**每玩家每 tick 最多 4 条**，非法/过期直接丢弃。

| type | 名称 | payload |
|---|---|---|
| 1 | MOVE | `i16 dx, i16 dy`（单位向量 ×1000） |
| 2 | ATTACK | `u16 target_net_id`（0 = 自动索敌） |
| 3 | STOP | 无 |
| 4 | CAST | `u8 slot, u8 aim(0 none/1 point/2 dir/3 target), i16 x, i16 y, u16 target` |
| 5 | ITEM | `u8 slot, u8 aim, i16 x, i16 y, u16 target` |
| 6 | RECALL | 无 |
| 7 | HEAL | 无 |
| 8 | BUY | `u8 catalog_index` |
| 9 | SKILL_UP | `u8 slot` |

坐标同样按 `px/4` 量化成 `i16`。

---

## 6. 快照协议（Server → Client）

- 传输：ENet，**unreliable**，20Hz。
- 固定长度记录，方便解析：

```
u8  magic = 0x53 ('S')
u8  version = 1
u32 tick
u16 count        # records in this chunk
u8  chunk_index  # 0 .. chunk_count-1
u8  chunk_count  # >= 1
count × 27 bytes:
  u16 net_id
  u8  kind        # 0 hero, 1 creep, 2 structure, 3 neutral
  u8  team
  i16 x           # px / 4
  i16 y           # px / 4
  u16 hp
  u16 max_hp
  u8  mana_pct    # 0..255
  u8  level
  u8  flags       # bit0 alive, bit1 stunned, bit2 recalling, bit3 attacking
  i8  facing      # angle / 1.40625°  (-128..127)
  u16 gold        # 非英雄填 0
  u8  cd0..cd3    # 剩余冷却 / 0.1s，255 = >=25.5s
  u8  data_id     # hero: roster 下标
                  # creep: 0 melee, 1 ranged, 2 siege
                  # structure: tier (0 outer, 1 inner, 2 heartspire)
                  # neutral: 0 small, 1 big
  u16 max_mana    # 英雄最大法力；非英雄填 0
  u16 move_speed  # 英雄当前移动速度 / 4 (px/s)；非英雄填 0
```

头固定 10B。服务端按 **每片最多 48 条记录** 分片（48×27+10 = 1306B，低于 ENet
MTU 1392），20Hz 每帧发送 `chunk_count` 个 unreliable 包；空快照也带完整头（count=0，
chunk_index=0，chunk_count=1）。客户端按 `tick` 缓存分片，收齐后按 `chunk_index` 顺序拼接
`records` 再交给 `Arena.hydrate_snapshot()`；**250ms** 内未收齐的帧整帧丢弃并计数，
下一帧独立处理（丢一片不会卡住或崩溃）。客户端用最近两个完整快照做 **100ms** 延迟插值；
`hp/mana/level/flags` 直接取最新值。
`data_id` 是客户端恢复模型/兵种/建筑层级的唯一依据；英雄下标越界时客户端才降级使用
net_id 顺序，并打印 warning。
`move_speed` 只用于本地英雄移动预测；非本地单位仍然只做插值。

### 6.0 本地英雄移动预测（CLIENT）

- 仅本地玩家英雄参与，技能 / 伤害 / 死亡 / 眩晕 / 冲刺 / 回城不预测。
- 客户端每帧用 `move_speed` 和当前输入方向积分 `predicted_pos`，因此输入 1~2 帧内生效。
- 快照到达时，本地英雄跳过 100ms 插值，直接用服务端位置校正：
  - 误差 > 120px 直接吸附；
  - 否则按快照间隔归一化后以 k ∈ [0.15, 0.3] 缓动。
- 其他单位继续只用插值。预测只改位置，不调用 `_step()`，不产生任何伤害/结算。

### CAST / ITEM 的 aim 编码（固定第 5 节语义）

命令字段本身不变（`u8 slot, u8 aim, i16 x, i16 y, u16 target`），其中：

| aim | 含义 | x / y / target |
|---|---|---|
| `AIM_NONE=0` | 无指向，自动选择 | x = y = target = 0 |
| `AIM_POINT=1` | 世界坐标点 | x, y = px / 4；target = 0 |
| `AIM_DIR=2` | **单位方向向量**（不是世界点） | x, y = dir × 1000；target = 0 |
| `AIM_TARGET=3` | 指定目标 | target = target_net_id；x, y 忽略（建议 0） |

所有值均为 little endian。客户端打包 `AIM_DIR` 前必须归一化方向；服务端按单位向量解释。

### 可靠事件（ENet reliable）

统一格式：`u8 event_type, u8 version = 1, payload`（little endian）。解码失败、事件类型不符
或版本不是 1 时返回 `null`。

| id | 事件 | payload | 传输 |
|---|---|---|---|
| `0x10` | `MATCH_START` | `u32 tick, u8 dawn_count, u8 dusk_count, dawn_count × u8, dusk_count × u8`（各 u8 为 roster 下标） | reliable |
| `0x11` | `MATCH_OVER` | `u8 winner, u8 reason_len, reason_len × u8`（UTF-8 reason） | reliable |
| `0x12` | `CAST_FX` | `u16 net_id, u8 slot, u8 kind, i16 x, i16 y, i16 dx, i16 dy, u16 radius, u16 duration_ms, u16 delay_ms` | unreliable |
| `0x13` | `KILL` | `u16 killer_net_id, u16 victim_net_id`（0 = 无击杀者） | reliable |
| `0x14` | `SHOT` | `u16 src_net_id, u16 target_net_id, u8 style, i16 dx, i16 dy` | unreliable |
| `0x15` | `IMPACT` | `u16 src_net_id, i16 x, i16 y, u8 kind, u16 radius` | unreliable |
| `0x16` | `INVENTORY` | `u16 net_id, u8 count, count × u8`（catalog 下标） | reliable |

FX 事件（`0x12`/`0x14`/`0x15`）是**纯表现**，允许丢失；服务端用 unreliable 广播，客户端
丢失时只是少一个视觉，不影响状态。

- `CAST_FX.kind`：`0` area，`1` line，`2` ring，`3` beam，`4` slash，`5` other。
- `SHOT.style`：`0` bolt，`1` arrow，`2` tower，`3` siege，`4` orb。
  `target_net_id != 0` 表示追踪弹，否则按 `dx,dy`（方向 ×1000）直线飞行。
- `IMPACT.kind`：`0` hit，`1` boom，`2` death，`3` heal。
- 坐标统一 `px / 4`；`radius` 同样是 `px / 4`；`duration_ms`/`delay_ms` 为毫秒。

---

## 7. 大厅（MVP 最简）

### 7.1 流程

1. 客户端连接 ENet → 发 `HELLO`。
2. 服务端回 `WELCOME` + 广播 `LOBBY`。
3. 客户端发 `PICK` / `READY`；服务端每次变化都广播 `LOBBY`。
4. 房主（slot 0）发 `START`，或所有真人 `READY` 后自动开始。
5. 服务端补 bot 到每队 5 人，发 `MATCH_START`，之后 20Hz 发快照。
6. `MATCH_OVER` 后 5 秒回到大厅状态（广播新的 `LOBBY`）。
   **这 5 秒的结算窗口内允许新连接直接进入下一局大厅，不要 REJECT。**

### 7.2 槽位

- slot `0..4` = dawn，slot `5..9` = dusk。
- slot 0 是房主。
- **同一队内英雄不可重复**（大厅层拒绝重复 PICK）。这样客户端可以用
  `(team, data_id)` 唯一确定自己的英雄，不需要额外的分配消息。

### 7.3 消息（reliable，帧格式 `u8 type, u8 ver=1, payload`）

Client → Server：

| type | 名称 | payload |
|---|---|---|
| 0x20 | HELLO | `u8 name_len, name utf8` |
| 0x21 | PICK | `u8 roster_index`（255 = 随机） |
| 0x22 | READY | `u8 ready` |
| 0x23 | START | 无（仅房主） |
| 0x24 | RESUME | `u32 token`（见 7.6） |

Server → Client：

| type | 名称 | payload |
|---|---|---|
| 0x30 | WELCOME | `u8 player_id, u8 slot, u8 is_host, u32 token` |
| 0x31 | LOBBY | `u8 count`，每项 `u8 slot, u8 team, u8 ready, u8 pick, u8 is_bot, u8 name_len, name` |
| 0x32 | REJECT | `u8 code`（1 满员 / 2 版本不符 / 3 非房主 / 4 比赛进行中） |
| 0x34 | RESUME_OK | `u8 slot, u8 team, u32 token` |
| 0x35 | RESUME_FAIL | `u8 code`（1 unknown / 2 expired） |
| 0x10 | MATCH_START | 见第 6 节（A 已实现） |
| 0x11 | MATCH_OVER | 见第 6 节（A 已实现） |

### 7.4 客户端需要自己推导的两件事

- **比赛时间**：`snapshot.tick / 60.0`（服务端物理 60Hz，快照每 3 tick 发一次 = 20Hz）。
- **比分**：累计收到的 `KILL` 事件，按 killer/victim 的 team 计分；服务端必须为每次英雄击杀
  发 `KILL`。

### 7.5 不做

- 登录、房间列表、观战。
- 中途加入（MVP 只允许在大厅阶段加入；比赛中只有持有 token 的 RESUME）。

### 7.6 比赛中断线重连

- 每个连接在 `HELLO` 时由服务端分配一个 **非零 u32 session token**，通过 `WELCOME` 下发。
  token 在该连接生命周期内稳定（跨多局有效），断线后由 `RESUME` 使用。
- `PLAYING` 中 peer 断开：
  - slot 保留，`peer = 0`，记录 `disconnected_at`；
  - 英雄交给 `BotBrain` 代打，快照和事件继续广播；
  - 服务端保留 `token -> slot` 映射 `grace` 秒（默认 30，`serve.gd grace=N` 可配）。
- 客户端在 grace 内用 `RESUME(token)`：
  - token 有效且 `now - disconnected_at <= grace` → 服务端重绑 peer、`RESUME_OK(slot, team, token)`，
    取消 bot，英雄恢复 `is_player=true / autopilot=false`，清空 AI 的移动/攻击意图；
  - 同一 token 的重连若早于服务端处理旧 peer 的断开，新 peer 直接接管 slot，旧连接被断开；
  - token 未知 → `RESUME_FAIL 1`；
  - 超过 grace（或比赛已结束）→ `RESUME_FAIL 2`，token 失效。
- grace 超时后该 slot 不再接受重连，英雄保持 bot 直到本局结束；下一局回到大厅后再按普通连接分配。
- 大厅（`LOBBY` / `POST_MATCH`）阶段断线仍立即释放 slot，不需要 token。
- 比赛中的新 peer 先进入 `resume-wait`：收到 `RESUME` 才绑定；收到其他消息或 1 秒内无
  `RESUME` 则按普通新玩家处理，回 `REJECT 4` 并断开（保持原有大厅拒绝语义）。
- 客户端断线时**不销毁 Arena**，显示 `Reconnecting... (Ns)` 覆盖层，每秒重试一次；
  30 秒或收到 `RESUME_FAIL` 后放弃，清空匹配状态并回大厅提示原因。
- 重连期间暂停发送游戏命令；`RESUME_OK` 后重置本地预测位置，避免用断线前的位置做校正。

---

## 8. 文件归属（避免并行冲突）

| Workstream | 只改这些 |
|---|---|
| **A. net-core** | `scripts/net/net_mode.gd`, `scripts/net/protocol.gd`, `scripts/net/commands.gd`, `scripts/match.gd`, `scripts/units/hero.gd`, `scripts/units/unit.gd`, `tools/sim_match.gd`, `tools/test_protocol.gd` |
| **B. server** | `scripts/net/server.gd`, `scripts/net/room.gd`, `tools/serve.gd`, `tools/fake_client.gd` |
| **C. client** | `scripts/net/client.gd`, `scripts/net/match_loader.gd`, `scripts/ui/net_lobby.gd`, `scenes/net_lobby.tscn`, 以及对 `scripts/ui/title.gd` / `scenes/title.tscn` / `scripts/ui/hud_canvas.gd` / `scripts/units/hero.gd` 的**最小侵入式补丁**（必须用 `# net:` 注释标出） |
| **D. infra** | `tools/export_server.sh`, `tools/deploy.sh`, `tools/load_test.gd`, `deploy/spirebreak-server.service`, `docs/DEPLOY.md` |

**B 必须额外提供 `tools/fake_client.gd`**：headless 的参考客户端，能完成 连接→HELLO→PICK→READY→
START→收快照→发命令→跑到 MATCH_OVER 的完整流程。它既是协议联调工具，也是 D 的压测基础。

**A 必须留下清楚的 seam**（空实现即可）：
- `Arena.mode`
- `Arena.apply_command(player_net_id, cmd)`（SERVER 用）
- `Arena.build_snapshot() -> PackedByteArray`（SERVER 用）
- `Arena.hydrate_snapshot(bytes)` / `Arena.set_local_player_net_id(id)`（CLIENT 用）
- `Hero.apply_command(cmd)`（把命令翻译成现有 API）
- `Arena.net_id_next` / `Arena.by_net_id`
- `Arena.player_input_enabled()`：LOCAL 为 true，SERVER 下只有 bot 为 true

B/C 只通过这些 seam 接入，**不要直接改 A 的文件**。如果确实需要改，先在自己的分支加
`TODO(net)` 注释并在报告里说明。

---

## 9. 验证命令

现有基线（本机 Godot 4.7.2，固定 60fps）：

```bash
# 单局 bot 对局
env -u DISPLAY godot --headless --path . --fixed-fps 60 \
  -s tools/sim_match.gd -- seed=1 limit=1100 hero=random
# 期望：seed=1 结果与 docs/net/baseline_seeds.txt 完全一致（notes 里说明除外）
```

各 workstream 的验收：

- **A**：`seed=1..12` 结果和 `docs/net/baseline_seeds.txt` **完全一致**（LOCAL 路径不允许有任何行为变化）；
  单机标题→选人→对局仍可玩；`--autopilot` 正常；protocol 编解码往返测试通过。
- **B**：`tools/serve.gd` + `tools/load_test.gd --clients=10` 从本机跑完整局；服务端
  CPU < 0.2 core、RSS < 300MB；日志有每局 tick/带宽统计。
- **C**：本机起服务器 + 1 个真实客户端，能移动/攻击/放技能/买装备/打完一局。
- **D**：目标机 systemd 拉起，10 个假客户端从外部连入跑完一局；`deploy.sh` 幂等。

---

## 10. 里程碑

| 阶段 | 内容 | 出口条件 |
|---|---|---|
| M1 | A 完成重构 + protocol；D 完成构建/部署骨架 | baseline 全绿；服务器能装 Godot 并跑 sim |
| M2 | B 服务端 + C 客户端并行 | 本机 10 客户端跑完一局 |
| M3 | 集成、压测、部署 | 2C2G 上 5v5 稳定跑完，CPU < 0.3 core |

### 6.1 装备同步 `INVENTORY`

- 服务端在以下时机为该英雄广播一次（reliable）：
  - 英雄首次生成（空列表）；
  - 该英雄 `items` 发生变化（购买/合成）后 0.5 秒内。
- `count` 最多 6；`catalog` 下标对应 `match_config.item_catalog.items`，客户端用它还原 `ItemData`。
- 客户端收到后替换该英雄的 `items` 数组并刷新 HUD/商店/计分板；不触发任何本地数值结算。
