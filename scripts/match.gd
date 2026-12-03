class_name Arena
extends Node2D
## The match: spawns heroes and creep waves, runs every unit each tick, gold / XP, win check.
## Global numbers live in data/match_config.tres (the `config` field in the Inspector).

signal match_over(winner: int)
signal feed(text: String, team: int)
## SERVER only: presentation events replicated to clients (NetProtocol.EVENT_*).
signal net_fx(event_type: int, data: Dictionary)

@export var config: MatchConfig
## 3D camera: pitch in degrees (90 = straight down), distance in metres, vertical field of view.
@export_range(35.0, 85.0) var camera_pitch := 56.0
@export_range(6.0, 25.0) var camera_distance := 10.5
@export_range(20.0, 70.0) var camera_fov := 38.0
## Debug fast-forward: simulation ticks per frame. Keep at 1 for normal play.
@export var sim_substeps := 1
## Set before the match enters the tree to override the teams: {"dawn": [you, ally, ally], "dusk": [...]}.
var lineup := {}
## Ground point the camera looks at (2D world pixels).
var cam_focus := Vector2.ZERO
## 3D presentation (null when headless).
var view: WorldView = null
var overlay: WorldOverlay = null

@onready var map: ArenaMap = $Map
@onready var units_root: Node2D = $Units
@onready var ground_root: Node2D = $Ground
@onready var air_root: Node2D = $Air
@onready var fx: FxLayer = $Fx
@onready var hud = $HUD

var headless := false
## LOCAL = single player, SERVER = authoritative sim, CLIENT = snapshot consumer (no _step).
var mode: int = NetMode.Mode.LOCAL
var time := 0.0
## Server tick counter (snapshot header). Does not affect simulation.
var net_tick := 0
## Replication id allocator and lookup (server assigns, client rebuilds).
var net_id_next := 0
var by_net_id := {}
var _local_player_net_id := 0
## CLIENT interpolation history (receipt time + net_id -> record).
const CLIENT_INTERP_DELAY := 0.1
## CLIENT local hero prediction: snap the predicted position when it drifts this far from
## the authoritative one; otherwise ease toward it. Only the local hero is predicted.
const PREDICT_SNAP_PX := 120.0
const PREDICT_CORRECT_K := 0.2
const PREDICT_SNAP_INTERVAL := 0.05
var predicted_pos := Vector2.ZERO
var _pred_server_pos := Vector2.ZERO
var _pred_speed := 0.0
var _pred_last_snap_t := 0.0
var _snapshots: Array = []
var _miss := {}
## CLIENT: units removed from the snapshot stay a moment so WorldView can play their death.
var _pending_free: Array = []
## SERVER command inbox: player_net_id -> Array[Dictionary].
var _cmd_queue := {}
var _cmd_seen := {}
## Number of structures the map scene contributes (they get the first net_ids).
var _map_structure_count := 0
## Heroes in net_id order: dawn lineup then dusk lineup (see _net_hero_data).
var _hero_net_order: Array = []
var _hud_ready := false
var units: Array[Unit] = []
var heroes: Array[Hero] = []
var structures: Array[Structure] = []
var neutrals: Array[NeutralMob] = []
var fx_nodes: Array = []
var walls: Array = []
var player: Hero
var kills := [0, 0]
var destroyed := [0, 0]
var wave_t := 0.0
var wave_count := 0
var over := false
var winner := -1
var end_reason := ""
var sudden_death := false
var lane_pts := PackedVector2Array()
var lane_cum := PackedFloat32Array()
var lane_len := 0.0
var creep_path := [PackedVector2Array(), PackedVector2Array()]
var fronts := [-1.0, -1.0]
var front_t := 0.0
var backdoor_t := 0.0
var shrine_cd := 0.0
var shrine_pos := Vector2.ZERO
var camps: Array = []
## Neutral monsters killed by each team's heroes (stats / sims).
var jungle_kills := [0, 0]
## Jungle gold paid out to each team (stats / sims).
var jungle_gold := [0, 0]
var fountain_cd := [0.0, 0.0]
var fountain_hits := 0
var fountain_kills := 0
var tower_hero_kills := 0
var tower_ramp_hits := {}
var gold_acc := 0.0
var joy_vector := Vector2.ZERO
var look_override := Vector2.INF
var structure_progress := {}
## Debug stats for the headless test.
var dbg := {"struct_dmg_hero": 0.0, "struct_dmg_creep": 0.0, "hero_deaths_tower": 0, "hero_deaths_hero": 0, "hero_deaths_other": 0}


func _ready() -> void:
	headless = DisplayServer.get_name() == "headless"
	if config == null:
		config = load("res://data/match_config.tres")
	_build_lane()
	_map_structure_count = map.get_structures().size()
	var teams := _lineup_teams()
	var dawn: Array = teams["dawn"]
	var dusk: Array = teams["dusk"]
	_hero_net_order.clear()
	_hero_net_order.append_array(dawn)
	_hero_net_order.append_array(dusk)
	if mode != NetMode.Mode.CLIENT:
		for s in map.get_structures():
			s.arena = self
			units.append(s)
			structures.append(s)
			_assign_net_id(s)
	shrine_pos = map.shrine_pos()
	var ci := 0
	for p in map.camp_positions():
		var big := map.is_big_camp(ci)
		camps.append({"pos": p, "respawn_t": 0.0, "index": ci, "big": big})
		ci += 1
	if mode != NetMode.Mode.CLIENT:
		for i in dawn.size():
			_spawn_hero(dawn[i], 0, i == 0, i)
		for i in dusk.size():
			_spawn_hero(dusk[i], 1, false, i)
		_update_structure_locks()
	wave_t = config.first_wave_time
	if mode == NetMode.Mode.CLIENT:
		# No spawns / no step: units arrive through hydrate_snapshot().
		if not headless:
			_build_view()
		return
	if player != null:
		cam_focus = player.position
	if not headless:
		if mode == NetMode.Mode.SERVER:
			_disable_2d_presentation()
		else:
			_build_view()
	var game := get_node_or_null("/root/Game")
	if game != null:
		if game.debug_args.has("autopilot") and player != null:
			player.autopilot = true
		if game.debug_args.has("speed"):
			sim_substeps = maxi(1, int(game.debug_args["speed"]))
	if hud != null and hud.has_method("setup") and not headless and mode != NetMode.Mode.SERVER:
		hud.setup(self)
		_hud_ready = true
	if not headless and mode != NetMode.Mode.SERVER:
		var sfx := get_node_or_null("/root/Sfx")
		if sfx != null:
			sfx.play_music(config.match_music, config.match_music_db)


## Resolves the teams for this match (player lineup from Game, else the config defaults).
func _lineup_teams() -> Dictionary:
	var dawn: Array = []
	var dusk: Array = []
	var game0 := get_node_or_null("/root/Game")
	if lineup.is_empty() and game0 != null and not game0.next_lineup.is_empty():
		lineup = game0.next_lineup
	if not lineup.is_empty():
		dawn = lineup["dawn"]
		dusk = lineup["dusk"]
	else:
		dawn = [config.player_hero]
		dawn.append_array(config.dawn_bots)
		dusk = config.dusk_bots
	return {"dawn": dawn, "dusk": dusk}


## Hides the 2D presentation on a non-headless server (the sim keeps calling step() directly).
func _disable_2d_presentation() -> void:
	for n in [map, ground_root, units_root, air_root, fx]:
		n.visible = false
		n.process_mode = Node.PROCESS_MODE_DISABLED


func _build_lane() -> void:
	lane_pts = map.get_lane()
	lane_cum.resize(lane_pts.size())
	lane_cum[0] = 0.0
	for i in range(1, lane_pts.size()):
		lane_cum[i] = lane_cum[i - 1] + lane_pts[i].distance_to(lane_pts[i - 1])
	lane_len = lane_cum[lane_pts.size() - 1]
	var path := PackedVector2Array()
	var d := 140.0
	while d < lane_len:
		path.append(lane_point_at(d))
		d += 90.0
	path.append(lane_pts[lane_pts.size() - 1])
	creep_path[0] = path
	var rev := path.duplicate()
	rev.reverse()
	var path1 := PackedVector2Array()
	var d1 := 140.0
	while d1 < lane_len:
		path1.append(lane_point_at(lane_len - d1))
		d1 += 90.0
	path1.append(lane_pts[0])
	creep_path[1] = path1
	# Keep creep waypoints out of tower / Heartspire bodies so creeps walk around them.
	for k in 2:
		var cp: PackedVector2Array = creep_path[k]
		for i in range(1, cp.size() - 1):
			for s in map.get_structures():
				var off: Vector2 = cp[i] - (s as Node2D).position
				var need: float = (s.stats.radius if s.stats != null else 44.0) + 36.0
				if off.length() < need:
					var tangent := (cp[i + 1] - cp[i - 1]).normalized()
					var side := tangent.orthogonal()
					if off.dot(side) < 0.0:
						side = -side
					cp[i] = (s as Node2D).position + side * need
		creep_path[k] = cp


func _assign_net_id(u: Unit) -> void:
	net_id_next += 1
	u.net_id = net_id_next
	by_net_id[net_id_next] = u


func _spawn_hero(d: HeroData, team: int, is_player: bool, idx: int) -> void:
	var h := Hero.new()
	h.setup(d, team, self, is_player)
	h.position = map.fountain_pos(team) + Vector2.from_angle(idx * 2.1 + 0.4) * 70.0
	h.name = ("Player_" if is_player else "Bot_") + str(d.id) + "_" + str(team) + "_" + str(idx)
	_assign_net_id(h)
	units_root.add_child(h)
	units.append(h)
	heroes.append(h)
	if is_player:
		player = h


# ---------------- network seams ----------------

## LOCAL drives its only hero from the keyboard; SERVER input arrives as commands.
func player_input_enabled() -> bool:
	return mode == NetMode.Mode.LOCAL


## SERVER: queue one client command. The queue is drained at the start of the next tick,
## at most NetCommands.MAX_PER_TICK commands per player.
func apply_command(player_net_id: int, cmd: Dictionary) -> void:
	if mode != NetMode.Mode.SERVER or player_net_id == 0:
		return
	if not NetCommands.validate(cmd):
		return
	var seen := int(_cmd_seen.get(player_net_id, 0))
	if not NetCommands.rate_ok(seen):
		return
	_cmd_seen[player_net_id] = seen + 1
	if not _cmd_queue.has(player_net_id):
		_cmd_queue[player_net_id] = []
	_cmd_queue[player_net_id].append(cmd)


func _consume_commands() -> void:
	for pid in _cmd_queue.keys():
		var u: Unit = by_net_id.get(pid)
		if u is Hero:
			for cmd in _cmd_queue[pid]:
				(u as Hero).apply_command(cmd)
	_cmd_queue.clear()
	_cmd_seen.clear()


## SERVER: the whole authoritative state as one snapshot packet.
func build_snapshot() -> PackedByteArray:
	return NetProtocol.encode_snapshot(net_tick, build_snapshot_records())


## SERVER: snapshot records for this tick; NetRoom chunks them for the wire.
func build_snapshot_records() -> Array:
	var records: Array = []
	for u in units:
		if u == null or not is_instance_valid(u) or u.net_id <= 0:
			continue
		records.append(_snapshot_record(u))
	return records


func _snapshot_record(u: Unit) -> Dictionary:
	var flags := 0
	if u.alive:
		flags |= NetProtocol.FLAG_ALIVE
	if u.stun_t > 0.0:
		flags |= NetProtocol.FLAG_STUNNED
	var level := 1
	var mana_pct := 0
	var max_mana := 0
	var gold := 0
	var cds := [0, 0, 0, 0]
	var facing := 0
	var data_id := 0
	var move_speed := 0
	if u is Hero:
		var h := u as Hero
		level = h.level
		mana_pct = clampi(roundi(255.0 * h.mana / maxf(h.max_mana, 1.0)), 0, 255)
		max_mana = clampi(roundi(h.max_mana), 0, 65535)
		gold = clampi(h.gold, 0, 65535)
		data_id = _roster_index_of(h.data)
		move_speed = clampi(roundi(h.cur_speed() / NetCommands.POS_SCALE), 0, 65535)
		if h.recall_t > 0.0:
			flags |= NetProtocol.FLAG_RECALLING
		if h.attack_command or h.anim_t > 0.0:
			flags |= NetProtocol.FLAG_ATTACKING
		for i in 4:
			cds[i] = clampi(ceili(h.cds[i] / 0.1), 0, 255)
		facing = clampi(roundi(h.facing.angle() * 128.0 / PI), -128, 127)
	elif u is Creep:
		var c := u as Creep
		data_id = 2 if c.is_siege else (1 if c.is_ranged else 0)
	elif u is Structure:
		data_id = (u as Structure).tier
	elif u is NeutralMob:
		data_id = _neutral_data_id(u)
	return {
		"net_id": u.net_id,
		"kind": int(u.kind),
		"team": u.team,
		"x": roundi(u.position.x / NetCommands.POS_SCALE),
		"y": roundi(u.position.y / NetCommands.POS_SCALE),
		"hp": clampi(roundi(u.hp), 0, 65535),
		"max_hp": clampi(roundi(u.max_hp), 1, 65535),
		"mana_pct": mana_pct,
		"level": level,
		"flags": flags,
		"facing": facing,
		"gold": gold,
		"cds": cds,
		"data_id": data_id,
		"max_mana": max_mana,
		"move_speed": move_speed,
	}


## Roster index of a hero, or 255 when it is not part of config.roster.
func _roster_index_of(d: HeroData) -> int:
	if d == null:
		return 255
	for i in config.roster.size():
		var rd := config.roster[i]
		if rd == d or (rd != null and rd.id == d.id):
			return i
	return 255


## 0 = small camp, 1 = big camp.
func _neutral_data_id(u: Unit) -> int:
	var m := u as NeutralMob
	if m == null or m.camp_index < 0 or m.camp_index >= camps.size():
		return 0
	return 1 if bool(camps[m.camp_index].get("big", false)) else 0


## CLIENT: replace presentation state with an authoritative snapshot. Unknown net_ids are
## created through the normal setup() paths; ids missing for 5 snapshots are removed.
func hydrate_snapshot(bytes: PackedByteArray) -> void:
	if mode != NetMode.Mode.CLIENT:
		return
	var snap := NetProtocol.decode_snapshot(bytes)
	if snap.is_empty():
		return
	var now := Time.get_ticks_msec() / 1000.0
	var recs := {}
	for r in snap["records"]:
		recs[int(r["net_id"])] = r
	_snapshots.append({"t": now, "tick": int(snap["tick"]), "rec": recs})
	while _snapshots.size() > 16:
		_snapshots.pop_front()
	while _snapshots.size() > 2 and now - float(_snapshots[0]["t"]) > 1.0:
		_snapshots.pop_front()
	for id in recs.keys():
		_miss.erase(id)
		var r: Dictionary = recs[id]
		var u: Unit = by_net_id.get(id)
		if u == null or not is_instance_valid(u):
			u = _create_net_unit(r)
			if u == null:
				continue
		_apply_snapshot_record(u, r)
	_correct_local_prediction(recs, now)
	for id in by_net_id.keys():
		if recs.has(id):
			continue
		_miss[id] = int(_miss.get(id, 0)) + 1
		if int(_miss[id]) >= 5:
			_remove_net_unit(id)


func _create_net_unit(r: Dictionary) -> Unit:
	var id := int(r["net_id"])
	var kind := int(r["kind"])
	var team := int(r["team"])
	var data_id := int(r.get("data_id", 0))
	var pos := NetCommands.dequantize_pos(int(r["x"]), int(r["y"]))
	var u: Unit = null
	match kind:
		Unit.Kind.HERO:
			var data: HeroData = null
			if data_id < config.roster.size():
				data = config.roster[data_id]
			if data == null:
				push_warning("net: invalid hero data_id %d for net_id %d, falling back" % [data_id, id])
				data = _net_hero_data(id)
			if data == null:
				return null
			var h := Hero.new()
			h.setup(data, team, self, id == _local_player_net_id)
			h.position = pos
			h.name = "NetHero_%d" % id
			units_root.add_child(h)
			units.append(h)
			heroes.append(h)
			u = h
		Unit.Kind.CREEP:
			var stats: UnitStats = config.creep_melee
			var siege := false
			match data_id:
				1:
					stats = config.creep_ranged
				2:
					stats = config.creep_siege
					siege = true
			if stats == null:
				stats = config.creep_melee
			if stats == null:
				return null
			var c := Creep.new()
			c.setup(stats, team, self, creep_path[team], 1.0, siege)
			c.position = pos
			c.name = "NetCreep_%d" % id
			units_root.add_child(c)
			units.append(c)
			u = c
		Unit.Kind.STRUCTURE:
			var s := Structure.new()
			var tier := data_id
			var srcs := map.get_structures()
			var src: Structure = null
			for cand in srcs:
				var cs := cand as Structure
				if cs != null and cs.tier == tier and cs.team_id == team:
					src = cs
					break
			if src == null:
				# Legacy fallback: structures used to be identified by net_id order.
				var idx := id - 1
				if idx >= 0 and idx < srcs.size():
					src = srcs[idx] as Structure
			if src != null:
				s.stats = src.stats
			s.team_id = team
			s.tier = tier
			s.position = pos
			s.name = "NetStructure_%d" % id
			units_root.add_child(s)
			s.team = team
			units.append(s)
			structures.append(s)
			u = s
		Unit.Kind.NEUTRAL:
			var big := data_id == 1
			var stats: UnitStats = config.camp_monster_big if big and config.camp_monster_big != null else config.camp_monster
			if stats == null:
				return null
			var m := NeutralMob.new()
			m.setup(stats, self, pos)
			m.name = "NetNeutral_%d" % id
			units_root.add_child(m)
			units.append(m)
			neutrals.append(m)
			u = m
		_:
			return null
	u.net_id = id
	by_net_id[id] = u
	if u is Hero and id == _local_player_net_id:
		player = u
		u.is_player = true
		cam_focus = u.position
		predicted_pos = u.position
		_pred_server_pos = u.position
		_pred_speed = (u as Hero).cur_speed()
		_pred_last_snap_t = Time.get_ticks_msec() / 1000.0
		_setup_client_hud()
	return u


## Fallback when a snapshot carries an unknown hero data_id: the deterministic net_id
## layout (structures first, then dawn lineup, then dusk lineup) still identifies the hero.
func _net_hero_data(net_id: int) -> HeroData:
	var idx := net_id - _map_structure_count - 1
	if idx >= 0 and idx < _hero_net_order.size():
		var d: HeroData = _hero_net_order[idx]
		if d != null:
			return d
	if config.player_hero != null:
		return config.player_hero
	return config.roster[0] if not config.roster.is_empty() else null


func _apply_snapshot_record(u: Unit, r: Dictionary) -> void:
	u.position = NetCommands.dequantize_pos(int(r["x"]), int(r["y"]))
	var flags := int(r["flags"])
	u.alive = (flags & NetProtocol.FLAG_ALIVE) != 0
	u.stun_t = 0.2 if (flags & NetProtocol.FLAG_STUNNED) != 0 else 0.0
	if u is Hero:
		var h := u as Hero
		var lvl := maxi(int(r["level"]), 1)
		if h.level != lvl:
			h.level = lvl
			h._recalc_stats()
		h.max_hp = maxf(float(int(r["max_hp"])), 1.0)
		h.hp = clampf(float(int(r["hp"])), 0.0, h.max_hp)
		var mm := float(int(r.get("max_mana", 0)))
		if mm > 0.0:
			h.max_mana = mm
		h.mana = h.max_mana * float(int(r["mana_pct"])) / 255.0
		h.gold = int(r["gold"])
		h.facing = Vector2.from_angle(int(r["facing"]) * PI / 128.0)
		h.recall_t = config.recall_time if (flags & NetProtocol.FLAG_RECALLING) != 0 else 0.0
		h.anim_t = 0.15 if (flags & NetProtocol.FLAG_ATTACKING) != 0 else 0.0
		var cds: Array = r["cds"]
		for i in 4:
			h.cds[i] = float(int(cds[i])) * 0.1
		h.visible = h.alive
	else:
		u.max_hp = maxf(float(int(r["max_hp"])), 1.0)
		u.hp = clampf(float(int(r["hp"])), 0.0, u.max_hp)
		u.visible = true


## CLIENT: the local hero is integrated ahead of the snapshot. Every snapshot only corrects it:
## small drift is eased (rate limited by the snapshot interval), large drift snaps.
func _correct_local_prediction(recs: Dictionary, now: float) -> void:
	if _local_player_net_id == 0 or player == null or not is_instance_valid(player):
		return
	var r = recs.get(_local_player_net_id)
	if r == null:
		return
	_pred_server_pos = NetCommands.dequantize_pos(int(r["x"]), int(r["y"]))
	_pred_speed = float(int(r.get("move_speed", 0))) * NetCommands.POS_SCALE
	if not _prediction_enabled():
		predicted_pos = _pred_server_pos
	else:
		var dt := maxf(now - _pred_last_snap_t, 0.001)
		var k := clampf(PREDICT_CORRECT_K * (dt / PREDICT_SNAP_INTERVAL), 0.15, 0.3)
		if predicted_pos.distance_to(_pred_server_pos) > PREDICT_SNAP_PX:
			predicted_pos = _pred_server_pos
		else:
			predicted_pos = predicted_pos.lerp(_pred_server_pos, k)
	player.position = predicted_pos
	_pred_last_snap_t = now


## Prediction is only safe while the server and the client agree on a plain walk: death,
## stun, dash and recall all move the hero through server-only state, so follow the snapshot.
func _prediction_enabled() -> bool:
	if player == null or not is_instance_valid(player) or not player.alive:
		return false
	return player.stun_t <= 0.0 and player.dash.is_empty() and player.recall_t <= 0.0


## CLIENT: one frame of local movement, integrated from the snapshot speed.
func _step_local_prediction(delta: float) -> void:
	if _local_player_net_id == 0 or player == null or not is_instance_valid(player):
		return
	if not _prediction_enabled():
		# Dead / stunned / dashing / recalling: the position comes from interpolated snapshots.
		predicted_pos = player.position
		return
	var dir := _client_move_dir()
	if dir.length_squared() > 0.0001:
		predicted_pos += dir.normalized() * _pred_speed * delta
		predicted_pos = predicted_pos.clamp(Vector2(40, 40), map.map_size - Vector2(40, 40))
	player.position = predicted_pos


func _client_move_dir() -> Vector2:
	var c := NetClient.instance
	if c == null or not is_instance_valid(c):
		return Vector2.ZERO
	return c.local_move_dir()


## net: a reconnect resumes the snapshot stream on a new peer. Drop any prediction history so
## the first snapshot after RESUME is authoritative instead of easing from a stale position.
func reset_local_prediction() -> void:
	if player == null or not is_instance_valid(player):
		return
	predicted_pos = player.position
	_pred_server_pos = player.position
	_pred_speed = player.move_speed
	_pred_last_snap_t = Time.get_ticks_msec() / 1000.0
	_snapshots.clear()
	_miss.clear()


func _remove_net_unit(id: int) -> void:
	var u: Unit = by_net_id.get(id)
	by_net_id.erase(id)
	_miss.erase(id)
	if u == null or not is_instance_valid(u):
		return
	units.erase(u)
	if u is Hero:
		heroes.erase(u)
		if player == u:
			player = null
	elif u is Structure:
		structures.erase(u)
	elif u is NeutralMob:
		neutrals.erase(u)
	u.alive = false
	if u is Hero:
		_detach_view_unit(u)
	# Let WorldView run its death animation before the node disappears (the visual still
	# holds a reference to the unit for one to two frames).
	_pending_free.append({"unit": u, "t": 0.8})


## Removes the 3D visual of `u` (used when a hero disappears for good; HeroVis has no
## self-removal path and would otherwise touch the freed node).
func _detach_view_unit(u: Unit) -> void:
	if view == null:
		return
	var key := u.get_instance_id()
	if not view.visuals.has(key):
		return
	var v = view.visuals[key]
	view.visuals.erase(key)
	if v != null and is_instance_valid(v):
		v.queue_free()


func _free_pending(delta: float) -> void:
	if _pending_free.is_empty():
		return
	var keep: Array = []
	for e in _pending_free:
		var u = e["unit"]
		if not is_instance_valid(u):
			continue
		var t: float = float(e["t"]) - delta
		if t <= 0.0:
			u.queue_free()
		else:
			e["t"] = t
			keep.append(e)
	_pending_free = keep


## CLIENT: Unit.step() is never run, so the hit flash has to decay on its own.
func _decay_hit_flash(delta: float) -> void:
	for u in units:
		if u.hit_flash > 0.0:
			u.hit_flash = maxf(0.0, u.hit_flash - delta)


# ---------------- CLIENT: presentation-only FX replay ----------------

## Advances fx_nodes without running any simulation. Projectile/AreaFx are in fx_only mode,
## so this can never deal damage, heal, or grant gold / XP.
func net_step_fx(delta: float) -> void:
	if mode != NetMode.Mode.CLIENT:
		return
	for f in fx_nodes.duplicate():
		if not is_instance_valid(f):
			fx_nodes.erase(f)
			continue
		f.step(delta)


## SHOT (0x14) -> a Projectile that only mirrors the server's shot.
func net_spawn_shot(src_id: int, target_id: int, style: int, dx: int, dy: int) -> Projectile:
	var u = by_net_id.get(src_id)
	if not (u is Unit) or not is_instance_valid(u):
		return null
	var src: Unit = u
	var target: Unit = null
	var cand = by_net_id.get(target_id)
	if cand is Unit and is_instance_valid(cand) and cand.alive:
		target = cand
	var p := Projectile.new()
	p.arena = self
	p.source = src
	p.team = src.team
	p.homing = target != null
	p.target = target
	p.style = _shot_style_name(style)
	p.speed = _shot_speed(p.style)
	p.fx_only = true
	if target != null:
		var d := target.position - src.position
		p.dir = d.normalized() if d.length_squared() > 0.0001 else Vector2.RIGHT
		p.max_dist = 1400.0
	else:
		p.dir = NetCommands.dir_vector(dx, dy)
		if p.dir == Vector2.ZERO:
			p.dir = Vector2.RIGHT
		p.max_dist = 900.0
	p.position = src.position
	_add_fx(p, air_root)
	return p


## CAST_FX (0x12) kind 0 -> a lingering AreaFx. Delay > 0 gets the telegraph look.
func net_spawn_area(src_id: int, x: int, y: int, radius: int, duration_ms: int, delay_ms: int) -> AreaFx:
	var f := AreaFx.new()
	var u = by_net_id.get(src_id)
	f.arena = self
	f.source = u if (u is Unit and is_instance_valid(u)) else null
	f.team = f.source.team if f.source != null else 0
	f.kind = "snare" if delay_ms > 0 else "volley"
	f.position = NetCommands.dequantize_pos(x, y)
	f.radius = maxf(float(radius) * NetCommands.POS_SCALE, 20.0)
	f.duration = maxf(float(duration_ms) / 1000.0, 0.05)
	f.delay = float(delay_ms) / 1000.0
	f.fx_only = true
	_add_fx(f, ground_root)
	return f


static func _shot_style_name(style: int) -> String:
	match style:
		NetProtocol.SHOT_STYLE_ARROW:
			return "arrow"
		NetProtocol.SHOT_STYLE_TOWER:
			return "tower"
		NetProtocol.SHOT_STYLE_SIEGE:
			return "siege"
		NetProtocol.SHOT_STYLE_ORB:
			return "orb"
		_:
			return "bolt"


static func _shot_style_id(style: String) -> int:
	match style:
		"arrow":
			return NetProtocol.SHOT_STYLE_ARROW
		"tower":
			return NetProtocol.SHOT_STYLE_TOWER
		"siege":
			return NetProtocol.SHOT_STYLE_SIEGE
		"orb", "wisp", "petal", "note", "fountain":
			return NetProtocol.SHOT_STYLE_ORB
		_:
			return NetProtocol.SHOT_STYLE_BOLT


static func _shot_speed(style: String) -> float:
	match style:
		"tower":
			return 950.0
		"siege":
			return 760.0
		"arrow":
			return 1350.0
		"orb":
			return 1200.0
		_:
			return 1500.0


## CLIENT: interpolate positions between the two snapshots around `now - 100ms`.
func _interpolate_units() -> void:
	if _snapshots.is_empty():
		return
	var render_t := Time.get_ticks_msec() / 1000.0 - CLIENT_INTERP_DELAY
	var a: Dictionary = _snapshots[0]
	var b: Dictionary = a
	for i in range(_snapshots.size() - 1):
		var s0: Dictionary = _snapshots[i]
		var s1: Dictionary = _snapshots[i + 1]
		if float(s0["t"]) <= render_t and render_t <= float(s1["t"]):
			a = s0
			b = s1
			break
		if render_t > float(s1["t"]):
			a = s1
			b = s1
	var alpha := 0.0
	if a != b:
		var span: float = float(b["t"]) - float(a["t"])
		alpha = clampf((render_t - float(a["t"])) / maxf(span, 0.0001), 0.0, 1.0)
	var ra: Dictionary = a["rec"]
	var rb: Dictionary = b["rec"]
	for id in by_net_id.keys():
		if id == _local_player_net_id and _prediction_enabled():
			continue
		var u: Unit = by_net_id.get(id)
		if u == null or not is_instance_valid(u):
			continue
		var r1 = rb.get(id)
		if r1 == null:
			continue
		var r0 = ra.get(id, r1)
		var p0 := NetCommands.dequantize_pos(int(r0["x"]), int(r0["y"]))
		var p1 := NetCommands.dequantize_pos(int(r1["x"]), int(r1["y"]))
		u.position = p0.lerp(p1, alpha)


## CLIENT: which remote hero is "you" (enables the HUD / camera follow).
func set_local_player_net_id(id: int) -> void:
	_local_player_net_id = id
	var u: Unit = by_net_id.get(id)
	if u is Hero:
		if player != null and player != u:
			player.is_player = false
		player = u
		u.is_player = true
		cam_focus = u.position
		predicted_pos = u.position
		_pred_server_pos = u.position
		_pred_speed = (u as Hero).cur_speed()
		_pred_last_snap_t = Time.get_ticks_msec() / 1000.0
		_setup_client_hud()


func _setup_client_hud() -> void:
	if _hud_ready or headless or mode != NetMode.Mode.CLIENT or hud == null:
		return
	if hud.has_method("setup"):
		hud.setup(self)
		_hud_ready = true


# ---------------- main loop ----------------

func _physics_process(delta: float) -> void:
	if mode == NetMode.Mode.CLIENT:
		return
	if over:
		return
	for i in sim_substeps:
		if over:
			break
		_step(delta)


func _process(delta: float) -> void:
	if mode == NetMode.Mode.CLIENT:
		_free_pending(delta)
		_interpolate_units()
		_step_local_prediction(delta)
		_decay_hit_flash(delta)
	if player == null:
		if mode == NetMode.Mode.CLIENT:
			cam_focus = map.map_size * 0.5
		return
	var target := player.position if player.alive else cam_focus
	if look_override != Vector2.INF:
		target = look_override
	var k := 1.0 - exp(-10.0 * delta)
	if look_override != Vector2.INF:
		k = 1.0 - exp(-18.0 * delta)
	cam_focus = cam_focus.lerp(target, k)
	# keep the view inside the map (the view sees further toward the top of the screen)
	cam_focus.x = clampf(cam_focus.x, 350.0, map.map_size.x - 350.0)
	cam_focus.y = clampf(cam_focus.y, 250.0, map.map_size.y - 150.0)


## Builds the 3D world view + overlay and hides the old 2D drawing (the 2D nodes keep simulating).
func _build_view() -> void:
	for n in [map, ground_root, units_root, air_root]:
		n.visible = false
		n.process_mode = Node.PROCESS_MODE_DISABLED
	fx.visible = false
	var t0 := Time.get_ticks_msec()
	view = WorldView.new()
	view.pitch = camera_pitch
	view.distance = camera_distance
	view.fov = camera_fov
	add_child(view)
	view.setup(self)
	print("3D view built in %d ms" % (Time.get_ticks_msec() - t0))
	var layer := CanvasLayer.new()
	layer.layer = 1
	layer.name = "WorldOverlay"
	add_child(layer)
	overlay = WorldOverlay.new()
	layer.add_child(overlay)
	overlay.setup(self, view)


func _step(dt: float) -> void:
	net_tick += 1
	if mode == NetMode.Mode.SERVER:
		_consume_commands()
	time += dt
	wave_t -= dt
	if wave_t <= 0.0:
		wave_t += config.wave_interval
		_spawn_wave()
	gold_acc += dt
	if gold_acc >= 1.0:
		gold_acc -= 1.0
		for h in heroes:
			h.gold += int(config.passive_gold_per_sec)
			if h.alive:
				h.add_xp(config.passive_xp_per_sec)
	if not sudden_death and time >= config.sudden_death_time:
		sudden_death = true
		feed.emit("SUDDEN DEATH! Buildings are weaker, creeps are stronger.", -1)
	_fountains(dt)
	_shrine(dt)
	_camps(dt)
	for u in units.duplicate():
		if u.alive or u is Hero:
			u.step(dt)
	for f in fx_nodes.duplicate():
		f.step(dt)
	_separate()
	front_t -= dt
	if front_t <= 0.0:
		front_t = 0.25
		_compute_fronts()
	backdoor_t -= dt
	if backdoor_t <= 0.0:
		backdoor_t = 0.25
		_update_backdoor()
	if not over and time >= config.tiebreak_time:
		_tiebreak()


func _spawn_wave() -> void:
	wave_count += 1
	var pm := config.sudden_death_creep_mult if sudden_death else 1.0
	for team in [0, 1]:
		var path: PackedVector2Array = creep_path[team]
		var tm: float = pm * (1.0 + config.creep_mult_per_building_destroyed * destroyed[team])
		var list: Array = []
		for i in config.melee_per_wave:
			list.append([config.creep_melee, false])
		for i in config.ranged_per_wave:
			list.append([config.creep_ranged, false])
		if config.siege_every_n_waves > 0 and wave_count % config.siege_every_n_waves == 0:
			list.append([config.creep_siege, true])
		var dir := (path[1] - path[0]).normalized()
		for i in list.size():
			var c := Creep.new()
			c.setup(list[i][0], team, self, path, tm, list[i][1])
			c.position = path[0] - dir * (i * 34.0) + dir.orthogonal() * randf_range(-20, 20)
			c.offset = dir.orthogonal() * randf_range(-40.0, 40.0)
			c.wp = 1
			_assign_net_id(c)
			units_root.add_child(c)
			units.append(c)


func _fountains(dt: float) -> void:
	for h in heroes:
		if not h.alive:
			continue
		if h.position.distance_to(map.fountain_pos(h.team)) <= config.fountain_radius:
			h.heal(h.max_hp * config.fountain_heal_pct * dt)
			h.mana = minf(h.max_mana, h.mana + h.max_mana * config.fountain_heal_pct * dt)
	# Fountain defense: each fountain fires at enemy heroes in range.
	for t in 2:
		fountain_cd[t] -= dt
		if fountain_cd[t] > 0.0:
			continue
		var fp := map.fountain_pos(t)
		var fired := false
		for h in heroes:
			if h.alive and h.team != t and h.is_targetable_by(t) and in_enemy_fountain(h.team, h.position):
				_fountain_shot(t, fp, h)
				fired = true
		if fired:
			fountain_cd[t] = config.fountain_shot_interval
			sfx_at("tower", fp, -4.0)


## True when pos is inside the ENEMY fountain's defense range (for a hero of this team).
func in_enemy_fountain(team: int, pos: Vector2, margin := 0.0) -> bool:
	return pos.distance_to(map.fountain_pos(1 - team)) <= config.fountain_attack_range + margin


func _fountain_shot(t: int, fp: Vector2, target: Hero) -> void:
	var p := Projectile.new()
	p.arena = self
	p.source = null
	p.team = t
	p.target = target
	p.homing = true
	p.speed = config.fountain_shot_speed
	p.damage = config.fountain_shot_damage
	p.style = "fountain"
	p.position = fp + (target.position - fp).normalized() * 40.0
	p.on_hit = func(u: Unit, pr: Projectile) -> void:
		var dealt := u.take_damage(pr.damage, null, true, false)
		fountain_hits += 1
		if not u.alive:
			fountain_kills += 1
		if dealt > 0.0 and not headless:
			fx.text(u.position + Vector2(0, -u.radius - 10), "-%d" % int(dealt), Color("7fe7ff"), 20)
	_add_fx(p, air_root)


## Floating number for a tower shot on a hero: shows the ramp multiplier (x2, x4, x8).
func tower_hit_text(u: Unit, dealt: float, mult: float) -> void:
	if headless:
		return
	var col := Color.WHITE
	if mult >= 8.0:
		col = Color("ff3b3b")
	elif mult >= 4.0:
		col = Color("ff8a3b")
	elif mult >= 2.0:
		col = Color("ffd84a")
	var txt := "-%d" % int(dealt)
	if mult > 1.0:
		txt += "  x%d" % int(mult)
	var step := log(mult) / log(2.0)  # 0, 1, 2, 3: each streak step sits further right, so it reads as a ramp
	fx.text(u.position + Vector2(-70.0 + 95.0 * step, -u.radius - 6), txt, col, int(17 + 3 * step), 3.3)


## Sim stats for the tower ramp: hits per UNCAPPED multiplier (x16+ = shots the cap cut down).
func note_tower_hit(raw_mult: float) -> void:
	var k := "x%d" % int(raw_mult) if raw_mult < 16.0 else "x16+"
	tower_ramp_hits[k] = tower_ramp_hits.get(k, 0) + 1


## Gold for a jungle monster right now: base x (1 + floor(minutes) x camp_gold_per_minute).
func camp_gold(base: int) -> int:
	return int(round(base * (1.0 + floorf(time / 60.0) * config.camp_gold_per_minute)))


func shrine_ready() -> bool:
	return shrine_cd <= 0.0


func _shrine(dt: float) -> void:
	shrine_cd -= dt
	if shrine_cd > 0.0:
		return
	for h in heroes:
		if h.alive and h.hp_frac() < 0.9 and h.position.distance_to(shrine_pos) <= config.shrine_radius + h.radius:
			h.heal(h.max_hp * config.shrine_heal_pct)
			h.mana = minf(h.max_mana, h.mana + h.max_mana * config.shrine_heal_pct)
			shrine_cd = config.shrine_cooldown
			fx_ring(shrine_pos, 20.0, 160.0, Color(0.5, 1.0, 0.6), 0.6, 6.0)
			fx_text(h.position + Vector2(0, -50), "+HEAL", Color(0.5, 1.0, 0.6), 18)
			sfx_at("heal", shrine_pos)
			break


func _camps(dt: float) -> void:
	if config.camp_monster == null:
		return
	for camp in camps:
		var alive_n := 0
		for m in neutrals:
			if m.alive and m.camp_index == camp["index"]:
				alive_n += 1
		if alive_n > 0:
			continue
		camp["respawn_t"] -= dt
		if camp["respawn_t"] <= 0.0:
			var big: bool = camp.get("big", false)
			var stats: UnitStats = config.camp_monster_big if (big and config.camp_monster_big != null) else config.camp_monster
			var n: int = config.monsters_per_big_camp if big else config.monsters_per_camp
			camp["respawn_t"] = config.big_camp_respawn if big else config.camp_respawn
			for i in n:
				var m := NeutralMob.new()
				var off := Vector2.from_angle(i * TAU / maxf(n, 1) + 0.6) * (46.0 if big else 34.0)
				m.setup(stats, self, camp["pos"] + off)
				m.camp_index = camp["index"]
				_assign_net_id(m)
				units_root.add_child(m)
				units.append(m)
				neutrals.append(m)


func _separate() -> void:
	var movers: Array[Unit] = []
	for u in units:
		if not u.alive or u.kind == Unit.Kind.STRUCTURE:
			continue
		if u is Hero and not (u as Hero).dash.is_empty():
			continue
		movers.append(u)
	var n := movers.size()
	for i in n:
		var a := movers[i]
		var ah := a.kind == Unit.Kind.HERO
		for j in range(i + 1, n):
			var b := movers[j]
			var d := b.position - a.position
			var min_d := a.radius + b.radius
			var l2 := d.length_squared()
			if l2 >= min_d * min_d:
				continue
			var l := sqrt(l2)
			var nrm := d / l if l > 0.01 else Vector2.from_angle(randf() * TAU)
			var push := (min_d - l) * 0.5
			var bh := b.kind == Unit.Kind.HERO
			var wa := 0.5
			if ah and not bh:
				wa = 0.2
			elif bh and not ah:
				wa = 0.8
			a.position -= nrm * push * wa
			b.position += nrm * push * (1.0 - wa)
	for s in structures:
		if not s.alive:
			continue
		for u in movers:
			var d2 := u.position - s.position
			var md := s.radius + u.radius
			if d2.length_squared() < md * md:
				var l3 := d2.length()
				u.position = s.position + (d2 / l3 if l3 > 0.01 else Vector2.RIGHT) * md
	for w in walls:
		for p in w.wall_points:
			for u in movers:
				if u.team == w.team:
					continue
				var d3: Vector2 = u.position - p
				var md2: float = w.wall_r + u.radius
				if d3.length_squared() < md2 * md2:
					var l4 := d3.length()
					u.position = p + (d3 / l4 if l4 > 0.01 else Vector2.RIGHT) * md2
	for u in movers:
		clamp_pos(u)


func _compute_fronts() -> void:
	fronts = [-1.0, -1.0]
	for u in units:
		if u.alive and u.kind == Unit.Kind.CREEP:
			var p := team_progress(u.team, u.position)
			if p > fronts[u.team]:
				fronts[u.team] = p


func _update_backdoor() -> void:
	for s in structures:
		if not s.alive:
			continue
		var protected := true
		for u in units:
			if u.alive and u.kind == Unit.Kind.CREEP and u.team != s.team \
					and u.position.distance_to(s.position) <= config.backdoor_radius:
				protected = false
				break
		var m := (1.0 - config.backdoor_reduction) if protected else 1.0
		if sudden_death:
			m *= config.sudden_death_structure_damage_mult
		s.damage_taken_mult = m


func _update_structure_locks() -> void:
	for team in [0, 1]:
		var outer := false
		var inner := false
		for s in structures:
			if s.team == team and s.alive:
				if s.tier == 0:
					outer = true
				elif s.tier == 1:
					inner = true
		for s in structures:
			if s.team == team:
				s.invulnerable = (s.tier == 1 and outer) or (s.tier == 2 and (outer or inner))


func _tiebreak() -> void:
	var w := -1
	var reason := ""
	if destroyed[0] != destroyed[1]:
		w = 0 if destroyed[0] > destroyed[1] else 1
		reason = "Time! More buildings destroyed"
	else:
		var hpsum := [0.0, 0.0]
		for s in structures:
			if s.alive:
				hpsum[s.team] += s.hp_frac()
		if absf(hpsum[0] - hpsum[1]) > 0.001:
			w = 0 if hpsum[0] > hpsum[1] else 1
			reason = "Time! Healthier buildings"
		else:
			w = 0 if kills[0] >= kills[1] else 1
			reason = "Time! More hero kills"
	_end_match(w, reason)


func _end_match(w: int, reason: String) -> void:
	if over:
		return
	over = true
	winner = w
	end_reason = reason
	for h in heroes:
		h.command_stop()
	if player != null:
		sfx_at("victory" if w == player.team else "defeat", player.position, 0.0, true)
	match_over.emit(w)


# ---------------- events from units ----------------

func on_damage(u: Unit, src: Unit, dealt: float, show: bool) -> void:
	if u.kind == Unit.Kind.STRUCTURE and src != null:
		if src.kind == Unit.Kind.HERO:
			dbg["struct_dmg_hero"] += dealt
		else:
			dbg["struct_dmg_creep"] += dealt
	if src != null and src.kind == Unit.Kind.HERO and u.kind == Unit.Kind.HERO and src.team != u.team:
		_hero_hits_hero(src, u)
	if headless or player == null or not show:
		return
	if src == player:
		var big := dealt >= 150.0
		fx.text(u.position + Vector2(0, -u.radius), str(int(dealt)) + ("!" if big else ""), Color("ffd84a") if big else Color.WHITE, 22 if big else 17)
	elif u == player and dealt >= 1.0:
		fx.text(u.position + Vector2(0, -u.radius), "-" + str(int(dealt)), Color("ff6b6b"), 17)
	elif src != null and src.kind == Unit.Kind.HERO and u.kind == Unit.Kind.HERO and dealt >= 40.0:
		fx.text(u.position + Vector2(0, -u.radius), str(int(dealt)), Color(1, 1, 1, 0.75), 14)


func _hero_hits_hero(attacker: Unit, victim: Unit) -> void:
	for s in structures:
		if s.alive and s.team == victim.team and victim.position.distance_to(s.position) <= s.attack_range + s.radius + 120.0:
			s.set_aggro(attacker, config.tower_aggro_time)
	for u in units:
		if u.alive and u.kind == Unit.Kind.CREEP and u.team == victim.team and u.position.distance_to(attacker.position) < 420.0:
			(u as Creep).force_target(attacker, 2.0)


func _credit(u: Unit, killer: Unit) -> Hero:
	if killer != null and killer is Hero and killer.team != u.team:
		return killer
	var best: Hero = null
	var bt := -INF
	for k in u.recent_attackers:
		if is_instance_valid(k) and k is Hero and k.team != u.team and time - u.recent_attackers[k] <= 10.0:
			if u.recent_attackers[k] > bt:
				bt = u.recent_attackers[k]
				best = k
	return best


func _share_xp(u: Unit, amount: float, enemy_of: int) -> void:
	var list: Array[Hero] = []
	for h in heroes:
		if h.alive and h.team != enemy_of and h.team != Unit.NEUTRAL_TEAM and h.position.distance_to(u.position) <= config.xp_share_radius:
			list.append(h)
	if list.is_empty():
		return
	var each := amount * (1.0 + 0.25 * (list.size() - 1)) / list.size()
	for h in list:
		h.add_xp(each)


func on_unit_died(u: Unit, killer: Unit) -> void:
	var kh := _credit(u, killer)
	if mode == NetMode.Mode.SERVER:
		var r := 40.0
		if u is Structure:
			r = 220.0
		elif u is Hero:
			r = 90.0
		_emit_impact(u.net_id, u.position, NetProtocol.IMPACT_DEATH, r)
	if view != null:
		view.unit_died(u)
	match u.kind:
		Unit.Kind.CREEP, Unit.Kind.NEUTRAL:
			if kh != null:
				var g := u.bounty_gold
				if u.kind == Unit.Kind.NEUTRAL:
					g = camp_gold(u.bounty_gold)
					jungle_gold[kh.team] += g
				kh.gold += g
				kh.last_hits += 1
				if kh == player and not headless:
					fx.text(u.position + Vector2(0, -30), "+%dg" % g, Art.GOLD, 18 if g > u.bounty_gold else 16)
					sfx_at("coin", u.position, -8.0)
			if u.kind == Unit.Kind.NEUTRAL:
				if kh != null:
					_share_xp(u, u.bounty_xp, 1 - kh.team)
					jungle_kills[kh.team] += 1
			else:
				_share_xp(u, u.bounty_xp, u.team)
			units.erase(u)
			by_net_id.erase(u.net_id)
			if u is NeutralMob:
				neutrals.erase(u)
			u.queue_free()
		Unit.Kind.HERO:
			var v: Hero = u
			kills[1 - v.team] += 1
			if killer != null and killer.kind == Unit.Kind.STRUCTURE:
				dbg["hero_deaths_tower"] += 1
			elif killer != null and killer.kind == Unit.Kind.HERO:
				dbg["hero_deaths_hero"] += 1
			else:
				dbg["hero_deaths_other"] += 1
			var assist_names: Array[String] = []
			if kh != null:
				kh.kills += 1
				kh.streak += 1
				kh.gold += config.gold_hero_kill + config.gold_streak_bonus * mini(v.last_streak, 5)
			for k in v.recent_attackers:
				if is_instance_valid(k) and k is Hero and k != kh and k.team != v.team and time - v.recent_attackers[k] <= 10.0:
					(k as Hero).assists += 1
					(k as Hero).gold += config.gold_assist
					assist_names.append(k.display_name)
			_share_xp(v, config.hero_kill_xp_base + config.hero_kill_xp_per_level * v.level, v.team)
			var vn := "You" if v == player else v.display_name
			var txt := ""
			if kh != null:
				var kn := "You" if kh == player else kh.display_name
				txt = "%s defeated %s" % [kn, vn]
			else:
				txt = "%s fell" % vn
			feed.emit(txt, 1 - v.team)
			sfx_at("death", v.position)
			if not headless:
				fx_ring(v.position, 10.0, 90.0, Art.team_color(v.team), 0.5, 6.0)
		Unit.Kind.STRUCTURE:
			var s: Structure = u
			destroyed[1 - s.team] += 1
			for h in heroes:
				if h.team != s.team:
					h.gold += config.gold_tower_team
			_share_xp(s, s.bounty_xp, s.team)
			var tname: String = ["Outer Tower", "Inner Tower", "Heartspire"][s.tier]
			feed.emit("%s %s destroyed!" % ["Dawn" if s.team == 0 else "Dusk", tname], 1 - s.team)
			sfx_at("boom", s.position, 0.0, true)
			if not headless:
				fx_ring(s.position, 20.0, 220.0, Color(1, 0.8, 0.4), 0.7, 10.0)
			_update_structure_locks()
			if s.is_heartspire():
				_end_match(1 - s.team, "%s Heartspire destroyed" % ("Dawn" if s.team == 0 else "Dusk"))
	u.recent_attackers.clear()


func on_level_up(h: Hero) -> void:
	if h == player and not headless:
		fx.text(h.position + Vector2(0, -70), "LEVEL %d" % h.level, Color("8fe8ff"), 22, 1.2)
		play_sfx("levelup", -4.0)
		if h.level == 4:
			feed.emit("Ultimate unlocked!", h.team)


func on_respawn(_h: Hero) -> void:
	pass


## Skill use counts by ability id (printed by tools/sim_match.gd).
var cast_counts := {}


func on_cast(h: Hero, ab: AbilityData) -> void:
	cast_counts[ab.id] = cast_counts.get(ab.id, 0) + 1
	sfx_at("cast", h.position, -6.0)


## Every purchase (printed by tools/sim_match.gd): item id -> count.
var buy_counts := {}
## Emitted after any hero buys/combines an item (the HUD refreshes slots / toasts).
signal item_bought(h: Hero, it: ItemData)


func on_item_bought(h: Hero, it: ItemData, _price: int) -> void:
	buy_counts[it.id] = buy_counts.get(it.id, 0) + 1
	if h == player:
		play_sfx("coin", -2.0)
	item_bought.emit(h, it)


func on_blink(h: Hero, from: Vector2, to: Vector2) -> void:
	cast_counts[&"blink"] = cast_counts.get(&"blink", 0) + 1
	sfx_at("cast", to, -4.0)
	if view != null:
		var col := Color(0.75, 0.55, 1.0)
		fx_ring(from, 10.0, 90.0, col, 0.35, 5.0)
		fx_ring(to, 90.0, 10.0, col, 0.3, 5.0)
		view.burst(Vector3(from.x * MeshKit.S, 0.4, from.y * MeshKit.S), col, 16, 0.35)
		view.burst(Vector3(to.x * MeshKit.S, 0.4, to.y * MeshKit.S), col, 16, 0.35)


# ---------------- spawning helpers ----------------

func spawn_homing(src: Unit, target: Unit, dmg: float, speed: float, style: String, offset := Vector2.ZERO, on_hit := Callable()) -> Projectile:
	var p := Projectile.new()
	p.arena = self
	p.source = src
	p.team = src.team
	p.target = target
	p.homing = true
	p.speed = speed
	p.damage = dmg
	p.style = style
	p.on_hit = on_hit
	p.position = src.position + offset
	_add_fx(p, air_root)
	return p


func spawn_line(src: Unit, from: Vector2, dir: Vector2, dist: float, speed: float, width: float, dmg: float, style: String, pierce: bool, on_hit := Callable()) -> Projectile:
	var p := Projectile.new()
	p.arena = self
	p.source = src
	p.team = src.team
	p.homing = false
	p.dir = dir.normalized()
	p.max_dist = dist
	p.speed = speed
	p.width = width
	p.damage = dmg
	p.style = style
	p.pierce = pierce
	p.on_hit = on_hit
	p.position = from
	_add_fx(p, air_root)
	return p


func spawn_area(src: Unit, kind: String, pos: Vector2, radius: float, opts: Dictionary) -> AreaFx:
	var f := AreaFx.new()
	f.arena = self
	f.source = src
	f.team = src.team
	f.kind = kind
	f.radius = radius
	f.position = pos
	f.duration = opts.get("duration", 1.0)
	f.delay = opts.get("delay", 0.0)
	f.tick = opts.get("tick", 0.5)
	f.dmg = opts.get("dmg", 0.0)
	f.slow = opts.get("slow", 0.0)
	f.root_dur = opts.get("root", 0.0)
	f.heal_amt = opts.get("heal", 0.0)
	_add_fx(f, ground_root)
	return f


func spawn_wall(src: Unit, center: Vector2, along: Vector2, duration: float) -> void:
	var f := AreaFx.new()
	f.arena = self
	f.source = src
	f.team = src.team
	f.kind = "wall"
	f.duration = duration
	f.position = center
	var pts := PackedVector2Array()
	for i in range(-2, 3):
		pts.append(center + along.normalized() * i * 56.0)
	f.wall_points = pts
	_add_fx(f, ground_root)
	walls.append(f)


func _add_fx(n: Node2D, parent: Node2D) -> void:
	fx_nodes.append(n)
	if headless:
		n.set_process(false)
	parent.add_child(n)
	if mode == NetMode.Mode.SERVER:
		if n is Projectile:
			_emit_shot(n as Projectile)
		elif n is AreaFx:
			_emit_cast_fx(n as AreaFx)


## SERVER: Projectile -> SHOT (0x14). The client rebuilds it as a presentation-only node.
func _emit_shot(p: Projectile) -> void:
	var src_id := 0
	if p.source != null and is_instance_valid(p.source):
		src_id = p.source.net_id
	var target_id := 0
	var d := p.dir
	if p.target != null and is_instance_valid(p.target):
		target_id = p.target.net_id
		var to := p.target.position - p.position
		if to.length_squared() > 0.0001:
			d = to
	var q := NetCommands.quantize_dir(d)
	net_fx.emit(NetProtocol.EVENT_SHOT, {
		"src": src_id,
		"target": target_id,
		"style": _shot_style_id(p.style),
		"dx": q.x,
		"dy": q.y,
	})


## SERVER: lingering AreaFx -> CAST_FX (0x12). Only the generic shape travels; the client
## replays it with a presentation-only node.
func _emit_cast_fx(f: AreaFx) -> void:
	var src_id := 0
	if f.source != null and is_instance_valid(f.source):
		src_id = f.source.net_id
	var q := NetCommands.quantize_pos(f.position)
	var kind := NetProtocol.CAST_KIND_AREA
	if f.kind == "wall":
		kind = NetProtocol.CAST_KIND_OTHER
	net_fx.emit(NetProtocol.EVENT_CAST_FX, {
		"net_id": src_id,
		"slot": 0,
		"kind": kind,
		"x": q.x,
		"y": q.y,
		"dx": 0,
		"dy": 0,
		"radius": maxi(0, roundi(f.radius / NetCommands.POS_SCALE)),
		"duration_ms": maxi(0, roundi(f.duration * 1000.0)),
		"delay_ms": maxi(0, roundi(f.delay * 1000.0)),
	})


## SERVER: one-shot effect -> IMPACT (0x15). `radius_px` is a world-pixel radius.
func _emit_impact(src_id: int, pos: Vector2, kind: int, radius_px: float) -> void:
	var q := NetCommands.quantize_pos(pos)
	net_fx.emit(NetProtocol.EVENT_IMPACT, {
		"src": src_id,
		"x": q.x,
		"y": q.y,
		"kind": kind,
		"radius": maxi(0, roundi(radius_px / NetCommands.POS_SCALE)),
	})



func remove_fx(n: Node) -> void:
	fx_nodes.erase(n)
	walls.erase(n)
	n.queue_free()


func fx_text(pos: Vector2, s: String, col: Color, size := 18) -> void:
	if not headless:
		fx.text(pos, s, col, size)


func fx_ring(pos: Vector2, r0: float, r1: float, col: Color, life := 0.35, width := 4.0) -> void:
	if mode == NetMode.Mode.SERVER:
		var kind := NetProtocol.IMPACT_BOOM if r1 >= 100.0 else NetProtocol.IMPACT_HIT
		_emit_impact(0, pos, kind, r1)
	if view != null:
		view.ring_fx(pos, r0, r1, col, life, clampf(width * 0.018, 0.05, 0.2))


func fx_slash(pos: Vector2, dir: Vector2, r: float, col: Color) -> void:
	if mode == NetMode.Mode.SERVER:
		_emit_impact(0, pos, NetProtocol.IMPACT_HIT, r)
	if view != null:
		view.slash_fx(pos, dir, r, col)


func fx_beam(a: Vector2, b: Vector2, col: Color, width := 6.0) -> void:
	if mode == NetMode.Mode.SERVER:
		_emit_impact(0, (a + b) * 0.5, NetProtocol.IMPACT_HIT, width * 2.0)
	if view != null:
		view.beam_fx(a, b, col, width)


func sfx_at(sound: String, pos: Vector2, vol := 0.0, always := false) -> void:
	if headless:
		return
	if not always and cam_focus.distance_to(pos) > 1000.0:
		return
	play_sfx(sound, vol)


func play_sfx(sound: String, vol := 0.0) -> void:
	var s := get_node_or_null("/root/Sfx")
	if s != null:
		s.play(sound, vol)


# ---------------- queries ----------------

func clamp_pos(u: Node2D) -> void:
	u.position = u.position.clamp(Vector2(40, 40), map.map_size - Vector2(40, 40))


func enemies_in_radius(team: int, pos: Vector2, r: float, include_structures := true) -> Array:
	var out: Array = []
	for u in units:
		if not u.alive or u.team == team:
			continue
		if not include_structures and u.kind == Unit.Kind.STRUCTURE:
			continue
		if not u.is_targetable_by(team):
			continue
		if pos.distance_to(u.position) <= r + u.radius:
			out.append(u)
	return out


## Heroes near `pos`. enemies=true -> heroes NOT on `team` (targetable ones), else allies of `team`.
func heroes_near(pos: Vector2, r: float, team: int, enemies: bool) -> Array:
	var out: Array = []
	for h in heroes:
		if not h.alive:
			continue
		if enemies:
			if h.team == team or not h.is_targetable_by(team):
				continue
		elif h.team != team:
			continue
		if pos.distance_to(h.position) <= r:
			out.append(h)
	return out


func alive_heroes(team: int) -> int:
	var n := 0
	for h in heroes:
		if h.alive and h.team == team:
			n += 1
	return n


func count_creeps_near(pos: Vector2, r: float, team: int) -> int:
	var n := 0
	for u in units:
		if u.alive and u.kind == Unit.Kind.CREEP and u.team == team and pos.distance_to(u.position) <= r:
			n += 1
	return n


## An enemy building (that can shoot) whose range covers hero `h` (plus margin).
func enemy_tower_threatening(h: Hero, margin: float) -> Structure:
	for s in structures:
		if s.alive and s.team != h.team and s.stats != null and s.stats.damage > 0.0:
			if h.position.distance_to(s.position) <= s.attack_range + s.radius + h.radius + margin:
				return s
	return null


func enemy_tower_covering(team: int, pos: Vector2, margin := 0.0) -> Structure:
	for s in structures:
		if s.alive and s.team != team and s.stats != null and s.stats.damage > 0.0:
			if pos.distance_to(s.position) <= s.attack_range + s.radius + margin:
				return s
	return null


func own_tower_covering(team: int, pos: Vector2) -> Structure:
	for s in structures:
		if s.alive and s.team == team and s.stats != null and s.stats.damage > 0.0:
			if pos.distance_to(s.position) <= s.attack_range + s.radius:
				return s
	return null


func attackable_structure_near(h: Hero, r: float) -> Structure:
	var best: Structure = null
	var bd := INF
	for s in structures:
		if s.alive and s.team != h.team and not s.invulnerable:
			var d := h.position.distance_to(s.position) - s.radius
			if d <= r and d < bd:
				bd = d
				best = s
	return best


func outermost_tower_progress(team: int) -> float:
	var best := 300.0
	for s in structures:
		if s.alive and s.team == team:
			best = maxf(best, team_progress(team, s.position))
	return best


## Distance along the lane from the Dawn end to the closest lane point.
func progress_of(pos: Vector2) -> float:
	var best := INF
	var bp := 0.0
	var n := lane_pts.size()
	var i := 0
	while i < n - 1:
		var a := lane_pts[i]
		var b := lane_pts[i + 1]
		var ab := b - a
		var t := clampf((pos - a).dot(ab) / maxf(ab.length_squared(), 0.001), 0.0, 1.0)
		var q := a + ab * t
		var d := pos.distance_squared_to(q)
		if d < best:
			best = d
			bp = lane_cum[i] + (lane_cum[i + 1] - lane_cum[i]) * t
		i += 1
	return bp


## Progress measured from `team`'s own base.
func team_progress(team: int, pos: Vector2) -> float:
	var p := progress_of(pos)
	return p if team == 0 else lane_len - p


func lane_point_at(d: float) -> Vector2:
	d = clampf(d, 0.0, lane_len)
	var lo := 0
	var hi := lane_cum.size() - 1
	while hi - lo > 1:
		var mid := (lo + hi) / 2
		if lane_cum[mid] < d:
			lo = mid
		else:
			hi = mid
	var seg := lane_cum[hi] - lane_cum[lo]
	var t := (d - lane_cum[lo]) / seg if seg > 0.0 else 0.0
	return lane_pts[lo].lerp(lane_pts[hi], t)


func lane_point(team: int, p: float) -> Vector2:
	return lane_point_at(p if team == 0 else lane_len - p)
