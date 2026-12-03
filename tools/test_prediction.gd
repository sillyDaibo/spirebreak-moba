extends SceneTree
## Headless check for client-side local hero prediction + smooth reconciliation.
##
##   godot --headless --path . -s tools/test_prediction.gd -- latency_ms=150 port=27215
##   godot --headless --path . -s tools/test_prediction.gd -- latency_ms=0   port=27216
##
## Starts an in-process GameServer (optionally with artificial link latency), connects one
## NetClient, waits for MATCH_START and then holds "move_right". It measures:
##   - frames from input to visible local movement (target <= 2)
##   - average distance between the predicted position and the authoritative server position
##     for the latest applied snapshot tick, after 2 s of movement (target < 40 px)
##   - residual error / jitter after releasing the key (must settle, no rubber band)
##
## The live server position is also printed: with latency_ms=N the server is inherently N ms
## behind the client's input, so the raw difference is roughly move_speed * N/1000 and cannot
## be used to judge prediction quality.

const DEFAULT_PORT := 27215

var opts := {
	"port": str(DEFAULT_PORT),
	"latency_ms": "150",
	"hero": "morrow",
}

var server: GameServer = null
var client: NetClient = null
var failures: Array[String] = []


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"
	Engine.max_fps = 60
	call_deferred("_run")


func _run() -> void:
	var port := int(opts["port"])
	var latency := maxi(0, int(opts["latency_ms"]))
	print("TEST prediction port=%d latency_ms=%d hero=%s" % [port, latency, opts["hero"]])

	server = GameServer.new()
	server.port = port
	server.server_name = "prediction-test"
	server.latency_ms = latency
	root.add_child(server)
	await _wait(0.3)
	if server.api == null:
		_fail("server failed to bind port %d" % port)
		_finish()
		return

	client = NetClient.ensure(root)
	client.auto_play = true
	client.auto_hero = StringName(str(opts["hero"]))
	client.connect_to("127.0.0.1", port)

	var arena: Arena = null
	var t := 0.0
	while t < 20.0:
		if client.loader != null and client.loader.arena != null \
				and is_instance_valid(client.loader.arena) and client.loader.arena.player != null:
			arena = client.loader.arena
			break
		await _wait(0.05)
		t += 0.05
	if arena == null:
		_fail("no client arena / local hero within 20s")
		_finish()
		return

	# Let the first snapshots establish the authoritative state.
	await _wait(1.0)
	if server.room == null or server.room.arena == null:
		_fail("server room missing after MATCH_START")
		_finish()
		return
	var hero_net := arena.player.net_id
	var authority: Unit = server.room.arena.by_net_id.get(hero_net)
	if authority == null:
		_fail("server has no hero net_id=%d" % hero_net)
		_finish()
		return

	var start_pos := arena.player.position
	Input.action_press("move_right")
	var frames := -1
	var frame_t := 0.0
	for i in 12:
		await process_frame
		frame_t += get_root().get_process_delta_time()
		if arena.player.position.distance_to(start_pos) > 0.5:
			frames = i + 1
			break
	if frames < 0:
		_fail("local hero did not move within 12 frames")
		Input.action_release("move_right")
		_finish()
		return

	# Keep moving: wait until 2 s after the input started, then sample one second.
	await _wait(maxf(2.0 - frame_t, 0.0))
	var sum_auth := 0.0
	var sum_live := 0.0
	var samples := 0
	var sample_end := Time.get_ticks_msec() + 600
	while Time.get_ticks_msec() < sample_end:
		await process_frame
		sum_auth += arena.player.position.distance_to(arena._pred_server_pos)
		sum_live += arena.player.position.distance_to(authority.position)
		samples += 1
	if samples == 0:
		_fail("no samples collected")
		Input.action_release("move_right")
		_finish()
		return
	var avg_auth := sum_auth / samples
	var avg_live := sum_live / samples

	# Release the key and verify convergence without jitter.
	Input.action_release("move_right")
	await _wait(1.0)
	var settle_sum := 0.0
	var settle_n := 0
	var lo := INF
	var hi := -INF
	var settle_end := Time.get_ticks_msec() + 400
	while Time.get_ticks_msec() < settle_end:
		await process_frame
		var p := arena.player.position
		settle_sum += p.distance_to(arena._pred_server_pos)
		lo = minf(lo, p.x)
		hi = maxf(hi, p.x)
		settle_n += 1
	var settle_err := settle_sum / maxi(settle_n, 1)
	var jitter := hi - lo

	print("TEST prediction frames=%d avg_authority_error=%.1fpx avg_live_error=%.1fpx settle_error=%.1fpx jitter=%.2fpx samples=%d" %
			[frames, avg_auth, avg_live, settle_err, jitter, samples])

	if frames > 2:
		_fail("movement started after %d frames (target <= 2)" % frames)
	if avg_auth >= 40.0:
		_fail("average authority error %.1fpx >= 40px" % avg_auth)
	if settle_err >= 10.0:
		_fail("did not converge after stop: %.1fpx >= 10px" % settle_err)
	if jitter >= 5.0:
		_fail("residual jitter %.2fpx >= 5px" % jitter)

	_finish()


func _finish() -> void:
	Input.action_release("move_right")
	if client != null:
		client.disconnect_from()
	if server != null:
		server.shutdown()
	await _wait(0.3)
	if failures.is_empty():
		print("PASS prediction latency_ms=%s frames ok, error < 40px, converged" % opts["latency_ms"])
		quit(0)
	else:
		for f in failures:
			printerr("FAIL " + f)
		quit(1)


func _fail(text: String) -> void:
	failures.append(text)
	printerr("FAIL " + text)


func _wait(seconds: float) -> void:
	if seconds <= 0.0:
		return
	await create_timer(seconds).timeout
