extends SceneTree
## Headless tests for match checkpoints + room-process restart recovery.
##
##   godot --headless --path . -s tools/test_checkpoint.gd
##   godot --headless --path . -s tools/test_checkpoint.gd -- scenario=1
##
## Scenarios:
##   1. Equivalence: 25 s SERVER Arena -> capture -> fresh Arena -> apply -> compare.
##   2. The restored Arena keeps simulating for 10 s (no NaN, HP in range, movement).
##   3. Process restart: real tools/serve.gd with checkpoint_dir, kill -9 at 10 s, restart
##      with the same room_id/port/dir, the client RESUME's and the match reaches MATCH_OVER.
##   4. Corrupt checkpoint: startup does not crash, falls back to the lobby, removes the file.
##   5. LOCAL: an ordinary single-player Arena writes nothing and keeps its old behaviour.
##
## Scenario "all" runs the property-completeness check as well: every script variable on
## Arena/Unit/Hero/Structure/NeutralMob/Creep/Projectile must be serialized or explicitly
## skipped. A new field added without updating NetCheckpoint fails the test.

const HOST := "127.0.0.1"

var failures: Array[String] = []
var checks := 0
var opts := {
	"scenario": "all",
	"port": "27215",
	"timeout": "90",
	"keep": "0",
}


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"
	Engine.max_fps = 60
	call_deferred("_run")


func _run() -> void:
	var which := str(opts["scenario"])
	if which == "all" or which == "fields":
		_scenario_fields()
	if which == "all" or which == "local":
		await _scenario_local()
	if which == "all" or which == "1":
		await _scenario_equivalence()
	if which == "all" or which == "2":
		await _scenario_continue()
	if which == "all" or which == "4":
		await _scenario_corrupt()
	if which == "all" or which == "3":
		await _scenario_restart()
	if failures.is_empty():
		print("PASS checkpoint (%d checks)" % checks)
		quit(0)
	else:
		for f in failures:
			printerr("FAIL " + f)
		quit(1)


# ---------------- scenario: field completeness ----------------

func _scenario_fields() -> void:
	print("TEST checkpoint field completeness")
	var a = load("res://scenes/match.tscn").instantiate()
	_check_script_fields("Arena", a, NetCheckpoint.ARENA_FIELDS, NetCheckpoint.ARENA_SKIP)
	a.free()
	var cases := [
		["Unit", Unit.new(), NetCheckpoint.UNIT_FIELDS, NetCheckpoint.UNIT_SKIP],
		["Hero", Hero.new(), NetCheckpoint.HERO_FIELDS, NetCheckpoint.HERO_SKIP],
		["Structure", Structure.new(), NetCheckpoint.STRUCTURE_FIELDS, NetCheckpoint.STRUCTURE_SKIP],
		["NeutralMob", NeutralMob.new(), NetCheckpoint.NEUTRAL_FIELDS, NetCheckpoint.NEUTRAL_SKIP],
		["Creep", Creep.new(), NetCheckpoint.CREEP_FIELDS, NetCheckpoint.CREEP_SKIP],
		["Projectile", Projectile.new(), NetCheckpoint.PROJECTILE_FIELDS,
				NetCheckpoint.PROJECTILE_SKIP],
	]
	for c in cases:
		var obj: Object = c[1]
		var extra: Array[String] = []
		if c[0] == "Hero" or c[0] == "Structure" or c[0] == "NeutralMob" or c[0] == "Creep":
			extra = NetCheckpoint.UNIT_FIELDS
		var skip_extra: Array[String] = []
		if c[0] != "Unit" and c[0] != "Projectile":
			skip_extra = NetCheckpoint.UNIT_SKIP
		_check_script_fields(str(c[0]), obj, _concat(extra, c[2]), _concat(skip_extra, c[3]))
		obj.free()


func _check_script_fields(label: String, obj: Object, serialized: Array, skipped: Array) -> void:
	var props := _script_props(obj)
	var allowed := _concat(serialized, skipped)
	var missing: Array[String] = []
	for p in props:
		if not allowed.has(p):
			missing.append(p)
	var stale: Array[String] = []
	for p in allowed:
		if not props.has(p):
			stale.append(p)
	var both: Array[String] = []
	for p in serialized:
		if skipped.has(p):
			both.append(p)
	if missing.is_empty() and stale.is_empty() and both.is_empty():
		_check(true, "%s: %d script fields covered (%d serialized, %d skipped)" %
				[label, props.size(), serialized.size(), skipped.size()])
	else:
		if not missing.is_empty():
			_fail("%s: unclassified fields: %s" % [label, ", ".join(missing)])
		if not stale.is_empty():
			_fail("%s: listed but not a script field: %s" % [label, ", ".join(stale)])
		if not both.is_empty():
			_fail("%s: serialized and skipped at once: %s" % [label, ", ".join(both)])


func _script_props(obj: Object) -> Array[String]:
	var out: Array[String] = []
	for p in obj.get_property_list():
		if int(p["usage"]) & PROPERTY_USAGE_SCRIPT_VARIABLE:
			out.append(str(p["name"]))
	out.sort()
	return out


# ---------------- scenario 1 + 2: equivalence and continued simulation ----------------

var _arena1: Arena
var _arena2: Arena


func _scenario_equivalence() -> void:
	print("TEST checkpoint equivalence (25 s simulation)")
	var cfg: MatchConfig = load("res://data/match_config.tres")
	var teams := _teams(cfg)
	_arena1 = _new_arena(cfg, teams, 8)
	_arena1.player.autopilot = true
	_check(await _wait_until(func() -> bool: return _arena1.time >= 25.0, 25.0),
			"equivalence: SERVER Arena reached 25 s (time=%.1f)" % _arena1.time)
	# Guarantee equipment / ranks / cooldowns are non-trivial at the capture point.
	var p: Hero = _arena1.heroes[0]
	var e: Hero = _arena1.heroes[5]
	var catalog := cfg.item_catalog.all_items()
	_give_item(p, catalog[1])
	_give_item(p, catalog[3])
	_give_item(e, catalog[4])
	p.level = 4
	p._recalc_stats()
	p.xp = 9.5
	p.gold = 1234
	p.hp = p.max_hp * 0.55
	p.mana = p.max_mana * 0.4
	p.ranks[0] = 2
	p.ranks[1] = 1
	p.ranks[2] = 1
	p.ranks[3] = 1
	p.cds[0] = 1.5
	p.cds[1] = 2.5
	p.cds[2] = 0.0
	p.cds[3] = 7.0
	e.cds[0] = 0.75

	var snap := NetCheckpoint.capture_arena(_arena1)
	_arena1.set_physics_process(false)
	_arena2 = _new_arena(cfg, teams, 8)
	var ok := NetCheckpoint.apply_arena(_arena2, snap)
	_check(ok, "equivalence: apply_arena returned true")
	if not ok:
		_arena1.queue_free()
		_arena2.queue_free()
		return
	_compare_arenas(_arena1, _arena2)
	# Applying over a live arena must also clear its old creeps / projectiles first.
	var dirty := _new_arena(cfg, teams, 8)
	await _wait(2.5)
	var dirty_extra: int = dirty.units.size() - dirty.heroes.size() - dirty.structures.size()
	_check(dirty_extra > 0, "equivalence: dirty Arena has %d dynamic units to clear" % dirty_extra)
	dirty.set_physics_process(false)
	var ok2 := NetCheckpoint.apply_arena(dirty, snap)
	_check(ok2, "equivalence: apply over a running Arena returned true")
	_compare_arenas(_arena1, dirty)
	dirty.queue_free()
	_arena1.queue_free()
	_arena1 = null
	print("EQUIV units=%d tick=%d time=%.2f net_id_next=%d" %
			[_arena2.units.size(), _arena2.net_tick, _arena2.time, _arena2.net_id_next])


func _scenario_continue() -> void:
	if _arena2 == null:
		# scenario=2 alone: build a short-lived arena first
		var cfg: MatchConfig = load("res://data/match_config.tres")
		var teams := _teams(cfg)
		_arena1 = _new_arena(cfg, teams, 8)
		_arena1.player.autopilot = true
		await _wait(1.5)
		var snap := NetCheckpoint.capture_arena(_arena1)
		_arena2 = _new_arena(cfg, teams, 8)
		NetCheckpoint.apply_arena(_arena2, snap)
		_arena1.queue_free()
		_arena1 = null
	print("TEST checkpoint continued simulation (10 s)")
	var before := _unit_sample(_arena2)
	var t0 := _arena2.time
	_check(await _wait_until(func() -> bool: return _arena2.time >= t0 + 10.0, 20.0),
			"continue: restored Arena ran another 10 s (time=%.1f)" % _arena2.time)
	var after := _unit_sample(_arena2)
	var moved := 0
	var hurt := 0
	for id in before.keys():
		if not after.has(id):
			continue
		if (before[id]["pos"] as Vector2).distance_to(after[id]["pos"]) > 1.0:
			moved += 1
		if absf(float(before[id]["hp"]) - float(after[id]["hp"])) > 0.5:
			hurt += 1
	var bad_pos := 0
	var bad_hp := 0
	for u in _arena2.units:
		if not is_finite(u.position.x) or not is_finite(u.position.y):
			bad_pos += 1
		if not is_finite(u.hp) or not is_finite(u.max_hp) or u.hp < 0.0 or u.hp > u.max_hp + 0.01:
			bad_hp += 1
	_check(bad_pos == 0, "continue: no NaN positions")
	_check(bad_hp == 0, "continue: every HP is finite and in [0,max]")
	_check(moved > 0 or hurt > 0 or _arena2.kills[0] + _arena2.kills[1] > 0,
			"continue: units moved (%d) or took damage (%d)" % [moved, hurt])
	print("CONTINUE moved=%d hurt=%d units=%d kills=%d-%d" %
			[moved, hurt, _arena2.units.size(), _arena2.kills[0], _arena2.kills[1]])
	_arena2.queue_free()
	_arena2 = null


func _compare_arenas(a: Arena, b: Arena) -> void:
	_check(a.units.size() == b.units.size() and _net_id_set(a) == _net_id_set(b),
			"equivalence: units=%d net_ids identical" % b.units.size())
	var problems: Array[String] = []
	var by_id := {}
	for u in b.units:
		by_id[u.net_id] = u
	for u in a.units:
		var v: Unit = by_id.get(u.net_id)
		if v == null:
			problems.append("missing %d" % u.net_id)
			continue
		if int(v.kind) != int(u.kind) or int(v.team) != int(u.team):
			problems.append("%d kind/team" % u.net_id)
		if not _vec_approx(v.position, u.position):
			problems.append("%d pos" % u.net_id)
		if absf(v.hp - u.hp) > 0.001 or absf(v.max_hp - u.max_hp) > 0.001:
			problems.append("%d hp" % u.net_id)
		if bool(v.alive) != bool(u.alive):
			problems.append("%d alive" % u.net_id)
		if u is Hero:
			var ha := u as Hero
			var hb := v as Hero
			if ha.level != hb.level or absf(ha.xp - hb.xp) > 0.001 or ha.gold != hb.gold:
				problems.append("%d level/xp/gold" % u.net_id)
			if _item_ids(ha) != _item_ids(hb):
				problems.append("%d items" % u.net_id)
			if Array(hb.ranks) != Array(ha.ranks) or not _arr_approx(hb.cds, ha.cds):
				problems.append("%d ranks/cds" % u.net_id)
	_check(problems.is_empty(), "equivalence: every unit matches (%s)" %
			("ok" if problems.is_empty() else ", ".join(problems.slice(0, 6))))
	_check(Array(a.kills) == Array(b.kills) and Array(a.destroyed) == Array(b.destroyed),
			"equivalence: kills=%s destroyed=%s" % [str(b.kills), str(b.destroyed)])
	_check(absf(a.time - b.time) < 0.001 and a.net_tick == b.net_tick
			and a.net_id_next == b.net_id_next,
			"equivalence: time=%.3f tick=%d net_id_next=%d" %
			[b.time, b.net_tick, b.net_id_next])
	_check(_camps_equal(a.camps, b.camps), "equivalence: %d jungle camps match" % b.camps.size())
	var extras: Array[String] = []
	for f in ["wave_t", "wave_count", "front_t", "backdoor_t", "shrine_cd", "gold_acc",
			"sudden_death", "over", "winner", "end_reason", "jungle_kills", "jungle_gold",
			"fountain_cd", "fountain_hits", "fountain_kills", "tower_hero_kills", "dbg"]:
		if not _values_equal(a.get(f), b.get(f)):
			extras.append(f)
	_check(extras.is_empty(), "equivalence: arena fields match (%s)" %
			("ok" if extras.is_empty() else ", ".join(extras)))


# ---------------- scenario 4: corrupt checkpoint ----------------

func _scenario_corrupt() -> void:
	print("TEST checkpoint corrupt file")
	var dir := _tmp_dir("corrupt")
	DirAccess.make_dir_recursive_absolute(dir)
	var path := dir.path_join("badroom.json")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("{ definitely not json ")
	f.close()
	var server := GameServer.new()
	server.port = int(opts["port"]) + 1
	server.server_name = "ck-corrupt"
	server.room_id = "badroom"
	server.checkpoint_dir = dir
	root.add_child(server)
	await _wait(0.5)
	_check(server.state == GameServer.State.LOBBY, "corrupt: server stayed in LOBBY")
	_check(server.room == null, "corrupt: no room was created")
	_check(not FileAccess.file_exists(path), "corrupt: checkpoint file was removed")
	_check(server.api != null and server.peer != null, "corrupt: transport is still alive")
	server.shutdown()
	await _wait(0.2)
	_rm_dir(dir)


# ---------------- scenario 5: LOCAL is untouched ----------------

func _scenario_local() -> void:
	print("TEST checkpoint LOCAL zero impact")
	var s := GameServer.new()
	_check(s.checkpoint_dir == "", "local: GameServer checkpoint_dir defaults to empty")
	s.free()
	var r := NetRoom.new()
	_check(r.checkpoint_dir == "", "local: NetRoom checkpoint_dir defaults to empty")
	r.free()
	var dir := _tmp_dir("local")
	DirAccess.make_dir_recursive_absolute(dir)
	var cfg: MatchConfig = load("res://data/match_config.tres")
	var teams := _teams(cfg)
	var arena = load("res://scenes/match.tscn").instantiate()
	arena.config = cfg
	arena.mode = NetMode.Mode.LOCAL
	arena.sim_substeps = 4
	arena.lineup = teams
	root.add_child(arena)
	await _wait(1.2)
	var t: float = arena.time
	await _wait(0.3)
	_check(arena.time > t, "local: LOCAL Arena still simulates")
	_check(_list_files(dir).is_empty(), "local: no checkpoint files were written")
	arena.queue_free()
	await _wait(0.1)
	_rm_dir(dir)


# ---------------- scenario 3: kill -9 a real room process ----------------

func _scenario_restart() -> void:
	print("TEST checkpoint room process restart (kill -9)")
	var cfg: MatchConfig = load("res://data/match_config.tres")
	var port := int(opts["port"])
	var room_id := "ck-restart"
	var dir := _tmp_dir("restart")
	DirAccess.make_dir_recursive_absolute(dir)
	var path := NetCheckpoint.room_path(dir, room_id)
	var log1 := dir.path_join("room1.log")
	var log2 := dir.path_join("room2.log")

	var pid1 := _spawn_room(port, room_id, dir, log1)
	_check(pid1 > 0, "restart: room process started pid=%d" % pid1)
	if pid1 <= 0:
		return
	_check(await _wait_for_log(log1, "SERVER listening", 12.0), "restart: room listens")

	var client := NetClient.ensure(root)
	client.auto_play = true
	client.auto_hero = &"morrow"
	client.reconnect_retry_ms = 500
	client.reconnect_grace_ms = 30000
	client.connect_to(HOST, port)
	_check(await _wait_until(func() -> bool: return _client_arena(client) != null, 20.0),
			"restart: client Arena created")
	_check(await _wait_for_log(log1, "SERVER match start", 12.0), "restart: server started the match")
	_check(await _wait_until(func() -> bool: return client.resume_token != 0, 10.0),
			"restart: client owns a token")
	# Buy one basic item so the checkpoint carries real equipment (cost 300 = starting gold).
	client.send_buy(0)
	await _wait(0.5)
	var arena := _client_arena(client)
	if arena == null:
		OS.kill(pid1)
		return
	var arena_ref := arena
	var token := client.resume_token
	var tick_before := -1
	_check(await _wait_until(func() -> bool:
			return client.last_tick >= 560 and client.last_tick > 0, 30.0),
			"restart: client saw >= 10 s of simulation (tick=%d)" % client.last_tick)
	tick_before = client.last_tick

	# Kill -9: no graceful shutdown, the checkpoint on disk is all that survives.
	_check(OS.kill(pid1) == OK, "restart: kill -9 sent")
	await _wait_until(func() -> bool: return not _pid_alive(pid1), 5.0)
	_check(not _pid_alive(pid1), "restart: room process is gone")
	_check(FileAccess.file_exists(path), "restart: checkpoint file exists after kill")
	var old_cp := NetCheckpoint.load_file(path)
	var old_arena: Dictionary = old_cp.get("arena", {})
	var old_tick := int(old_arena.get("net_tick", -1))
	var old_hero := _hero_by_slot(old_arena, 0)
	_check(old_tick >= 540 and old_hero != null,
			"restart: checkpoint tick=%d hero=%d" %
			[old_tick, int(old_hero.get("net_id", -1)) if old_hero != null else -1])

	# The client must notice the dead link (or we close its stale socket once) and keep
	# retrying while the port is unbound.
	var noticed := await _wait_until(func() -> bool: return client.reconnecting, 4.0)
	if not noticed:
		print("RESTART client transport still stale after 4 s, closing it")
		client.peer.close()
		noticed = await _wait_until(func() -> bool: return client.reconnecting, 5.0)
	_check(noticed, "restart: client entered the reconnect loop")
	await _wait(1.5)
	_check(client.reconnecting and client.resume_token == token,
			"restart: reconnect loop survives while the port is down")
	_check(FileAccess.file_exists(path), "restart: checkpoint survives the downtime")

	var pid2 := _spawn_room(port, room_id, dir, log2)
	_check(pid2 > 0, "restart: room process restarted pid=%d" % pid2)
	var restored := await _wait_for_log(log2, "SERVER checkpoint restored", 15.0)
	_check(restored, "restart: server restored the checkpoint")
	var log2_text := FileAccess.get_file_as_string(log2)
	_check(log2_text.contains("-> bot"), "restart: hero was handed to a bot before RESUME")
	_check(await _wait_for_log(log2, "SERVER listening", 12.0), "restart: room listens again")
	var resumed := await _wait_until(func() -> bool:
			return not client.reconnecting and client.online and client.last_tick > tick_before,
			30.0)
	_check(resumed, "restart: client RESUME'd and snapshots continue (tick=%d > %d)" %
			[client.last_tick, tick_before])
	_check(_client_arena(client) == arena_ref,
			"restart: client kept its Arena (no MATCH_START needed)")
	_check(await _wait_for_log(log2, "SERVER resume slot=", 10.0),
			"restart: server logged 'resume slot='")
	_check(client.last_tick >= old_tick,
			"restart: tick continued from the checkpoint (%d >= %d)" % [client.last_tick, old_tick])

	# Compare the live restored match against the pre-kill checkpoint (0.5 s checkpoint
	# interval in this test, so <= ~1 s of simulation drift).
	var fresh := await _wait_for_file_tick(path, old_tick, 6.0)
	_check(fresh, "restart: a new checkpoint was written after the restore")
	var cp2 := NetCheckpoint.load_file(path)
	var new_arena: Dictionary = cp2.get("arena", {})
	var new_hero := _unit_by_net_id(new_arena, int(old_hero.get("net_id", 0)))
	_check(new_hero != null, "restart: the human hero survives with the same net_id")
	if new_hero != null:
		var oh: Dictionary = old_hero.get("hero", {})
		var nh: Dictionary = new_hero.get("hero", {})
		_check(int(nh.get("level", -1)) == int(oh.get("level", -2)),
				"restart: hero level %d preserved" % int(nh.get("level", -1)))
		var lost := _items_lost(oh.get("items", []), nh.get("items", []))
		_check(lost.is_empty(), "restart: no checkpoint item was lost (old=%s new=%s)" %
				[str(oh.get("items", [])), str(nh.get("items", []))])
		_check(_same_int_list(oh.get("ranks", []), nh.get("ranks", [])),
				"restart: skill ranks preserved %s" %
				str(Array(nh.get("ranks", [])).map(func(v): return int(v))))
		# The hero is bot-driven between restore and RESUME, so a shop purchase is expected;
		# allow 2 s of passive gold plus the cost of anything newly bought.
		var bought := _items_cost(cfg, _items_new(oh.get("items", []), nh.get("items", [])))
		var gold_drift: int = absi(int(nh.get("gold", 0)) - int(oh.get("gold", 0)))
		var gold_budget: int = 10 + bought
		_check(gold_drift <= gold_budget,
				"restart: gold drift %d within 2 s budget %d" % [gold_drift, gold_budget])
		var hp_drift: float = absf(float(new_hero.get("hp", 0.0)) - float(old_hero.get("hp", 0.0)))
		var hp_budget: float = float(old_hero.get("max_hp", 100.0)) * 0.35 + 300.0
		_check(hp_drift <= hp_budget,
				"restart: HP drift %.0f within 2 s budget %.0f" % [hp_drift, hp_budget])

	var over := await _wait_until(func() -> bool: return _client_saw_over(client),
			float(opts["timeout"]))
	_check(over, "restart: client saw MATCH_OVER")
	_check(await _wait_for_log(log2, "ROOM match over", 10.0), "restart: server logged match over")
	_check(await _wait_until(func() -> bool: return not FileAccess.file_exists(path), 6.0),
			"restart: checkpoint deleted after the match")

	client.disconnect_from()
	await _wait(0.3)
	if _pid_alive(pid2):
		OS.kill(pid2)
	await _wait(0.2)
	if str(opts["keep"]) != "1":
		_rm_dir(dir)


func _spawn_room(port: int, room_id: String, dir: String, log_path: String) -> int:
	var godot := OS.get_executable_path()
	var proj := ProjectSettings.globalize_path("res://")
	var script := proj.path_join("tools/serve.gd")
	var args: Array[String] = [
		"--headless", "--path", proj, "-s", script, "--",
		"port=%d" % port, "room_id=%s" % room_id, "checkpoint_dir=%s" % dir,
		"checkpoint_interval=0.5", "grace=30", "tiebreak=30", "sudden_death=20",
		"name=ck-test", "speed=1",
	]
	var parts: Array[String] = []
	for a in args:
		parts.append(_shq(a))
	var fmt := "GODOT_SILENCE_ROOT_WARNING=1 exec %s %s > %s 2>&1"
	var cmd := fmt % [_shq(godot), " ".join(parts), _shq(log_path)]
	return OS.create_process("/bin/bash", ["-c", cmd])


# ---------------- helpers ----------------

func _teams(cfg: MatchConfig) -> Dictionary:
	var dawn: Array = []
	var dusk: Array = []
	for i in 5:
		dawn.append(cfg.roster[i % cfg.roster.size()])
	for i in 5:
		dusk.append(cfg.roster[(i + 3) % cfg.roster.size()])
	return {"dawn": dawn, "dusk": dusk}


func _new_arena(cfg: MatchConfig, teams: Dictionary, speed: int) -> Arena:
	var a = load("res://scenes/match.tscn").instantiate()
	a.config = cfg
	a.mode = NetMode.Mode.SERVER
	a.sim_substeps = speed
	a.lineup = teams
	root.add_child(a)
	return a


func _give_item(h: Hero, it: ItemData) -> void:
	if it == null:
		return
	for owned in h.items:
		if owned != null and String(owned.id) == String(it.id):
			return
	h.items.append(it)
	h.items_changed()


func _net_id_set(a: Arena) -> Dictionary:
	var out := {}
	for u in a.units:
		out[u.net_id] = true
	return out


func _unit_sample(a: Arena) -> Dictionary:
	var out := {}
	for u in a.units:
		out[u.net_id] = {"pos": u.position, "hp": u.hp}
	return out


func _item_ids(h: Hero) -> String:
	var ids: Array = []
	for it in h.items:
		ids.append(String(it.id) if it != null else "")
	ids.sort()
	return str(ids)


func _vec_approx(a: Vector2, b: Vector2) -> bool:
	return absf(a.x - b.x) < 0.001 and absf(a.y - b.y) < 0.001


func _arr_approx(a: Array, b: Array) -> bool:
	if a.size() != b.size():
		return false
	for i in a.size():
		if absf(float(a[i]) - float(b[i])) > 0.001:
			return false
	return true


func _values_equal(a: Variant, b: Variant) -> bool:
	if typeof(a) != typeof(b):
		return false
	match typeof(a):
		TYPE_FLOAT:
			return absf(float(a) - float(b)) < 0.001
		TYPE_ARRAY:
			if (a as Array).size() != (b as Array).size():
				return false
			for i in (a as Array).size():
				if not _values_equal(a[i], b[i]):
					return false
			return true
		TYPE_DICTIONARY:
			var da := a as Dictionary
			var db := b as Dictionary
			if da.size() != db.size():
				return false
			for k in da.keys():
				if not db.has(k) or not _values_equal(da[k], db[k]):
					return false
			return true
	return a == b


func _camps_equal(a: Array, b: Array) -> bool:
	if a.size() != b.size():
		return false
	for i in a.size():
		var ca: Dictionary = a[i]
		var cb: Dictionary = b[i]
		if int(ca.get("index", -1)) != int(cb.get("index", -2)):
			return false
		if bool(ca.get("big", false)) != bool(cb.get("big", true)):
			return false
		if absf(float(ca.get("respawn_t", 0.0)) - float(cb.get("respawn_t", 0.0))) > 0.001:
			return false
		if not _vec_approx(ca.get("pos", Vector2.ZERO), cb.get("pos", Vector2.ZERO)):
			return false
	return true


func _hero_by_slot(arena_data: Dictionary, idx: int) -> Dictionary:
	for rec in (arena_data.get("units", []) as Array):
		if int(rec.get("kind", -1)) == Unit.Kind.HERO \
				and int((rec.get("hero", {}) as Dictionary).get("hero_index", -1)) == idx:
			return rec
	return {}


func _unit_by_net_id(arena_data: Dictionary, net_id: int) -> Dictionary:
	for rec in (arena_data.get("units", []) as Array):
		if int(rec.get("net_id", 0)) == net_id:
			return rec
	return {}


func _same_int_list(a: Array, b: Array) -> bool:
	if a.size() != b.size():
		return false
	for i in a.size():
		if int(a[i]) != int(b[i]):
			return false
	return true


func _items_lost(old: Array, new: Array) -> Array:
	var have := {}
	for v in new:
		have[str(v)] = true
	var out: Array = []
	for v in old:
		if not have.has(str(v)):
			out.append(str(v))
	return out


func _items_new(old: Array, new: Array) -> Array:
	var had := {}
	for v in old:
		had[str(v)] = true
	var out: Array = []
	for v in new:
		if not had.has(str(v)):
			out.append(str(v))
	return out


func _items_cost(cfg: MatchConfig, ids: Array) -> int:
	if ids.is_empty() or cfg == null or cfg.item_catalog == null:
		return 0
	var total := 0
	for it in cfg.item_catalog.all_items():
		if it != null and ids.has(String(it.id)):
			total += it.cost
	return total


func _concat(a: Array, b: Array) -> Array:
	var out: Array = []
	out.append_array(a)
	out.append_array(b)
	return out


func _tmp_dir(name: String) -> String:
	return "/tmp/opencode/spirebreak-ck-%d/%s" % [OS.get_process_id(), name]


func _list_files(dir: String) -> Array[String]:
	var out: Array[String] = []
	var d := DirAccess.open(dir)
	if d == null:
		return out
	d.list_dir_begin()
	var n := d.get_next()
	while n != "":
		if not d.current_is_dir():
			out.append(n)
		n = d.get_next()
	d.list_dir_end()
	return out


func _rm_dir(dir: String) -> void:
	var d := DirAccess.open(dir)
	if d == null:
		return
	d.list_dir_begin()
	var n := d.get_next()
	while n != "":
		if not d.current_is_dir():
			d.remove(n)
		n = d.get_next()
	d.list_dir_end()
	DirAccess.remove_absolute(dir)


func _shq(s: String) -> String:
	return "'" + s.replace("'", "'\\''") + "'"


func _pid_alive(pid: int) -> bool:
	if pid <= 0:
		return false
	return FileAccess.file_exists("/proc/%d/stat" % pid)


func _wait_for_log(path: String, needle: String, timeout: float) -> bool:
	return await _wait_until(func() -> bool:
		if not FileAccess.file_exists(path):
			return false
		return FileAccess.get_file_as_string(path).contains(needle), timeout)


func _wait_for_file_tick(path: String, after_tick: int, timeout: float) -> bool:
	return await _wait_until(func() -> bool:
		var d := NetCheckpoint.load_file(path)
		if d.is_empty():
			return false
		var a: Dictionary = d.get("arena", {})
		return int(a.get("net_tick", -1)) > after_tick, timeout)


func _client_arena(client: NetClient) -> Arena:
	if client == null or client.loader == null:
		return null
	var a := client.loader.arena
	return a if a != null and is_instance_valid(a) else null


func _client_saw_over(client: NetClient) -> bool:
	var a := _client_arena(client)
	return a == null or a.over


func _check(ok: bool, msg: String) -> void:
	checks += 1
	if ok:
		print("PASS " + msg)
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
