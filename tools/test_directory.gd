extends SceneTree
## End-to-end test for tools/directory.gd and the room-side quick-match wiring.
##
##   godot --headless --path . -s tools/test_directory.gd
##
## Phases:
##   1. start a directory (idle=5 queue_timeout=2 cap=3, room ports 27400-27410)
##   2. POST /rooms, wait for /internal/room-ready (room appears in /rooms)
##   3. three clients POST /queue, receive the same room, connect with tools/fake_client.gd
##      and MATCH_START must arrive without anyone pressing READY (expected_players path)
##   4. a human joins/leaves a lobby room; idle+grace later its process is gone and its UDP
##      port is free (PLAYING rooms are never reaped by contract, so this uses LOBBY)
##   5. restart with cap=1: the second POST /rooms must return 503 capacity
##   6. the directory stays healthy after repeated requests (no crash / socket leak)

const DIR_PORT := 27499
const DIR_PORT_2 := 27498
const ROOM_PORTS := "27400-27410"
const ROOM_PORTS_2 := "27420-27430"
const SECRET := "testsecret"
const IDLE_S := 5
const QUEUE_TIMEOUT_S := 2

var failures: Array[String] = []
var base_url := ""
var proj := ""
var godot := ""
var dir_pid := 0
var dir2_pid := 0
var _log_seq := 0
var _logs: Array[String] = []
var dir_data_a := ""
var dir_data_b := ""


func _initialize() -> void:
	proj = ProjectSettings.globalize_path("res://").trim_suffix("/")
	godot = OS.get_executable_path()
	call_deferred("_run")


func _run() -> void:
	print("TEST directory proj=%s godot=%s" % [proj, godot])
	dir_data_a = "/tmp/opencode/dir-test-%d-a.json" % OS.get_process_id()
	dir_data_b = "/tmp/opencode/dir-test-%d-b.json" % OS.get_process_id()
	base_url = "http://127.0.0.1:%d" % DIR_PORT
	var dir_log := _tmp_log("directory-a")
	dir_pid = _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/directory.gd", "--",
			"port=%d" % DIR_PORT, "ports=" + ROOM_PORTS, "cap=3", "idle=%d" % IDLE_S,
			"queue_timeout=%d" % QUEUE_TIMEOUT_S, "public_host=127.0.0.1",
			"data=" + dir_data_a, "secret=" + SECRET], dir_log)
	if dir_pid <= 0:
		_fail("could not start directory")
		_finish()
		return
	if not await _wait_health(8.0):
		_fail("directory /health never became ready")
		_finish()
		return
	_check(true, "directory health ok")

	# ---------------------------------------------------------------- phase 1
	var created := await _http("POST", "/rooms", {"name": "manual"})
	_check(int(created.get("status", 0)) == 201, "POST /rooms -> 201 (got %d)" % int(created.get("status", 0)))
	var manual: Dictionary = created.get("data", {})
	_check(str(manual.get("code", "")).length() == 4, "room code is 4 chars: %s" % str(manual.get("code", "")))
	var ready_room := await _wait_room(str(manual.get("code", "")), 5.0)
	_check(not ready_room.is_empty(), "room registered within 5s: %s" % str(ready_room.get("code", "")))
	if not ready_room.is_empty():
		_check(str(ready_room.get("host", "")) == "127.0.0.1", "public host returned")
		_check(int(ready_room.get("state", "")) == 0 or str(ready_room.get("state", "")) == "LOBBY",
				"room state is LOBBY")

	# ---------------------------------------------------------------- phase 2
	var tickets: Array[String] = []
	for i in 3:
		var q := await _http("POST", "/queue", {"name": "p%d" % i})
		_check(int(q.get("status", 0)) == 200, "POST /queue #%d -> 200" % i)
		tickets.append(str(q.get("data", {}).get("ticket", "")))
	_check(tickets.size() == 3 and tickets[0].length() == 32, "queue tickets are 32 hex chars")

	var matched: Array = [null, null, null]
	var deadline := Time.get_ticks_msec() + 12000
	while Time.get_ticks_msec() < deadline:
		var all_matched := true
		for i in tickets.size():
			if matched[i] != null:
				continue
			var st := await _http("GET", "/queue/" + tickets[i])
			var data: Dictionary = st.get("data", {})
			if str(data.get("state", "")) == "matched":
				matched[i] = data.get("room", {})
			else:
				all_matched = false
		if all_matched:
			break
		await _wait(0.4)
	_check(matched[0] != null and matched[1] != null and matched[2] != null,
			"all 3 tickets matched")
	if matched[0] == null or matched[1] == null or matched[2] == null:
		_finish()
		return
	var room0: Dictionary = matched[0]
	_check(str(matched[1].get("code", "")) == str(room0.get("code", ""))
			and str(matched[2].get("code", "")) == str(room0.get("code", "")),
			"all tickets point at the same room %s" % str(room0.get("code", "")))
	var room_port := int(room0.get("port", 0))
	var room_host := str(room0.get("host", "127.0.0.1"))
	_check(room_port >= 27400 and room_port <= 27410, "matched room uses the test port pool (%d)" % room_port)

	# Load the matched room into /rooms before the clients connect.
	var listed := await _wait_room(str(room0.get("code", "")), 5.0)
	_check(not listed.is_empty(), "quick-match room registered")

	var fake_logs: Array[String] = []
	var fake_pids: Array[int] = []
	for i in 3:
		var log_path := _tmp_log("fake-%d" % i)
		var pid := _spawn_logged(godot,
				["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
				"host=%s" % room_host, "port=%d" % room_port, "auto=0", "timeout=40",
				"exit_ms=6000", "name=dir%d" % i], log_path)
		fake_logs.append(log_path)
		fake_pids.append(pid)
	_check(fake_pids[0] > 0 and fake_pids[1] > 0 and fake_pids[2] > 0, "3 fake clients spawned")

	var started := await _wait_logs(fake_logs, "FAKE MATCH_START", 16.0)
	_check(started, "MATCH_START reached without READY (expected_players auto-start)")
	if started:
		var slots := {}
		for i in fake_logs.size():
			var txt := _read_log(fake_logs[i])
			for line in txt.split("\n"):
				if line.contains("FAKE welcome slot="):
					var piece := line.split("slot=", true, 1)
					if piece.size() > 1:
						slots[int(piece[1].split(" ", true, 1)[0])] = true
		_check(slots.size() == 3, "3 distinct welcome slots in the same room: %s" % str(slots.keys()))

	var all_left := await _wait_pids_gone(fake_pids, 15.0)
	_check(all_left, "fake clients disconnected gracefully")
	for pid in fake_pids:
		if pid > 0 and _alive(pid):
			OS.kill(pid)

	# ---------------------------------------------------------------- phase 3: reap
	# PLAYING rooms are never reaped by contract, so the idle test uses a room that a human
	# joins and leaves while it is still in the lobby.
	var lobby_created := await _http("POST", "/rooms", {"name": "idle-lobby"})
	_check(int(lobby_created.get("status", 0)) == 201, "idle-test room created")
	var lobby_room: Dictionary = lobby_created.get("data", {})
	var lobby_code := str(lobby_room.get("code", ""))
	var lobby_port := int(lobby_room.get("port", 0))
	var lobby_ready := await _wait_room(lobby_code, 5.0)
	_check(not lobby_ready.is_empty(), "idle-test room registered")
	var lobby_pid := _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
			"host=%s" % room_host, "port=%d" % lobby_port, "auto=0", "timeout=20",
			"exit_ms=3000", "name=idle"], _tmp_log("idle-leave"))
	_check(await _wait_pids_gone([lobby_pid], 10.0), "lobby client disconnected")
	var spawn_info := _parse_spawn_log(_read_log(dir_log), lobby_code)
	var room_pid := int(spawn_info.get("pid", 0))
	_check(room_pid > 0, "directory log has the idle room pid (%d)" % room_pid)
	var reap_line := await _wait_reap(dir_log, lobby_code, float(IDLE_S) + 8.0)
	_check(reap_line != "", "idle lobby room was reaped after idle+grace (port %d)" % lobby_port)
	if room_pid > 0:
		_check(not _alive(room_pid), "room process %d is gone" % room_pid)
	var rooms_now := await _http("GET", "/rooms")
	var codes: Array = []
	for r in rooms_now.get("data", {}).get("rooms", []):
		codes.append(str(r.get("code", "")))
	_check(not codes.has(lobby_code), "reaped room is no longer listed")
	if room_pid > 0 and not _alive(room_pid):
		var probe := ENetMultiplayerPeer.new()
		var bind_err := probe.create_server(lobby_port, 1)
		_check(bind_err == OK, "UDP port %d is free after reap" % lobby_port)
		probe.close()

	# ---------------------------------------------------------------- phase 4: capacity
	dir2_pid = _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/directory.gd", "--",
			"port=%d" % DIR_PORT_2, "ports=" + ROOM_PORTS_2, "cap=1", "idle=30",
			"queue_timeout=20", "public_host=127.0.0.1", "data=" + dir_data_b,
			"secret=" + SECRET],
			_tmp_log("directory-b"))
	var old_base := base_url
	base_url = "http://127.0.0.1:%d" % DIR_PORT_2
	if not await _wait_health(8.0):
		_fail("capacity directory did not become ready")
	else:
		var first := await _http("POST", "/rooms", {"name": "cap-one"})
		_check(int(first.get("status", 0)) == 201, "cap=1: first room -> 201")
		var second := await _http("POST", "/rooms", {"name": "cap-two"})
		_check(int(second.get("status", 0)) == 503
				and str(second.get("data", {}).get("error", "")) == "capacity",
				"cap=1: second room -> 503 capacity (got %d/%s)" % [
					int(second.get("status", 0)), str(second.get("data", {}).get("error", ""))])

	# ---------------------------------------------------------------- phase 5: leak check
	base_url = old_base
	var fd_before := _fd_count(dir_pid)
	var healthy := true
	for i in 20:
		var h := await _http("GET", "/health")
		if int(h.get("status", 0)) != 200 or not bool(h.get("data", {}).get("ok", false)):
			healthy = false
	_check(healthy, "directory still healthy after 20 requests")
	await _wait(0.5)
	var fd_after := _fd_count(dir_pid)
	_check(fd_before > 0 and fd_after <= fd_before + 2,
			"directory sockets did not leak (fd %d -> %d)" % [fd_before, fd_after])

	_finish()


# ---------------------------------------------------------------- helpers

func _check(cond: bool, what: String) -> void:
	if cond:
		print("PASS " + what)
	else:
		failures.append(what)
		print("FAIL " + what)


func _fail(what: String) -> void:
	failures.append(what)
	print("FAIL " + what)


func _finish() -> void:
	_kill_logged_rooms("/tmp/opencode")
	for pid in [dir_pid, dir2_pid]:
		if int(pid) > 0 and _alive(int(pid)):
			OS.kill(int(pid))
	for path in [dir_data_a, dir_data_b]:
		if path != "" and FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
	if failures.is_empty():
		print("TEST_DIRECTORY PASS")
		quit(0)
	else:
		print("TEST_DIRECTORY FAIL %d" % failures.size())
		for f in failures:
			print("  - " + f)
		quit(1)


func _wait(seconds: float) -> void:
	await create_timer(seconds).timeout


func _http(method: String, path: String, body: Dictionary = {}) -> Dictionary:
	var req := HTTPRequest.new()
	req.timeout = 5.0
	root.add_child(req)
	var payload := "" if body.is_empty() else JSON.stringify(body)
	var headers := PackedStringArray(["Content-Type: application/json"])
	var m := HTTPClient.METHOD_GET
	if method == "POST":
		m = HTTPClient.METHOD_POST
	elif method == "DELETE":
		m = HTTPClient.METHOD_DELETE
	var err := req.request(base_url + path, headers, m, payload)
	if err != OK:
		req.queue_free()
		return {"status": 0, "data": {"error": "request " + error_string(err)}}
	var result: Array = await req.request_completed
	req.queue_free()
	var code := int(result[1])
	var data := {}
	var raw: PackedByteArray = result[3]
	if raw.size() > 0:
		var parsed = JSON.parse_string(raw.get_string_from_utf8())
		if typeof(parsed) == TYPE_DICTIONARY:
			data = parsed
	return {"status": code, "data": data}


func _wait_health(seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var h := await _http("GET", "/health")
		if int(h.get("status", 0)) == 200:
			return true
		await _wait(0.2)
	return false


func _wait_room(code: String, seconds: float) -> Dictionary:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var r := await _http("GET", "/rooms")
		for room in r.get("data", {}).get("rooms", []):
			if str(room.get("code", "")) == code:
				return room
		await _wait(0.25)
	return {}


func _wait_logs(paths: Array[String], needle: String, seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var all := true
		for p in paths:
			if not _read_log(p).contains(needle):
				all = false
				break
		if all:
			return true
		await _wait(0.3)
	return false


func _spawn_logged(exe: String, args: Array, log_path: String) -> int:
	_logs.append(log_path)
	var parts: Array[String] = []
	parts.append(_sh(exe))
	for a in args:
		parts.append(_sh(str(a)))
	# bash exec()s the real process, so OS.create_process returns the pid we must kill later
	# while stdout/stderr still land in the per-test log file.
	var cmd := "exec " + " ".join(parts) + " >" + _sh(log_path) + " 2>&1"
	return OS.create_process("/bin/bash", ["-c", cmd])


func _sh(s: String) -> String:
	return "'" + s.replace("'", "'\\''") + "'"


func _tmp_log(tag: String) -> String:
	_log_seq += 1
	return "/tmp/opencode/dir-test-%d-%d-%s.log" % [OS.get_process_id(), _log_seq, tag]


func _read_log(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	return FileAccess.get_file_as_string(path)


func _wait_pids_gone(pids: Array[int], seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var alive := false
		for pid in pids:
			if _alive(pid):
				alive = true
				break
		if not alive:
			return true
		await _wait(0.4)
	return false


func _wait_reap(log_path: String, code: String, seconds: float) -> String:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		for line in _read_log(log_path).split("\n"):
			if not line.begins_with("DIR reap"):
				continue
			if line.contains("code=%s " % code):
				return line
		await _wait(0.5)
	return ""


func _parse_spawn_log(text: String, code: String) -> Dictionary:
	for line in text.split("\n"):
		if not line.begins_with("DIR spawn"):
			continue
		var kv := {}
		for part in line.split(" "):
			var eq := part.find("=")
			if eq > 0:
				kv[part.substr(0, eq)] = part.substr(eq + 1)
		if str(kv.get("code", "")) == code:
			return {"pid": int(kv.get("pid", 0)), "port": int(kv.get("port", 0))}
	return {}


func _kill_logged_rooms(_dir: String) -> void:
	for path in _logs:
		for line in _read_log(path).split("\n"):
			if not line.begins_with("DIR spawn"):
				continue
			var kv := {}
			for part in line.split(" "):
				var eq := part.find("=")
				if eq > 0:
					kv[part.substr(0, eq)] = part.substr(eq + 1)
			var pid := int(kv.get("pid", 0))
			if pid > 0 and _alive(pid):
				OS.kill(pid)


func _alive(pid: int) -> bool:
	if pid <= 0:
		return false
	var out: Array = []
	if OS.execute("cat", ["/proc/%d/stat" % pid], out) != 0 or out.is_empty():
		return false
	var txt := str(out[0])
	var close := txt.rfind(")")
	if close < 0:
		return false
	return not txt.substr(close + 2).begins_with("Z")


func _fd_count(pid: int) -> int:
	if pid <= 0:
		return 0
	var out: Array = []
	if OS.execute("bash", ["-c", "ls -1 /proc/%d/fd 2>/dev/null | wc -l" % pid], out) != 0:
		return 0
	return int(str(out[0]).strip_edges())
