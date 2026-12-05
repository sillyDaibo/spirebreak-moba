extends SceneTree
## End-to-end tests for directory room registry, crash respawn, adoption and orphan cleanup.
##
##   godot --headless --path . -s tools/test_respawn.gd
##   godot --headless --path . -s tools/test_respawn.gd -- scenario=1
##
## Scenarios:
##   1. kill -9 a room: directory respawns it on the same code/port, the client RESUME's,
##      the tick continues and the match reaches MATCH_OVER; the checkpoint is removed.
##   2. SIGKILL the directory while the room survives: the new directory adopts the room
##      within 6 s, without spawning a duplicate process.
##   3. restart the directory and kill the room (systemd semantics): the new directory
##      respawns the room from the checkpoint and the client can RESUME.
##   4. four consecutive room crashes: the fourth marks the room dead, frees the port and
##      leaves the directory healthy.
##   5. a restored room with no human for --orphan-timeout=5 is killed, its checkpoint removed
##      and its port freed.
##
## Every scenario uses its own HTTP and UDP ports; checkpoints live under /tmp/opencode.

const SECRET := "respawnsecret"
const HOST := "127.0.0.1"

var failures: Array[String] = []
var proj := ""
var godot := ""
var base_url := ""
var _tmp_root := ""
var _log_seq := 0
var _logs: Array[String] = []
var _pids: Array[int] = []


func _initialize() -> void:
	proj = ProjectSettings.globalize_path("res://").trim_suffix("/")
	godot = OS.get_executable_path()
	call_deferred("_run")


func _run() -> void:
	_tmp_root = "/tmp/opencode/respawn-%d" % OS.get_process_id()
	DirAccess.make_dir_recursive_absolute(_tmp_root)
	var which := "all"
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() == 2 and kv[0] == "scenario":
			which = kv[1]
	if which == "all" or which == "1":
		await _scenario_room_kill()
	if which == "all" or which == "2":
		await _scenario_directory_adopt()
	if which == "all" or which == "3":
		await _scenario_directory_restart()
	if which == "all" or which == "4":
		await _scenario_crash_loop()
	if which == "all" or which == "5":
		await _scenario_orphan()
	if failures.is_empty():
		print("TEST_RESPAWN PASS")
		quit(0)
	else:
		print("TEST_RESPAWN FAIL %d" % failures.size())
		for f in failures:
			print("  - " + f)
		quit(1)


# ---------------------------------------------------------------- scenario 1

func _scenario_room_kill() -> void:
	print("TEST respawn room kill -9")
	var env := await _setup("room-kill", 27599, "27500-27505", ["room_stale=3"])
	if int(env["dir_pid"]) <= 0:
		return
	var room := await _create_room("crash-room")
	if room.is_empty():
		_fail("room-kill: POST /rooms failed")
		await _cleanup(env, [])
		return
	var code := str(room["code"])
	var port := int(room["port"])
	var reg := await _wait_reg(env["data"], code, 5.0)
	_check(not reg.is_empty(), "room-kill: registry recorded the room")
	if reg.is_empty():
		await _cleanup(env, [])
		return
	var old_pid := int(reg["pid"])
	var fake_log := _tmp_log("kill-client")
	var fake_pid := _spawn_fake(port, fake_log, ["auto=1", "start=1", "start_delay=1", "timeout=120"])
	var started := await _wait_log(fake_log, "FAKE MATCH_START", 20.0)
	_check(started, "room-kill: match started")
	var token := _parse_token(_read_log(fake_log))
	_check(token != 0, "room-kill: client owns a token")
	var cp := str(env["cp_dir"]).path_join(str(reg["room_id"]) + ".json")
	var tick_before := await _wait_checkpoint_tick(cp, 540, 30.0)
	_check(tick_before >= 540, "room-kill: checkpoint reached ~10 s (tick=%d)" % tick_before)

	var t0 := Time.get_ticks_msec()
	_check(OS.kill(old_pid) == OK, "room-kill: kill -9 sent to room pid=%d" % old_pid)
	var new_reg := await _wait_new_pid(env["data"], code, old_pid, 8.0)
	var respawn_ms := Time.get_ticks_msec() - t0
	_check(not new_reg.is_empty(), "room-kill: room respawned within 8 s (%d ms)" % respawn_ms)
	_check(respawn_ms <= 8000, "room-kill: respawn latency %d ms <= 8000" % respawn_ms)
	if new_reg.is_empty():
		await _cleanup(env, [fake_pid])
		return
	_check(str(new_reg.get("code", "")) == code, "room-kill: room code unchanged (%s)" % code)
	_check(int(new_reg.get("port", 0)) == port, "room-kill: room port unchanged (%d)" % port)
	_check(int(new_reg.get("pid", 0)) != old_pid, "room-kill: a new process owns the room")
	var listed := await _wait_room(code, 6.0)
	_check(not listed.is_empty(), "room-kill: respawned room is listed in /rooms")
	var rooms_now := await _http("GET", "/rooms")
	var same := 0
	for r in rooms_now.get("data", {}).get("rooms", []):
		if str(r.get("code", "")) == code:
			same += 1
			_check(int(r.get("port", 0)) == port, "room-kill: /rooms advertises the same port")
	_check(same == 1, "room-kill: exactly one entry for the room (got %d)" % same)

	var resume_log := _tmp_log("kill-resume")
	var resume_pid := _spawn_fake(port, resume_log, ["resume_token=%d" % token, "timeout=120",
			"quit_delay=3000"])
	_check(await _wait_log(resume_log, "FAKE RESUME_OK", 20.0),
			"room-kill: client RESUME succeeded")
	_check(await _wait_log(resume_log, "FAKE MATCH_OVER", 90.0),
			"room-kill: match reached MATCH_OVER after the crash")
	var tick_after := _parse_result_tick(_read_log(resume_log))
	_check(tick_after > tick_before, "room-kill: tick continued (%d > %d)" % [tick_after, tick_before])
	_check(await _wait_until(func() -> bool: return not FileAccess.file_exists(cp), 6.0),
			"room-kill: checkpoint removed after MATCH_OVER")
	await _cleanup(env, [fake_pid, resume_pid])


# ---------------------------------------------------------------- scenario 2

func _scenario_directory_adopt() -> void:
	print("TEST respawn directory SIGKILL + room adopt")
	var env := await _setup("adopt", 27598, "27510-27515",
			["room_stale=3", "tiebreak=120", "sudden_death=120"])
	if int(env["dir_pid"]) <= 0:
		return
	var room := await _create_room("adopt-room")
	if room.is_empty():
		_fail("adopt: POST /rooms failed")
		await _cleanup(env, [])
		return
	var code := str(room["code"])
	var port := int(room["port"])
	var reg := await _wait_reg(env["data"], code, 5.0)
	_check(not reg.is_empty(), "adopt: registry recorded the room")
	if reg.is_empty():
		await _cleanup(env, [])
		return
	var old_pid := int(reg["pid"])
	_check(OS.kill(int(env["dir_pid"])) == OK, "adopt: directory SIGKILL sent")
	_check(await _wait_pids_gone([int(env["dir_pid"])], 4.0), "adopt: old directory is gone")
	_check(_alive(old_pid), "adopt: room process survived the directory kill")

	var log2 := _tmp_log("adopt-directory2")
	var t0 := Time.get_ticks_msec()
	var new_pid := await _start_directory(int(env["dir_port"]), str(env["room_ports"]),
			str(env["data"]), str(env["cp_dir"]), log2, ["room_stale=3",
			"tiebreak=120", "sudden_death=120"])
	_check(new_pid > 0, "adopt: new directory is healthy")
	if new_pid <= 0:
		OS.kill(old_pid)
		return
	env["dir_pid"] = new_pid
	env["log"] = log2
	var adopted := await _wait_room(code, 6.0)
	var adopt_ms := Time.get_ticks_msec() - t0
	_check(not adopted.is_empty(), "adopt: room visible again within 6 s (%d ms)" % adopt_ms)
	_check(adopt_ms <= 6000, "adopt: adoption latency %d ms <= 6000" % adopt_ms)
	var reg2 := await _wait_reg(env["data"], code, 3.0)
	_check(not reg2.is_empty() and int(reg2.get("pid", 0)) == old_pid,
			"adopt: registry kept the original pid (%d)" % old_pid)
	_check(_alive(old_pid), "adopt: no duplicate spawn replaced the room")
	var new_log_text := _read_log(log2)
	_check(not new_log_text.contains("DIR spawn"),
			"adopt: new directory never spawned a duplicate room")
	_check(new_log_text.contains("DIR recover rooms=1 adopted=1"),
			"adopt: directory logged rooms=1 adopted=1")
	var rooms_now := await _http("GET", "/rooms")
	var same := 0
	for r in rooms_now.get("data", {}).get("rooms", []):
		if str(r.get("code", "")) == code:
			same += 1
			_check(int(r.get("port", 0)) == port, "adopt: /rooms port unchanged")
	_check(same == 1, "adopt: /rooms has exactly one entry (got %d)" % same)
	await _cleanup(env, [])


# ---------------------------------------------------------------- scenario 3

func _scenario_directory_restart() -> void:
	print("TEST respawn directory restart (room killed with it)")
	var env := await _setup("restart", 27597, "27520-27525", ["room_stale=3"])
	if int(env["dir_pid"]) <= 0:
		return
	var room := await _create_room("restart-room")
	if room.is_empty():
		_fail("restart: POST /rooms failed")
		await _cleanup(env, [])
		return
	var code := str(room["code"])
	var port := int(room["port"])
	var reg := await _wait_reg(env["data"], code, 5.0)
	_check(not reg.is_empty(), "restart: registry recorded the room")
	if reg.is_empty():
		await _cleanup(env, [])
		return
	var old_pid := int(reg["pid"])
	var old_rid := str(reg["room_id"])
	var fake_log := _tmp_log("restart-client")
	var fake_pid := _spawn_fake(port, fake_log, ["auto=1", "start=1", "start_delay=1", "timeout=120"])
	_check(await _wait_log(fake_log, "FAKE MATCH_START", 20.0), "restart: match started")
	var token := _parse_token(_read_log(fake_log))
	_check(token != 0, "restart: client owns a token")
	var cp := str(env["cp_dir"]).path_join(old_rid + ".json")
	var tick_before := await _wait_checkpoint_tick(cp, 120, 20.0)
	_check(tick_before >= 120, "restart: checkpoint exists (tick=%d)" % tick_before)

	# systemd sends SIGTERM to the whole cgroup; simulate the worst case with SIGKILL.
	_check(OS.kill(int(env["dir_pid"])) == OK, "restart: directory killed")
	_check(OS.kill(old_pid) == OK, "restart: room killed with the directory")
	_check(await _wait_pids_gone([int(env["dir_pid"]), old_pid], 5.0),
			"restart: both processes are gone")
	_check(FileAccess.file_exists(cp), "restart: checkpoint survived")

	var new_pid := await _start_directory(int(env["dir_port"]), str(env["room_ports"]),
			str(env["data"]), str(env["cp_dir"]), env["log"], ["room_stale=3"])
	_check(new_pid > 0, "restart: new directory is healthy")
	if new_pid <= 0:
		await _cleanup(env, [fake_pid])
		return
	env["dir_pid"] = new_pid
	var new_reg := await _wait_new_pid(env["data"], code, old_pid, 8.0)
	_check(not new_reg.is_empty(), "restart: room respawned from the registry")
	if new_reg.is_empty():
		await _cleanup(env, [fake_pid])
		return
	_check(str(new_reg.get("code", "")) == code, "restart: room code unchanged")
	_check(int(new_reg.get("port", 0)) == port, "restart: room port unchanged")
	var listed := await _wait_room(code, 6.0)
	_check(not listed.is_empty(), "restart: respawned room is listed")
	_check(await _wait_log_contains(env["log"], "DIR recover rooms=1 adopted=0 respawned=1", 5.0),
			"restart: directory logged adopted=0 respawned=1")

	var resume_log := _tmp_log("restart-resume")
	var resume_pid := _spawn_fake(port, resume_log, ["resume_token=%d" % token, "timeout=120",
			"quit_delay=3000"])
	_check(await _wait_log(resume_log, "FAKE RESUME_OK", 20.0),
			"restart: client RESUME succeeded after the directory restart")
	_check(await _wait_log(resume_log, "FAKE MATCH_OVER", 90.0),
			"restart: match reached MATCH_OVER")
	var tick_after := _parse_result_tick(_read_log(resume_log))
	_check(tick_after > tick_before, "restart: tick continued (%d > %d)" % [tick_after, tick_before])
	_check(await _wait_until(func() -> bool: return not FileAccess.file_exists(cp), 6.0),
			"restart: checkpoint removed after MATCH_OVER")
	await _cleanup(env, [fake_pid, resume_pid])


# ---------------------------------------------------------------- scenario 4

func _scenario_crash_loop() -> void:
	print("TEST respawn crash loop guard")
	var env := await _setup("crash-loop", 27596, "27530-27535",
			["room_stale=3", "tiebreak=120", "sudden_death=120", "orphan_timeout=60"])
	if int(env["dir_pid"]) <= 0:
		return
	var room := await _create_room("crash-loop-room")
	if room.is_empty():
		_fail("crash-loop: POST /rooms failed")
		await _cleanup(env, [])
		return
	var code := str(room["code"])
	var port := int(room["port"])
	var reg := await _wait_reg(env["data"], code, 5.0)
	_check(not reg.is_empty(), "crash-loop: registry recorded the room")
	if reg.is_empty():
		await _cleanup(env, [])
		return
	var fake_log := _tmp_log("loop-client")
	var fake_pid := _spawn_fake(port, fake_log, ["auto=1", "start=1", "start_delay=1", "timeout=60"])
	_check(await _wait_log(fake_log, "FAKE MATCH_START", 20.0), "crash-loop: match started")
	var cp := str(env["cp_dir"]).path_join(str(reg["room_id"]) + ".json")
	_check(await _wait_checkpoint_tick(cp, 30, 15.0) >= 30, "crash-loop: checkpoint exists")

	var pid := int(reg["pid"])
	for i in 4:
		_check(OS.kill(pid) == OK, "crash-loop: kill #%d sent" % (i + 1))
		if i < 3:
			var next_reg := await _wait_new_pid(env["data"], code, pid, 8.0)
			_check(not next_reg.is_empty(), "crash-loop: respawn #%d within 8 s" % (i + 1))
			if next_reg.is_empty():
				break
			pid = int(next_reg["pid"])
			_check(await _wait_room(code, 6.0) != {}, "crash-loop: respawn #%d is listed" % (i + 1))
		else:
			var gone := await _wait_room_gone(env["data"], code, 10.0)
			_check(gone, "crash-loop: room marked dead after the 4th crash")
			_check(not _alive(pid), "crash-loop: dead room process is gone")
			_check(_port_free(port), "crash-loop: UDP port %d was released" % port)
	var health := await _http("GET", "/health")
	_check(int(health.get("status", 0)) == 200, "crash-loop: directory is still healthy")
	await _cleanup(env, [fake_pid])


# ---------------------------------------------------------------- scenario 5

func _scenario_orphan() -> void:
	print("TEST respawn orphan timeout")
	var env := await _setup("orphan", 27595, "27540-27545",
			["room_stale=3", "tiebreak=120", "sudden_death=120", "orphan_timeout=5"])
	if int(env["dir_pid"]) <= 0:
		return
	var room := await _create_room("orphan-room")
	if room.is_empty():
		_fail("orphan: POST /rooms failed")
		await _cleanup(env, [])
		return
	var code := str(room["code"])
	var port := int(room["port"])
	var reg := await _wait_reg(env["data"], code, 5.0)
	_check(not reg.is_empty(), "orphan: registry recorded the room")
	if reg.is_empty():
		await _cleanup(env, [])
		return
	var fake_log := _tmp_log("orphan-client")
	var fake_pid := _spawn_fake(port, fake_log, ["auto=1", "start=1", "start_delay=1", "timeout=60"])
	_check(await _wait_log(fake_log, "FAKE MATCH_START", 20.0), "orphan: match started")
	var cp := str(env["cp_dir"]).path_join(str(reg["room_id"]) + ".json")
	_check(await _wait_checkpoint_tick(cp, 30, 15.0) >= 30, "orphan: checkpoint exists")

	# No human ever comes back: kill the client, then kill the room.
	OS.kill(fake_pid)
	await _wait_pids_gone([fake_pid], 3.0)
	var old_pid := int(reg["pid"])
	_check(OS.kill(old_pid) == OK, "orphan: room killed")
	var new_reg := await _wait_new_pid(env["data"], code, old_pid, 8.0)
	_check(not new_reg.is_empty(), "orphan: room restored from the checkpoint")
	if new_reg.is_empty():
		await _cleanup(env, [])
		return
	_check(await _wait_room(code, 6.0) != {}, "orphan: restored room is listed")
	var t0 := Time.get_ticks_msec()
	var gone := await _wait_room_gone(env["data"], code, 12.0)
	var orphan_ms := Time.get_ticks_msec() - t0
	_check(gone, "orphan: room removed after the 5 s orphan timeout (%d ms)" % orphan_ms)
	_check(not FileAccess.file_exists(cp), "orphan: checkpoint removed")
	_check(_port_free(port), "orphan: UDP port %d was released" % port)
	await _cleanup(env, [])


# ---------------------------------------------------------------- environment

func _setup(tag: String, dir_port: int, room_ports: String, extra: Array) -> Dictionary:
	var base := _tmp_root.path_join(tag)
	var cp_dir := base.path_join("rooms")
	DirAccess.make_dir_recursive_absolute(cp_dir)
	var data := base.path_join("directory.json")
	var log := base.path_join("directory.log")
	_logs.append(log)
	var dir_pid := await _start_directory(dir_port, room_ports, data, cp_dir, log, extra)
	return {"dir_pid": dir_pid, "dir_port": dir_port, "room_ports": room_ports,
			"data": data, "cp_dir": cp_dir, "log": log}


func _start_directory(dir_port: int, room_ports: String, data: String, cp_dir: String,
		log: String, extra: Array) -> int:
	base_url = "http://127.0.0.1:%d" % dir_port
	var args: Array[String] = [
		"--headless", "--path", proj, "-s", "tools/directory.gd", "--",
		"port=%d" % dir_port, "ports=" + room_ports, "cap=4", "idle=300",
		"queue_timeout=20", "public_host=%s" % HOST, "secret=" + SECRET,
		"data=" + data, "checkpoint_dir=" + cp_dir, "checkpoint_interval=0.5",
		"report=1", "tiebreak=30", "sudden_death=20",
	]
	for a in extra:
		args.append(str(a))
	for attempt in 3:
		var pid := _spawn_logged(godot, args, log)
		if pid > 0 and await _wait_health(8.0):
			_pids.append(pid)
			return pid
		if pid > 0:
			OS.kill(pid)
		await _wait(0.5)
	return 0


func _cleanup(env: Dictionary, extra_pids: Array) -> void:
	var dir_pid := int(env.get("dir_pid", 0))
	if dir_pid > 0 and _alive(dir_pid):
		OS.kill(dir_pid)
	for pid in extra_pids:
		if int(pid) > 0 and _alive(int(pid)):
			OS.kill(int(pid))
	for line in _read_log(str(env.get("log", ""))).split("\n"):
		if not line.begins_with("DIR spawn") and not line.begins_with("DIR respawn"):
			continue
		var pid := _kv_int(line, "pid")
		if pid > 0 and _alive(pid):
			OS.kill(pid)
	for rid in _read_rooms(str(env.get("data", ""))):
		var pid := int(_read_rooms(str(env.get("data", "")))[rid].get("pid", 0))
		if pid > 0 and _alive(pid):
			OS.kill(pid)
	await _wait(0.4)


# ---------------------------------------------------------------- assertions

func _check(cond: bool, what: String) -> void:
	if cond:
		print("PASS " + what)
	else:
		failures.append(what)
		print("FAIL " + what)


func _fail(what: String) -> void:
	failures.append(what)
	print("FAIL " + what)


# ---------------------------------------------------------------- HTTP / rooms

func _create_room(name: String) -> Dictionary:
	var created := await _http("POST", "/rooms", {"name": name})
	_check(int(created.get("status", 0)) == 201, "POST /rooms -> 201 for %s" % name)
	var room: Dictionary = created.get("data", {})
	if room.is_empty():
		return {}
	var listed := await _wait_room(str(room.get("code", "")), 6.0)
	_check(not listed.is_empty(), "room %s registered in /rooms" % str(room.get("code", "")))
	return room


func _wait_room(code: String, seconds: float) -> Dictionary:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var r := await _http("GET", "/rooms")
		for room in r.get("data", {}).get("rooms", []):
			if str(room.get("code", "")) == code:
				return room
		await _wait(0.2)
	return {}


func _wait_room_gone(data: String, code: String, seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if _find_reg(data, code).is_empty():
			var r := await _http("GET", "/rooms")
			var seen := false
			for room in r.get("data", {}).get("rooms", []):
				if str(room.get("code", "")) == code:
					seen = true
			if not seen:
				return true
		await _wait(0.2)
	return false


func _wait_reg(data: String, code: String, seconds: float) -> Dictionary:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var reg := _find_reg(data, code)
		if not reg.is_empty():
			return reg
		await _wait(0.1)
	return {}


func _wait_new_pid(data: String, code: String, old_pid: int, seconds: float) -> Dictionary:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var reg := _find_reg(data, code)
		if not reg.is_empty() and int(reg.get("pid", 0)) != old_pid \
				and _alive(int(reg.get("pid", 0))):
			return reg
		await _wait(0.15)
	return {}


func _find_reg(data: String, code: String) -> Dictionary:
	var rooms := _read_rooms(data)
	for rid in rooms:
		var d: Dictionary = rooms[rid]
		if str(d.get("code", "")) == code:
			var out := d.duplicate(true)
			out["room_id"] = str(rid)
			return out
	return {}


func _read_rooms(data: String) -> Dictionary:
	if data == "" or not FileAccess.file_exists(data):
		return {}
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(data))
	if typeof(parsed) != TYPE_DICTIONARY:
		return {}
	var rooms = (parsed as Dictionary).get("rooms", {})
	return rooms if typeof(rooms) == TYPE_DICTIONARY else {}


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


# ---------------------------------------------------------------- processes / files

func _spawn_logged(exe: String, args: Array, log_path: String) -> int:
	_logs.append(log_path)
	var parts: Array[String] = [_sh(exe)]
	for a in args:
		parts.append(_sh(str(a)))
	var cmd := "exec " + " ".join(parts) + " >" + _sh(log_path) + " 2>&1"
	return OS.create_process("/bin/bash", ["-c", cmd])


func _spawn_fake(port: int, log_path: String, extra: Array) -> int:
	var args: Array = ["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
			"host=%s" % HOST, "port=%d" % port, "name=respawn"]
	for a in extra:
		args.append(str(a))
	var pid := _spawn_logged(godot, args, log_path)
	_pids.append(pid)
	return pid


func _sh(s: String) -> String:
	return "'" + s.replace("'", "'\\''") + "'"


func _tmp_log(tag: String) -> String:
	_log_seq += 1
	return _tmp_root.path_join("%03d-%s.log" % [_log_seq, tag])


func _read_log(path: String) -> String:
	if path == "" or not FileAccess.file_exists(path):
		return ""
	return FileAccess.get_file_as_string(path)


func _wait_log(path: String, needle: String, seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if _read_log(path).contains(needle):
			return true
		await _wait(0.2)
	return false


func _wait_log_contains(path: String, needle: String, seconds: float) -> bool:
	return await _wait_log(path, needle, seconds)


func _wait_checkpoint_tick(path: String, min_tick: int, seconds: float) -> int:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var t := _checkpoint_tick(path)
		if t >= min_tick:
			return t
		await _wait(0.3)
	return _checkpoint_tick(path)


func _checkpoint_tick(path: String) -> int:
	if not FileAccess.file_exists(path):
		return -1
	var parsed = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(parsed) != TYPE_DICTIONARY:
		return -1
	var arena = (parsed as Dictionary).get("arena", {})
	if typeof(arena) != TYPE_DICTIONARY:
		return -1
	return int((arena as Dictionary).get("net_tick", -1))


func _parse_token(text: String) -> int:
	for line in text.split("\n"):
		if not line.contains("FAKE welcome"):
			continue
		var idx := line.find("token=")
		if idx < 0 or line.length() < idx + 14:
			continue
		return line.substr(idx + 6, 8).hex_to_int()
	return 0


func _parse_result_tick(text: String) -> int:
	for line in text.split("\n"):
		if not line.begins_with("FAKE_RESULT"):
			continue
		return _kv_int(line, "last_tick")
	return 0


func _kv_int(line: String, key: String) -> int:
	var marker := key + "="
	var idx := line.find(marker)
	if idx < 0:
		return 0
	var rest := line.substr(idx + marker.length())
	var end := rest.find(" ")
	if end >= 0:
		rest = rest.substr(0, end)
	return int(rest) if rest.is_valid_int() else 0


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


func _wait_pids_gone(pids: Array, seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var any := false
		for pid in pids:
			if _alive(int(pid)):
				any = true
		if not any:
			return true
		await _wait(0.2)
	return false


func _port_free(port: int) -> bool:
	var probe := ENetMultiplayerPeer.new()
	var err := probe.create_server(port, 1)
	probe.close()
	return err == OK


func _wait_until(cond: Callable, seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		if bool(cond.call()):
			return true
		await _wait(0.2)
	return bool(cond.call())


func _wait(seconds: float) -> void:
	await create_timer(seconds).timeout
