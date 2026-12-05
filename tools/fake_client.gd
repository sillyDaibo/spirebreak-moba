extends SceneTree
## Headless reference client (workstream B): drives the full lobby -> match -> MATCH_OVER flow
## over the real wire protocol. Also the simplest possible example of a networked client.
##
##   godot --headless --path . -s tools/fake_client.gd -- host=127.0.0.1 port=27015 \
##         hero=random auto=1 name=fake
##
## Options:
##   host=127.0.0.1  port=27015  hero=random|<roster index>|<hero id>
##   auto=1          pick automatically; non-host clients ready up, the host sends START
##   ready_delay=0   wait N seconds before READY (gives other clients time to join a lobby)
##   start=1         host: send START after start_delay instead of READY (0 = just READY)
##   start_delay=2   seconds before the host sends START
##   quit_delay=2000 keep polling N ms after MATCH_OVER for a clean teardown, then exit
##   lobby_ms=0     leave after N ms if no match ever starts (lobby connect/disconnect test)
##   exit_ms=0      gracefully disconnect and quit after N ms from start (idle/reap tests)
##   name=fake       HELLO name
##   resume_token=0  skip HELLO and send RESUME with this u32 token (manual reconnect test)
##   join_ticket=..  send JOIN(ticket) before HELLO so the room reserves the team half
##   team=-1         assert the WELCOME slot belongs to this team (-1 = no check)
##   timeout=2400    give up after N seconds
##   move_ms=50      command rate (20 Hz)
##
## Prints connect time, snapshot / entity counts, KILL events, the match result and exits 0.

const RELIABLE := MultiplayerPeer.TRANSFER_MODE_RELIABLE
const UNRELIABLE := MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
const NetSnapshotAssembler := preload("res://scripts/net/snapshot_assembler.gd")

var opts := {
	"host": "127.0.0.1",
	"port": "27015",
	"hero": "random",
	"auto": "1",
	"name": "fake",
	"timeout": "2400",
	"move_ms": "50",
	"attack_ms": "2500",
	"ready_delay": "0",
	"start": "1",
	"start_delay": "2",
	"quit_delay": "2000",
	"lobby_ms": "0",
	"exit_ms": "0",
	"resume_token": "0",
	"join_ticket": "",
	"team": "-1",
}

var api: SceneMultiplayer
var peer: ENetMultiplayerPeer

var status := "connecting"
var slot := -1
var team := 0
var pick := 255
var requested_pick := 255
var roster: Array = []
var token := 0

var hello_sent := false
var pick_sent := false
var ready_sent := false
var start_sent := false
var failed := false

var match_started := false
var match_over := false
var over_info := {}
var own_net := 0
var enemy_target := Vector2.ZERO
var lane_target_scale := 0.86

var snapshots := 0
var max_entities := 0
var last_entities := 0
var last_server_tick := 0
var kills: Array = []
## KILL accounting mirrors the real client (match_loader): killer net_id -> team, with an
## uncredited kill (killer 0) scored to the victim's opposing team.
var kills_credited := 0
var kills_unscored := 0
var kills_by_team := [0, 0]
var net_team := {}

var seq := 0
var cmd_tick := 0
var snapshot_assembler: NetSnapshotAssembler = NetSnapshotAssembler.new()
var connect_start_ms := 0
var connect_ms := -1
var started_ms := 0
var last_move_ms := 0
var last_attack_ms := 0
var ready_at_ms := -1
var start_at_ms := -1
var quit_at_ms := -1
var close_at_ms := -1
var closing := false
var server_gone := false


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"

	Engine.max_fps = 60
	started_ms = Time.get_ticks_msec()
	var cfg: MatchConfig = load("res://data/match_config.tres")
	if cfg != null:
		roster = cfg.roster
	requested_pick = _resolve_hero(str(opts["hero"]))

	connect_start_ms = Time.get_ticks_msec()
	peer = ENetMultiplayerPeer.new()
	var err := peer.create_client(str(opts["host"]), int(opts["port"]))
	if err != OK:
		push_error("fake_client: create_client failed: %s" % error_string(err))
		quit(2)
		return
	api = MultiplayerAPI.create_default_interface() as SceneMultiplayer
	api.set_root_path(^"/root")
	api.multiplayer_peer = peer
	api.connected_to_server.connect(_on_connected)
	api.connection_failed.connect(_on_connection_failed)
	api.server_disconnected.connect(_on_server_disconnected)
	api.peer_packet.connect(_on_peer_packet)
	print("FAKE start host=%s port=%s hero=%s auto=%s name=%s" %
			[opts["host"], opts["port"], opts["hero"], opts["auto"], opts["name"]])


func _process(_delta: float) -> bool:
	if api != null:
		api.poll()
	var now := Time.get_ticks_msec()
	snapshot_assembler.expire(now)
	if match_over:
		# Ask ENet for a graceful disconnect (after queued packets), keep polling until it lands,
		# then exit. This keeps the server's teardown free of forced-close noise.
		if not closing and quit_at_ms >= 0 and now >= quit_at_ms:
			closing = true
			close_at_ms = now + 2000
			var ep := peer.get_peer(1) if peer != null else null
			if ep != null and ep.get_state() == ENetPacketPeer.STATE_CONNECTED:
				ep.peer_disconnect_later()
		if closing and (server_gone or now >= close_at_ms):
			quit(0)
			return true
		return false
	if api == null:
		return true
	if not match_over and int(opts["exit_ms"]) > 0 and now - started_ms >= int(opts["exit_ms"]):
		# Test-only graceful leave: reuse the MATCH_OVER teardown path (peer_disconnect_later)
		# so the server sees a normal disconnect instead of a UDP timeout.
		print("FAKE exit_ms reached after %dms" % int(opts["exit_ms"]))
		match_over = true
		quit_at_ms = now
		return false
	if int(opts["lobby_ms"]) > 0 and not match_started and now - started_ms >= int(opts["lobby_ms"]):
		print("FAKE lobby hold done after %dms, leaving" % int(opts["lobby_ms"]))
		quit(0)
		return true
	if status == "connecting" and now - connect_start_ms > 8000:
		_fail("connect timeout")
		return true
	if slot >= 0 and not match_started:
		if start_at_ms >= 0 and now >= start_at_ms:
			start_at_ms = -1
			_send_start()
		if ready_at_ms >= 0 and now >= ready_at_ms:
			ready_at_ms = -1
			_send_ready()
	if now - started_ms > int(float(opts["timeout"]) * 1000.0):
		print("FAKE timeout after %.0fs snapshots=%d last_tick=%d" %
				[(now - started_ms) / 1000.0, snapshots, last_server_tick])
		quit(2)
		return true

	if match_started and not match_over and own_net > 0:
		if now - last_move_ms >= int(opts["move_ms"]):
			last_move_ms = now
			_send_move_toward_target()
		if now - last_attack_ms >= int(opts["attack_ms"]):
			last_attack_ms = now
			_send_command({"type": NetCommands.ATTACK, "target_net_id": 0})
	return false


# ---------------- network ----------------

func _on_connected() -> void:
	if status == "connected":
		return
	status = "connected"
	connect_ms = Time.get_ticks_msec() - connect_start_ms
	print("FAKE connected in %dms" % connect_ms)
	var resume_token := int(opts["resume_token"])
	if resume_token != 0:
		_send_resume(resume_token)
	else:
		if str(opts["join_ticket"]) != "":
			_send_join(str(opts["join_ticket"]))
		_send_hello()


func _on_connection_failed() -> void:
	_fail("connection failed")


func _on_server_disconnected() -> void:
	server_gone = true
	if match_over or failed:
		return
	print("FAKE server disconnected (snapshots=%d)" % snapshots)
	quit(3)


func _fail(reason: String) -> void:
	if match_over or failed:
		return
	failed = true
	print("FAKE FAIL %s" % reason)
	if peer != null:
		peer.close()
	quit(1)


func _send_join(ticket: String) -> void:
	print("FAKE sending JOIN ticket_bytes=%d" % ticket.length())
	_send(NetProtocol.encode_join(ticket), RELIABLE)


func _send_hello() -> void:
	if hello_sent:
		return
	hello_sent = true
	var nm: String = str(opts["name"])
	var raw := nm.to_utf8_buffer()
	var b := PackedByteArray()
	b.append(0x20)
	b.append(NetProtocol.EVENT_VERSION)
	b.append(mini(raw.size(), 255))
	for i in mini(raw.size(), 255):
		b.append(raw[i])
	_send(b, RELIABLE)


func _send_pick() -> void:
	if pick_sent:
		return
	pick_sent = true
	var b := PackedByteArray()
	b.append(0x21)
	b.append(NetProtocol.EVENT_VERSION)
	b.append(requested_pick)
	_send(b, RELIABLE)


func _send_ready() -> void:
	if ready_sent:
		return
	ready_sent = true
	var b := PackedByteArray()
	b.append(0x22)
	b.append(NetProtocol.EVENT_VERSION)
	b.append(1)
	_send(b, RELIABLE)


func _send_start() -> void:
	if start_sent:
		return
	start_sent = true
	var b := PackedByteArray()
	b.append(0x23)
	b.append(NetProtocol.EVENT_VERSION)
	_send(b, RELIABLE)


func _send_resume(resume_token: int) -> void:
	print("FAKE sending RESUME token=%08x" % resume_token)
	_send(NetProtocol.encode_resume(resume_token), RELIABLE)


func _send(bytes: PackedByteArray, mode: int) -> void:
	if api == null or status != "connected":
		return
	api.send_bytes(bytes, 1, mode)


func _send_command(cmd: Dictionary) -> void:
	cmd["seq"] = seq
	cmd["tick"] = cmd_tick
	seq = (seq + 1) & 0xFF
	cmd_tick += 1
	var bytes := NetProtocol.encode_command(cmd)
	if not bytes.is_empty():
		_send(bytes, UNRELIABLE)


func _send_move_toward_target() -> void:
	var dir := Vector2.ZERO
	if enemy_target != Vector2.ZERO:
		var to := enemy_target - _own_position()
		var dist := to.length()
		if dist > 700.0:
			dir = to.normalized()
		else:
			# Orbit the enemy base so the hero keeps moving instead of hugging the fountain.
			dir = (-to).normalized().orthogonal()
	if dir == Vector2.ZERO:
		dir = Vector2(1, 1).normalized()
	var q := NetCommands.quantize_move(dir)
	_send_command({"type": NetCommands.MOVE, "dx": q.x, "dy": q.y})


var _own_pos := Vector2.ZERO


func _own_position() -> Vector2:
	return _own_pos


# ---------------- packets ----------------

func _on_peer_packet(_id: int, packet: PackedByteArray) -> void:
	if packet.is_empty():
		return
	var bytes := packet
	# Tolerate a SceneMultiplayer NETWORK_COMMAND_RAW byte if it is still attached.
	if bytes.decode_u8(0) == 0x03 and bytes.size() > 1:
		var nxt := bytes.decode_u8(1)
		if nxt == NetProtocol.SNAPSHOT_MAGIC or (nxt >= 0x10 and nxt <= 0x35):
			bytes = bytes.slice(1)
	var type := bytes.decode_u8(0)
	if type == 0x30:
		_on_welcome(bytes)
	elif type == 0x31:
		_on_lobby(bytes)
	elif type == 0x32:
		_on_reject(bytes)
	elif type == 0x34:
		_on_resume_ok(bytes)
	elif type == 0x35:
		_on_resume_fail(bytes)
	elif type == NetProtocol.EVENT_MATCH_START:
		_on_match_start(bytes)
	elif type == NetProtocol.EVENT_MATCH_OVER:
		_on_match_over(bytes)
	elif type == NetProtocol.EVENT_KILL:
		_on_kill(bytes)
	elif type == NetProtocol.SNAPSHOT_MAGIC:
		_on_snapshot(bytes)


func _on_welcome(b: PackedByteArray) -> void:
	var info = NetProtocol.decode_welcome(b)
	if info == null:
		return
	slot = int(info["slot"])
	team = 0 if slot < 5 else 1
	token = int(info["token"])
	connect_ms = Time.get_ticks_msec() - connect_start_ms
	print("FAKE welcome slot=%d team=%s host=%d token=%08x connect_ms=%d" %
			[slot, "DAWN" if team == 0 else "DUSK", int(info["is_host"]), token, connect_ms])
	var want_team := int(opts["team"])
	if want_team >= 0 and team != want_team:
		_fail("welcome team=%d expected %d (slot %d)" % [team, want_team, slot])
		return
	_prepare_targets()
	_send_pick()
	if str(opts["auto"]) != "1":
		return
	if slot == 0 and str(opts["start"]) == "1":
		start_at_ms = Time.get_ticks_msec() + int(float(opts["start_delay"]) * 1000.0)
	else:
		ready_at_ms = Time.get_ticks_msec() + int(float(opts["ready_delay"]) * 1000.0)


func _on_resume_ok(b: PackedByteArray) -> void:
	var info = NetProtocol.decode_resume_ok(b)
	if info == null:
		return
	slot = int(info["slot"])
	team = int(info["team"])
	token = int(info["token"])
	match_started = true
	print("FAKE RESUME_OK slot=%d team=%s token=%08x" %
			[slot, "DAWN" if team == 0 else "DUSK", token])


func _on_resume_fail(b: PackedByteArray) -> void:
	var info = NetProtocol.decode_resume_fail(b)
	var code := int(info["code"]) if info != null else 0
	_fail("RESUME_FAIL code=%d" % code)


## Walk toward the enemy half of the lane. Map endpoints come from the lane markers so this
## stays correct if the map is reshaped.
func _prepare_targets() -> void:
	var scene: PackedScene = load("res://scenes/maps/one_lane.tscn")
	if scene == null:
		return
	var m = scene.instantiate()
	var lane: PackedVector2Array = m.get_lane()
	if lane.size() >= 2:
		var a := lane[0]
		var z := lane[lane.size() - 1]
		var goal := z if team == 0 else a
		var mid := a.lerp(z, 0.5)
		enemy_target = mid.lerp(goal, lane_target_scale)
	m.free()


func _on_lobby(b: PackedByteArray) -> void:
	if b.size() < 3:
		return
	var count := b.decode_u8(2)
	var off := 3
	for i in count:
		if off + 6 > b.size():
			return
		var s := b.decode_u8(off)
		var p := b.decode_u8(off + 3)
		var bot := b.decode_u8(off + 4) != 0
		var n := b.decode_u8(off + 5)
		if not bot and s == slot:
			pick = p
		off += 6 + n


func _on_reject(b: PackedByteArray) -> void:
	var code := b.decode_u8(2) if b.size() >= 3 else 0
	match code:
		GameServer.REJECT_RUNNING:
			if match_started:
				# Harmless: READY/START raced the auto-start.
				pass
			else:
				_fail("match already running (join rejected)")
		GameServer.REJECT_NOT_HOST:
			print("FAKE reject: not host")
		GameServer.REJECT_FULL:
			_fail("server full")
		GameServer.REJECT_VERSION:
			_fail("protocol version mismatch")
		GameServer.REJECT_BAD_TICKET:
			_fail("join ticket rejected")
		_:
			print("FAKE reject code=%d" % code)


func _on_match_start(b: PackedByteArray) -> void:
	var info = NetProtocol.decode_match_start(b)
	if info == null:
		return
	match_started = true
	last_move_ms = Time.get_ticks_msec()
	last_attack_ms = Time.get_ticks_msec()
	print("FAKE MATCH_START tick=%d dawn=%s dusk=%s" % [info["tick"], str(info["dawn"]), str(info["dusk"])])


func _on_snapshot(b: PackedByteArray) -> void:
	var full: PackedByteArray = snapshot_assembler.push(b, Time.get_ticks_msec())
	if full.is_empty():
		return
	b = full
	var snap := NetProtocol.decode_snapshot(b)
	if snap.is_empty():
		return
	snapshots += 1
	last_server_tick = int(snap["tick"])
	last_entities = snap["records"].size()
	max_entities = maxi(max_entities, last_entities)
	for r in snap["records"]:
		net_team[int(r["net_id"])] = int(r["team"])
	if own_net == 0:
		for r in snap["records"]:
			if int(r["kind"]) == Unit.Kind.HERO and int(r["team"]) == team and int(r["data_id"]) == pick:
				own_net = int(r["net_id"])
				print("FAKE own hero net_id=%d hero_index=%d" % [own_net, pick])
				break
	if own_net != 0:
		for r in snap["records"]:
			if int(r["net_id"]) == own_net:
				_own_pos = NetCommands.dequantize_pos(int(r["x"]), int(r["y"]))
				break


func _on_kill(b: PackedByteArray) -> void:
	var k = NetProtocol.decode_kill(b)
	if k == null:
		return
	kills.append(k)
	var killer := int(k["killer"])
	var victim := int(k["victim"])
	var kt := int(net_team.get(killer, -1)) if killer != 0 else -1
	var vt := int(net_team.get(victim, -1))
	# Same rule as scripts/net/match_loader.gd: the killer's team scores; when the killer is
	# uncredited (0 = tower/creep last hit) the victim's opposing team scores.
	var score_team := kt
	if score_team < 0 and vt >= 0:
		score_team = 1 - vt
	if score_team >= 0 and score_team < 2:
		kills_credited += 1
		kills_by_team[score_team] += 1
	else:
		kills_unscored += 1


func _on_match_over(b: PackedByteArray) -> void:
	var info = NetProtocol.decode_match_over(b)
	if info == null:
		return
	match_over = true
	over_info = info
	quit_at_ms = Time.get_ticks_msec() + int(float(opts["quit_delay"]))
	var elapsed := (Time.get_ticks_msec() - started_ms) / 1000.0
	print("FAKE MATCH_OVER winner=%s reason=\"%s\"" %
			[_team_name(int(info["winner"])), info["reason"]])
	print("FAKE_RESULT slot=%d hero=%s connect_ms=%d snapshots=%d entities=%d max_entities=%d kills_seen=%d kills_credited=%d kills_dawn=%d kills_dusk=%d kills_unscored=%d last_tick=%d elapsed=%.1fs winner=%d reason=\"%s\"" % [
		slot, _hero_label(pick), connect_ms, snapshots, last_entities, max_entities,
		kills.size(), kills_credited, int(kills_by_team[0]), int(kills_by_team[1]), kills_unscored,
		last_server_tick, elapsed, int(info["winner"]), info["reason"]])


# ---------------- helpers ----------------

func _resolve_hero(hero: String) -> int:
	if hero == "" or hero == "random":
		return 255
	if hero.is_valid_int():
		var i := int(hero)
		return clampi(i, 0, maxi(roster.size() - 1, 0))
	for i in roster.size():
		var d: HeroData = roster[i]
		if d != null and str(d.id) == hero:
			return i
	push_warning("fake_client: unknown hero '%s', using random" % hero)
	return 255


func _hero_label(index: int) -> String:
	if index >= 0 and index < roster.size():
		var d: HeroData = roster[index]
		if d != null:
			return str(d.id)
	return "random"


func _team_name(t: int) -> String:
	if t == 0:
		return "DAWN"
	if t == 1:
		return "DUSK"
	return "NONE"
