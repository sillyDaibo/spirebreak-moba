extends SceneTree
## Headless regression for the reconnect crash: SceneMultiplayer.poll() dispatches signals
## synchronously, so a REJECT / connection failure / server disconnect handler must not tear
## the peer down while poll() is still on the stack (that crashed with signal 11).
##
##   godot --headless --path . -s tools/test_reconnect.gd -- port=27115
##   godot --headless --path . -s tools/test_reconnect.gd -- host=127.0.0.1 port=27115 cycles=20
##
## It starts an in-process GameServer, runs 20 connect/disconnect cycles, one closed-port
## failure, then 10 reconnects during the server's POST_MATCH window (each one receives
## REJECT 4 and immediately disconnects from the signal handler).

const DEFAULT_PORT := 27115

var opts := {
	"host": "127.0.0.1",
	"port": str(DEFAULT_PORT),
	"cycles": "20",
	"reject-cycles": "10",
}

var client: NetClient = null
var server: GameServer = null
var rejects := 0
var failures: Array[String] = []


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
	var cycles := maxi(1, int(opts["cycles"]))
	var reject_cycles := maxi(1, int(opts["reject-cycles"]))
	print("TEST reconnect host=%s port=%d cycles=%d reject_cycles=%d" %
			[host, port, cycles, reject_cycles])

	server = GameServer.new()
	server.port = port
	server.server_name = "reconnect-test"
	root.add_child(server)
	await _wait(0.25)
	if server.api == null:
		push_error("TEST server failed to bind %d" % port)
		quit(1)
		return

	client = NetClient.ensure(root)
	client.auto_play = false
	client.rejected.connect(_on_rejected)

	var objects_before := Performance.get_monitor(Performance.OBJECT_COUNT)

	for i in cycles:
		if not await _connect(host, port, 3.0):
			_fail("normal cycle %d: connect failed" % (i + 1))
			break
		client.disconnect_from()
		if not await _wait_client_closed(1.5):
			_fail("normal cycle %d: client did not close" % (i + 1))
			break
		if not await _wait_server_empty(1.5):
			_fail("normal cycle %d: server slot leaked" % (i + 1))
			break
	if failures.is_empty():
		print("PASS reconnect %dx" % cycles)

	# Closed port: ENet fails asynchronously; _on_connection_failed must tear down safely.
	var closed_port := port + 1 if port < 65500 else port - 1
	client.connect_to(host, closed_port)
	await _wait(0.1)
	var failed := false
	var t := 0.0
	while t < 8.0:
		if not client.connecting and client.api == null:
			failed = true
			break
		await _wait(0.05)
		t += 0.05
	if failed:
		print("PASS closed port %d fails gracefully" % closed_port)
	else:
		_fail("closed port %d did not fail within 8s" % closed_port)
	await _wait(0.1)

	# PLAYING: every new peer is REJECTed and dropped. The test handler calls
	# disconnect_from() synchronously from the rejected signal, i.e. the original crash path.
	# (POST_MATCH now accepts and defers the welcome instead, so PLAYING is the reject path.)
	server.state = GameServer.State.PLAYING
	server._post_timer = 0.0
	var reject_ok := 0
	for i in reject_cycles:
		var before := rejects
		client.connect_to(host, port)
		await _wait(0.05)
		var rt := 0.0
		while rejects == before and rt < 3.0:
			await _wait(0.05)
			rt += 0.05
		if rejects == before:
			_fail("reject cycle %d: no REJECT within 3s" % (i + 1))
			break
		reject_ok += 1
		# The server kicks rejected peers after 500ms; our client may already be torn down.
		await _wait(0.55)
		if not await _wait_client_closed(1.0):
			_fail("reject cycle %d: client did not close" % (i + 1))
			break
	if failures.is_empty():
		print("PASS in-match reject %dx" % reject_ok)

	server.state = GameServer.State.LOBBY
	server._post_timer = 0.0
	client.disconnect_from()
	await _wait(0.2)
	server.shutdown()
	await _wait(0.2)

	var objects_after := Performance.get_monitor(Performance.OBJECT_COUNT)
	print("TEST objects before=%d after=%d delta=%d" % [objects_before, objects_after, objects_after - objects_before])
	print("TEST alive client_api=%s server_api=%s rejects=%d" %
			[str(client.api), str(server.api), rejects])

	if failures.is_empty():
		print("PASS all reconnect tests")
		quit(0)
	else:
		for f in failures:
			printerr("FAIL " + f)
		quit(1)


func _on_rejected(_code: int) -> void:
	rejects += 1
	# This is exactly what the lobby / reconnect path does, from inside api.poll().
	client.disconnect_from()


func _connect(host: String, port: int, timeout: float) -> bool:
	client.connect_to(host, port)
	var t := 0.0
	while t < timeout:
		if client.online:
			return true
		if client.api == null and not client.connecting:
			return false
		await _wait(0.05)
		t += 0.05
	return false


func _wait_client_closed(timeout: float) -> bool:
	var t := 0.0
	while t < timeout:
		if client.api == null and not client.connecting:
			return true
		await _wait(0.02)
		t += 0.02
	return false


func _wait_server_empty(timeout: float) -> bool:
	var t := 0.0
	while t < timeout:
		if server.peers.is_empty():
			return true
		await _wait(0.02)
		t += 0.02
	return false


func _wait(seconds: float) -> void:
	await create_timer(seconds).timeout


func _fail(text: String) -> void:
	failures.append(text)
	printerr("FAIL " + text)
