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
##
## Every 5 s it prints tick, players, room state, traffic, snapshot size, tick cost, RSS and CPU.

var opts := {
	"port": "27015",
	"name": "Spirebreak",
	"speed": "1",
	"duration": "0",
	"report": "5",
	"latency_ms": "0",
}

var server: GameServer
var started_ms := 0
var last_report_ms := 0
var last_cpu_s := 0.0
var last_cpu_ms := 0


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
	root.add_child(server)

	started_ms = Time.get_ticks_msec()
	last_report_ms = started_ms
	last_cpu_s = _cpu_seconds()
	last_cpu_ms = started_ms
	print("SERVE options port=%s name=%s speed=%s duration=%s latency_ms=%s" %
			[opts["port"], opts["name"], opts["speed"], opts["duration"], opts["latency_ms"]])


func _process(_delta: float) -> bool:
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
	print("SERVE t=%.1fs tick=%d state=%s players=%d slots=%d entities=%d snap=%.1fKB sent=%dB/%dpkt err=%d matches=%d tick_ms=%.2f rss=%.1fMB cpu=%.2fcore" % [
		elapsed, int(s["tick"]), s["state"], int(s["players"]), int(s["slots"]),
		int(s["entities"]), float(s["snapshot_kb"]), int(s["bytes_sent"]), int(s["packets_sent"]),
		int(s["send_errors"]), int(s["matches"]), tick_ms, _rss_mb(), cpu_core])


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
