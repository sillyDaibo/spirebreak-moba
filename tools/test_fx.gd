extends SceneTree
## Headless FX replication check: one in-process server + one auto-playing client.
## Runs ~30 seconds of game time, then compares the FX events the Arena emitted with the
## ones the client decoded. Unreliable FX is allowed to drop, so the bar is a ratio.
##
##   godot --headless --path . -s tools/test_fx.gd -- port=27125 seconds=30
##
## Also asserts every replayed Projectile / AreaFx is in fx_only mode (no damage path).

const DEFAULT_PORT := 27125

var opts := {
	"host": "127.0.0.1",
	"port": str(DEFAULT_PORT),
	"seconds": "30",
	"min-ratio": "0.5",
}

var server: GameServer = null
var client: NetClient = null
var watched_arena: Arena = null

var server_shots := 0
var server_casts := 0
var server_impacts := 0
var client_shots := 0
var client_casts := 0
var client_impacts := 0
var fx_nodes_seen := 0
var fx_nodes_unsafe := 0
var match_over := false
var failures: Array[String] = []
var _cast_t := 1.5
var _area_injected := false


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"
	call_deferred("_run")


func _run() -> void:
	var host := str(opts["host"])
	var port := int(opts["port"])
	var seconds := float(opts["seconds"])
	var min_ratio := float(opts["min-ratio"])
	print("TEST fx server=%s:%d seconds=%.0f" % [host, port, seconds])

	server = GameServer.new()
	server.port = port
	server.server_name = "fx-test"
	root.add_child(server)
	await _wait(0.25)
	if server.api == null:
		_fail("server failed to bind %d" % port)
		_finish()
		return

	client = NetClient.ensure(root)
	client.auto_play = true
	client.auto_hero = &"lumi"
	client.shot_fx.connect(_on_client_shot)
	client.cast_fx.connect(_on_client_cast)
	client.impact_fx.connect(_on_client_impact)
	client.match_over.connect(_on_match_over)
	client.connect_to(host, port)

	var t := 0.0
	while t < 8.0 and not client.online:
		await _wait(0.05)
		t += 0.05
	if not client.online:
		_fail("client did not connect")
		_finish()
		return

	# Hook the server the moment the room exists so no FX event is missed.
	t = 0.0
	while t < 8.0 and server.room == null:
		await _wait(0.05)
		t += 0.05
	if server.room == null or server.room.arena == null:
		_fail("match did not start")
		_finish()
		return
	watched_arena = server.room.arena
	watched_arena.net_fx.connect(_on_server_fx)

	t = 0.0
	while t < seconds + 12.0:
		await _wait(0.05)
		t += 0.05
		if client.arena != null and is_instance_valid(client.arena):
			_count_fx_nodes(client.arena)
			# Area skills are rare before level 3-4, so inject one harmless server-side
			# AreaFx to guarantee the CAST_FX path is exercised deterministically.
			if not _area_injected and watched_arena.time > 2.0 and not watched_arena.heroes.is_empty():
				_area_injected = true
				var h: Hero = watched_arena.heroes[0]
				watched_arena.spawn_area(h, "volley", h.position + Vector2(200.0, 0.0), 140.0,
						{"duration": 1.5, "tick": 0.5, "dmg": 0.0})
			_cast_t += 0.05
			if _cast_t >= 1.5:
				_cast_t = 0.0
				# Lumi's Star Snare (slot 1) is a point area with a 10s cooldown; repeated
				# attempts guarantee the CAST_FX path runs even if the bots stay passive.
				var p := client.arena.player
				if p != null:
					client.send_skill_up(1)
					client.send_cast(1, {"point": p.position + Vector2(220.0, 0.0)})
			if client.arena.time >= seconds:
				break
		if match_over:
			break

	_check_counts(min_ratio)
	_finish()


func _on_server_fx(event_type: int, _data: Dictionary) -> void:
	match event_type:
		NetProtocol.EVENT_SHOT:
			server_shots += 1
		NetProtocol.EVENT_CAST_FX:
			server_casts += 1
		NetProtocol.EVENT_IMPACT:
			server_impacts += 1


func _on_client_shot(_data: Dictionary) -> void:
	client_shots += 1


func _on_client_cast(_data: Dictionary) -> void:
	client_casts += 1


func _on_client_impact(_data: Dictionary) -> void:
	client_impacts += 1


func _on_match_over(_data: Dictionary) -> void:
	match_over = true


func _count_fx_nodes(a: Arena) -> void:
	for n in a.fx_nodes:
		if not is_instance_valid(n):
			continue
		if n is Projectile or n is AreaFx:
			fx_nodes_seen += 1
			if not bool(n.get("fx_only")):
				fx_nodes_unsafe += 1


func _check_counts(min_ratio: float) -> void:
	print("TEST emitted shots=%d cast_fx=%d impacts=%d" % [server_shots, server_casts, server_impacts])
	print("TEST received shots=%d cast_fx=%d impacts=%d ratio=%.2f" %
			[client_shots, client_casts, client_impacts, min_ratio])
	print("TEST fx_nodes seen=%d unsafe=%d" % [fx_nodes_seen, fx_nodes_unsafe])
	if server_shots == 0:
		_fail("server emitted no SHOT")
	if server_casts == 0:
		_fail("server emitted no CAST_FX")
	if server_impacts == 0:
		_fail("server emitted no IMPACT")
	if client_shots == 0 or client_shots < int(server_shots * min_ratio):
		_fail("client missed too many SHOT (%d/%d)" % [client_shots, server_shots])
	if client_casts == 0 or client_casts < int(server_casts * min_ratio):
		_fail("client missed too many CAST_FX (%d/%d)" % [client_casts, server_casts])
	if client_impacts == 0 or client_impacts < int(server_impacts * min_ratio):
		_fail("client missed too many IMPACT (%d/%d)" % [client_impacts, server_impacts])
	if fx_nodes_seen == 0:
		_fail("client replayed no Projectile/AreaFx")
	if fx_nodes_unsafe != 0:
		_fail("%d FX nodes could run the damage path" % fx_nodes_unsafe)


func _finish() -> void:
	if client != null:
		client.disconnect_from()
	if server != null:
		server.shutdown()
	await _wait(0.2)
	if failures.is_empty():
		print("PASS fx replication")
		quit(0)
	else:
		for f in failures:
			printerr("FAIL " + f)
		quit(1)


func _wait(seconds: float) -> void:
	await create_timer(seconds).timeout


func _fail(text: String) -> void:
	failures.append(text)
	printerr("FAIL " + text)
