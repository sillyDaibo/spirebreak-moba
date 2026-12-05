extends SceneTree
## Dedicated headless server entry point (workstream B).
##
##   godot --headless --path . -s tools/serve.gd -- server=1 port=27015 name=Spirebreak
##   godot --headless --path . -s tools/serve.gd -- --server --port=27015
##
## Options (accept both key=value and --key=value):
##   port=27015     UDP port
##   name=...       server name used in logs
##   speed=1        Arena simulation substeps (debug fast-forward; 1 = real time)
##   duration=0     quit after N seconds (0 = run forever; useful for measurements)
##   latency_ms=0   artificial link latency (test only; commands and snapshots are delayed)
##   grace=30       seconds a disconnected player may RESUME its slot (0 = no reconnect)
##   tiebreak=0     test-only: override config.tiebreak_time (seconds; 0 = keep config)
##   sudden_death=0 test-only: override config.sudden_death_time (0 = keep config)
##   room_id=...    directory room id (reported back with every heartbeat)
##   directory_url=http://127.0.0.1:8088  enable directory heartbeats (off when empty)
##   secret=...     shared secret for the directory /internal/* endpoints
##   expected_players=0  quick match: auto-start at N humans (0 = manual start)
##   autostart_wait=10   quick match: start anyway N seconds after the first join
##   auto_start=0   accepted for directory-spawned rooms; expected_players drives the start
##   checkpoint_dir=    write <dir>/<room_id>.json every checkpoint_interval s (empty = off)
##   restore=auto       auto = resume the saved match on startup; 0 = always start in the lobby
##   checkpoint_interval=2.0  seconds between atomic checkpoint writes
##
## Every 5 s it prints tick, players, room state, traffic, snapshot size, tick cost, RSS and CPU.

var opts := {
	"port": "27015",
	"name": "Spirebreak",
	"speed": "1",
	"duration": "0",
	"report": "5",
	"latency_ms": "0",
	"grace": "30",
	"tiebreak": "0",
	"sudden_death": "0",
	"room_id": "",
	"directory_url": "",
	"secret": "",
	"expected_players": "0",
	"autostart_wait": "10",
	"auto_start": "0",
	"checkpoint_dir": "",
	"restore": "auto",
	"checkpoint_interval": "2.0",
}

var server: GameServer
var reporter: DirectoryReporter
var started_ms := 0
var last_report_ms := 0
var last_cpu_s := 0.0
var last_cpu_ms := 0
var _overrides_applied := false
var _tiebreak := 0.0
var _sudden_death := 0.0


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"

	Engine.max_fps = 60
	server = GameServer.new()
	server.port = int(opts["port"])
	server.server_name = str(opts["name"])
	server.sim_substeps = maxi(1, int(opts["speed"]))
	server.latency_ms = maxi(0, int(opts["latency_ms"]))
	server.reconnect_grace = maxf(0.0, float(opts["grace"]))
	server.expected_players = maxi(0, int(opts["expected_players"]))
	server.autostart_wait = maxf(0.0, float(opts["autostart_wait"]))
	server.secret = str(opts["secret"])
	server.room_id = str(opts["room_id"])
	server.checkpoint_dir = str(opts["checkpoint_dir"])
	server.restore = str(opts["restore"])
	server.checkpoint_interval = maxf(0.1, float(opts["checkpoint_interval"]))
	_tiebreak = float(opts["tiebreak"])
	_sudden_death = float(opts["sudden_death"])
	root.add_child(server)

	# The directory is optional: without directory_url the room behaves exactly as before.
	if str(opts["directory_url"]) != "":
		reporter = DirectoryReporter.new()
		reporter.setup(server, str(opts["directory_url"]), str(opts["secret"]),
				str(opts["room_id"]), int(opts["port"]))
		root.add_child(reporter)
		server.match_finished.connect(_on_match_finished)

	started_ms = Time.get_ticks_msec()
	last_report_ms = started_ms
	last_cpu_s = _cpu_seconds()
	last_cpu_ms = started_ms
	print("SERVE options port=%s name=%s speed=%s duration=%s latency_ms=%s grace=%s room_id=%s directory=%s expected_players=%s checkpoint=%s restore=%s" %
			[opts["port"], opts["name"], opts["speed"], opts["duration"], opts["latency_ms"],
			opts["grace"], opts["room_id"], opts["directory_url"], opts["expected_players"],
			opts["checkpoint_dir"], opts["restore"]])


func _process(_delta: float) -> bool:
	if not _overrides_applied and server != null and server.config != null:
		_overrides_applied = true
		if _tiebreak > 0.0:
			server.config.tiebreak_time = _tiebreak
		if _sudden_death > 0.0:
			server.config.sudden_death_time = _sudden_death
	var now := Time.get_ticks_msec()
	var duration := float(opts["duration"])
	if duration > 0.0 and (now - started_ms) / 1000.0 >= duration:
		print("SERVE duration reached, shutting down")
		server.shutdown()
		quit(0)
		return true
	if now - last_report_ms >= int(float(opts["report"]) * 1000.0):
		last_report_ms = now
		_print_stats(now)
	return false


## Report the finished match to the directory; MMR/history are written there, not here.
func _on_match_finished(winner: int, _reason: String) -> void:
	if reporter == null:
		return
	reporter.queue_result(winner, server.last_result_players, server.last_match_duration_s)
	print("ACCT queued players=%d winner=%d duration=%ds" %
			[server.last_result_players.size(), winner, server.last_match_duration_s])


func _print_stats(now: int) -> void:
	var s := server.stats()
	var elapsed := (now - started_ms) / 1000.0
	var cpu_total := _cpu_seconds()
	var cpu_delta := cpu_total - last_cpu_s
	var wall_delta := (now - last_cpu_ms) / 1000.0
	last_cpu_s = cpu_total
	last_cpu_ms = now
	var cpu_core := cpu_delta / maxf(wall_delta, 0.001)
	var tick_ms := Performance.get_monitor(Performance.TIME_PHYSICS_PROCESS) * 1000.0
	print("SERVE t=%.1fs tick=%d state=%s players=%d slots=%d entities=%d snap=%.1fKB/%dch max=%dB sent=%dB/%dpkt err=%d matches=%d resume=%d/%d tick_ms=%.2f rss=%.1fMB cpu=%.2fcore" % [
		elapsed, int(s["tick"]), s["state"], int(s["players"]), int(s["slots"]),
		int(s["entities"]), float(s["snapshot_kb"]), int(s["snapshot_chunks"]),
		int(s["max_snapshot_bytes"]), int(s["bytes_sent"]), int(s["packets_sent"]),
		int(s["send_errors"]), int(s["matches"]), int(s["resume_ok"]), int(s["resume_fail"]),
		tick_ms, _rss_mb(), cpu_core])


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
	# After the comm field: index 0 = state (field 3), so utime (14) = 11, stime (15) = 12.
	if parts.size() < 13:
		return 0.0
	return (float(int(parts[11])) + float(int(parts[12]))) / 100.0


## procfs files report size 0, so FileAccess.get_as_text() returns nothing; ask cat for it.
func _read_proc(path: String) -> String:
	var out: Array = []
	if OS.execute("cat", [path], out) != 0 or out.is_empty():
		return ""
	return str(out[0])
