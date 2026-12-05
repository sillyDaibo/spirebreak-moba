class_name NetRoom
extends Node
## One authoritative match: owns the Arena, feeds client commands into it and replicates
## snapshots / reliable events back through the GameServer.
##
## Commands are buffered per slot and drained at the start of every physics tick, before the
## Arena child steps. Snapshots go out every 3rd physics tick (20 Hz) on the unreliable channel.

signal finished(winner: int, reason: String)

const SNAPSHOT_EVERY := 3
const RELIABLE := MultiplayerPeer.TRANSFER_MODE_RELIABLE
const UNRELIABLE := MultiplayerPeer.TRANSFER_MODE_UNRELIABLE


## Arena subclass: the only way to see the credited killer before Arena.on_unit_died clears
## recent_attackers. Everything else is inherited unchanged.
class TrackedArena extends Arena:
	var room_ref

	func on_unit_died(u: Unit, killer: Unit) -> void:
		if room_ref != null:
			room_ref._note_death(u, killer)
		super.on_unit_died(u, killer)

	func on_cast(h: Hero, ab: AbilityData) -> void:
		if room_ref != null:
			room_ref._note_cast(h, ab)
		super.on_cast(h, ab)


var server: GameServer
var config: MatchConfig
var dawn_lineup: Array = []
var dusk_lineup: Array = []
## Slots driven by a connected human: slot -> true.
var human_slots := {}
var sim_substeps := 1
## Periodic match checkpoint (empty = disabled). Set by GameServer before add_child().
var checkpoint_dir := ""
var checkpoint_interval := 2.0

var arena: Arena
## slot (0..9) <-> hero net_id, taken from arena.heroes order (dawn 0..4, dusk 0..4).
var slot_net := {}
var net_slot := {}
var last_snapshot_bytes := 0
var last_snapshot_chunks := 0
var max_snapshot_bytes := 0
var snapshots_sent := 0
var snapshot_chunks := 0
var kills_sent := 0
var casts_sent := 0
var shots_sent := 0
var impacts_sent := 0
var cast_fx_sent := 0
## FX payload bytes (one copy; broadcast multiplies by the peer count).
var fx_bytes := 0
## Inventory sync: events and payload bytes for the bandwidth report.
var inventory_sent := 0
var inventory_bytes := 0

var _cmds := {}
var _finished := false
## Seconds since the last checkpoint write.
var _ck_t := 0.0
## net_id -> Array[int] of catalog indices last broadcast.
var _inv_sent := {}
var _inv_t := 0.0
var _inv_started := false


func _ready() -> void:
	arena = load("res://scenes/match.tscn").instantiate()
	arena.set_script(TrackedArena)
	arena.room_ref = self
	# set_script() re-creates the script instance, so the scene-set config must be restored.
	arena.config = config
	arena.mode = NetMode.Mode.SERVER
	arena.sim_substeps = maxi(1, sim_substeps)
	arena.lineup = {"dawn": dawn_lineup, "dusk": dusk_lineup}
	add_child(arena)
	arena.net_fx.connect(_on_net_fx)

	slot_net.clear()
	net_slot.clear()
	for slot in mini(GameServer.MAX_SLOTS, arena.heroes.size()):
		var h: Hero = arena.heroes[slot]
		slot_net[slot] = h.net_id
		net_slot[h.net_id] = slot
		if human_slots.has(slot):
			# BotBrain takes over any hero that is not flagged as a player. Networked heroes
			# must stay hands-off so only client commands move them.
			h.is_player = true
			h.autopilot = false
		else:
			h.is_player = false
			h.autopilot = false
	print("ROOM ready heroes=%d structures=%d tick_hz=%d" %
			[arena.heroes.size(), arena.structures.size(), Engine.physics_ticks_per_second])


# ---------------- checkpoints / process-restart recovery ----------------

func checkpoint_path() -> String:
	var rid := server.room_id if server != null else ""
	return NetCheckpoint.room_path(checkpoint_dir, rid)


func _tick_checkpoint(delta: float) -> void:
	if checkpoint_dir == "" or server == null or arena == null:
		return
	if arena.mode != NetMode.Mode.SERVER:
		return
	if _finished or arena.over or checkpoint_interval <= 0.0:
		return
	_ck_t += delta
	if _ck_t < checkpoint_interval:
		return
	_ck_t = 0.0
	var data := NetCheckpoint.capture_room(server)
	if data.is_empty():
		return
	if not NetCheckpoint.save_file(checkpoint_path(), data):
		push_warning("ROOM checkpoint write failed path=%s" % checkpoint_path())


## Rebuilds the Arena from `<checkpoint_dir>/<room_id>.json` (NetRoom is already in the tree
## with the saved lineup, so _ready has recreated the map, structures and heroes).
func restore_from(path: String) -> bool:
	var data := NetCheckpoint.load_file(path)
	if data.is_empty():
		return false
	if int(data.get("version", 0)) != NetCheckpoint.VERSION:
		return false
	if str(data.get("state", "")) != "PLAYING":
		return false
	if server != null and server.room_id != "" and str(data.get("room_id", "")) != server.room_id:
		return false
	var arena_data = data.get("arena", {})
	if typeof(arena_data) != TYPE_DICTIONARY:
		return false
	var ok := restore_from_data(arena_data)
	if ok and server != null:
		server.state = GameServer.State.PLAYING
	return ok


func restore_from_data(arena_data: Dictionary) -> bool:
	if arena == null:
		return false
	if not NetCheckpoint.apply_arena(arena, arena_data):
		return false
	_finished = false
	arena.over = false
	_cmds.clear()
	_inv_sent.clear()
	_inv_started = false
	_inv_t = 0.0
	_ck_t = 0.0
	slot_net.clear()
	net_slot.clear()
	for slot in mini(GameServer.MAX_SLOTS, arena.heroes.size()):
		var h: Hero = arena.heroes[slot]
		slot_net[slot] = h.net_id
		net_slot[h.net_id] = slot
	print("ROOM restored tick=%d time=%.1f units=%d heroes=%d structures=%d" %
			[arena.net_tick, arena.time, arena.units.size(), arena.heroes.size(),
			arena.structures.size()])
	return true


## Every peer is gone after a process restart: bots keep the match running until RESUME.
## Iterate the slot map (not human_slots, which is empty on a fresh room) so a captured
## is_player=true hero actually becomes bot-driven.
func release_all_humans() -> void:
	for slot in slot_net.keys().duplicate():
		release_slot(int(slot))
		if arena == null:
			continue
		var h = arena.by_net_id.get(int(slot_net.get(slot, 0)))
		if h is Hero:
			var hero := h as Hero
			hero.input_move = Vector2.ZERO
			hero.has_move_point = false
			hero.attack_command = false
			hero.attack_target = null
	human_slots.clear()


func _physics_process(delta: float) -> void:
	if arena == null or _finished:
		return
	_drain_commands()
	# First tick is after MATCH_START, so the client already owns an Arena when INVENTORY lands.
	if not _inv_started:
		_inv_started = true
		for h in arena.heroes:
			_send_inventory(h, [])
		_sync_inventory()
	# Arena steps after this node (child order), so this snapshot is the previous tick's state.
	if arena.net_tick % SNAPSHOT_EVERY == 0:
		_send_snapshot()
	_inv_t += delta
	if _inv_t >= 0.5:
		_inv_t = 0.0
		_sync_inventory()
	if arena.over:
		_finish_match()
	_tick_checkpoint(delta)


# ---------------- input ----------------

func queue_command(slot: int, cmd: Dictionary) -> void:
	if _finished or arena == null or arena.over or not human_slots.has(slot):
		return
	if not NetCommands.validate(cmd):
		return
	if not _cmds.has(slot):
		_cmds[slot] = []
	var buf: Array = _cmds[slot]
	if buf.size() >= GameServer.MAX_CMD_BACKLOG:
		return
	buf.append(cmd)


func _drain_commands() -> void:
	for slot in _cmds.keys():
		var buf: Array = _cmds[slot]
		if buf.is_empty():
			continue
		var nid := int(slot_net.get(slot, 0))
		if nid <= 0:
			buf.clear()
			continue
		for i in mini(buf.size(), NetCommands.MAX_PER_TICK):
			arena.apply_command(nid, buf[i])
		buf.clear()


## A client left mid-match: hand its hero to the bot so the simulation keeps 5v5.
func release_slot(slot: int) -> void:
	human_slots.erase(slot)
	_cmds.erase(slot)
	var nid := int(slot_net.get(slot, 0))
	var h = arena.by_net_id.get(nid) if arena != null else null
	if h is Hero:
		(h as Hero).is_player = false
		(h as Hero).autopilot = false
		print("ROOM slot=%d hero=%d -> bot" % [slot, nid])


## A disconnected client came back within the grace window: restore human control exactly
## where the bot left the hero, with no stale movement / attack intent from the AI.
func resume_slot(slot: int) -> void:
	if _finished or arena == null or arena.over:
		return
	human_slots[slot] = true
	_cmds.erase(slot)
	var nid := int(slot_net.get(slot, 0))
	var h = arena.by_net_id.get(nid)
	if h is Hero:
		var hero := h as Hero
		hero.is_player = true
		hero.autopilot = false
		hero.input_move = Vector2.ZERO
		hero.has_move_point = false
		hero.attack_command = false
		hero.attack_target = null
		if hero.brain != null:
			hero.brain.think_t = 0.0
			hero.brain.retreating = false
			hero.brain.fight_target = null
			hero.brain.fight_lock_t = 0.0
			hero.brain.state = "lane"
		print("ROOM slot=%d hero=%d -> human (resume)" % [slot, nid])


## RESUME_OK follows the reconnect: send the reliable UI state the client missed.
func resend_inventory(slot: int) -> void:
	if server == null or arena == null:
		return
	var nid := int(slot_net.get(slot, 0))
	var h = arena.by_net_id.get(nid)
	if h is Hero:
		_send_inventory(h as Hero, _catalog_indices(h as Hero))


# ---------------- replication ----------------

func _send_snapshot() -> void:
	if server == null or arena == null:
		return
	var chunks := NetProtocol.encode_snapshot_chunks(arena.net_tick, arena.build_snapshot_records())
	last_snapshot_bytes = 0
	last_snapshot_chunks = chunks.size()
	snapshots_sent += 1
	snapshot_chunks += chunks.size()
	for bytes in chunks:
		last_snapshot_bytes += bytes.size()
		max_snapshot_bytes = maxi(max_snapshot_bytes, bytes.size())
		server.broadcast(bytes, UNRELIABLE)


## INVENTORY: compare every hero's items with the last broadcast list. Runs at 2 Hz.
func _sync_inventory() -> void:
	for h in arena.heroes:
		var indices := _catalog_indices(h)
		var prev = _inv_sent.get(h.net_id, null)
		if prev == null:
			# First appearance: the contract wants one explicit empty list.
			_send_inventory(h, [])
			prev = []
		if _same_indices(indices, prev):
			continue
		_send_inventory(h, indices)


func _catalog_indices(h: Hero) -> Array:
	var cat := arena.config.item_catalog
	if cat == null:
		return []
	var catalog := cat.all_items()
	var out: Array = []
	for it in h.items:
		if it == null:
			continue
		var idx := -1
		for i in catalog.size():
			var cand: ItemData = catalog[i]
			if cand == it or (cand != null and it != null and cand.id == it.id):
				idx = i
				break
		if idx < 0:
			push_warning("net: item '%s' missing from catalog for hero %d, skipped" %
					[String(it.id), h.net_id])
			continue
		out.append(idx)
	return out


func _send_inventory(h: Hero, indices: Array) -> void:
	if server == null:
		return
	var bytes := NetProtocol.encode_inventory(h.net_id, indices)
	inventory_sent += 1
	inventory_bytes += bytes.size()
	_inv_sent[h.net_id] = indices.duplicate()
	server.broadcast(bytes, RELIABLE)


static func _same_indices(a: Array, b: Array) -> bool:
	if a.size() != b.size():
		return false
	for i in a.size():
		if int(a[i]) != int(b[i]):
			return false
	return true


func _note_death(u: Unit, killer: Unit) -> void:
	if not (u is Hero) or _finished:
		return
	var killer_id := 0
	if killer is Hero and killer.team != u.team:
		killer_id = (killer as Hero).net_id
	kills_sent += 1
	if server != null:
		server.broadcast(NetProtocol.encode_kill(killer_id, u.net_id), RELIABLE)


func _finish_match() -> void:
	if _finished:
		return
	_finished = true
	NetCheckpoint.remove_file(checkpoint_path())
	if server != null:
		server.broadcast(NetProtocol.encode_match_over(arena.winner, arena.end_reason), RELIABLE)
	print("ROOM match over winner=%d reason=\"%s\" tick=%d snapshots=%d chunks=%d max_chunk=%dB kills=%d casts=%d shots=%d cast_fx=%d impacts=%d fx_bytes=%d inventory=%d inv_bytes=%d dbg=%s" %
			[arena.winner, arena.end_reason, arena.net_tick, snapshots_sent, snapshot_chunks,
			max_snapshot_bytes, kills_sent, casts_sent,
			shots_sent, cast_fx_sent, impacts_sent, fx_bytes, inventory_sent, inventory_bytes, str(arena.dbg)])
	finished.emit(arena.winner, arena.end_reason)


## FX events (SHOT / CAST_FX / IMPACT): pure presentation, so unreliable.
func _on_net_fx(event_type: int, data: Dictionary) -> void:
	if _finished or server == null:
		return
	var bytes := PackedByteArray()
	match event_type:
		NetProtocol.EVENT_SHOT:
			shots_sent += 1
			bytes = NetProtocol.encode_shot(int(data.get("src", 0)), int(data.get("target", 0)),
					int(data.get("style", 0)), int(data.get("dx", 0)), int(data.get("dy", 0)))
		NetProtocol.EVENT_CAST_FX:
			cast_fx_sent += 1
			bytes = NetProtocol.encode_cast_fx(int(data.get("net_id", 0)), int(data.get("slot", 0)),
					int(data.get("kind", 0)), int(data.get("x", 0)), int(data.get("y", 0)),
					int(data.get("dx", 0)), int(data.get("dy", 0)), int(data.get("radius", 0)),
					int(data.get("duration_ms", 0)), int(data.get("delay_ms", 0)))
		NetProtocol.EVENT_IMPACT:
			impacts_sent += 1
			bytes = NetProtocol.encode_impact(int(data.get("src", 0)), int(data.get("x", 0)),
					int(data.get("y", 0)), int(data.get("kind", 0)), int(data.get("radius", 0)))
	if bytes.is_empty():
		return
	fx_bytes += bytes.size()
	server.broadcast(bytes, UNRELIABLE)


## Counts hero skill activations for the end-of-match log (the CAST_FX stream now comes
## from Arena's FX nodes, not from this hook).
func _note_cast(h: Hero, _ab: AbilityData) -> void:
	if _finished or h == null:
		return
	casts_sent += 1
