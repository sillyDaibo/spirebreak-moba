extends SceneTree
## Headless end-to-end test for mid-match reconnect (docs/net/NETWORK_PLAN.md 7.6).
##
##   godot --headless --path . -s tools/test_reconnect_match.gd
##
## Scenarios:
##   1. grace=5: drop mid-match, RESUME 2 s later -> server "resume slot=..", human control
##      restored, snapshots continue, match reaches MATCH_OVER.
##   2. grace=5: drop, wait 6 s, RESUME -> RESUME_FAIL 2, client tears down to the lobby.
##   3. wrong token 0xDEADBEEF -> RESUME_FAIL 1.
##   4. 10 clients, one drops and reconnects, all reach MATCH_OVER with server send_errors=0.
##
## Match configs are shortened through tiebreak_time so the run stays a couple of minutes;
## the simulation, snapshots and win condition are the normal ones.

const HOST := "127.0.0.1"

var failures: Array[String] = []
var checks := 0
var opts := {
	"scenario": "all", # all | load | clients
	"drop": "1",
	"host": "127.0.0.1",
	"port": "27140",
	"timeout": "120",
}


class MiniClient extends Node:
	const RELIABLE := MultiplayerPeer.TRANSFER_MODE_RELIABLE
	const UNRELIABLE := MultiplayerPeer.TRANSFER_MODE_UNRELIABLE
	const NetSnapshotAssembler := preload("res://scripts/net/snapshot_assembler.gd")

	var label := ""
	var host := HOST
	var port := 0
	var api: SceneMultiplayer
	var peer: ENetMultiplayerPeer
	var status := "idle" # idle | connecting | connected | resumed | failed | dropped
	var slot := -1
	var team := 0
	var pick := 255
	var token := 0
	var own_net := 0
	var match_started := false
	var match_over := false
	var over_info := {}
	var snapshots := 0
	var snapshots_at_resume := -1
	var resume_ok := 0
	var resume_fail := 0
	var resume_fail_code := 0
	var roster: Array = []

	var _resume_token := 0
	var _started_ms := 0
	var _seq := 0
	var _tick := 0
	var _last_move_ms := 0
	var _own_pos := Vector2.ZERO
	var _enemy_target := Vector2.ZERO
	var _snap_asm: NetSnapshotAssembler = NetSnapshotAssembler.new()


	func _ready() -> void:
		var cfg := load("res://data/match_config.tres") as MatchConfig
		if cfg != null:
			roster = cfg.roster


	func start(hostname: String, port_number: int, resume_token := 0) -> int:
		host = hostname
		port = port_number
		_resume_token = resume_token
		return _open()


	func _open() -> int:
		_close()
		var next_api := MultiplayerAPI.create_default_interface() as SceneMultiplayer
		var next_peer := ENetMultiplayerPeer.new()
		var err := next_peer.create_client(host, port)
		if err != OK:
			status = "failed"
			return err
		api = next_api
		peer = next_peer
		api.multiplayer_peer = peer
		api.set_root_path(^"/root")
		api.connected_to_server.connect(_on_connected)
		api.connection_failed.connect(_on_connection_failed)
		api.server_disconnected.connect(_on_server_disconnected)
		api.peer_packet.connect(_on_peer_packet)
		status = "connecting"
		_started_ms = Time.get_ticks_msec()
		return OK


	func _close() -> void:
		var old_api := api
		var old_peer := peer
		api = null
		peer = null
		if old_api != null:
			old_api.multiplayer_peer = null
		if old_peer != null:
			old_peer.close()


	## Abrupt client-side drop, as if the process/network vanished (no RESUME request).
	func force_drop() -> void:
		_close()
		status = "dropped"


	func leave_graceful() -> void:
		if peer == null:
			return
		var ep := peer.get_peer(1)
		if ep != null and ep.get_state() == ENetPacketPeer.STATE_CONNECTED:
			ep.peer_disconnect_later()


	## Opens a fresh transport and asks the server to resume the stored token.
	func begin_resume(resume_token: int) -> int:
		_resume_token = resume_token
		return _open()


	func _process(_delta: float) -> void:
		if api != null:
			api.poll()
		var now := Time.get_ticks_msec()
		_snap_asm.expire(now)
		if status == "connecting" and now - _started_ms > 8000:
			status = "failed"
			return
		if match_started and not match_over and own_net > 0 \
				and (status == "connected" or status == "resumed"):
			if now - _last_move_ms >= 50:
				_last_move_ms = now
				_send_move()


	func _on_connected() -> void:
		status = "connected"
		if _resume_token != 0:
			_send(NetProtocol.encode_resume(_resume_token), RELIABLE)
		else:
			_send_hello()


	func _on_connection_failed() -> void:
		status = "failed"


	func _on_server_disconnected() -> void:
		if status != "failed":
			status = "gone"


	func _on_peer_packet(_id: int, packet: PackedByteArray) -> void:
		if packet.is_empty():
			return
		var bytes := packet
		if bytes.decode_u8(0) == 0x03 and bytes.size() > 1:
			var nxt := bytes.decode_u8(1)
			if nxt == NetProtocol.SNAPSHOT_MAGIC or (nxt >= 0x10 and nxt <= 0x35):
				bytes = bytes.slice(1)
		match bytes.decode_u8(0):
			NetProtocol.LOBBY_MSG_WELCOME:
				_on_welcome(bytes)
			NetProtocol.LOBBY_MSG_LOBBY:
				_on_lobby(bytes)
			NetProtocol.LOBBY_MSG_RESUME_OK:
				_on_resume_ok(bytes)
			NetProtocol.LOBBY_MSG_RESUME_FAIL:
				_on_resume_fail(bytes)
			NetProtocol.EVENT_MATCH_START:
				match_started = true
			NetProtocol.EVENT_MATCH_OVER:
				var info = NetProtocol.decode_match_over(bytes)
				if info != null:
					match_over = true
					over_info = info
			NetProtocol.SNAPSHOT_MAGIC:
				_on_snapshot(bytes)


	func _on_welcome(b: PackedByteArray) -> void:
		var info = NetProtocol.decode_welcome(b)
		if info != null:
			slot = int(info["slot"])
			token = int(info["token"])
		elif b.size() >= 5:
			# Older server (5-byte WELCOME): no session token.
			slot = b.decode_u8(3)
			token = 0
		else:
			return
		team = 0 if slot < 5 else 1
		print("MINI welcome %s slot=%d token=%08x" % [label, slot, token])
		_prepare_target()
		_send_pick()
		_send_ready()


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


	func _on_resume_ok(b: PackedByteArray) -> void:
		var info = NetProtocol.decode_resume_ok(b)
		if info == null:
			return
		slot = int(info["slot"])
		team = int(info["team"])
		token = int(info["token"])
		status = "resumed"
		match_started = true
		resume_ok += 1
		snapshots_at_resume = snapshots
		print("MINI RESUME_OK %s slot=%d team=%d" % [label, slot, team])


	func _on_resume_fail(b: PackedByteArray) -> void:
		var info = NetProtocol.decode_resume_fail(b)
		resume_fail += 1
		resume_fail_code = int(info["code"]) if info != null else 0
		status = "resume_failed"
		print("MINI RESUME_FAIL %s code=%d" % [label, resume_fail_code])


	func _on_snapshot(b: PackedByteArray) -> void:
		var full: PackedByteArray = _snap_asm.push(b, Time.get_ticks_msec())
		if full.is_empty():
			return
		b = full
		var snap := NetProtocol.decode_snapshot(b)
		if snap.is_empty():
			return
		snapshots += 1
		if own_net == 0:
			for r in snap["records"]:
				if int(r["kind"]) == Unit.Kind.HERO and int(r["team"]) == team \
						and int(r["data_id"]) == pick:
					own_net = int(r["net_id"])
					break
		if own_net != 0:
			for r in snap["records"]:
				if int(r["net_id"]) == own_net:
					_own_pos = NetCommands.dequantize_pos(int(r["x"]), int(r["y"]))
					break


	func _send_hello() -> void:
		var nm := label
		var raw := nm.to_utf8_buffer()
		var b := PackedByteArray()
		b.append(NetProtocol.LOBBY_MSG_HELLO)
		b.append(NetProtocol.EVENT_VERSION)
		b.append(mini(raw.size(), 255))
		for i in mini(raw.size(), 255):
			b.append(raw[i])
		_send(b, RELIABLE)


	func _send_pick() -> void:
		var b := PackedByteArray()
		b.append(NetProtocol.LOBBY_MSG_PICK)
		b.append(NetProtocol.EVENT_VERSION)
		b.append(255)
		_send(b, RELIABLE)


	func _send_ready() -> void:
		var b := PackedByteArray()
		b.append(NetProtocol.LOBBY_MSG_READY)
		b.append(NetProtocol.EVENT_VERSION)
		b.append(1)
		_send(b, RELIABLE)


	func _send(bytes: PackedByteArray, mode: int) -> void:
		if api == null or peer == null:
			return
		if peer.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED:
			return
		api.send_bytes(bytes, 1, mode)


	func _send_move() -> void:
		var dir := Vector2(1, 1).normalized()
		if _enemy_target != Vector2.ZERO:
			var to := _enemy_target - _own_pos
			if to.length() > 700.0:
				dir = to.normalized()
			else:
				dir = (-to).normalized().orthogonal()
		var q := NetCommands.quantize_move(dir)
		var cmd := {"type": NetCommands.MOVE, "seq": _seq, "tick": _tick, "dx": q.x, "dy": q.y}
		_seq = (_seq + 1) & 0xFF
		_tick += 1
		_send(NetProtocol.encode_command(cmd), UNRELIABLE)


	func _prepare_target() -> void:
		var scene := load("res://scenes/maps/one_lane.tscn") as PackedScene
		if scene == null:
			return
		var m = scene.instantiate()
		var lane: PackedVector2Array = m.get_lane()
		if lane.size() >= 2:
			var a := lane[0]
			var z := lane[lane.size() - 1]
			var goal := z if team == 0 else a
			_enemy_target = a.lerp(z, 0.5).lerp(goal, 0.86)
		m.free()


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"
	Engine.max_fps = 60
	call_deferred("_run")


func _run() -> void:
	if str(opts["scenario"]) == "clients":
		await _scenario_external_clients()
	elif str(opts["scenario"]) == "load":
		await _scenario_ten_clients(str(opts["drop"]) == "1")
	else:
		await _scenario_resume_success()
		await _scenario_expired_and_bad_token()
		await _scenario_ten_clients(true)
	if failures.is_empty():
		print("PASS reconnect match (%d checks)" % checks)
		quit(0)
	else:
		for f in failures:
			printerr("FAIL " + f)
		quit(1)


# ---------------- scenario 1 ----------------

func _scenario_resume_success() -> void:
	print("TEST scenario 1: resume within grace")
	var port := 27130
	var server := _start_server(port, 5.0, 2)
	server.config.tiebreak_time = 60.0
	server.config.sudden_death_time = 45.0
	await _wait(0.3)

	var client := NetClient.ensure(root)
	client.auto_play = true
	client.auto_hero = &"morrow"
	client.reconnect_retry_ms = 2000
	client.reconnect_grace_ms = 30000
	client.connect_to(HOST, port)
	_check(await _wait_until(func() -> bool: return _client_arena(client) != null, 20.0),
			"scenario 1: client Arena created")
	_check(await _wait_until(func() -> bool: return server.state == GameServer.State.PLAYING, 10.0),
			"scenario 1: server PLAYING")
	var arena := _client_arena(client)
	if arena == null:
		await _end_server(server, client)
		return
	var token := client.resume_token
	_check(token != 0, "scenario 1: WELCOME carries a nonzero token")
	var slot := client.slot

	await _wait(3.0)
	_check(server.room != null and server.room.arena != null, "scenario 1: room alive")
	if server.room == null or server.room.arena == null:
		_end_server(server, client)
		return
	var nid := int(server.room.slot_net.get(slot, 0))
	var hero = server.room.arena.by_net_id.get(nid)
	_check(hero is Hero and (hero as Hero).is_player, "scenario 1: hero starts human-controlled")

	var tick_before := client.last_tick
	var snaps := [0]
	client.snapshot.connect(func(_b: PackedByteArray) -> void: snaps[0] += 1)

	client.peer.close()
	_check(await _wait_until(func() -> bool: return client.reconnecting, 3.0),
			"scenario 1: client enters reconnect state")
	_check(_client_arena(client) != null, "scenario 1: Arena kept during reconnect")
	_check(client.send_move(Vector2.RIGHT) != OK,
			"scenario 1: game commands are suppressed while reconnecting")
	_check(await _wait_until(func() -> bool: return _client_resumed(client), 12.0),
			"scenario 1: client resumed")
	_check(server.resume_ok == 1, "scenario 1: server resume_ok == 1")
	var has_resume_log := false
	for line in server.resume_events:
		if line.begins_with("resume slot="):
			has_resume_log = true
	_check(has_resume_log, "scenario 1: server logged resume slot=")
	_check(slot == client.slot, "scenario 1: resumed into the same slot")
	hero = server.room.arena.by_net_id.get(nid)
	_check(hero is Hero and (hero as Hero).is_player and not (hero as Hero).autopilot,
			"scenario 1: hero back under human control")
	_check(server.room.human_slots.has(slot), "scenario 1: room slot is human again")

	# The resumed peer must carry commands and snapshots on the new connection.
	var pos0: Vector2 = (hero as Hero).position if hero is Hero else Vector2.ZERO
	var tick_resumed := client.last_tick
	for i in 24:
		client.send_move(Vector2.RIGHT)
		await _wait(0.05)
	_check(snaps[0] > 0, "scenario 1: snapshots received after resume")
	_check(client.last_tick > tick_resumed, "scenario 1: snapshot tick advanced after resume")
	if hero is Hero and (hero as Hero).alive:
		if (hero as Hero).position.distance_to(pos0) <= 20.0:
			_fail("scenario 1: commands did not move the resumed hero")
		else:
			_check(true, "scenario 1: commands move the resumed hero")
	_check(client.last_tick > tick_before, "scenario 1: match clock advanced")

	_check(await _wait_until(func() -> bool: return server.state == GameServer.State.POST_MATCH, 90.0),
			"scenario 1: match reaches POST_MATCH")
	_check(await _wait_until(func() -> bool: return _client_saw_over(client), 10.0),
			"scenario 1: client sees MATCH_OVER")
	await _end_server(server, client)


# ---------------- scenario 2 + 3 ----------------

func _scenario_expired_and_bad_token() -> void:
	print("TEST scenario 2: grace expiry")
	var port := 27131
	var server := _start_server(port, 5.0, 1)
	server.config.tiebreak_time = 300.0
	server.config.sudden_death_time = 240.0
	await _wait(0.3)

	var client := NetClient.ensure(root)
	client.auto_play = true
	client.auto_hero = &"morrow"
	client.reconnect_retry_ms = 60000
	client.reconnect_grace_ms = 30000
	client.connect_to(HOST, port)
	_check(await _wait_until(func() -> bool: return _match_started(client, server), 20.0),
			"scenario 2: match started")
	if _client_arena(client) == null:
		await _end_server(server, client)
		return
	var token := client.resume_token
	client.peer.close()
	_check(await _wait_until(func() -> bool: return client.reconnecting, 3.0),
			"scenario 2: client enters reconnect state")

	await _wait(6.0)
	_check(server.grace_expired >= 1, "scenario 2: server grace expired")
	_check(server.state == GameServer.State.PLAYING, "scenario 2: server keeps the bot match running")
	client.connect_resume()
	_check(await _wait_until(func() -> bool: return client.resume_fail_code != 0, 10.0),
			"scenario 2: client got a resume failure")
	_check(client.resume_fail_code == 2, "scenario 2: RESUME_FAIL code 2 (expired)")
	_check(not client.reconnecting and client.api == null, "scenario 2: client tore the link down")
	_check(token != 0, "scenario 2: token was issued")
	_check(await _wait_until(func() -> bool: return _client_arena(client) == null, 5.0),
			"scenario 2: client Arena dropped on expiry")
	_check(await _wait_until(func() -> bool: return _current_scene_path().ends_with("net_lobby.tscn"), 5.0),
			"scenario 2: client returned to the lobby")
	_check(server.api != null and server.peer != null, "scenario 2: server survived the expiry")

	# Scenario 3 reuses the still-running match: a new peer with a bogus token.
	print("TEST scenario 3: unknown token")
	var bad := MiniClient.new()
	bad.label = "bad-token"
	bad.name = "MiniBadToken"
	root.add_child(bad)
	bad.start(HOST, port, 0xDEADBEEF)
	_check(await _wait_until(func() -> bool: return bad.resume_fail_code != 0, 10.0),
			"scenario 3: bogus RESUME answered")
	_check(bad.resume_fail_code == 1, "scenario 3: RESUME_FAIL code 1 (unknown)")
	bad.queue_free()
	await _wait(0.2)
	await _end_server(server, client)


# ---------------- scenario 4 ----------------

func _scenario_ten_clients(with_drop: bool) -> void:
	print("TEST scenario 4: 10 clients, drop=%s" % str(with_drop))
	var port := 27132
	var server := _start_server(port, 10.0, 4)
	server.config.tiebreak_time = 60.0
	server.config.sudden_death_time = 45.0
	await _wait(0.3)
	var wall0 := Time.get_ticks_msec()
	var cpu0 := _cpu_seconds()

	var clients: Array = []
	for i in 10:
		var c := MiniClient.new()
		c.label = "c%d" % i
		c.name = "MiniClient%d" % i
		root.add_child(c)
		clients.append(c)
		c.start(HOST, port)
	_check(await _wait_until(func() -> bool: return server.state == GameServer.State.PLAYING, 20.0),
			"scenario 4: match started")
	_check(await _wait_until(func() -> bool: return _all_flag(clients, "match_started"), 15.0),
			"scenario 4: all clients got MATCH_START")

	await _wait(3.0)
	if with_drop:
		var reconnecting_client = clients[4]
		var token: int = reconnecting_client.token
		var snaps_before: int = reconnecting_client.snapshots
		reconnecting_client.force_drop()
		await _wait(1.0)
		reconnecting_client.begin_resume(token)
		_check(await _wait_until(func() -> bool: return reconnecting_client.resume_ok == 1, 10.0),
				"scenario 4: dropped client resumed")
		_check(await _wait_until(func() -> bool: return reconnecting_client.snapshots > snaps_before, 5.0),
				"scenario 4: resumed client keeps receiving snapshots")
	else:
		await _wait(1.0)

	_check(await _wait_until(func() -> bool: return _all_flag(clients, "match_over"), 90.0),
			"scenario 4: all 10 clients reached MATCH_OVER")
	var all_over := true
	for c in clients:
		if not c.match_over:
			all_over = false
	_check(all_over, "scenario 4: 9 normal + 1 reconnected finished" if with_drop
			else "scenario 4: all 10 normal clients finished")
	if with_drop:
		_check(server.resume_ok == 1 and server.resume_fail == 0, "scenario 4: exactly one resume")
	else:
		_check(server.resume_ok == 0 and server.resume_fail == 0, "scenario 4: no resume without a drop")
	_check(server.send_errors == 0, "scenario 4: server send_errors == 0")
	_check(server.api != null and server.peer != null, "scenario 4: server alive")
	if server.room != null:
		_check(server.room.max_snapshot_bytes <= 1392,
				"scenario 4: snapshot chunk <= MTU (%d B)" % server.room.max_snapshot_bytes)
		_check(server.room.max_snapshot_bytes <= 1306,
				"scenario 4: snapshot chunk <= 48-record budget (%d B)" % server.room.max_snapshot_bytes)
		print("SNAP chunks=%d last=%d max=%dB" %
				[server.room.snapshot_chunks, server.room.last_snapshot_chunks,
				server.room.max_snapshot_bytes])
	_print_load_stats(server, wall0, cpu0)

	for c in clients:
		c.leave_graceful()
	await _wait_until(func() -> bool: return server.peers.is_empty(), 3.0)
	for c in clients:
		c.queue_free()
	await _wait(0.2)
	server.shutdown()
	await _wait(0.3)


# ---------------- external client load (serve.gd in another process) ----------------

func _scenario_external_clients() -> void:
	var host := str(opts["host"])
	var port := int(opts["port"])
	var timeout := float(opts["timeout"])
	print("TEST external clients=10 host=%s port=%d" % [host, port])
	var clients: Array = []
	for i in 10:
		var c := MiniClient.new()
		c.label = "x%d" % i
		c.name = "ExtClient%d" % i
		root.add_child(c)
		clients.append(c)
		c.start(host, port)
	_check(await _wait_until(func() -> bool: return _all_flag(clients, "match_started"), 20.0),
			"external: all clients got MATCH_START")
	_check(await _wait_until(func() -> bool: return _all_flag(clients, "match_over"), timeout),
			"external: all clients reached MATCH_OVER")
	var snaps := 0
	for c in clients:
		snaps += int(c.snapshots)
	print("LOADTEST clients=10 match_over=%d snapshots=%d" %
			[1 if _all_flag(clients, "match_over") else 0, snaps])
	for c in clients:
		c.queue_free()
	await _wait(0.2)

func _start_server(port: int, grace: float, speed: int) -> GameServer:
	var server := GameServer.new()
	server.port = port
	server.server_name = "reconnect-match-test"
	server.reconnect_grace = grace
	server.sim_substeps = speed
	root.add_child(server)
	return server


func _end_server(server: GameServer, client: NetClient) -> void:
	if client.loader != null:
		client.loader._post_timer = -1.0
	client.disconnect_from()
	await _wait(0.25)
	server.shutdown()
	await _wait(0.25)


func _client_arena(client: NetClient) -> Arena:
	if client == null or client.loader == null:
		return null
	var a := client.loader.arena
	return a if a != null and is_instance_valid(a) else null


func _current_scene_path() -> String:
	var scene := current_scene
	return scene.scene_file_path if scene != null else ""


func _client_saw_over(client: NetClient) -> bool:
	var a := _client_arena(client)
	return a == null or a.over


func _client_resumed(client: NetClient) -> bool:
	return client.resume_fail_code == 0 and not client.reconnecting and client.online \
			and client.last_tick > 0


func _match_started(client: NetClient, server: GameServer) -> bool:
	return _client_arena(client) != null and server.state == GameServer.State.PLAYING


func _all_flag(nodes: Array, property: String) -> bool:
	for n in nodes:
		if not bool(n.get(property)):
			return false
	return true


func _check(ok: bool, msg: String) -> void:
	checks += 1
	if ok:
		print("PASS %s" % msg)
	else:
		_fail(msg)


func _fail(msg: String) -> void:
	failures.append(msg)
	printerr("FAIL " + msg)


func _wait_until(cond: Callable, timeout: float) -> bool:
	var t := 0.0
	while t < timeout:
		if bool(cond.call()):
			return true
		await _wait(0.05)
		t += 0.05
	return bool(cond.call())


func _wait(seconds: float) -> void:
	await create_timer(seconds).timeout


func _print_load_stats(server: GameServer, wall0: int, cpu0: float) -> void:
	var now := Time.get_ticks_msec()
	var wall := maxf((now - wall0) / 1000.0, 0.001)
	var cpu := (_cpu_seconds() - cpu0) / wall
	var st := server.stats()
	print("LOADTEST clients=10 state=%s tick=%d sent=%dB/%dpkt err=%d matches=%d resume=%d/%d grace_expired=%d wall=%.1fs cpu=%.2fcore rss=%.1fMB" % [
		st["state"], int(st["tick"]), int(st["bytes_sent"]), int(st["packets_sent"]),
		int(st["send_errors"]), int(st["matches"]), int(st["resume_ok"]), int(st["resume_fail"]),
		int(st["grace_expired"]), wall, cpu, _rss_mb()])


func _rss_mb() -> float:
	var parts := _read_proc("/proc/%d/statm" % OS.get_process_id()).split(" ", false)
	if parts.size() < 2:
		return 0.0
	return float(int(parts[1])) * 4096.0 / (1024.0 * 1024.0)


func _cpu_seconds() -> float:
	var txt := _read_proc("/proc/%d/stat" % OS.get_process_id())
	var close := txt.rfind(")")
	if close < 0:
		return 0.0
	var parts := txt.substr(close + 2).split(" ", false)
	if parts.size() < 13:
		return 0.0
	return (float(int(parts[11])) + float(int(parts[12]))) / 100.0


func _read_proc(path: String) -> String:
	var out: Array = []
	if OS.execute("cat", [path], out) != 0 or out.is_empty():
		return ""
	return str(out[0])
