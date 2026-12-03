class_name NetMatchLoader
extends Node
## Turns MATCH_START into a CLIENT Arena. Owns the snapshot -> Arena.hydrate_snapshot link.
##
## The Arena is configured *before* it enters the tree: mode = CLIENT and lineup restored
## from the roster indices in MATCH_START (HeroData objects, not data_ids). After add_child
## the loader identifies this player's hero by (team, data_id) — lobby guarantees no
## duplicate picks inside a team — and points the HUD/camera at it.

const MATCH_SCENE := "res://scenes/match.tscn"
const CONFIG_PATH := "res://data/match_config.tres"

var client: NetClient = null
var arena: Arena = null
var local_net_id := 0
var local_team := 0
var local_pick := -1
var _pending_kills: Array = []
## INVENTORY can arrive before the hero exists in a snapshot.
var _pending_inventory := {}
## After MATCH_OVER: wait for the server's new LOBBY (it broadcasts one ~5s later). The
## fallback timer covers a server that never sends it.
const POST_MATCH_FALLBACK := 6.5
var _post_timer := -1.0
var _leaving := false


func _ready() -> void:
	if client == null:
		return
	client.match_started.connect(_on_match_started)
	client.snapshot.connect(_on_snapshot)
	client.match_over.connect(_on_match_over)
	client.kill_event.connect(_on_kill)
	client.cast_fx.connect(_on_cast_fx)
	client.shot_fx.connect(_on_shot_fx)
	client.impact_fx.connect(_on_impact_fx)
	client.inventory_updated.connect(_on_inventory)
	client.lobby_updated.connect(_on_lobby_updated)
	client.resume_failed.connect(_on_resume_failed)


func _process(delta: float) -> void:
	if _post_timer > 0.0:
		_post_timer -= delta
		if _post_timer <= 0.0:
			_go_lobby(true)
	if arena != null and is_instance_valid(arena):
		arena.net_step_fx(delta)


## Drops the current match (explicit disconnect). The scene tree owns the actual navigation.
func reset() -> void:
	if arena != null and is_instance_valid(arena):
		if is_inside_tree() and get_tree().current_scene == arena:
			get_tree().current_scene = null
		arena.queue_free()
	arena = null
	local_net_id = 0
	local_pick = -1
	_pending_kills.clear()
	_pending_inventory.clear()


func _on_match_started(data: Dictionary) -> void:
	if arena != null and is_instance_valid(arena):
		return
	var cfg := load(CONFIG_PATH) as MatchConfig
	if cfg == null:
		push_error("net: match config missing")
		return
	var dawn := _heroes_for(data.get("dawn", []), cfg)
	var dusk := _heroes_for(data.get("dusk", []), cfg)
	local_team = client.my_team() if client != null else 0
	local_pick = _local_roster_index(dawn, dusk, cfg)
	local_net_id = 0
	var scene := load(MATCH_SCENE) as PackedScene
	var a := scene.instantiate() as Arena
	a.mode = NetMode.Mode.CLIENT
	a.lineup = {"dawn": dawn, "dusk": dusk}
	var tree := get_tree()
	var old := tree.current_scene
	tree.root.add_child(a)
	tree.current_scene = a
	arena = a
	if old != null and old != a:
		old.queue_free()
	client.arena = a
	_leaving = false
	_post_timer = -1.0
	a.tree_exiting.connect(_on_arena_exiting)
	print("net: MATCH_START dawn=%s dusk=%s team=%d pick=%d" %
			[data.get("dawn", []), data.get("dusk", []), local_team, local_pick])


## Keeps NetClient from holding a freed Arena when the scene changes outside our control
## (pause menu -> Main Menu, editor stop, ...).
func _on_arena_exiting() -> void:
	if client != null and client.arena == arena:
		client.arena = null
	arena = null
	local_net_id = 0
	_post_timer = -1.0


func _on_lobby_updated(_lobby: Dictionary) -> void:
	# The matching server broadcasts LOBBY ~5s after MATCH_OVER. Defer the scene switch so it
	# never runs inside SceneMultiplayer.poll().
	if arena != null and arena.over and not _leaving:
		_go_lobby.call_deferred(false)


## Leaves the match scene but keeps the ENet connection (so the next lobby is instant).
## `disconnect_first` is the fallback when the server never sent a fresh LOBBY.
func _go_lobby(disconnect_first: bool) -> void:
	if _leaving:
		return
	if not disconnect_first and (arena == null or not arena.over):
		return
	_leaving = true
	_post_timer = -1.0
	if disconnect_first and client != null:
		client.disconnect_from()
	if client != null:
		client.leave_match()
	if is_inside_tree():
		get_tree().change_scene_to_file("res://scenes/net_lobby.tscn")


## Roster indices from MATCH_START -> HeroData, keeping the wire order (team slot order).
func _heroes_for(indices: Array, cfg: MatchConfig) -> Array:
	var out: Array = []
	for idx in indices:
		var i := int(idx)
		if i >= 0 and i < cfg.roster.size():
			out.append(cfg.roster[i])
	return out


func _local_roster_index(dawn: Array, dusk: Array, cfg: MatchConfig) -> int:
	if client != null:
		var picked := client.my_pick()
		if picked >= 0 and picked != 255:
			return picked
	# Fallback: MATCH_START lists heroes in team slot order.
	var list: Array = dawn if local_team == 0 else dusk
	var within := 0
	if client != null and client.slot >= 0:
		within = client.slot % 5
	if within < list.size():
		return _roster_index_of(list[within], cfg)
	return -1


func _roster_index_of(d: HeroData, cfg: MatchConfig) -> int:
	if d == null:
		return -1
	for i in cfg.roster.size():
		var rd: HeroData = cfg.roster[i]
		if rd != null and rd.id == d.id:
			return i
	return -1


func _on_snapshot(bytes: PackedByteArray) -> void:
	if arena == null or not is_instance_valid(arena):
		return
	var snap := NetProtocol.decode_snapshot(bytes)
	if snap.is_empty():
		return
	client.last_tick = int(snap["tick"])
	arena.net_tick = client.last_tick
	arena.time = float(client.last_tick) / 60.0
	if local_net_id == 0:
		local_net_id = _find_local_hero(snap["records"])
		if local_net_id != 0:
			print("net: local hero net_id=%d" % local_net_id)
	arena.hydrate_snapshot(bytes)
	_flush_inventory()
	# Point the HUD/camera at our hero after the whole snapshot exists, so portraits and the
	# team bar see every unit from the first frame.
	if local_net_id != 0 and arena.player == null:
		arena.set_local_player_net_id(local_net_id)
	_flush_kills()


func _find_local_hero(records: Array) -> int:
	var fallback := 0
	for r in records:
		if int(r.get("kind", -1)) != Unit.Kind.HERO or int(r.get("team", -1)) != local_team:
			continue
		var id := int(r["net_id"])
		if fallback == 0:
			fallback = id
		if local_pick >= 0 and int(r.get("data_id", -1)) == local_pick:
			return id
	if fallback != 0:
		push_warning("net: local hero pick %d not in snapshot, using team net_id %d" % [local_pick, fallback])
	return fallback


func _on_kill(killer: int, victim: int) -> void:
	_pending_kills.append([killer, victim])
	_flush_kills()


func _flush_kills() -> void:
	if arena == null or _pending_kills.is_empty():
		return
	var keep: Array = []
	for pair in _pending_kills:
		var killer = arena.by_net_id.get(int(pair[0]))
		var victim = arena.by_net_id.get(int(pair[1]))
		if victim is Unit:
			var vt := int((victim as Unit).team)
			# Score for the killer's team; an uncredited kill (0) goes to the other side.
			var score_team := vt
			if killer is Unit:
				score_team = int((killer as Unit).team)
			elif vt == 0 or vt == 1:
				score_team = 1 - vt
			if score_team >= 0 and score_team < arena.kills.size():
				arena.kills[score_team] += 1
			if killer is Unit:
				arena.feed.emit("%s slain by %s" % [(victim as Unit).display_name, (killer as Unit).display_name], score_team)
			else:
				arena.feed.emit("%s slain" % (victim as Unit).display_name, score_team)
			# Per-hero K/D from the reliable KILL stream (assists stay 0 in the MVP).
			if killer is Hero:
				(killer as Hero).kills += 1
			if victim is Hero:
				(victim as Hero).deaths += 1
		elif keep.size() < 16:
			keep.append(pair)
	_pending_kills = keep


## INVENTORY: replace the hero's item list with the server's catalog indices. Presentation
## only; stats stay snapshot-driven, so no local recalc happens here.
func _on_inventory(net_id: int, indices: Array) -> void:
	if arena == null or not is_instance_valid(arena):
		return
	var u = arena.by_net_id.get(net_id)
	if u is Hero:
		_apply_inventory(u, indices)
	else:
		_pending_inventory[net_id] = indices.duplicate()


func _flush_inventory() -> void:
	if _pending_inventory.is_empty():
		return
	for id in _pending_inventory.keys():
		var u = arena.by_net_id.get(id)
		if u is Hero:
			_apply_inventory(u, _pending_inventory[id])
			_pending_inventory.erase(id)


func _apply_inventory(h: Hero, indices: Array) -> void:
	var cat := arena.config.item_catalog
	if cat == null:
		return
	var catalog := cat.all_items()
	var items: Array[ItemData] = []
	for raw in indices:
		var idx := int(raw)
		if idx < 0 or idx >= catalog.size():
			push_warning("net: inventory index %d out of range for hero %d" % [idx, h.net_id])
			continue
		items.append(catalog[idx])
	h.items = items


func _on_match_over(data: Dictionary) -> void:
	if arena == null:
		return
	arena.over = true
	arena.winner = int(data.get("winner", 0))
	arena.end_reason = str(data.get("reason", ""))
	arena.match_over.emit(arena.winner)
	_post_timer = POST_MATCH_FALLBACK
	print("net: MATCH_OVER winner=%d reason=%s" % [arena.winner, arena.end_reason])


## Reconnect expired or was refused by the server: the match cannot be resumed, so drop the
## stale Arena and return to the lobby with the reason recorded on the client.
func _on_resume_failed(_code: int) -> void:
	if not is_inside_tree():
		return
	if _leaving:
		return
	_leaving = true
	_post_timer = -1.0
	if arena != null and is_instance_valid(arena):
		if get_tree().current_scene == arena:
			get_tree().current_scene = null
		arena.queue_free()
	arena = null
	local_net_id = 0
	_pending_kills.clear()
	_pending_inventory.clear()
	get_tree().change_scene_to_file("res://scenes/net_lobby.tscn")


## CAST_FX: the server already resolved the hit, so the client only plays the shape.
func _on_cast_fx(data: Dictionary) -> void:
	if arena == null or not is_instance_valid(arena):
		return
	var pos := NetCommands.dequantize_pos(int(data.get("x", 0)), int(data.get("y", 0)))
	var kind := int(data.get("kind", NetProtocol.CAST_KIND_AREA))
	var radius := float(int(data.get("radius", 0))) * NetCommands.POS_SCALE
	var dur := float(int(data.get("duration_ms", 0))) / 1000.0
	var delay := float(int(data.get("delay_ms", 0))) / 1000.0
	var dir := NetCommands.dir_vector(int(data.get("dx", 0)), int(data.get("dy", 0)))
	if dir == Vector2.ZERO:
		dir = Vector2.RIGHT
	match kind:
		NetProtocol.CAST_KIND_AREA:
			arena.net_spawn_area(int(data.get("net_id", 0)), int(data.get("x", 0)), int(data.get("y", 0)),
					int(data.get("radius", 0)), int(data.get("duration_ms", 0)), int(data.get("delay_ms", 0)))
		NetProtocol.CAST_KIND_LINE:
			arena.fx_beam(pos, pos + dir * maxf(radius, 200.0), Color(0.7, 0.85, 1.0, 0.8), 5.0)
		NetProtocol.CAST_KIND_RING:
			arena.fx_ring(pos, 8.0, maxf(radius, 30.0), Color(0.6, 0.8, 1.0, 0.7), maxf(dur, 0.25), 3.0)
		NetProtocol.CAST_KIND_BEAM:
			arena.fx_beam(pos, pos + dir * maxf(radius, 200.0), Color(1.0, 0.85, 0.5, 0.9), 6.0)
		NetProtocol.CAST_KIND_SLASH:
			arena.fx_slash(pos, dir, maxf(radius, 30.0), Color(1.0, 0.8, 0.6, 0.9))
		_:
			arena.fx_ring(pos, 8.0, 46.0, Color(0.6, 0.8, 1.0, 0.7), 0.25, 3.0)


## SHOT: rebuild the server projectile as a presentation-only node.
func _on_shot_fx(data: Dictionary) -> void:
	if arena == null or not is_instance_valid(arena):
		return
	arena.net_spawn_shot(int(data.get("src", 0)), int(data.get("target", 0)),
			int(data.get("style", 0)), int(data.get("dx", 0)), int(data.get("dy", 0)))


## IMPACT: hit flash / burst / death / heal. Purely visual.
func _on_impact_fx(data: Dictionary) -> void:
	if arena == null or not is_instance_valid(arena):
		return
	var pos := NetCommands.dequantize_pos(int(data.get("x", 0)), int(data.get("y", 0)))
	var radius := float(int(data.get("radius", 0))) * NetCommands.POS_SCALE
	var u = arena.by_net_id.get(int(data.get("src", 0)))
	var unit: Unit = u if (u is Unit and is_instance_valid(u)) else null
	var col := Art.team_color(unit.team) if unit != null else Color(1.0, 0.85, 0.5)
	match int(data.get("kind", NetProtocol.IMPACT_HIT)):
		NetProtocol.IMPACT_HIT:
			if unit == null:
				unit = _unit_near(pos, radius)
			if unit != null:
				unit.hit_flash = 0.12
			if arena.view != null:
				arena.view.burst(MeshKit.v3(pos, 0.4), col.lightened(0.35), 8, 0.3)
		NetProtocol.IMPACT_BOOM:
			arena.fx_ring(pos, 10.0, maxf(radius, 40.0), Color(1.0, 0.8, 0.4), 0.35, 6.0)
			if arena.view != null:
				arena.view.burst(MeshKit.v3(pos, 0.3), col.lightened(0.3), 16, maxf(radius * MeshKit.S * 0.6, 0.3))
		NetProtocol.IMPACT_DEATH:
			if unit != null and arena.view != null:
				arena.view.unit_died(unit)
			elif arena.view != null:
				arena.view.burst(MeshKit.v3(pos, 0.4), col.lightened(0.3), 16, 0.3)
			# Creeps/neutrals are gone for good; heroes and structures stay in the snapshot
			# (dead flags) so the HUD can show the respawn / destroyed state.
			if unit != null and (unit.kind == Unit.Kind.CREEP or unit.kind == Unit.Kind.NEUTRAL):
				arena._remove_net_unit(unit.net_id)
		NetProtocol.IMPACT_HEAL:
			arena.fx_ring(pos, 10.0, maxf(radius, 50.0), Color(0.5, 1.0, 0.6), 0.45, 5.0)
		_:
			if arena.view != null:
				arena.view.burst(MeshKit.v3(pos, 0.4), col, 8, 0.3)


## One-shot IMPACT events carry no victim id (fx_ring / fx_slash only know a position), so
## resolve the closest living unit for the hit flash.
func _unit_near(pos: Vector2, radius: float) -> Unit:
	var best: Unit = null
	var bd := maxf(radius, 60.0)
	for id in arena.by_net_id:
		var cand = arena.by_net_id[id]
		if not (cand is Unit) or not is_instance_valid(cand) or not cand.alive:
			continue
		var d: float = cand.position.distance_to(pos) - cand.radius
		if d <= bd and (best == null or d < bd):
			bd = d
			best = cand
	return best
