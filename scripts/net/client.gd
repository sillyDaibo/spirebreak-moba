class_name NetClient
extends Node
## Client half of the network MVP: ENet connection, lobby handshake, command uplink and
## snapshot / event fan-out. See docs/net/NETWORK_PLAN.md sections 3-7.
##
## Transport is the same one workstream D validated in tools/load_test.gd: a private
## SceneMultiplayer + ENetMultiplayerPeer, polled from _process(), with raw packets through
## send_bytes() / peer_packet. SceneMultiplayer may prefix traffic with NETWORK_COMMAND_RAW
## (0x03); incoming packets are stripped before the first byte is interpreted.
##
## The node has to outlive scene changes, so callers add it under /root (see ensure()).
## It only forwards: it never simulates and never calls Arena._step().

signal connected
signal disconnected
signal lobby_updated(lobby: Dictionary)
signal match_started(data: Dictionary)
signal match_over(data: Dictionary)
signal snapshot(bytes: PackedByteArray)
signal cast_fx(data: Dictionary)
signal shot_fx(data: Dictionary)
signal impact_fx(data: Dictionary)
signal inventory_updated(net_id: int, indices: Array)
signal kill_event(killer: int, victim: int)
signal rejected(code: int)
signal logged(text: String)
## A RESUME succeeded (slot is restored, snapshots continue on the new peer).
signal resumed(slot: int)
## Reconnect gave up (code 1 unknown / 2 expired / 3 client timeout).
signal resume_failed(code: int)

const DEFAULT_HOST := "127.0.0.1"
const DEFAULT_PORT := 27015
const LOBBY_VERSION := 1

## Client -> server lobby opcodes (section 7.3).
const MSG_HELLO := 0x20
const MSG_PICK := 0x21
const MSG_READY := 0x22
const MSG_START := 0x23
const MSG_RESUME := 0x24
## Server -> client lobby opcodes.
const MSG_WELCOME := 0x30
const MSG_LOBBY := 0x31
const MSG_REJECT := 0x32
const MSG_RESUME_OK := 0x34
const MSG_RESUME_FAIL := 0x35

const RESUME_FAIL_UNKNOWN := 1
const RESUME_FAIL_EXPIRED := 2
const RESUME_FAIL_TIMEOUT := 3

const INPUT_HZ := 20.0
const NAME := "player"
## ENet retries a silent UDP connect indefinitely; fail it ourselves so the UI can retry.
const CONNECT_TIMEOUT_MS := 5000
## Mid-match reconnect: retry this often, and give up after this long (server grace is 30s).
const RECONNECT_RETRY_MS := 1000
const RECONNECT_GRACE_MS := 30000
## A connected resume link that never answers RESUME_OK/FAIL is dropped and retried.
const RESUME_REPLY_TIMEOUT_MS := 5000

## The match scene loads a fresh NetClient-dependent Arena; keeping one static handle makes
## the Hero guards (scripts/units/hero.gd) a one-line call without scene plumbing.
static var instance: NetClient = null

const NetSnapshotAssembler := preload("res://scripts/net/snapshot_assembler.gd")

var api: SceneMultiplayer = null
var peer: ENetMultiplayerPeer = null
var host := DEFAULT_HOST
var port := DEFAULT_PORT
var connecting := false
var online := false

## Lobby identity, filled by WELCOME.
var player_id := 0
var slot := -1
var is_host := false
## Directory room code ("" for a direct IP connection). Set by the room browser; the protocol
## is unchanged, so this is display-only metadata owned by the client UI.
var room_code := ""
## Opaque directory match ticket (party / solo quick match). When set, the next fresh
## connection sends JOIN before HELLO so the room reserves the assigned team half.
var join_ticket := ""
## Team the directory assigned (0/1, -1 = none). Display only; the room owns the slot.
var join_team := -1
## u32 session token from WELCOME; required to RESUME after a mid-match disconnect.
var resume_token := 0

## Mid-match reconnect loop. While true the Arena stays alive, input is suspended and the HUD
## draws a countdown; the client reconnects and sends RESUME on its own.
var reconnecting := false
var reconnect_retry_ms := RECONNECT_RETRY_MS
var reconnect_grace_ms := RECONNECT_GRACE_MS
## Last RESUME_FAIL code, for the lobby/title prompt (0 = none).
var resume_fail_code := 0
var _reconnect_until_ms := 0
var _next_retry_ms := 0
var _awaiting_resume := false
var _resume_sent_ms := 0
var _pending_reconnect := false
## RESUME_FAIL arrives inside api.poll(); teardown + scene change are deferred to _process().
var _pending_resume_fail := -1

## Last LOBBY broadcast: {"players": [...], "by_slot": {...}}.
var lobby := {}
## Last decoded snapshot tick (the server runs 60Hz, snapshots 20Hz).
var last_tick := 0
## Chunked-snapshot reassembly + drop accounting.
var snapshot_assembler: NetSnapshotAssembler = NetSnapshotAssembler.new()
## The match Arena once MatchLoader has created it.
var arena: Arena = null
var loader: NetMatchLoader = null

var _seq := 0
var _cmd_tick := 0
var _last_input_ms := 0
var _last_attack_sent := 0
var _move_target := Vector2.INF
var _was_moving := false
var _closing := false

## SceneMultiplayer.poll() dispatches signals synchronously. Tearing the peer down from one of
## those callbacks corrupts the API while poll() is still on the stack (signal 11), so every
## cleanup request is recorded and executed by _process() after poll() returns.
var _polling := false
var _pending_teardown := false
var _pending_reason := ""
var _pending_emit_disconnected := false
var _connect_started_ms := 0
## connect_to() called from a poll callback (e.g. Retry after REJECT) must wait for teardown.
var _pending_connect := false
var _pending_host := DEFAULT_HOST
var _pending_port := DEFAULT_PORT

## CLI / mock-server convenience: auto HELLO + PICK + READY (and START when host).
var auto_play := false
var auto_hero: StringName = &""
var _auto_start_sent := false
var _auto_start_at := 0

## --net-test=1 input driver: exercises MOVE / ATTACK / CAST / BUY over the real wire.
var test_mode := false
var _test_t := -1.0
var _test_phase := 0

## --fx-debug=1: print FX receipt counters every 5 seconds. Off by default (no output).
var fx_debug := false
var _fx_shots := 0
var _fx_casts := 0
var _fx_impacts := 0
var _fx_dbg_t := 0.0


func _ready() -> void:
	instance = self
	process_mode = Node.PROCESS_MODE_ALWAYS
	loader = NetMatchLoader.new()
	loader.client = self
	add_child(loader)
	var game := get_node_or_null("/root/Game")
	if game != null:
		var args: Dictionary = game.debug_args
		test_mode = args.has("net-test") or args.has("--net-test")
		fx_debug = _debug_flag(args, "fx-debug")


func _exit_tree() -> void:
	if instance == self:
		instance = null
	_closing = true
	if _polling:
		# Never release the peer while poll() is on the stack; the tree is going away anyway.
		_pending_teardown = true
		_pending_reason = "exit"
		_pending_emit_disconnected = false
		return
	_teardown()


## Returns the persistent client, creating it under `root` (usually get_tree().root).
static func ensure(root: Node) -> NetClient:
	if instance != null and is_instance_valid(instance):
		return instance
	var c := NetClient.new()
	c.name = "NetClient"
	root.add_child(c)
	return instance


# ---------------- connection ----------------

## Safe from any context, including SceneMultiplayer signal callbacks: when called during
## poll() the teardown is deferred until _process() regains control.
func connect_to(hostname := DEFAULT_HOST, port_number := DEFAULT_PORT) -> int:
	host = hostname
	port = port_number
	_pending_connect = true
	_pending_host = hostname
	_pending_port = port_number
	_closing = true
	reconnecting = false
	_pending_reconnect = false
	_awaiting_resume = false
	resume_fail_code = 0
	_request_teardown("reconnect", false)
	return OK


## Re-opens the transport with the current identity and sends RESUME(token). The Arena, slot
## and token are kept: this is the mid-match reconnect path, not a fresh join.
func connect_resume(token := -1) -> int:
	if token > 0:
		resume_token = token
	if resume_token == 0:
		return ERR_UNCONFIGURED
	if not reconnecting:
		reconnecting = true
		_reconnect_until_ms = Time.get_ticks_msec() + reconnect_grace_ms
	_closing = false
	_awaiting_resume = false
	online = false
	connecting = false
	_drop_transport()
	_next_retry_ms = Time.get_ticks_msec() + reconnect_retry_ms
	var err := _open_connection(host, port)
	if err != OK:
		_fail_resume(RESUME_FAIL_TIMEOUT, "connect failed")
	return err


func _open_connection(hostname: String, port_number: int) -> int:
	host = hostname
	port = port_number
	var next_api := MultiplayerAPI.create_default_interface() as SceneMultiplayer
	var next_peer := ENetMultiplayerPeer.new()
	var err := next_peer.create_client(host, port)
	if err != OK:
		logged.emit("net: create_client(%s:%d) failed: %s" % [host, port, error_string(err)])
		connecting = false
		online = false
		_closing = true
		disconnected.emit()
		return err
	api = next_api
	peer = next_peer
	api.multiplayer_peer = peer
	api.set_root_path(^"/root")
	api.connected_to_server.connect(_on_connected)
	api.connection_failed.connect(_on_connection_failed)
	api.server_disconnected.connect(_on_server_disconnected)
	api.peer_packet.connect(_on_peer_packet)
	connecting = true
	_closing = false
	_connect_started_ms = Time.get_ticks_msec()
	logged.emit("net: connecting to %s:%d" % [host, port])
	return OK


## Idempotent, re-entrant. During poll() it only records the request.
func disconnect_from() -> void:
	_closing = true
	clear_join_ticket()
	_request_teardown("disconnect", false)


## Leaves the current match but keeps the connection (post-match -> lobby).
func leave_match() -> void:
	arena = null
	_move_target = Vector2.INF
	_was_moving = false
	_auto_start_at = 0
	if loader != null and is_instance_valid(loader):
		loader.reset()


## Queue (or immediately run) the single teardown path. `emit_disconnected` is remembered so
## the signal fires after the peer is gone, never from inside poll().
func _request_teardown(reason: String, emit_disconnected: bool) -> void:
	_pending_teardown = true
	if _pending_reason == "":
		_pending_reason = reason
	_pending_emit_disconnected = _pending_emit_disconnected or emit_disconnected
	if not _polling:
		_flush_teardown()


func _flush_teardown() -> void:
	if not _pending_teardown:
		return
	var reason := _pending_reason
	var emit_disconnected := _pending_emit_disconnected
	var reconnect := _pending_connect
	var next_host := _pending_host
	var next_port := _pending_port
	_pending_teardown = false
	_pending_reason = ""
	_pending_emit_disconnected = false
	_pending_connect = false
	_teardown()
	if emit_disconnected:
		logged.emit("net: " + reason)
		disconnected.emit()
	if reconnect:
		_open_connection(next_host, next_port)


## The only place that releases api/peer. RefCounted handles the rest; never free().
func _teardown() -> void:
	_drop_transport()
	snapshot_assembler.reset()
	lobby = {}
	slot = -1
	is_host = false
	player_id = 0
	resume_token = 0
	reconnecting = false
	resume_fail_code = 0
	_awaiting_resume = false
	arena = null
	_auto_start_at = 0
	_pending_emit_disconnected = false
	if loader != null and is_instance_valid(loader):
		loader.reset()


## Releases the transport but keeps the match identity (slot / token / Arena) for RESUME.
func _drop_transport() -> void:
	var old_api := api
	var old_peer := peer
	api = null
	peer = null
	if old_api != null:
		old_api.multiplayer_peer = null
	if old_peer != null:
		old_peer.close()
	connecting = false
	online = false


func _process(delta: float) -> void:
	snapshot_assembler.expire(Time.get_ticks_msec())
	if fx_debug:
		_fx_dbg_t += delta
		if _fx_dbg_t >= 5.0:
			_fx_dbg_t = 0.0
			_print_fx_debug()
	if test_mode and arena != null and not reconnecting:
		_run_test_input(delta)
	if reconnecting:
		if _process_reconnect_state():
			return
	if api == null:
		_flush_teardown()
		return
	_polling = true
	api.poll()
	_polling = false
	# Anything a signal handler asked for (disconnect, reconnect, failure) runs here, with the
	# poll() stack frame gone.
	if _pending_resume_fail >= 0:
		var fail_code := _pending_resume_fail
		_pending_resume_fail = -1
		_fail_resume(fail_code, "server code=%d" % fail_code)
		return
	if _pending_reconnect:
		_pending_reconnect = false
		if reconnecting:
			_retry_transport()
		else:
			_begin_reconnect()
		return
	if _pending_teardown:
		_flush_teardown()
		return
	if peer == null:
		return
	if connecting and not online \
			and Time.get_ticks_msec() - _connect_started_ms > CONNECT_TIMEOUT_MS:
		_on_connection_failed()
		if api == null:
			return
	if online and peer.get_connection_status() == MultiplayerPeer.CONNECTION_DISCONNECTED \
			and not _closing:
		_on_server_disconnected()
		if api == null or _pending_reconnect:
			return
	if _auto_start_at > 0 and Time.get_ticks_msec() >= _auto_start_at:
		_auto_start_at = 0
		_auto_start_sent = true
		send_start()
	if online and not reconnecting and arena != null and is_instance_valid(arena):
		_send_input()


func _on_connected() -> void:
	connecting = false
	online = true
	_closing = false
	if reconnecting:
		logged.emit("net: reconnect link up, sending RESUME")
		_send_resume()
		_awaiting_resume = true
		_resume_sent_ms = Time.get_ticks_msec()
		return
	logged.emit("net: connected to %s:%d" % [host, port])
	# JOIN must reach the room before HELLO; both are reliable, so order is preserved. The
	# lobby scene sends HELLO after `connected`, which keeps the old flow unchanged.
	if join_ticket != "":
		send_join(join_ticket)
	connected.emit()
	if auto_play:
		send_hello(NAME)
		send_pick(roster_index_for(auto_hero))
		send_ready(true)


func _on_connection_failed() -> void:
	if _closing:
		return
	if reconnecting:
		_pending_reconnect = true
		return
	_request_teardown("connection failed", true)


func _on_server_disconnected() -> void:
	if _closing:
		return
	if reconnecting:
		# The freshly opened resume link dropped too: retry until the grace deadline.
		_pending_reconnect = true
		return
	var was := online
	if arena != null and is_instance_valid(arena) and not arena.over and resume_token != 0:
		_pending_reconnect = true
		_closing = true
		logged.emit("net: connection lost, reconnecting")
		return
	_request_teardown("server disconnected", was)


# ---------------- mid-match reconnect ----------------

## Called after poll() returns, so the old peer is safe to release.
func _begin_reconnect() -> void:
	_closing = false
	if resume_token == 0 or arena == null or not is_instance_valid(arena) or arena.over:
		_request_teardown("server disconnected", true)
		return
	_drop_transport()
	reconnecting = true
	_awaiting_resume = false
	resume_fail_code = 0
	snapshot_assembler.reset()
	_reconnect_until_ms = Time.get_ticks_msec() + reconnect_grace_ms
	_next_retry_ms = Time.get_ticks_msec() + reconnect_retry_ms
	logged.emit("net: reconnecting (%ds grace)" % int(reconnect_grace_ms / 1000))


func _retry_transport() -> void:
	if not reconnecting:
		return
	_drop_transport()
	_awaiting_resume = false
	_closing = false
	_next_retry_ms = Time.get_ticks_msec() + reconnect_retry_ms


## Returns true when the caller should stop _process() for this frame.
func _process_reconnect_state() -> bool:
	var now := Time.get_ticks_msec()
	if resume_token == 0 or arena == null or not is_instance_valid(arena) or arena.over:
		_fail_resume(RESUME_FAIL_EXPIRED, "match ended")
		return true
	if now >= _reconnect_until_ms:
		_fail_resume(RESUME_FAIL_TIMEOUT, "timed out")
		return true
	if api == null:
		if now >= _next_retry_ms:
			_open_resume_link()
		return true
	if _awaiting_resume and now - _resume_sent_ms > RESUME_REPLY_TIMEOUT_MS:
		_retry_transport()
		return true
	return false


func _open_resume_link() -> void:
	_next_retry_ms = Time.get_ticks_msec() + reconnect_retry_ms
	var err := _open_connection(host, port)
	if err != OK:
		_retry_transport()


func _send_resume() -> void:
	if resume_token == 0:
		return
	_send(NetProtocol.encode_resume(resume_token), true)


func _apply_resume_ok(packet: PackedByteArray, off: int) -> void:
	var ok = NetProtocol.decode_resume_ok(packet, off)
	if ok == null:
		return
	slot = int(ok["slot"])
	resume_token = int(ok["token"])
	is_host = slot == 0
	player_id = slot
	reconnecting = false
	_awaiting_resume = false
	online = true
	resume_fail_code = 0
	_seq = 0
	_cmd_tick = 0
	_last_attack_sent = 0
	_last_input_ms = 0
	_move_target = Vector2.INF
	_was_moving = false
	snapshot_assembler.reset()
	if arena != null and is_instance_valid(arena):
		arena.reset_local_prediction()
	logged.emit("net: resumed slot=%d" % slot)
	resumed.emit(slot)


func _apply_resume_fail(packet: PackedByteArray, off: int) -> void:
	var fail = NetProtocol.decode_resume_fail(packet, off)
	if fail == null:
		return
	_pending_resume_fail = int(fail["code"])


func _fail_resume(code: int, reason: String) -> void:
	reconnecting = false
	_awaiting_resume = false
	_teardown()
	resume_fail_code = code
	logged.emit("net: reconnect failed (%s)" % reason)
	resume_failed.emit(code)


## Seconds left before the client gives up; the HUD countdown reads this.
func reconnect_seconds_left() -> int:
	if not reconnecting:
		return 0
	return clampi(int(ceil(float(_reconnect_until_ms - Time.get_ticks_msec()) / 1000.0)), 0,
			int(reconnect_grace_ms / 1000))


# ---------------- lobby uplink ----------------

## Opaque directory match ticket; the room validates it and reserves the team half.
func send_join(ticket: String) -> int:
	if ticket == "":
		return ERR_INVALID_PARAMETER
	return _send(NetProtocol.encode_join(ticket), true)


func clear_join_ticket() -> void:
	join_ticket = ""
	join_team = -1


func send_hello(name := NAME) -> int:
	var raw := name.to_utf8_buffer()
	var n := mini(raw.size(), 255)
	var b := PackedByteArray()
	b.resize(2 + 1 + n)
	b.encode_u8(0, MSG_HELLO)
	b.encode_u8(1, LOBBY_VERSION)
	b.encode_u8(2, n)
	for i in n:
		b.encode_u8(3 + i, raw[i])
	return _send(b, true)


func send_pick(roster_index: int) -> int:
	var hero_index := roster_index
	if hero_index < 0 and auto_hero != &"":
		hero_index = roster_index_for(auto_hero)
	if hero_index < 0:
		hero_index = 255
	var b := PackedByteArray()
	b.resize(3)
	b.encode_u8(0, MSG_PICK)
	b.encode_u8(1, LOBBY_VERSION)
	b.encode_u8(2, hero_index)
	return _send(b, true)


func send_ready(ready: bool) -> int:
	var b := PackedByteArray()
	b.resize(3)
	b.encode_u8(0, MSG_READY)
	b.encode_u8(1, LOBBY_VERSION)
	b.encode_u8(2, 1 if ready else 0)
	return _send(b, true)


func send_start() -> int:
	var b := PackedByteArray()
	b.resize(2)
	b.encode_u8(0, MSG_START)
	b.encode_u8(1, LOBBY_VERSION)
	return _send(b, true)


# ---------------- lobby receive ----------------

func _on_peer_packet(_peer_id: int, packet: PackedByteArray) -> void:
	var off := 0
	# SceneMultiplayer wraps raw payloads in NETWORK_COMMAND_RAW when it is the sender.
	if packet.size() >= 2 and packet[0] == 0x03:
		off = 1
	if packet.size() <= off:
		return
	var type := packet.decode_u8(off)
	match type:
		NetProtocol.SNAPSHOT_MAGIC:
			_receive_snapshot(packet.slice(off))
		NetProtocol.EVENT_MATCH_START:
			var ms = NetProtocol.decode_match_start(packet.slice(off))
			if ms != null:
				_auto_start_at = 0
				match_started.emit(ms)
		NetProtocol.EVENT_MATCH_OVER:
			var mo = NetProtocol.decode_match_over(packet.slice(off))
			if mo != null:
				match_over.emit(mo)
		NetProtocol.EVENT_CAST_FX:
			var cf = NetProtocol.decode_cast_fx(packet.slice(off))
			if cf != null:
				if fx_debug:
					_fx_casts += 1
				cast_fx.emit(cf)
		NetProtocol.EVENT_SHOT:
			var sf = NetProtocol.decode_shot(packet.slice(off))
			if sf != null:
				if fx_debug:
					_fx_shots += 1
				shot_fx.emit(sf)
		NetProtocol.EVENT_IMPACT:
			var imf = NetProtocol.decode_impact(packet.slice(off))
			if imf != null:
				if fx_debug:
					_fx_impacts += 1
				impact_fx.emit(imf)
		NetProtocol.EVENT_INVENTORY:
			var inv = NetProtocol.decode_inventory(packet.slice(off))
			if inv != null:
				inventory_updated.emit(int(inv["net_id"]), inv["indices"])
		NetProtocol.EVENT_KILL:
			var ke = NetProtocol.decode_kill(packet.slice(off))
			if ke != null:
				kill_event.emit(int(ke["killer"]), int(ke["victim"]))
		MSG_WELCOME:
			_decode_welcome(packet, off)
		MSG_LOBBY:
			_decode_lobby(packet, off)
		MSG_REJECT:
			_decode_reject(packet, off)
		MSG_RESUME_OK:
			_apply_resume_ok(packet, off)
		MSG_RESUME_FAIL:
			_apply_resume_fail(packet, off)


## Feeds one snapshot datagram; emits the consolidated packet once all chunks of a tick land.
func _receive_snapshot(bytes: PackedByteArray) -> void:
	var packet: PackedByteArray = snapshot_assembler.push(bytes, Time.get_ticks_msec())
	if not packet.is_empty():
		snapshot.emit(packet)


func snapshots_dropped() -> int:
	return snapshot_assembler.drops


func snapshots_completed() -> int:
	return snapshot_assembler.frames


func _decode_welcome(packet: PackedByteArray, off: int) -> void:
	var info = NetProtocol.decode_welcome(packet, off)
	if info == null:
		return
	player_id = int(info["player_id"])
	slot = int(info["slot"])
	is_host = bool(info["is_host"])
	resume_token = int(info["token"])
	# The room accepted the ticket and assigned a slot; a later manual connect must not
	# replay a stale team reservation.
	clear_join_ticket()
	logged.emit("net: welcome player=%d slot=%d host=%s" % [player_id, slot, str(is_host)])


func _decode_lobby(packet: PackedByteArray, off: int) -> void:
	if packet.size() < off + 3 or packet.decode_u8(off + 1) != LOBBY_VERSION:
		return
	var count := packet.decode_u8(off + 2)
	var pos := off + 3
	var players: Array = []
	var by_slot := {}
	for i in count:
		if pos + 6 > packet.size():
			return
		var e := {
			"slot": packet.decode_u8(pos),
			"team": packet.decode_u8(pos + 1),
			"ready": packet.decode_u8(pos + 2) != 0,
			"pick": packet.decode_u8(pos + 3),
			"bot": packet.decode_u8(pos + 4) != 0,
		}
		var n := packet.decode_u8(pos + 5)
		pos += 6
		if pos + n > packet.size():
			return
		e["name"] = packet.slice(pos, pos + n).get_string_from_utf8()
		pos += n
		players.append(e)
		by_slot[int(e["slot"])] = e
	lobby = {"players": players, "by_slot": by_slot}
	lobby_updated.emit(lobby)
	if auto_play and is_host and not _auto_start_sent:
		_auto_start_at = Time.get_ticks_msec() + 300


func _decode_reject(packet: PackedByteArray, off: int) -> void:
	if packet.size() < off + 3:
		return
	var code := packet.decode_u8(off + 2)
	if code == NetProtocol.REJECT_BAD_TICKET:
		clear_join_ticket()
	logged.emit("net: rejected code=%d" % code)
	rejected.emit(code)


## The roster index this client picked, as reported by the last LOBBY broadcast.
func my_pick() -> int:
	var me: Dictionary = lobby.get("by_slot", {}).get(slot, {})
	if me.is_empty():
		if slot >= 0 and not lobby.get("players", []).is_empty():
			for e in lobby["players"]:
				if int(e["slot"]) == slot:
					me = e
					break
	return int(me.get("pick", -1))


## Lobby entry for a slot, or {}.
func player_at(slot_index: int) -> Dictionary:
	return lobby.get("by_slot", {}).get(slot_index, {})


func my_team() -> int:
	return 0 if slot < 5 else 1


# ---------------- game commands ----------------

func _send_command(cmd: Dictionary) -> int:
	if reconnecting:
		return ERR_UNCONFIGURED
	cmd["seq"] = _seq
	cmd["tick"] = _cmd_tick
	_seq = (_seq + 1) & 0xFF
	var packet := NetProtocol.encode_command(cmd)
	if packet.is_empty():
		return ERR_INVALID_PARAMETER
	return _send(packet, false)


func send_move(dir: Vector2) -> int:
	var q := NetCommands.quantize_move(dir)
	return _send_command({"type": NetCommands.MOVE, "dx": q.x, "dy": q.y})


func send_attack(target_net_id: int) -> int:
	return _send_command({"type": NetCommands.ATTACK, "target_net_id": target_net_id})


func send_stop() -> int:
	return _send_command({"type": NetCommands.STOP})


func send_cast(slot_index: int, aim := {}) -> int:
	var a := _encode_aim(aim)
	return _send_command({"type": NetCommands.CAST, "slot": slot_index,
			"aim": a["aim"], "x": a["x"], "y": a["y"], "target": a["target"]})


func send_item(aim := {}) -> int:
	var a := _encode_aim(aim)
	return _send_command({"type": NetCommands.ITEM,
			"aim": a["aim"], "x": a["x"], "y": a["y"], "target": a["target"]})


func send_recall() -> int:
	return _send_command({"type": NetCommands.RECALL})


func send_heal() -> int:
	return _send_command({"type": NetCommands.HEAL})


func send_buy(catalog_index: int) -> int:
	return _send_command({"type": NetCommands.BUY, "catalog_index": catalog_index})


## Index of `item` in the catalog's basic + upgraded list, or -1.
func catalog_index_of(item: ItemData) -> int:
	var cfg := _config()
	if cfg == null or cfg.item_catalog == null or item == null:
		return -1
	var items := cfg.item_catalog.all_items()
	for i in items.size():
		var it: ItemData = items[i]
		if it == item or (it != null and it.id == item.id):
			return i
	return -1


func send_buy_item(item: ItemData) -> bool:
	var idx := catalog_index_of(item)
	if idx < 0:
		return false
	return send_buy(idx) == OK


func send_skill_up(slot_index: int) -> int:
	return _send_command({"type": NetCommands.SKILL_UP, "slot": slot_index})


## HUD aim ({"point"} / {"dir", "mag"} / {"target"}) -> protocol aim fields.
func _encode_aim(aim: Dictionary) -> Dictionary:
	var out := {"aim": NetCommands.AIM_NONE, "x": 0, "y": 0, "target": 0}
	if aim.has("target"):
		var target = aim["target"]
		if target is Unit and is_instance_valid(target) and int(target.net_id) > 0:
			out["aim"] = NetCommands.AIM_TARGET
			out["target"] = int(target.net_id)
			return out
	if aim.has("point"):
		var p := NetCommands.quantize_pos(aim["point"] as Vector2)
		out["aim"] = NetCommands.AIM_POINT
		out["x"] = p.x
		out["y"] = p.y
		return out
	if aim.has("dir"):
		var d := NetCommands.quantize_dir(aim["dir"] as Vector2)
		if d != Vector2i.ZERO:
			out["aim"] = NetCommands.AIM_DIR
			out["x"] = d.x
			out["y"] = d.y
	return out


## Click-to-move target recorded by Hero.command_move() in CLIENT mode.
func set_move_target(point: Vector2) -> void:
	_move_target = point


func clear_move_target() -> void:
	_move_target = Vector2.INF


## A new attack click must reach the server even when the target net_id is unchanged.
func note_attack_intent() -> void:
	_last_attack_sent = 0


## Current movement direction from keyboard / touch joystick / click-to-move. Shared by the
## uplink and the client-side prediction so both integrate exactly the same input.
func local_move_dir() -> Vector2:
	var dir := Input.get_vector("move_left", "move_right", "move_up", "move_down")
	if dir.length_squared() < 0.01 and arena != null:
		dir = arena.joy_vector
	if dir.length_squared() < 0.01 and _move_target != Vector2.INF and arena != null \
			and arena.player != null:
		var to := _move_target - arena.player.position
		if to.length() > 80.0:
			dir = to.normalized()
		else:
			_move_target = Vector2.INF
	return dir


# ---------------- per-frame input uplink ----------------

func _send_input() -> void:
	if get_tree() != null and get_tree().paused:
		return
	var now := Time.get_ticks_msec()
	if now - _last_input_ms < int(1000.0 / INPUT_HZ):
		return
	_last_input_ms = now
	if arena == null or not is_instance_valid(arena) or arena.player == null:
		if arena != null and not is_instance_valid(arena):
			arena = null
		return
	_cmd_tick = last_tick

	var p := arena.player
	if not p.alive:
		_was_moving = false
		return

	var dir := local_move_dir()
	if dir.length_squared() > 0.0001:
		send_move(dir)
		_was_moving = true
	elif _was_moving:
		send_stop()
		_was_moving = false

	# ATTACK is a one-shot intent: send it when the target changes (or after it clears).
	var target := p.attack_target
	if target != null and is_instance_valid(target) and int(target.net_id) > 0:
		if int(target.net_id) != _last_attack_sent:
			send_attack(int(target.net_id))
			_last_attack_sent = int(target.net_id)
	else:
		_last_attack_sent = 0


# ---------------- helpers ----------------

## One-line FX receipt counters for remote visibility checks (--fx-debug=1).
func _print_fx_debug() -> void:
	var live := 0
	if arena != null and is_instance_valid(arena):
		live = arena.fx_nodes.size()
	print("FXDBG shots=%d casts=%d impacts=%d live_fx=%d" % [_fx_shots, _fx_casts, _fx_impacts, live])


## Command-line flag, accepting both `fx-debug` and `--fx-debug` spellings.
static func _debug_flag(args: Dictionary, key: String) -> bool:
	for k in [key, "--" + key]:
		if args.has(k):
			var v := str(args[k]).to_lower()
			return not (v == "0" or v == "false" or v == "off")
	return false


func _send(packet: PackedByteArray, reliable: bool) -> int:
	if api == null or peer == null or peer.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED:
		return ERR_UNCONFIGURED
	var mode := MultiplayerPeer.TRANSFER_MODE_RELIABLE if reliable else MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
	return api.send_bytes(packet, 1, mode)


func roster_index_for(hero_id: StringName) -> int:
	var cfg := _config()
	if cfg == null:
		return -1
	for i in cfg.roster.size():
		var d: HeroData = cfg.roster[i]
		if d != null and d.id == hero_id:
			return i
	return -1


func _config() -> MatchConfig:
	return load("res://data/match_config.tres") as MatchConfig


## --net-test=1: drive the same Hero entry points a player would, so the mock server sees
## real MOVE / ATTACK / CAST / BUY payloads. Test-only; never enabled by normal play.
func _run_test_input(delta: float) -> void:
	if arena == null or arena.player == null:
		return
	_test_t += delta
	var p := arena.player
	if _test_t >= 0.8 and _test_phase == 0:
		_test_phase = 1
		p.command_move(p.position + Vector2(300, 0))
	elif _test_t >= 1.4 and _test_phase == 1:
		_test_phase = 2
		var enemy: Unit = null
		for id in arena.by_net_id:
			var u: Unit = arena.by_net_id[id]
			if u is Hero and u.team != p.team:
				enemy = u
				break
		if enemy != null:
			p.command_attack(enemy)
	elif _test_t >= 2.0 and _test_phase == 2:
		_test_phase = 3
		p.cast(0)
	elif _test_t >= 2.6 and _test_phase == 3:
		_test_phase = 4
		var cfg := _config()
		if cfg != null and cfg.item_catalog != null and not cfg.item_catalog.basic.is_empty():
			send_buy_item(cfg.item_catalog.basic[0])
	elif _test_t >= 3.2 and _test_phase == 4:
		_test_phase = 5
		p.start_recall()
	elif _test_t >= 3.8 and _test_phase == 5:
		_test_phase = 6
		p.cast_heal()


# ---------------- CLI convenience ----------------

## Used by the title screen's --connect quick path.
func auto_join(hero_id: StringName) -> void:
	auto_play = true
	auto_hero = hero_id
