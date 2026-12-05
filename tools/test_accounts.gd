extends SceneTree
## End-to-end test for directory accounts, MMR, match history and MMR-aware matchmaking.
##
##   godot --headless --path . -s tools/test_accounts.gd
##
## Phases:
##   1. register / login / me, case-insensitive uniqueness, salt stability
##   2. bad password, nonce replay, expired nonce, per-user and per-IP rate limits,
##      auth lock and tampered session
##   3. two registered players finish a real room match: zero-sum MMR + history
##   4. /internal/result duplicate report changes MMR exactly once
##   5. directory restart keeps accounts / MMR / history / sessions
##   6. corrupt data file is backed up and the directory still starts
##   7. 12 seeded MMRs: close groups match first, stragglers start on timeout
##   8. guests queue and match without touching persisted state
##   9. 10 clients, 2 logged-in accounts, full match with server err=0

const DIR_PORT := 27888
const DIR_PORT_RATE := 27889
const DIR_PORT_IP := 27890
const DIR_PORT_MMR := 27891
const DIR_PORT_CORRUPT := 27892
const ROOM_PORTS := "27800-27820"
const SECRET := "accttest"
const QUEUE_TIMEOUT_S := 2

const NetCrypto := preload("res://scripts/net/crypto.gd")
const JoinTicket := preload("res://scripts/net/join_ticket.gd")

var failures: Array[String] = []
var base_url := ""
var proj := ""
var godot := ""
var dir_pid := 0
var dir_log := ""
var data_path := ""
var _log_seq := 0
var _logs: Array[String] = []
var _spawned_dirs: Array[int] = []
var _dir_logs: Array[String] = []
var _dir_pid_by_port := {}

var alice_id := ""
var alice_session := ""
var alice_k := ""
var bob_id := ""
var bob_session := ""
var bob_k := ""


func _initialize() -> void:
	proj = ProjectSettings.globalize_path("res://").trim_suffix("/")
	godot = OS.get_executable_path()
	call_deferred("_run")


func _run() -> void:
	print("TEST accounts proj=%s godot=%s" % [proj, godot])
	_kill_stale()
	_crypto_vectors()
	data_path = _tmp_json("main")
	dir_log = _spawn_dir(DIR_PORT, ROOM_PORTS, data_path,
			["queue_timeout=%d" % QUEUE_TIMEOUT_S, "autostart_wait=25",
			"tiebreak=20", "sudden_death=10", "auth_ip_per_min=1000",
			"auth_user_per_s=0", "report=5", "idle=20", "cap=6"])
	base_url = "http://127.0.0.1:%d" % DIR_PORT
	if dir_pid <= 0 or not await _wait_health(10.0):
		_fail("main directory did not start")
		_finish()
		return
	_check(true, "main directory health ok")

	await _phase_auth()
	await _phase_security()
	await _phase_match()
	await _phase_duplicate()
	await _phase_restart()
	await _phase_corrupt()
	await _phase_matchmaking()
	await _phase_guest()
	await _phase_ten()

	_finish()


func _crypto_vectors() -> void:
	var vec := NetCrypto.pbkdf2_sha256("password", "salt", 1, 32).hex_encode()
	_check(vec == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b",
			"PBKDF2-HMAC-SHA256 RFC vector")
	var t0 := Time.get_ticks_msec()
	var k := NetCrypto.derive_k_hex("hunter2", "alice", NetCrypto.salt_for("alice"))
	var ms := Time.get_ticks_msec() - t0
	print("BENCH pbkdf2 it=%d ms=%d k=%s" % [NetCrypto.ITERATIONS, ms, k.substr(0, 16)])
	_check(ms < 1500, "PBKDF2 derivation under 1.5 s (%d ms)" % ms)


# ---------------------------------------------------------------- phase 1

func _phase_auth() -> void:
	print("TEST phase 1: register / login / me")
	var reg := await _register("alice", "secret1")
	_check(int(reg.get("status", 0)) == 201, "register alice -> 201 (got %d)" %
			int(reg.get("status", 0)))
	var acc: Dictionary = reg.get("data", {}).get("account", {})
	alice_id = str(acc.get("id", ""))
	alice_session = str(reg.get("data", {}).get("session", ""))
	alice_k = str(reg.get("k", ""))
	_check(alice_id != "" and alice_session != "", "register returns account id + session")
	_check(int(acc.get("mmr", 0)) == 1000, "new account starts at 1000 MMR")

	var me := await _http("GET", "/auth/me", {}, alice_session)
	_check(int(me.get("status", 0)) == 200, "/auth/me -> 200")
	_check(str(me.get("data", {}).get("account", {}).get("name", "")) == "alice",
			"/auth/me returns alice")
	_check(await _no_auth("/auth/me") == 401, "/auth/me without token -> 401")

	var login := await _login("alice", "secret1")
	_check(int(login.get("status", 0)) == 200, "login alice -> 200")
	alice_session = str(login.get("data", {}).get("session", ""))
	_check(str(login.get("data", {}).get("account", {}).get("name", "")) == "alice",
			"login returns the account")
	await _wait(0.2)

	var dup := await _register("ALICE", "secret1")
	_check(int(dup.get("status", 0)) == 409
			and str(dup.get("data", {}).get("error", "")) == "user_taken",
			"duplicate ALICE -> 409 user_taken")
	var weak := await _register("ab", "secret1")
	_check(int(weak.get("status", 0)) == 400, "short username -> 400 weak")

	var salt_a := await _http("GET", "/auth/salt?user=alice")
	var salt_b := await _http("GET", "/auth/salt?user=alice")
	var salt_ghost := await _http("GET", "/auth/salt?user=nobody_here")
	_check(str(salt_a.get("data", {}).get("salt", "")) ==
			str(salt_b.get("data", {}).get("salt", "")), "salt is stable for a name")
	_check(str(salt_ghost.get("data", {}).get("salt", "")).length() == 32,
			"unknown username also gets a 32-hex salt")

	var bob := await _register("bob", "secret2")
	_check(int(bob.get("status", 0)) == 201, "register bob -> 201")
	bob_id = str(bob.get("data", {}).get("account", {}).get("id", ""))
	bob_session = str(bob.get("data", {}).get("session", ""))
	bob_k = str(bob.get("k", ""))

	var board := await _http("GET", "/leaderboard?limit=20")
	_check(int(board.get("status", 0)) == 200, "leaderboard -> 200")
	var names: Array = []
	for p in board.get("data", {}).get("players", []):
		names.append(str(p.get("name", "")))
	_check(names.has("alice") and names.has("bob"), "leaderboard lists both accounts")

	var hist := await _http("GET", "/history", {}, alice_session)
	_check(int(hist.get("status", 0)) == 200
			and (hist.get("data", {}).get("matches", []) as Array).is_empty(),
			"fresh account has empty history")


# ---------------------------------------------------------------- phase 2

func _phase_security() -> void:
	print("TEST phase 2: security / rate limits")
	# Tampered session is rejected by the main directory.
	var tampered := alice_session.substr(0, alice_session.length() - 1)
	tampered += "0" if tampered.substr(-1) != "0" else "1"
	var bad := await _http("GET", "/auth/me", {}, tampered)
	_check(int(bad.get("status", 0)) == 401, "tampered session -> 401")

	# Dedicated directory with the production defaults for per-user limits and lock.
	var sec_data := _tmp_json("security")
	var sec_log := _spawn_dir(DIR_PORT_RATE, "27830-27840", sec_data,
			["queue_timeout=2", "auth_ip_per_min=1000", "auth_user_per_s=1",
			"auth_max_fail=5", "auth_lock_s=2", "nonce_ttl_s=1", "report=10"])
	base_url = "http://127.0.0.1:%d" % DIR_PORT_RATE
	if not await _wait_health(10.0):
		_fail("security directory did not start")
		return
	var reg := await _register("ratel", "secret3")
	_check(int(reg.get("status", 0)) == 201, "register ratel -> 201")
	var ratel_k := str(reg.get("k", ""))
	var dup := await _register("ratel", "secret3")
	_check(int(dup.get("status", 0)) == 429,
			"same username within 1 s -> 429 (got %d)" % int(dup.get("status", 0)))

	await _wait(1.1)
	var ch1 := await _http("GET", "/auth/challenge")
	var nonce1 := str(ch1.get("data", {}).get("nonce", ""))
	var proof1 := NetCrypto.proof_hex(ratel_k, nonce1)
	var play := await _http("POST", "/auth/login",
			{"user": "ratel", "k_hex": ratel_k, "nonce": nonce1, "proof": proof1})
	_check(int(play.get("status", 0)) == 200, "valid nonce login -> 200")
	await _wait(1.1)
	var replay := await _http("POST", "/auth/login",
			{"user": "ratel", "k_hex": ratel_k, "nonce": nonce1, "proof": proof1})
	_check(int(replay.get("status", 0)) == 401, "replayed nonce -> 401")

	var ch2 := await _http("GET", "/auth/challenge")
	var old_nonce := str(ch2.get("data", {}).get("nonce", ""))
	await _wait(2.0)
	var expired := await _http("POST", "/auth/login",
			{"user": "ratel", "k_hex": ratel_k, "nonce": old_nonce,
			"proof": NetCrypto.proof_hex(ratel_k, old_nonce)})
	_check(int(expired.get("status", 0)) == 401, "expired nonce -> 401")

	# A separate account so the earlier failed nonces do not pre-trigger its lock.
	await _wait(1.1)
	var locky := await _register("locky", "secret5")
	_check(int(locky.get("status", 0)) == 201, "register locky -> 201")
	var lock_k := str(locky.get("k", ""))
	var lock_salt := NetCrypto.salt_for("locky")
	await _wait(1.1)
	var last_status := 0
	for i in 5:
		var ch := await _http("GET", "/auth/challenge")
		var n := str(ch.get("data", {}).get("nonce", ""))
		var wrong_k := NetCrypto.derive_k_hex("wrongpass", "locky", lock_salt)
		var r := await _http("POST", "/auth/login",
				{"user": "locky", "k_hex": wrong_k, "nonce": n,
				"proof": NetCrypto.proof_hex(wrong_k, n)})
		last_status = int(r.get("status", 0))
		_check(last_status == 401, "wrong password %d -> 401" % (i + 1))
		await _wait(1.1)
	_check(last_status == 401, "fifth wrong password still -> 401")
	var locked := await _login("locky", "secret5")
	_check(int(locked.get("status", 0)) == 429, "login while locked -> 429")
	await _wait(2.2)
	var unlocked := await _login("locky", "secret5")
	_check(int(unlocked.get("status", 0)) == 200, "lock expires after 2 s -> 200")

	# Per-IP limit on a fresh directory: 3 auth requests per minute.
	var ip_data := _tmp_json("iplimit")
	_spawn_dir(DIR_PORT_IP, "27850-27860", ip_data,
			["auth_ip_per_min=3", "auth_user_per_s=0", "report=10"])
	base_url = "http://127.0.0.1:%d" % DIR_PORT_IP
	if not await _wait_health(10.0):
		_fail("IP-limit directory did not start")
		return
	var statuses: Array[int] = []
	for i in 4:
		var r := await _http("GET", "/auth/challenge")
		statuses.append(int(r.get("status", 0)))
	_check(statuses[0] == 200 and statuses[1] == 200 and statuses[2] == 200
			and statuses[3] == 429, "per-IP limit -> 429 on the 4th request: %s" %
			str(statuses))
	_kill_dir(int(_dir_pid_by_port.get(DIR_PORT_IP, 0)))
	# Restore the main directory's URL for the next phase.
	base_url = "http://127.0.0.1:%d" % DIR_PORT
	if not await _wait_health(10.0):
		_fail("main directory unreachable after security phase")


# ---------------------------------------------------------------- phase 3

func _phase_match() -> void:
	print("TEST phase 3: two accounts, real match, zero-sum MMR")
	var before_a := await _account("alice")
	var before_b := await _account("bob")
	var qa := await _http("POST", "/queue", {"name": "alice", "client_id": "acct-a"},
			alice_session)
	var qb := await _http("POST", "/queue", {"name": "bob", "client_id": "acct-b"},
			bob_session)
	_check(int(qa.get("status", 0)) == 200 and int(qb.get("status", 0)) == 200,
			"both accounts queued with a session")
	var ta := str(qa.get("data", {}).get("ticket", ""))
	var tb := str(qb.get("data", {}).get("ticket", ""))
	var sa := await _wait_ticket(ta, 12.0)
	var sb := await _wait_ticket(tb, 12.0)
	_check(str(sa.get("state", "")) == "matched" and str(sb.get("state", "")) == "matched",
			"both accounts matched")
	var room: Dictionary = sa.get("room", {})
	_check(str(room.get("code", "")) == str(sb.get("room", {}).get("code", "")),
			"both accounts are in the same room")
	var host := str(room.get("host", "127.0.0.1"))
	var port := int(room.get("port", 0))
	var room_code := str(room.get("code", ""))
	_check(port > 0, "matched room has a port")
	if port <= 0:
		return

	var log_a := _tmp_log("match-alice")
	var log_b := _tmp_log("match-bob")
	var pid_a := _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
			"host=%s" % host, "port=%d" % port, "auto=1", "start=0", "name=alice",
			"join_ticket=%s" % str(sa.get("join_ticket", "")),
			"team=%d" % int(sa.get("team", -1)), "timeout=120", "quit_delay=500",
			"move_ms=80"], log_a)
	var pid_b := _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
			"host=%s" % host, "port=%d" % port, "auto=1", "start=0", "name=bob",
			"join_ticket=%s" % str(sb.get("join_ticket", "")),
			"team=%d" % int(sb.get("team", -1)), "timeout=120", "quit_delay=500",
			"move_ms=80"], log_b)
	_check(pid_a > 0 and pid_b > 0, "two real clients spawned")
	var over := await _wait_logs([log_a, log_b], "FAKE MATCH_OVER", 140.0)
	_check(over, "match finished")
	var winner := _winner_of(_read_log(log_a))
	_check(winner >= 0, "parsed winner=%d" % winner)
	for pid in [pid_a, pid_b]:
		if pid > 0 and _alive(pid):
			OS.kill(pid)

	var ok_history := await _wait_accounts_history(
			["alice", "bob"], 1, 20.0)
	_check(ok_history, "both accounts have one history entry")
	var after_a := await _account("alice")
	var after_b := await _account("bob")
	var delta_a := int(after_a.get("mmr", 0)) - int(before_a.get("mmr", 0))
	var delta_b := int(after_b.get("mmr", 0)) - int(before_b.get("mmr", 0))
	_check(delta_a != 0 and delta_b != 0, "both MMR moved: %d / %d" % [delta_a, delta_b])
	_check(delta_a == -delta_b, "MMR change is zero-sum: %d / %d" % [delta_a, delta_b])
	var a_won := delta_a > 0
	var winner_name := "alice" if a_won else "bob"
	var team_a := int(sa.get("team", -1))
	_check((team_a == winner) == a_won,
			"%s won and gained MMR" % winner_name)

	var hist := await _http("GET", "/history", {}, alice_session)
	var matches: Array = hist.get("data", {}).get("matches", [])
	_check(matches.size() == 1, "alice history has exactly one match")
	if not matches.is_empty():
		var m: Dictionary = matches[0]
		_check(str(m.get("room", "")) == room_code, "history records the room code")
		_check(int(m.get("delta", 0)) == delta_a, "history delta matches MMR change")
		_check(int(m.get("mmr_before", 0)) == int(before_a.get("mmr", 0)),
				"history stores mmr_before")
		_check(int(m.get("winner", -1)) == winner, "history stores the winner team")

	var dir_text := _read_log(dir_log)
	_check(dir_text.contains("ACCT reported=2"), "room logged ACCT reported=2")


# ---------------------------------------------------------------- phase 4

func _phase_duplicate() -> void:
	print("TEST phase 4: duplicate /internal/result")
	var r1 := await _register("dup1", "secret4")
	var r2 := await _register("dup2", "secret4")
	var id1 := str(r1.get("data", {}).get("account", {}).get("id", ""))
	var id2 := str(r2.get("data", {}).get("account", {}).get("id", ""))
	var body := {
		"room_id": "dup-room", "secret": SECRET, "winner": 0, "duration_s": 61,
		"players": [{"key": "a:" + id1, "team": 0}, {"key": "a:" + id2, "team": 1},
				{"key": "g:guest-x", "team": 1}],
	}
	var first := await _http("POST", "/internal/result", body)
	_check(int(first.get("status", 0)) == 200, "first result -> 200")
	var mmr1 := int(first.get("data", {}).get("mmr", [{}])[0].get("after", 0)) if \
			not (first.get("data", {}).get("mmr", []) as Array).is_empty() else 0
	_check(int(first.get("data", {}).get("updated", 0)) == 2, "two accounts updated")
	var second := await _http("POST", "/internal/result", body)
	_check(bool(second.get("data", {}).get("duplicate", false)),
			"identical report is marked duplicate")
	_check(int(second.get("data", {}).get("mmr", [{}])[0].get("after", 0)) == mmr1,
			"duplicate report returns the same MMR")
	var me1 := await _account("dup1")
	_check(int(me1.get("mmr", 0)) == mmr1, "MMR changed only once")
	var hist1: Array = (await _http("GET", "/history", {},
			str(r1.get("data", {}).get("session", "")))).get("data", {}).get("matches", [])
	_check(hist1.size() == 1, "duplicate report does not add a history entry")


# ---------------------------------------------------------------- phase 5

func _phase_restart() -> void:
	print("TEST phase 5: directory restart")
	var before := await _account("alice")
	var before_hist: Array = (await _http("GET", "/history", {},
			alice_session)).get("data", {}).get("matches", [])
	var before_code := str(before.get("name", ""))
	_check(before_code == "alice", "alice exists before restart")
	await _wait(2.5)
	_kill_logged_rooms(dir_log)
	_kill_dir(int(_dir_pid_by_port.get(DIR_PORT, 0)))
	await _wait(1.5)
	dir_log = _spawn_dir(DIR_PORT, ROOM_PORTS, data_path,
			["queue_timeout=%d" % QUEUE_TIMEOUT_S, "autostart_wait=25",
			"tiebreak=20", "sudden_death=10", "auth_ip_per_min=1000",
			"auth_user_per_s=0", "report=5", "idle=20", "cap=6"])
	base_url = "http://127.0.0.1:%d" % DIR_PORT
	_check(await _wait_health(10.0), "restarted directory health ok")
	var after := await _account("alice")
	_check(int(after.get("mmr", 0)) == int(before.get("mmr", 0)),
			"MMR survives restart (%d)" % int(after.get("mmr", 0)))
	_check(int(after.get("wins", 0)) == int(before.get("wins", 0))
			and int(after.get("losses", 0)) == int(before.get("losses", 0)),
			"wins/losses survive restart")
	var after_hist: Array = (await _http("GET", "/history", {},
			alice_session)).get("data", {}).get("matches", [])
	_check(after_hist.size() == before_hist.size(), "history survives restart (%d)" %
			after_hist.size())
	_check(int(after_hist[0].get("delta", 0)) == int(before_hist[0].get("delta", 0)),
			"history contents survive restart")
	var me := await _http("GET", "/auth/me", {}, alice_session)
	_check(int(me.get("status", 0)) == 200, "session survives restart")
	var login := await _login("alice", "secret1")
	_check(int(login.get("status", 0)) == 200, "alice can still log in after restart")
	var dup := await _register("ALICE", "secret1")
	_check(int(dup.get("status", 0)) == 409, "user_taken still enforced after restart")


# ---------------------------------------------------------------- phase 6

func _phase_corrupt() -> void:
	print("TEST phase 6: corrupt data file")
	var path := _tmp_json("corrupt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("{ definitely not json")
	f.close()
	var log := _spawn_dir(DIR_PORT_CORRUPT, "27860-27870", path,
			["report=10", "cap=1"])
	base_url = "http://127.0.0.1:%d" % DIR_PORT_CORRUPT
	var healthy := await _wait_health(10.0)
	_check(healthy, "directory starts with a corrupt data file")
	var backed_up := false
	var dir := DirAccess.open(path.get_base_dir())
	if dir != null:
		for name in dir.get_files():
			if str(name).begins_with(path.get_file() + ".corrupt-"):
				backed_up = true
	_check(backed_up, "corrupt file was renamed to .corrupt-<ts>")
	_check(_read_log(log).contains("DIRECTORY data corrupt"),
			"corruption logged as an error")
	_kill_dir(int(_dir_pid_by_port.get(DIR_PORT_CORRUPT, 0)))
	base_url = "http://127.0.0.1:%d" % DIR_PORT
	if not await _wait_health(10.0):
		_fail("main directory unreachable after corruption phase")


# ---------------------------------------------------------------- phase 7

func _phase_matchmaking() -> void:
	print("TEST phase 7: MMR matchmaking with 12 waiting groups")
	var seed_path := _tmp_json("mmr")
	var mmrs := [1000, 1005, 990, 1010, 1020, 980, 1030, 1040, 970, 950, 1200, 1250]
	var accounts := {}
	var sessions := {}
	var exp := int(Time.get_unix_time_from_system()) + 3600
	for i in mmrs.size():
		var id := "mmracct%02d" % i
		var name := "mmr%02d" % i
		accounts[id] = {"id": id, "name": name, "mmr": mmrs[i], "wins": i, "losses": 0,
				"salt": NetCrypto.salt_for(name), "k_hex": "00".repeat(32),
				"created_at": exp, "history": []}
		sessions["sess-mmr-%02d" % i] = {"account_id": id, "exp": exp}
	_write_json(seed_path, {"version": 1, "accounts": accounts, "sessions": sessions})
	var log := _spawn_dir(DIR_PORT_MMR, "27870-27880", seed_path,
			["queue_timeout=5", "auth_ip_per_min=1000", "auth_user_per_s=0",
			"cap=4", "report=10"])
	base_url = "http://127.0.0.1:%d" % DIR_PORT_MMR
	if not await _wait_health(10.0):
		_fail("MMR directory did not start")
		return
	var tickets: Array[String] = []
	var started_ms: Array[int] = []
	for i in mmrs.size():
		var r := await _http("POST", "/queue", {"name": "mmr%02d" % i,
				"client_id": "mmr-cid-%02d" % i}, "sess-mmr-%02d" % i)
		_check(int(r.get("status", 0)) == 200, "MMR account %d queued" % i)
		tickets.append(str(r.get("data", {}).get("ticket", "")))
		started_ms.append(Time.get_ticks_msec())

	var states: Array = []
	for i in 10:
		states.append(await _wait_ticket(tickets[i], 12.0))
	var first_room := ""
	var selected_mmrs: Array[int] = []
	for i in 10:
		_check(str(states[i].get("state", "")) == "matched",
				"close-MMR queue %d matched" % i)
		if first_room == "":
			first_room = str(states[i].get("room", {}).get("code", ""))
		elif str(states[i].get("room", {}).get("code", "")) != first_room:
			_check(false, "close-MMR group split across rooms")
		selected_mmrs.append(mmrs[i])
	var anchor := float(mmrs[0])
	var total := 0.0
	for m in selected_mmrs:
		total += float(m)
	var avg := total / maxf(1.0, selected_mmrs.size())
	var wait_s := (Time.get_ticks_msec() - started_ms[0]) / 1000.0
	var tol := mini(1000, 100 + 100 * int(wait_s / 10.0))
	_check(absf(avg - anchor) <= float(tol),
			"first match average within MMR tolerance (avg=%.1f anchor=%.1f tol=%d)" %
			[avg, anchor, tol])

	var stragglers := 0
	var last_room := ""
	for i in range(10, 12):
		var st := await _wait_ticket(tickets[i], 12.0)
		if str(st.get("state", "")) == "matched":
			stragglers += 1
			last_room = str(st.get("room", {}).get("code", ""))
	_check(stragglers == 2, "high-MMR stragglers still match on timeout")
	_check(last_room != first_room, "stragglers get their own room")
	var elapsed := (Time.get_ticks_msec() - started_ms[10]) / 1000.0
	_check(elapsed >= 3.5, "stragglers waited for the queue timeout (%.1fs)" % elapsed)
	var health := await _http("GET", "/health")
	_check(int(health.get("status", 0)) == 200, "MMR directory healthy after matches")
	_kill_logged_rooms(log)
	_kill_dir(int(_dir_pid_by_port.get(DIR_PORT_MMR, 0)))
	base_url = "http://127.0.0.1:%d" % DIR_PORT
	if not await _wait_health(10.0):
		_fail("main directory unreachable after MMR phase")


# ---------------------------------------------------------------- phase 8

func _phase_guest() -> void:
	print("TEST phase 8: guests match without persistence")
	var before := await _http("GET", "/leaderboard?limit=100")
	var before_count := (before.get("data", {}).get("players", []) as Array).size()
	var q1 := await _http("POST", "/queue", {"name": "guest1", "client_id": "g-cid-1"})
	var q2 := await _http("POST", "/queue", {"name": "guest2", "client_id": "g-cid-2"})
	var t1 := str(q1.get("data", {}).get("ticket", ""))
	var t2 := str(q2.get("data", {}).get("ticket", ""))
	var s1 := await _wait_ticket(t1, 12.0)
	var s2 := await _wait_ticket(t2, 12.0)
	_check(str(s1.get("state", "")) == "matched" and str(s2.get("state", "")) == "matched",
			"guests match without a session")
	var payload := JoinTicket.b64url_decode(str(s1.get("join_ticket", ""))).get_string_from_utf8()
	_check(payload.contains("|g:g-cid-1|"), "guest join ticket carries g:<client_id>")
	var after := await _http("GET", "/leaderboard?limit=100")
	var after_count := (after.get("data", {}).get("players", []) as Array).size()
	_check(before_count == after_count, "guest queue writes no accounts (%d)" % after_count)


# ---------------------------------------------------------------- phase 9

func _phase_ten() -> void:
	print("TEST phase 9: 10 clients, 2 accounts")
	var qa := await _http("POST", "/queue", {"name": "alice", "client_id": "acct-a"},
			alice_session)
	var qb := await _http("POST", "/queue", {"name": "bob", "client_id": "acct-b"},
			bob_session)
	var tickets: Array[String] = [str(qa.get("data", {}).get("ticket", "")),
			str(qb.get("data", {}).get("ticket", ""))]
	var sessions: Array[String] = [alice_session, bob_session]
	for i in 8:
		var r := await _http("POST", "/queue", {"name": "ten-guest-%d" % i,
				"client_id": "ten-guest-%d" % i})
		tickets.append(str(r.get("data", {}).get("ticket", "")))
		sessions.append("")
	var states: Array = []
	for i in tickets.size():
		states.append(await _wait_ticket(tickets[i], 15.0))
	var room := ""
	for i in states.size():
		_check(str(states[i].get("state", "")) == "matched",
				"ten-client queue %d matched" % i)
		var rc := str(states[i].get("room", {}).get("code", ""))
		if room == "":
			room = rc
		elif rc != room:
			_check(false, "ten-client queue split rooms")
	var host := str(states[0].get("room", {}).get("host", "127.0.0.1"))
	var port := int(states[0].get("room", {}).get("port", 0))
	_check(room != "" and port > 0, "ten-client match has a room")

	var before_a := await _account("alice")
	var before_b := await _account("bob")
	var hists_a: Array = (await _http("GET", "/history", {}, alice_session)).get("data", {}).get("matches", [])
	var hists_b: Array = (await _http("GET", "/history", {}, bob_session)).get("data", {}).get("matches", [])
	var logs: Array[String] = []
	var pids: Array[int] = []
	for i in tickets.size():
		var lp := _tmp_log("ten-%d" % i)
		var pid := _spawn_logged(godot,
				["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
				"host=%s" % host, "port=%d" % port, "auto=1", "start=0",
				"name=%s" % ("alice" if i == 0 else ("bob" if i == 1 else "ten-%d" % i)),
				"join_ticket=%s" % str(states[i].get("join_ticket", "")),
				"team=%d" % int(states[i].get("team", -1)), "timeout=180",
				"quit_delay=500", "move_ms=80"], lp)
		logs.append(lp)
		pids.append(pid)
	_check(pids.size() == 10, "ten fake clients spawned")
	var over := await _wait_logs(logs, "FAKE MATCH_OVER", 180.0)
	_check(over, "ten-client match finished")
	for pid in pids:
		if pid > 0 and _alive(pid):
			OS.kill(pid)
	var fails := 0
	for lp in logs:
		if _read_log(lp).contains("FAKE FAIL"):
			fails += 1
	_check(fails == 0, "no fake-client failures")

	var ok := await _wait_accounts_history(["alice", "bob"], 2, 20.0)
	_check(ok, "both accounts gained a second history entry")
	var after_a := await _account("alice")
	var after_b := await _account("bob")
	_check(int(after_a.get("mmr", 0)) != int(before_a.get("mmr", 0))
			or int(after_b.get("mmr", 0)) != int(before_b.get("mmr", 0)),
			"ten-client match moved account MMR")
	var hist_a: Array = (await _http("GET", "/history", {}, alice_session)).get("data", {}).get("matches", [])
	var hist_b: Array = (await _http("GET", "/history", {}, bob_session)).get("data", {}).get("matches", [])
	_check(hist_a.size() == hists_a.size() + 1 and hist_b.size() == hists_b.size() + 1,
			"history grew by one for both accounts")
	var txt := _read_log(dir_log)
	var err_zero := 0
	for line in txt.split("\n"):
		if line.begins_with("SERVE") and line.contains("err=0"):
			err_zero += 1
	_check(err_zero > 0, "room reported server err=0")
	_check(txt.contains("ACCT reported=2"), "ten-client room reported 2 accounts")


# ---------------------------------------------------------------- auth helpers

func _register(name: String, password: String) -> Dictionary:
	var salt_r := await _http("GET", "/auth/salt?user=" + name.to_lower().uri_encode())
	var salt := str(salt_r.get("data", {}).get("salt", ""))
	var ch := await _http("GET", "/auth/challenge")
	var nonce := str(ch.get("data", {}).get("nonce", ""))
	var k := NetCrypto.derive_k_hex(password, name, salt)
	var r := await _http("POST", "/auth/register",
			{"user": name, "k_hex": k, "nonce": nonce,
			"proof": NetCrypto.proof_hex(k, nonce)})
	r["k"] = k
	return r


func _login(name: String, password: String) -> Dictionary:
	var salt_r := await _http("GET", "/auth/salt?user=" + name.to_lower().uri_encode())
	var salt := str(salt_r.get("data", {}).get("salt", ""))
	var ch := await _http("GET", "/auth/challenge")
	var nonce := str(ch.get("data", {}).get("nonce", ""))
	var k := NetCrypto.derive_k_hex(password, name, salt)
	return await _http("POST", "/auth/login",
			{"user": name, "k_hex": k, "nonce": nonce,
			"proof": NetCrypto.proof_hex(k, nonce)})


func _account(name: String) -> Dictionary:
	var r := await _http("GET", "/leaderboard?limit=100")
	for p in r.get("data", {}).get("players", []):
		if str(p.get("name", "")) == name:
			return p
	return {}


func _wait_accounts_history(names: Array, count: int, seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var ok := true
		for name in names:
			var token := alice_session if str(name) == "alice" else bob_session
			var r := await _http("GET", "/history", {}, token)
			var matches: Array = r.get("data", {}).get("matches", [])
			if matches.size() < count:
				ok = false
				break
		if ok:
			return true
		await _wait(0.4)
	return false


# ---------------------------------------------------------------- process helpers

func _spawn_dir(port: int, ports: String, data: String, extra: Array) -> String:
	var log := _tmp_log("dir-%d" % port)
	var args: Array = ["--headless", "--path", proj, "-s", "tools/directory.gd", "--",
			"port=%d" % port, "ports=" + ports, "public_host=127.0.0.1",
			"secret=" + SECRET, "data=" + data, "cap=4"]
	args.append_array(extra)
	var pid := _spawn_logged(godot, args, log)
	dir_pid = pid
	_dir_pid_by_port[port] = pid
	_spawned_dirs.append(pid)
	_dir_logs.append(log)
	return log


func _kill_dir(pid: int) -> void:
	if pid > 0 and _alive(pid):
		OS.kill(pid)


## Leftover rooms from an earlier interrupted run hold UDP ports in our test range.
func _kill_stale() -> void:
	OS.execute("pkill", ["-f", "tools/serve.gd.*port=278"])
	OS.execute("pkill", ["-f", "tools/directory.gd.*port=278"])


func _kill_logged_rooms(log: String) -> void:
	for line in _read_log(log).split("\n"):
		if not line.begins_with("DIR spawn"):
			continue
		var pid := 0
		for part in line.split(" "):
			var eq := part.find("=")
			if eq > 0 and part.substr(0, eq) == "pid":
				pid = int(part.substr(eq + 1))
		if pid > 0 and _alive(pid):
			OS.kill(pid)


func _finish() -> void:
	for log in _dir_logs:
		_kill_logged_rooms(log)
	for pid in _spawned_dirs:
		if int(pid) > 0 and _alive(int(pid)):
			OS.kill(int(pid))
	await _wait(0.5)
	_kill_stale()
	if failures.is_empty():
		print("TEST_ACCOUNTS PASS")
		quit(0)
	else:
		print("TEST_ACCOUNTS FAIL %d" % failures.size())
		for f in failures:
			print("  - " + f)
		quit(1)


func _winner_of(text: String) -> int:
	for line in text.split("\n"):
		var at := line.find("FAKE MATCH_OVER winner=")
		if at < 0:
			continue
		var rest := line.substr(at + len("FAKE MATCH_OVER winner="))
		var head := rest.split(" ", true, 1)[0]
		if head == "DAWN":
			return 0
		if head == "DUSK":
			return 1
		if head.is_valid_int():
			return int(head)
	return -1


# ---------------------------------------------------------------- HTTP / IO helpers

func _http(method: String, path: String, body: Dictionary = {},
		token: String = "") -> Dictionary:
	var req := HTTPRequest.new()
	req.timeout = 5.0
	root.add_child(req)
	var payload := "" if body.is_empty() else JSON.stringify(body)
	var headers := PackedStringArray(["Content-Type: application/json"])
	if token != "":
		headers.append("Authorization: Bearer " + token)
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


func _no_auth(path: String) -> int:
	var r := await _http("GET", path)
	return int(r.get("status", 0))


func _wait_health(seconds: float) -> bool:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var h := await _http("GET", "/health")
		if int(h.get("status", 0)) == 200:
			return true
		await _wait(0.2)
	return false


func _wait_ticket(ticket: String, seconds: float) -> Dictionary:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	var last := {}
	while Time.get_ticks_msec() < deadline:
		var r := await _http("GET", "/queue/" + ticket)
		last = r.get("data", {})
		if str(last.get("state", "")) != "waiting":
			return last
		await _wait(0.25)
	return last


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
		await _wait(0.4)
	return false


func _write_json(path: String, doc: Dictionary) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string(JSON.stringify(doc))
	f.close()


func _spawn_logged(exe: String, args: Array, log_path: String) -> int:
	_logs.append(log_path)
	var parts: Array[String] = []
	parts.append(_sh(exe))
	for a in args:
		parts.append(_sh(str(a)))
	var cmd := "exec " + " ".join(parts) + " >" + _sh(log_path) + " 2>&1"
	return OS.create_process("/bin/bash", ["-c", cmd])


func _sh(s: String) -> String:
	return "'" + s.replace("'", "'\\''") + "'"


func _tmp_log(tag: String) -> String:
	_log_seq += 1
	return "/tmp/opencode/accounts-test-%d-%d-%s.log" % [OS.get_process_id(), _log_seq, tag]


func _tmp_json(tag: String) -> String:
	_log_seq += 1
	var path := "/tmp/opencode/accounts-data-%d-%d-%s.json" % [
			OS.get_process_id(), _log_seq, tag]
	for suffix in ["", ".tmp"]:
		if FileAccess.file_exists(path + suffix):
			DirAccess.remove_absolute(path + suffix)
	var dir := DirAccess.open(path.get_base_dir())
	if dir != null:
		for name in dir.get_files():
			if str(name).begins_with(path.get_file() + ".corrupt-"):
				DirAccess.remove_absolute(path.get_base_dir() + "/" + str(name))
	return path


func _read_log(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	return FileAccess.get_file_as_string(path)


func _alive(pid: int) -> bool:
	return pid > 0 and OS.is_process_running(pid)


func _wait(seconds: float) -> void:
	await create_timer(seconds).timeout


func _check(cond: bool, what: String) -> void:
	if cond:
		print("PASS " + what)
	else:
		failures.append(what)
		print("FAIL " + what)


func _fail(what: String) -> void:
	failures.append(what)
	print("FAIL " + what)
