class_name GameServer
extends Node
## Authoritative 5v5 game server: ENet transport, lobby state machine and room lifecycle.
##
## Wire format lives in scripts/net/protocol.gd / commands.gd (workstream A). This node owns
## exactly one SceneMultiplayer + ENetMultiplayerPeer, allocates lobby slots first-come-first-
## served, and hands the match itself to NetRoom.
##
## Run it through tools/serve.gd:
##     godot --headless --path . -s tools/serve.gd -- port=27015

signal match_started
signal match_finished(winner: int, reason: String)

const MAX_SLOTS := 10
const TEAM_SIZE := 5
const POST_MATCH_DELAY := 5.0
const MAX_NAME_LEN := 24
const MAX_CMD_BACKLOG := 16

const MSG_HELLO := 0x20
const MSG_PICK := 0x21
const MSG_READY := 0x22
const MSG_START := 0x23
const MSG_RESUME := 0x24
const MSG_JOIN := 0x25

const MSG_WELCOME := 0x30
const MSG_LOBBY := 0x31
const MSG_REJECT := 0x32
const MSG_RESUME_OK := 0x34
const MSG_RESUME_FAIL := 0x35

const REJECT_FULL := 1
const REJECT_VERSION := 2
const REJECT_NOT_HOST := 3
const REJECT_RUNNING := 4
const REJECT_BAD_TICKET := 5

const RESUME_FAIL_UNKNOWN := 1
const RESUME_FAIL_EXPIRED := 2

## How long a peer that connected during PLAYING may take to send RESUME before it is
## treated as an ordinary (rejected) newcomer.
const RESUME_WAIT_MS := 1000

const RAW_PREFIX := 0x03

enum State { LOBBY, PLAYING, POST_MATCH }

## UDP port to listen on; set before add_child().
var port := 27015
## Shown in logs only.
var server_name := "Spirebreak"
## Debug fast-forward passed to the Arena (1 = real time).
var sim_substeps := 1
## Seconds a disconnected player may RESUME its slot during PLAYING (0 = no reconnect).
var reconnect_grace := 30.0
## Quick-match rooms: start when this many humans joined, or after autostart_wait seconds.
## 0 disables auto-start (manual host START / all-ready keeps working).
var expected_players := 0
var autostart_wait := 10.0
## Shared directory secret + this room's id, used to validate JOIN tickets. Empty secret
## disables JOIN (direct-IP / standalone rooms keep working).
var secret := ""
var room_id := ""
## Test-only artificial link latency in ms (default 0). Incoming peer packets and outgoing
## sends are both held this long, which makes the server look like a real remote host.
var latency_ms := 0
var _in_delay: Array = []
var _out_delay: Array = []

var state := State.LOBBY
## One entry per slot: peer (0 = empty/bot), name, pick (-1/255 = auto), ready, token and
## the disconnect timestamp used by the reconnect grace window.
var slots: Array = []
## peer_id -> slot. Only connected, accepted peers.
var peers := {}
## Connected during PLAYING but not yet bound to a slot (waiting for RESUME).
var _resume_peers := {}
## peer_id -> unix ms after which the waiting peer is rejected as a normal newcomer.
var _resume_wait_at := {}
## u32 session token -> slot. Allocated on HELLO and valid for the connection lifetime.
var tokens := {}
## Tokens whose grace window ended (or whose match finished) so a late RESUME gets "expired"
## instead of "unknown".
var expired_tokens := {}
var room: NetRoom = null
## Match checkpoints: empty dir = disabled (default). Enabled only by an explicit serve option.
var checkpoint_dir := ""
var checkpoint_interval := 2.0
## "auto" restores <checkpoint_dir>/<room_id>.json on startup; "0" always starts in the lobby.
var restore := "auto"

## Reconnect telemetry (also asserted by tools/test_reconnect_match.gd).
var resume_ok := 0
var resume_fail := 0
var grace_expired := 0
## Human-readable milestones: "resume slot=3 peer=..." / "grace expired slot=3".
var resume_events: Array[String] = []

var config: MatchConfig
var roster: Array = []

var api: SceneMultiplayer
var peer: ENetMultiplayerPeer

var bytes_sent := 0
var packets_sent := 0
var send_errors := 0
var clients_ever := 0
var matches_played := 0
var last_match_summary := ""
## Result of the most recent finished match, read by tools/serve.gd before the report.
var last_result_players: Array = []
var last_match_duration_s := 0

var _post_timer := 0.0
var _match_start_ms := 0
## Unix ms when the first human joined the current lobby (0 = empty); used by auto-start.
var _first_human_ms := 0
## peer_id -> unix ms at which a rejected peer is disconnected (lets the REJECT flush first).
var _kick_at := {}
## Peers accepted during POST_MATCH whose WELCOME/LOBBY is deferred until the next lobby.
var _pending_welcome := {}
## Peers that already received WELCOME in this connection (avoids a duplicate on late HELLO).
var _welcomed := {}
## JOIN bookkeeping: peer_id -> validated team / client id, and the last moment a peer may
## wait for a free slot in its reserved half before it is rejected as FULL.
var _join_team := {}
var _join_key := {}
var _join_deadline := {}
var _hello_seen := {}
var tickets_ok := 0
var tickets_bad := 0

## How long a validated JOIN may wait for its team half to free a slot.
const JOIN_WAIT_MS := 5000


func _ready() -> void:
	config = load("res://data/match_config.tres")
	roster = config.roster if config != null else []
	for i in MAX_SLOTS:
		slots.append({"peer": 0, "name": "", "pick": 255, "ready": false,
				"token": 0, "disconnected_at": 0, "key": ""})
	_setup_transport()
	if checkpoint_dir != "":
		_maybe_restore_checkpoint()


func _setup_transport() -> void:
	var p := ENetMultiplayerPeer.new()
	var err := p.create_server(port, MAX_SLOTS)
	if err != OK:
		push_error("GameServer: create_server(%d) failed: %s" % [port, error_string(err)])
		return
	peer = p
	api = MultiplayerAPI.create_default_interface() as SceneMultiplayer
	if api == null:
		push_error("GameServer: no SceneMultiplayer available")
		return
	api.set_root_path(get_path())
	api.multiplayer_peer = peer
	api.peer_connected.connect(_on_peer_connected)
	api.peer_disconnected.connect(_on_peer_disconnected)
	api.peer_packet.connect(_on_peer_packet)
	print("SERVER listening name=\"%s\" port=%d max_clients=%d roster=%d" %
			[server_name, port, MAX_SLOTS, roster.size()])


func _process(delta: float) -> void:
	if api != null:
		api.poll()
	if latency_ms > 0:
		_flush_delayed()
	if not _kick_at.is_empty():
		var now := Time.get_ticks_msec()
		for id in _kick_at.keys():
			if now >= int(_kick_at[id]):
				_kick_at.erase(id)
				_kick(int(id))
	if not _resume_wait_at.is_empty():
		var now2 := Time.get_ticks_msec()
		for id in _resume_wait_at.keys():
			if now2 >= int(_resume_wait_at[id]):
				_resume_wait_at.erase(id)
				_reject_resume_wait(int(id))
	if not _join_deadline.is_empty():
		_retry_join_waits()
	_check_grace()
	if state == State.LOBBY:
		_check_expected_start()
	if state == State.POST_MATCH:
		_post_timer -= delta
		if _post_timer <= 0.0:
			_return_to_lobby()


func shutdown() -> void:
	_in_delay.clear()
	_out_delay.clear()
	if room != null:
		room.queue_free()
		room = null
	if peer != null:
		peer.close()
		peer = null
	api = null


# ---------------- match checkpoints / process-restart recovery ----------------

func checkpoint_path() -> String:
	return NetCheckpoint.room_path(checkpoint_dir, room_id)


## Runs at the end of _ready(), before any peer can connect, so a resuming client never
## races the restore and falls into the lobby path.
func _maybe_restore_checkpoint() -> void:
	if checkpoint_dir == "" or str(restore) == "0":
		return
	var path := checkpoint_path()
	if path == "" or not FileAccess.file_exists(path):
		return
	restore_from_checkpoint(path)


## Loads the saved match and jumps straight to PLAYING. A corrupt/incompatible file is an
## error log + lobby fallback, never a crash.
func restore_from_checkpoint(path: String) -> bool:
	if state != State.LOBBY or room != null:
		return false
	var data := NetCheckpoint.load_file(path)
	if data.is_empty():
		_restore_failed(path, "unreadable or malformed JSON")
		return false
	if int(data.get("version", 0)) != NetCheckpoint.VERSION:
		_restore_failed(path, "version %s != %d" % [str(data.get("version", "?")), NetCheckpoint.VERSION])
		return false
	if str(data.get("state", "")) != "PLAYING":
		_restore_failed(path, "state %s is not PLAYING" % str(data.get("state", "?")))
		return false
	if room_id != "" and str(data.get("room_id", "")) != room_id:
		_restore_failed(path, "room_id %s != %s" % [str(data.get("room_id", "?")), room_id])
		return false
	if not NetCheckpoint.apply_room(self, data):
		_restore_failed(path, "state could not be applied")
		return false
	print("SERVER checkpoint restored room=%s tick=%d slots=%d tokens=%d file=%s" %
			[room_id, room.arena.net_tick, _human_count(), tokens.size(), path])
	return true


func _restore_failed(path: String, reason: String) -> void:
	var msg := "SERVER checkpoint restore failed reason=\"%s\" file=%s" % [reason, path]
	push_error(msg)
	print(msg)
	NetCheckpoint.remove_file(path)
	if room != null:
		room.queue_free()
		room = null
	state = State.LOBBY
	peers.clear()
	tokens.clear()
	expired_tokens.clear()
	_resume_peers.clear()
	_resume_wait_at.clear()
	_pending_welcome.clear()
	_welcomed.clear()
	for i in MAX_SLOTS:
		slots[i] = {"peer": 0, "name": "", "pick": 255, "ready": false,
				"token": 0, "disconnected_at": 0, "key": ""}


# ---------------- connection / slot management ----------------

func _on_peer_connected(id: int) -> void:
	if state == State.PLAYING:
		# A peer connecting mid-match is either a resuming player (RESUME arrives immediately)
		# or an ordinary newcomer that must still get REJECT 4. Wait briefly for RESUME.
		_resume_peers[id] = true
		_resume_wait_at[id] = Time.get_ticks_msec() + RESUME_WAIT_MS
		print("SERVER resume-wait peer=%d state=PLAYING" % id)
		return
	var slot := _free_slot()
	if slot < 0:
		_send_raw(id, _reject_packet(REJECT_FULL), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
		_kick_deferred(id)
		return
	_claim_slot(slot, id)
	if state == State.POST_MATCH:
		_pending_welcome[id] = true
		print("SERVER join peer=%d slot=%d (%d online) deferred until lobby" % [id, slot, peers.size()])
		return
	print("SERVER join peer=%d slot=%d (%d online)" % [id, slot, peers.size()])
	_broadcast_lobby()


func _claim_slot(slot: int, id: int) -> void:
	slots[slot]["peer"] = id
	slots[slot]["name"] = "Player %d" % (slot + 1)
	slots[slot]["pick"] = 255
	slots[slot]["ready"] = false
	slots[slot]["token"] = 0
	slots[slot]["disconnected_at"] = 0
	slots[slot]["key"] = ""
	peers[id] = slot
	clients_ever += 1
	if state == State.LOBBY and _first_human_ms == 0:
		_first_human_ms = Time.get_ticks_msec()


func _on_peer_disconnected(id: int) -> void:
	_kick_at.erase(id)
	_pending_welcome.erase(id)
	_welcomed.erase(id)
	_join_team.erase(id)
	_join_deadline.erase(id)
	_hello_seen.erase(id)
	if _resume_peers.has(id):
		_resume_peers.erase(id)
		_resume_wait_at.erase(id)
		print("SERVER resume-wait peer=%d left" % id)
		return
	if not peers.has(id):
		return
	var slot := int(peers[id])
	peers.erase(id)
	print("SERVER leave peer=%d slot=%d (%d online) state=%s" % [id, slot, peers.size(), state_name()])
	if state == State.PLAYING:
		# Keep the slot + token for the grace window; a bot drives the hero meanwhile.
		slots[slot]["peer"] = 0
		slots[slot]["ready"] = false
		slots[slot]["disconnected_at"] = Time.get_ticks_msec()
		if room != null:
			room.release_slot(slot)
		if reconnect_grace <= 0.0:
			_expire_slot(slot)
	else:
		# Lobby or post-match: the slot is free for the next connection immediately.
		_clear_slot(slot)
		if state == State.LOBBY:
			if _human_count() == 0:
				_first_human_ms = 0
			_broadcast_lobby()


func _kick_deferred(id: int) -> void:
	_kick_at[id] = Time.get_ticks_msec() + 500


func _kick(id: int) -> void:
	if peer != null:
		peer.disconnect_peer(id)


func _free_slot() -> int:
	for i in MAX_SLOTS:
		if int(slots[i]["peer"]) == 0:
			return i
	return -1


func _clear_slot(slot: int) -> void:
	_forget_token(slot)
	slots[slot]["peer"] = 0
	slots[slot]["name"] = ""
	slots[slot]["pick"] = 255
	slots[slot]["ready"] = false
	slots[slot]["disconnected_at"] = 0
	slots[slot]["key"] = ""


func _forget_token(slot: int) -> void:
	var token := int(slots[slot]["token"])
	if token != 0:
		tokens.erase(token)
	slots[slot]["token"] = 0


## Moves the slot's token into the expired set: a later RESUME gets RESUME_FAIL 2, never a
## stale success, while a plain unknown token still gets RESUME_FAIL 1.
func _expire_token(slot: int) -> void:
	var token := int(slots[slot]["token"])
	if token != 0:
		tokens.erase(token)
		expired_tokens[token] = true
		if expired_tokens.size() > 256:
			expired_tokens.clear()
	slots[slot]["token"] = 0


## Allocates a fresh nonzero u32 session token that no other slot currently owns.
func _new_token() -> int:
	for i in 128:
		var t := randi() & 0xFFFFFFFF
		if t != 0 and not tokens.has(t):
			return t
	return int(Time.get_ticks_usec()) & 0xFFFFFFFF


# ---------------- reconnect grace ----------------

func _check_grace() -> void:
	if state != State.PLAYING:
		return
	var now := Time.get_ticks_msec()
	var grace_ms := int(reconnect_grace * 1000.0)
	for slot in MAX_SLOTS:
		var at := int(slots[slot]["disconnected_at"])
		if at > 0 and now - at >= grace_ms:
			_expire_slot(slot)


## Grace over: the slot can no longer be resumed this match, but the bot keeps playing.
func _expire_slot(slot: int) -> void:
	if int(slots[slot]["disconnected_at"]) <= 0 and int(slots[slot]["token"]) == 0:
		return
	_expire_token(slot)
	slots[slot]["disconnected_at"] = 0
	grace_expired += 1
	var line := "grace expired slot=%d" % slot
	resume_events.append(line)
	print("SERVER " + line)


func _human_count() -> int:
	var n := 0
	for s in slots:
		if int(s["peer"]) != 0:
			n += 1
	return n


## Public getters for external reporters (directory heartbeat).
func human_count() -> int:
	return _human_count()


func room_state_name() -> String:
	return state_name()


# ---------------- packet dispatch ----------------

func _on_peer_packet(id: int, packet: PackedByteArray) -> void:
	if packet.is_empty():
		return
	if not peers.has(id) and not _resume_peers.has(id):
		return
	if latency_ms > 0:
		_in_delay.append({"at": Time.get_ticks_msec() + latency_ms, "id": id, "packet": packet})
		return
	_dispatch(id, packet)


## Test-only: release the inbound and outbound packets whose artificial delay elapsed.
func _flush_delayed() -> void:
	var now := Time.get_ticks_msec()
	if not _in_delay.is_empty():
		var keep: Array = []
		for e in _in_delay:
			if now >= int(e["at"]):
				_dispatch(int(e["id"]), e["packet"])
			else:
				keep.append(e)
		_in_delay = keep
	if not _out_delay.is_empty():
		var keep_out: Array = []
		for e in _out_delay:
			if now >= int(e["at"]):
				_send_now(int(e["peer"]), e["bytes"], int(e["mode"]))
			else:
				keep_out.append(e)
		_out_delay = keep_out


func _dispatch(id: int, bytes: PackedByteArray) -> void:
	if bytes.is_empty():
		return
	var type := bytes.decode_u8(0)
	# SceneMultiplayer may hand us the NETWORK_COMMAND_RAW command byte (0x03) still attached.
	if type == RAW_PREFIX and _looks_like_payload(bytes.slice(1)):
		_dispatch(id, bytes.slice(1))
		return
	if type >= 0x20 and type <= 0x25:
		_handle_lobby(id, bytes)
	elif type >= 1 and type <= 9:
		_handle_commands(id, bytes)


## True when `bytes` parses cleanly as a lobby message or a full command batch. Used only to
## decide whether a leading 0x03 is SceneMultiplayer's raw prefix (and not a STOP command).
func _looks_like_payload(bytes: PackedByteArray) -> bool:
	if bytes.is_empty():
		return false
	var t := bytes.decode_u8(0)
	if t >= 0x20 and t <= 0x25:
		return bytes.size() >= 2
	if t >= 1 and t <= 9:
		return _commands_fit(bytes)
	return false


func _commands_fit(bytes: PackedByteArray) -> bool:
	var off := 0
	while off < bytes.size():
		var cmd := NetProtocol.decode_command(bytes, off)
		if cmd.is_empty():
			return false
		var size := NetCommands.command_size(int(cmd["type"]))
		if size <= 0 or off + size > bytes.size():
			return false
		off += size
	return off == bytes.size()


func _handle_commands(id: int, bytes: PackedByteArray) -> void:
	if state != State.PLAYING or room == null:
		return
	var slot := int(peers.get(id, -1))
	if slot < 0:
		return
	for cmd in NetProtocol.decode_commands(bytes):
		room.queue_command(slot, cmd)


func _handle_lobby(id: int, bytes: PackedByteArray) -> void:
	if bytes.size() < 2:
		return
	var type := bytes.decode_u8(0)
	if bytes.decode_u8(1) != NetProtocol.EVENT_VERSION:
		_send(id, _reject_packet(REJECT_VERSION), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
		return
	if type == MSG_RESUME:
		_handle_resume(id, bytes)
		return
	if type == MSG_JOIN:
		# JOIN precedes HELLO and may arrive before the peer is bound to a slot.
		_handle_join(id, bytes)
		return
	if _resume_peers.has(id):
		# A mid-match connection that did not ask to resume is an ordinary newcomer.
		_reject_resume_wait(id)
		return
	var slot := int(peers.get(id, -1))
	if slot < 0:
		return
	match type:
		MSG_HELLO:
			_handle_hello(slot, bytes)
		MSG_PICK:
			_handle_pick(slot, bytes)
		MSG_READY:
			_handle_ready(slot, bytes)
		MSG_START:
			_handle_start(slot)


## Validates the opaque directory ticket and reserves the requested team half. A bad ticket is
## REJECT 5 and a deferred disconnect; no ticket (old client) keeps the free-slot behaviour.
func _handle_join(id: int, bytes: PackedByteArray) -> void:
	var decoded = NetProtocol.decode_join(bytes)
	if decoded == null:
		_reject_join(id, "malformed_packet")
		return
	var res := JoinTicket.validate(secret, room_id, str(decoded["ticket"]))
	if not bool(res.get("ok", false)):
		_reject_join(id, str(res.get("reason", "bad_ticket")))
		return
	tickets_ok += 1
	_join_team[id] = int(res["team"])
	_join_key[id] = str(res["client_id"])
	_join_deadline[id] = Time.get_ticks_msec() + JOIN_WAIT_MS
	print("SERVER join ticket peer=%d team=%d key=%s room=%s" %
			[id, int(res["team"]), str(res["client_id"]), room_id])
	_try_assign_team(id)


func _reject_join(id: int, reason: String) -> void:
	tickets_bad += 1
	print("SERVER join reject peer=%d reason=%s" % [id, reason])
	_send_raw(id, _reject_packet(REJECT_BAD_TICKET), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
	_kick_deferred(id)


## Moves a JOIN peer into a free slot of its team half. Returns true when it is already there.
func _try_assign_team(id: int) -> bool:
	if not peers.has(id):
		return false
	var team := int(_join_team.get(id, -1))
	if team < 0:
		return true
	var cur := int(peers[id])
	if _team_of(cur) == team:
		_join_deadline.erase(id)
		return true
	var target := _free_slot_in_team(team)
	if target < 0:
		# Both halves can be full yet every peer sits in the wrong one: swap with a peer that
		# wants the opposite half instead of timing out.
		var other := _find_reverse_peer(team)
		if other < 0:
			return false
		_swap_peer_slots(id, cur, other)
		_join_deadline.erase(id)
		if _hello_seen.has(id):
			_welcome(other)
			_broadcast_lobby()
		return true
	_move_peer_slot(id, cur, target)
	_join_deadline.erase(id)
	if _hello_seen.has(id):
		_welcome(target)
		_broadcast_lobby()
	return true


func _free_slot_in_team(team: int) -> int:
	for s in TEAM_SIZE:
		var slot := team * TEAM_SIZE + s
		if int(slots[slot]["peer"]) == 0:
			return slot
	return -1


## A slot in `team`'s half whose peer validated for the other team.
func _find_reverse_peer(team: int) -> int:
	for s in TEAM_SIZE:
		var slot := team * TEAM_SIZE + s
		var pid := int(slots[slot]["peer"])
		if pid != 0 and int(_join_team.get(pid, -1)) == 1 - team:
			return slot
	return -1


func _swap_peer_slots(id: int, id_slot: int, other_slot: int) -> void:
	var other_id := int(slots[other_slot]["peer"])
	var a: Dictionary = slots[id_slot].duplicate()
	var b: Dictionary = slots[other_slot].duplicate()
	a["peer"] = id
	b["peer"] = other_id
	slots[other_slot] = a
	slots[id_slot] = b
	peers[id] = other_slot
	peers[other_id] = id_slot
	var ta := int(a["token"])
	var tb := int(b["token"])
	if ta != 0:
		tokens[ta] = other_slot
	if tb != 0:
		tokens[tb] = id_slot
	# The peer we swapped with now sits in its own reserved half too.
	_join_deadline.erase(other_id)
	if _hello_seen.has(other_id):
		_welcome(id_slot)
	print("SERVER team swap peer=%d<->%d slots=%d<->%d" % [id, other_id, id_slot, other_slot])


## Preserves the slot's identity (name/pick/token) while moving the peer to another half.
func _move_peer_slot(id: int, from_slot: int, to_slot: int) -> void:
	var keep: Dictionary = slots[from_slot].duplicate()
	var token := int(keep["token"])
	if token != 0:
		tokens.erase(token)
	slots[from_slot]["peer"] = 0
	slots[from_slot]["name"] = ""
	slots[from_slot]["pick"] = 255
	slots[from_slot]["ready"] = false
	slots[from_slot]["token"] = 0
	slots[from_slot]["disconnected_at"] = 0
	keep["peer"] = id
	slots[to_slot] = keep
	peers[id] = to_slot
	if token != 0:
		tokens[token] = to_slot
	print("SERVER team slot peer=%d %d->%d team=%d" % [id, from_slot, to_slot, _team_of(to_slot)])


func _retry_join_waits() -> void:
	var now := Time.get_ticks_msec()
	for id in _join_deadline.keys():
		var pid := int(id)
		if not peers.has(pid):
			_join_deadline.erase(pid)
			_join_team.erase(pid)
			continue
		if _try_assign_team(pid):
			continue
		if now >= int(_join_deadline[pid]):
			_join_deadline.erase(pid)
			_join_team.erase(pid)
			print("SERVER join wait full peer=%d" % pid)
			_send_raw(pid, _reject_packet(REJECT_FULL), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
			_kick_deferred(pid)


func _handle_hello(slot: int, bytes: PackedByteArray) -> void:
	_hello_seen[int(slots[slot]["peer"])] = true
	var name := ""
	if bytes.size() >= 3:
		var n := mini(int(bytes.decode_u8(2)), bytes.size() - 3)
		name = bytes.slice(3, 3 + n).get_string_from_utf8().strip_edges()
	name = _sanitize_name(name)
	if name != "":
		slots[slot]["name"] = name
	var pid := int(slots[slot]["peer"])
	if _join_team.has(pid) and _team_of(slot) != int(_join_team[pid]):
		if not _try_assign_team(pid):
			print("SERVER hello waiting for team-slot peer=%d team=%d" %
					[pid, int(_join_team[pid])])
			return
		slot = int(peers[pid])
	if int(slots[slot]["token"]) == 0:
		var token := _new_token()
		slots[slot]["token"] = token
		tokens[token] = slot
	if _join_key.has(pid):
		slots[slot]["key"] = str(_join_key[pid])
	print("SERVER hello slot=%d name=\"%s\" token=%08x key=%s" %
			[slot, slots[slot]["name"], int(slots[slot]["token"]), str(slots[slot]["key"])])
	_welcome(slot)
	_broadcast_lobby()


## A mid-match peer that never sent RESUME (or sent something else first) behaves exactly
## like a newcomer: REJECT 4 and drop after the reply has had time to flush.
func _reject_resume_wait(id: int) -> void:
	if _resume_peers.has(id):
		_resume_peers.erase(id)
		_resume_wait_at.erase(id)
	_send_raw(id, _reject_packet(REJECT_RUNNING), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
	_kick_deferred(id)
	print("SERVER reject peer=%d code=%d (playing)" % [id, REJECT_RUNNING])


func _handle_resume(peer_id: int, bytes: PackedByteArray) -> void:
	var decoded = NetProtocol.decode_resume(bytes)
	if decoded == null:
		_send_resume_fail(peer_id, RESUME_FAIL_UNKNOWN)
		_kick_deferred(peer_id)
		return
	var token := int(decoded["token"])
	var slot := int(tokens.get(token, -1))
	var fail := 0
	if token == 0:
		fail = RESUME_FAIL_UNKNOWN
	elif slot < 0:
		fail = RESUME_FAIL_EXPIRED if expired_tokens.has(token) else RESUME_FAIL_UNKNOWN
	elif int(slots[slot]["token"]) != token:
		fail = RESUME_FAIL_UNKNOWN
	elif state != State.PLAYING:
		fail = RESUME_FAIL_EXPIRED
	elif int(slots[slot]["peer"]) != 0:
		# The same token reconnected before the server processed the old peer's disconnect:
		# the new peer takes the slot over and the stale connection is dropped.
		var old_peer := int(slots[slot]["peer"])
		if old_peer == peer_id:
			fail = RESUME_FAIL_UNKNOWN
		else:
			peers.erase(old_peer)
			_welcomed.erase(old_peer)
			_kick_at[old_peer] = Time.get_ticks_msec() + 50
	elif int(slots[slot]["disconnected_at"]) <= 0 \
			or Time.get_ticks_msec() - int(slots[slot]["disconnected_at"]) > int(reconnect_grace * 1000.0):
		fail = RESUME_FAIL_EXPIRED
	if fail != 0:
		resume_fail += 1
		_send_resume_fail(peer_id, fail)
		_kick_deferred(peer_id)
		print("SERVER resume fail peer=%d token=%08x code=%d" % [peer_id, token, fail])
		if fail == RESUME_FAIL_EXPIRED and slot >= 0:
			_expire_slot(slot)
		return
	_resume_peers.erase(peer_id)
	_resume_wait_at.erase(peer_id)
	peers[peer_id] = slot
	slots[slot]["peer"] = peer_id
	slots[slot]["disconnected_at"] = 0
	_welcomed[peer_id] = true
	if room != null:
		room.resume_slot(slot)
	resume_ok += 1
	var line := "resume slot=%d peer=%d token=%08x" % [slot, peer_id, token]
	resume_events.append(line)
	if resume_events.size() > 256:
		resume_events.pop_front()
	print("SERVER " + line)
	_send_raw(peer_id, NetProtocol.encode_resume_ok(slot, _team_of(slot), token),
			MultiplayerPeer.TRANSFER_MODE_RELIABLE)
	# Reliable UI state the resumed client may have missed while it was away.
	if room != null:
		room.resend_inventory(slot)


func _send_resume_fail(peer_id: int, code: int) -> void:
	_send_raw(peer_id, NetProtocol.encode_resume_fail(code), MultiplayerPeer.TRANSFER_MODE_RELIABLE)


## Sends WELCOME once per connection, and only while in LOBBY (post-match joins are deferred).
func _welcome(slot: int) -> void:
	var pid := int(slots[slot]["peer"])
	if pid == 0 or not peers.has(pid) or state != State.LOBBY or _welcomed.has(pid):
		return
	_welcomed[pid] = true
	_send_raw(pid, _welcome_packet(slot), MultiplayerPeer.TRANSFER_MODE_RELIABLE)


func _handle_pick(slot: int, bytes: PackedByteArray) -> void:
	if state != State.LOBBY:
		_send(int(slots[slot]["peer"]), _reject_packet(REJECT_RUNNING), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
		return
	if bytes.size() < 3:
		return
	var pick := int(bytes.decode_u8(2))
	if pick == 255:
		pick = _random_free_hero(slot)
	elif pick >= roster.size():
		pick = _random_free_hero(slot)
	elif _pick_taken(slot, pick):
		# Same-team duplicates are not allowed: silently switch to a free hero.
		var free := _random_free_hero(slot, pick)
		if free >= 0:
			pick = free
	slots[slot]["pick"] = pick
	print("SERVER pick slot=%d hero=%s" % [slot, _hero_name(pick)])
	_broadcast_lobby()


func _handle_ready(slot: int, bytes: PackedByteArray) -> void:
	if state != State.LOBBY:
		_send(int(slots[slot]["peer"]), _reject_packet(REJECT_RUNNING), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
		return
	slots[slot]["ready"] = bytes.size() >= 3 and bytes.decode_u8(2) != 0
	_broadcast_lobby()
	_maybe_auto_start()


func _handle_start(slot: int) -> void:
	if state != State.LOBBY:
		_send(int(slots[slot]["peer"]), _reject_packet(REJECT_RUNNING), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
		return
	if slot != 0:
		_send(int(slots[slot]["peer"]), _reject_packet(REJECT_NOT_HOST), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
		return
	_start_match()


func _maybe_auto_start() -> void:
	if state != State.LOBBY:
		return
	var humans := 0
	var ready := 0
	for s in slots:
		if int(s["peer"]) == 0:
			continue
		humans += 1
		if bool(s["ready"]):
			ready += 1
	# Quick-match rooms wait for the expected head count; one early READY must not start a
	# half-empty match while the other matched players are still connecting.
	if expected_players > 0 and humans < expected_players:
		return
	if humans > 0 and ready == humans:
		_start_match()


## Quick-match rooms: start as soon as `expected_players` humans are in, or after
## `autostart_wait` seconds from the first join. Goes through the same _start_match() path
## as host START, so lineup/bot filling rules stay in one place.
func _check_expected_start() -> void:
	if expected_players <= 0 or state != State.LOBBY or room != null:
		return
	var humans := _human_count()
	if humans == 0:
		_first_human_ms = 0
		return
	var now := Time.get_ticks_msec()
	if _first_human_ms == 0:
		_first_human_ms = now
	if humans >= expected_players:
		# The last matched peer may still be resolving its JOIN team slot or sending HELLO;
		# starting now would emit MATCH_START before its WELCOME. Wait for assignment (the
		# autostart_wait timeout below still bounds a peer that never sends HELLO).
		var assigned := _join_deadline.is_empty() and _welcomed.size() >= humans
		if not assigned and now - _first_human_ms < int(autostart_wait * 1000.0):
			return
		_start_match()
		return
	if now - _first_human_ms >= int(autostart_wait * 1000.0):
		_start_match()


# ---------------- match lifecycle ----------------

func _start_match() -> void:
	if state != State.LOBBY or room != null:
		return
	var humans := _human_count()
	if humans == 0:
		return
	var dawn := _build_team(0)
	var dusk := _build_team(1)
	room = NetRoom.new()
	room.name = "Room"
	room.server = self
	room.config = config
	room.sim_substeps = sim_substeps
	room.dawn_lineup = dawn
	room.dusk_lineup = dusk
	room.checkpoint_dir = checkpoint_dir
	room.checkpoint_interval = checkpoint_interval
	room.finished.connect(_on_room_finished)
	for slot in MAX_SLOTS:
		if int(slots[slot]["peer"]) != 0:
			room.human_slots[slot] = true
	state = State.PLAYING
	matches_played += 1
	_match_start_ms = Time.get_ticks_msec()
	add_child(room)
	var dawn_ids: Array = []
	var dusk_ids: Array = []
	for d in dawn:
		dawn_ids.append(_roster_index(d))
	for d in dusk:
		dusk_ids.append(_roster_index(d))
	_broadcast(NetProtocol.encode_match_start(0, dawn_ids, dusk_ids), MultiplayerPeer.TRANSFER_MODE_RELIABLE)
	print("SERVER match start #%d humans=%d dawn=%s dusk=%s" %
			[matches_played, humans, str(dawn_ids), str(dusk_ids)])
	match_started.emit()


## Five unique heroes per team; human picks first, bots fill the rest. A missing pick becomes
## a random free hero for that team (the player still controls it).
func _build_team(team: int) -> Array[HeroData]:
	var used := {}
	var out: Array[HeroData] = []
	for s in TEAM_SIZE:
		var slot := team * TEAM_SIZE + s
		var d: HeroData = null
		var pick := int(slots[slot]["pick"])
		if int(slots[slot]["peer"]) != 0 and pick >= 0 and pick < roster.size() and not used.has(pick):
			d = roster[pick]
		if d == null:
			var idx := _random_free_index(used)
			if idx >= 0:
				d = roster[idx]
		if d == null:
			d = roster[0]
		for i in roster.size():
			if roster[i] == d:
				used[i] = true
				break
		out.append(d)
	return out


func _random_free_index(used: Dictionary) -> int:
	var free: Array = []
	for i in roster.size():
		if not used.has(i):
			free.append(i)
	if free.is_empty():
		return -1
	return int(free[randi() % free.size()])


func _random_free_hero(slot: int, avoid := -1) -> int:
	var team := _team_of(slot)
	var used := _team_picks(team)
	if avoid >= 0:
		used[avoid] = true
	var free: Array = []
	for i in roster.size():
		if not used.has(i):
			free.append(i)
	if free.is_empty():
		return 255
	return int(free[randi() % free.size()])


func _team_picks(team: int) -> Dictionary:
	var out := {}
	for s in TEAM_SIZE:
		var slot := team * TEAM_SIZE + s
		if int(slots[slot]["peer"]) == 0:
			continue
		var p := int(slots[slot]["pick"])
		if p >= 0 and p < roster.size():
			out[p] = true
	return out


func _pick_taken(slot: int, pick: int) -> bool:
	var team := _team_of(slot)
	for s in TEAM_SIZE:
		var other := team * TEAM_SIZE + s
		if other == slot or int(slots[other]["peer"]) == 0:
			continue
		if int(slots[other]["pick"]) == pick:
			return true
	return false


func _team_of(slot: int) -> int:
	return 0 if slot < TEAM_SIZE else 1


func _on_room_finished(winner: int, reason: String) -> void:
	if state != State.PLAYING:
		return
	state = State.POST_MATCH
	NetCheckpoint.remove_file(checkpoint_path())
	_post_timer = POST_MATCH_DELAY
	# A slot that is still disconnected when the match ends can no longer resume: the Arena
	# is gone. Invalidate its token so a late RESUME gets RESUME_FAIL 2 instead of a stale OK.
	for slot in MAX_SLOTS:
		if int(slots[slot]["peer"]) == 0:
			_expire_token(slot)
			slots[slot]["disconnected_at"] = 0
	# The 5s window is effectively the next lobby: clear the finished match's picks/readies so
	# any peer that connects now can take a free slot and join immediately.
	_reset_lobby_slots()
	var secs := (Time.get_ticks_msec() - _match_start_ms) / 1000.0
	last_match_summary = "match #%d over in %.1fs winner=%s reason=\"%s\"" % [
		matches_played, secs, _team_name(winner), reason]
	last_match_duration_s = int(round(secs))
	last_result_players.clear()
	for slot in MAX_SLOTS:
		var key := str(slots[slot].get("key", ""))
		if key != "":
			last_result_players.append({"key": key, "team": _team_of(slot)})
	print("SERVER " + last_match_summary + " -> lobby in %ds" % int(POST_MATCH_DELAY))
	print("ACCT result players=%d keys=%s" %
			[last_result_players.size(), str(last_result_players)])
	match_finished.emit(winner, reason)
	# The report handler runs synchronously in the emit; the finished match's identities must
	# not leak into the next match in this room.
	for slot in MAX_SLOTS:
		slots[slot]["key"] = ""
	_join_key.clear()


func _return_to_lobby() -> void:
	if room != null:
		room.queue_free()
		room = null
	NetCheckpoint.remove_file(checkpoint_path())
	state = State.LOBBY
	_reset_lobby_slots()
	_first_human_ms = Time.get_ticks_msec() if _human_count() > 0 else 0
	# Peers that connected during the post-match window now get their WELCOME and the LOBBY.
	for pid in _pending_welcome.keys():
		var id := int(pid)
		if peers.has(id):
			_welcome(int(peers[id]))
	_pending_welcome.clear()
	print("SERVER back to lobby (%d online)" % peers.size())
	_broadcast_lobby()


func _reset_lobby_slots() -> void:
	for i in MAX_SLOTS:
		slots[i]["ready"] = false
		slots[i]["pick"] = 255
		if int(slots[i]["peer"]) == 0:
			slots[i]["name"] = ""


# ---------------- packets out ----------------

func broadcast(bytes: PackedByteArray, mode: int) -> void:
	for pid in peers.keys():
		_send(int(pid), bytes, mode)


func _send(peer_id: int, bytes: PackedByteArray, mode: int) -> void:
	if api == null or not peers.has(peer_id):
		return
	_send_raw(peer_id, bytes, mode)


func _send_raw(peer_id: int, bytes: PackedByteArray, mode: int) -> void:
	if api == null or peer == null:
		return
	if latency_ms > 0:
		_out_delay.append({"at": Time.get_ticks_msec() + latency_ms, "peer": peer_id,
				"bytes": bytes, "mode": mode})
		return
	_send_now(peer_id, bytes, mode)


func _send_now(peer_id: int, bytes: PackedByteArray, mode: int) -> void:
	# ENet logs "max channels: 0" when a peer vanished between poll() and send.
	var ep := peer.get_peer(peer_id)
	if ep == null or ep.get_state() != ENetPacketPeer.STATE_CONNECTED:
		return
	var err := api.send_bytes(bytes, peer_id, mode)
	if err != OK:
		print("SEND_FAIL peer=%d mode=%d err=%s state=%d" % [peer_id, mode, error_string(err), ep.get_state()])
	if err == OK:
		bytes_sent += bytes.size()
		packets_sent += 1
	else:
		send_errors += 1


func _welcome_packet(slot: int) -> PackedByteArray:
	return NetProtocol.encode_welcome(slot, slot, slot == 0, int(slots[slot]["token"]))


func _reject_packet(code: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(3)
	b.encode_u8(0, MSG_REJECT)
	b.encode_u8(1, NetProtocol.EVENT_VERSION)
	b.encode_u8(2, code)
	return b


func _lobby_packet() -> PackedByteArray:
	var b := PackedByteArray()
	b.append(MSG_LOBBY)
	b.append(NetProtocol.EVENT_VERSION)
	b.append(MAX_SLOTS)
	for slot in MAX_SLOTS:
		var e: Dictionary = slots[slot]
		var is_bot := 1 if int(e["peer"]) == 0 else 0
		b.append(slot)
		b.append(0 if slot < TEAM_SIZE else 1)
		b.append(1 if bool(e["ready"]) else 0)
		b.append(int(e["pick"]) if not is_bot else 255)
		b.append(is_bot)
		var nm := "BOT" if is_bot == 1 else str(e["name"])
		var raw := nm.to_utf8_buffer()
		var n := mini(raw.size(), MAX_NAME_LEN)
		b.append(n)
		for i in n:
			b.append(raw[i])
	return b


func _broadcast_lobby() -> void:
	if state != State.LOBBY:
		return
	_broadcast(_lobby_packet(), MultiplayerPeer.TRANSFER_MODE_RELIABLE)


func _broadcast(bytes: PackedByteArray, mode: int) -> void:
	broadcast(bytes, mode)


# ---------------- helpers ----------------

func _sanitize_name(name: String) -> String:
	var s := name.replace("\n", " ").replace("\r", " ").replace("\t", " ").strip_edges()
	if s.length() > MAX_NAME_LEN:
		s = s.substr(0, MAX_NAME_LEN)
	return s


func _roster_index(d: HeroData) -> int:
	if d == null:
		return 255
	for i in roster.size():
		var rd: HeroData = roster[i]
		if rd == d or (rd != null and rd.id == d.id):
			return i
	return 0


func _hero_name(index: int) -> String:
	if index >= 0 and index < roster.size():
		var d: HeroData = roster[index]
		if d != null:
			return str(d.id)
	return "?"


func _team_name(team: int) -> String:
	if team == 0:
		return "DAWN"
	if team == 1:
		return "DUSK"
	return "NONE"


func state_name() -> String:
	match state:
		State.LOBBY:
			return "LOBBY"
		State.PLAYING:
			return "PLAYING"
		State.POST_MATCH:
			return "POST_MATCH"
	return "?"


func stats() -> Dictionary:
	var tick := 0
	var entities := 0
	var snap_kb := 0.0
	var snap_chunks := 0
	var max_chunk := 0
	if room != null and room.arena != null:
		tick = room.arena.net_tick
		entities = room.arena.units.size()
		snap_kb = room.last_snapshot_bytes / 1024.0
		snap_chunks = room.last_snapshot_chunks
		max_chunk = room.max_snapshot_bytes
	return {
		"state": state_name(),
		"players": peers.size(),
		"slots": _human_count(),
		"tick": tick,
		"entities": entities,
		"snapshot_kb": snap_kb,
		"snapshot_chunks": snap_chunks,
		"max_snapshot_bytes": max_chunk,
		"bytes_sent": bytes_sent,
		"packets_sent": packets_sent,
		"send_errors": send_errors,
		"matches": matches_played,
		"resume_ok": resume_ok,
		"resume_fail": resume_fail,
		"grace_expired": grace_expired,
		"tickets_ok": tickets_ok,
		"tickets_bad": tickets_bad,
	}
