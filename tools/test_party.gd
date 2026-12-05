extends SceneTree
## End-to-end test for parties, group matching and JOIN tickets.
##
##   godot --headless --path . -s tools/test_party.gd
##
## Phases:
##   1. 3-person party + 7 solos -> one room, party together, teams 5/5
##   2. 4-person party + 4-person party + 3 solos -> no split, 5/5, one solo left waiting
##   3. a sixth member of a full party -> 409 party_full
##   4. leader leaves -> transfer; last member leaves -> party gone, queue empty
##   5. JOIN tickets: valid team reservation, tampered team/signature/expiry -> REJECT 5
##   6. legacy clients without JOIN still start a match (regression)
##   7. 10 real clients (incl. a 3-person party) finish a match with server err=0
##
## Existing protocol / prediction / reconnect suites are run separately.

const DIR_PORT := 27699
const DIR_PORT_2 := 27799
const ROOM_PORTS := "27600-27620"
const ROOM_PORTS_2 := "27720-27740"
const SECRET := "partytest"
const QUEUE_TIMEOUT_S := 20
const PARTY_TTL_S := 60

const JoinTicket := preload("res://scripts/net/join_ticket.gd")

var failures: Array[String] = []
var base_url := ""
var proj := ""
var godot := ""
var dir_pid := 0
var dir2_pid := 0
var dir_log := ""
var dir2_log := ""
var _log_seq := 0
var _logs: Array[String] = []


func _initialize() -> void:
	proj = ProjectSettings.globalize_path("res://").trim_suffix("/")
	godot = OS.get_executable_path()
	call_deferred("_run")


func _run() -> void:
	print("TEST party proj=%s godot=%s" % [proj, godot])
	base_url = "http://127.0.0.1:%d" % DIR_PORT
	dir_log = _tmp_log("party-dir-a")
	dir_pid = _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/directory.gd", "--",
			"port=%d" % DIR_PORT, "ports=" + ROOM_PORTS, "cap=6", "idle=20",
			"queue_timeout=%d" % QUEUE_TIMEOUT_S, "party_ttl=%d" % PARTY_TTL_S,
			"public_host=127.0.0.1", "secret=" + SECRET,
			"tiebreak=60", "sudden_death=45", "report=10"], dir_log)
	if dir_pid <= 0 or not await _wait_health(10.0):
		_fail("directory A did not start")
		_finish()
		return
	_check(true, "directory A health ok")

	await _phase_one()
	await _phase_two()
	await _phase_three()
	await _phase_four()
	await _phase_join_tickets()
	await _phase_legacy()
	await _phase_ten_clients()

	_finish()


# ---------------------------------------------------------------- phase 1

func _phase_one() -> void:
	print("TEST phase 1: 3 party + 7 solo")
	var ids: Array[String] = ["p1-a", "p1-b", "p1-c"]
	var created := await _create_party("party-one", ids[0])
	var code := str(created.get("code", ""))
	_check(code.length() == 4, "party code is 4 chars: %s" % code)
	for i in range(1, 3):
		var joined := await _join_party(code, "member%d" % i, ids[i])
		_check(int(joined.get("status", 0)) == 200, "party join %d -> 200" % i)
	var queued := await _queue_party(code, ids[0])
	_check(int(queued.get("status", 0)) == 200, "party queued as a group")

	var solo_tickets: Array[String] = []
	for i in 7:
		var q := await _http("POST", "/queue", {"name": "solo%d" % i, "client_id": "p1-solo-%d" % i})
		_check(int(q.get("status", 0)) == 200, "solo %d queued" % i)
		solo_tickets.append(str(q.get("data", {}).get("ticket", "")))

	var party_state := await _wait_party_state(code, ids[0], ["MATCHED"], 25.0)
	_check(str(party_state.get("state", "")) == "MATCHED", "3-party matched")
	var room: Dictionary = party_state.get("room", {}) if typeof(party_state.get("room")) == TYPE_DICTIONARY else {}
	var room_code := str(room.get("code", ""))
	_check(room_code.length() == 4, "party has a room code: %s" % room_code)

	var teams: Array[int] = []
	for cid in ids:
		var view := await _get_party(code, cid)
		teams.append(int(view.get("team", -1)))
		_check(str(view.get("join_ticket", "")) != "", "member %s got a join ticket" % cid)
	_check(teams.size() == 3 and teams[0] == teams[1] and teams[1] == teams[2],
			"3 party members share one team: %s" % str(teams))
	var counts := [0, 0]
	if teams.size() == 3 and teams[0] >= 0:
		counts[teams[0]] += 3
	for i in solo_tickets.size():
		var st := await _wait_ticket(solo_tickets[i], 10.0)
		_check(str(st.get("state", "")) == "matched", "solo %d matched" % i)
		_check(str(st.get("room", {}).get("code", "")) == room_code, "solo %d in the party room" % i)
		var t := int(st.get("team", -1))
		if t >= 0 and t < 2:
			counts[t] += 1
		_check(str(st.get("join_ticket", "")) != "", "solo %d got a join ticket" % i)
	_check(counts[0] == 5 and counts[1] == 5, "teams are 5/5: %s" % str(counts))


# ---------------------------------------------------------------- phase 2

func _phase_two() -> void:
	print("TEST phase 2: 4 + 4 party + 3 solo")
	var a_ids: Array[String] = ["p2a-0", "p2a-1", "p2a-2", "p2a-3"]
	var b_ids: Array[String] = ["p2b-0", "p2b-1", "p2b-2", "p2b-3"]
	var a := await _create_party("party-a", a_ids[0])
	var b := await _create_party("party-b", b_ids[0])
	for i in range(1, 4):
		await _join_party(str(a.get("code", "")), "a%d" % i, a_ids[i])
		await _join_party(str(b.get("code", "")), "b%d" % i, b_ids[i])
	await _queue_party(str(a.get("code", "")), a_ids[0])
	await _queue_party(str(b.get("code", "")), b_ids[0])
	var solo_tickets: Array[String] = []
	for i in 3:
		var q := await _http("POST", "/queue", {"name": "p2-solo%d" % i, "client_id": "p2-solo-%d" % i})
		solo_tickets.append(str(q.get("data", {}).get("ticket", "")))

	var a_state := await _wait_party_state(str(a.get("code", "")), a_ids[0], ["MATCHED"], 25.0)
	var b_state := await _wait_party_state(str(b.get("code", "")), b_ids[0], ["MATCHED"], 25.0)
	_check(str(a_state.get("state", "")) == "MATCHED", "party A matched")
	_check(str(b_state.get("state", "")) == "MATCHED", "party B matched")
	var room_a: Dictionary = a_state.get("room", {}) if typeof(a_state.get("room")) == TYPE_DICTIONARY else {}
	var room_b: Dictionary = b_state.get("room", {}) if typeof(b_state.get("room")) == TYPE_DICTIONARY else {}
	_check(str(room_a.get("code", "")) == str(room_b.get("code", "")),
			"both parties share one room: %s / %s" % [room_a.get("code", ""), room_b.get("code", "")])

	var a_teams: Array[int] = []
	var b_teams: Array[int] = []
	for cid in a_ids:
		a_teams.append(int((await _get_party(str(a.get("code", "")), cid)).get("team", -1)))
	for cid in b_ids:
		b_teams.append(int((await _get_party(str(b.get("code", "")), cid)).get("team", -1)))
	_check(_all_equal(a_teams), "party A is not split: %s" % str(a_teams))
	_check(_all_equal(b_teams), "party B is not split: %s" % str(b_teams))

	var counts := [0, 0]
	for t in a_teams:
		if t >= 0 and t < 2:
			counts[t] += 1
	for t in b_teams:
		if t >= 0 and t < 2:
			counts[t] += 1
	var matched_solos := 0
	for i in solo_tickets.size():
		var st := await _http("GET", "/queue/" + solo_tickets[i])
		var data: Dictionary = st.get("data", {})
		if str(data.get("state", "")) == "matched":
			matched_solos += 1
			var t := int(data.get("team", -1))
			if t >= 0 and t < 2:
				counts[t] += 1
		elif i == solo_tickets.size() - 1:
			_check(str(data.get("state", "")) == "waiting",
					"the group that did not fit stays queued")
	_check(matched_solos == 2, "two solos filled the room (got %d)" % matched_solos)
	_check(counts[0] + counts[1] <= 10, "room holds at most 10: %d" % (counts[0] + counts[1]))
	_check(counts[0] == 5 and counts[1] == 5, "teams balanced 5/5: %s" % str(counts))
	await _http("DELETE", "/queue/" + solo_tickets[solo_tickets.size() - 1])


# ---------------------------------------------------------------- phase 3

func _phase_three() -> void:
	print("TEST phase 3: party capacity")
	var ids: Array[String] = ["p3-0", "p3-1", "p3-2", "p3-3", "p3-4"]
	var p := await _create_party("full", ids[0])
	var code := str(p.get("code", ""))
	for i in range(1, 5):
		var joined := await _join_party(code, "m%d" % i, ids[i])
		_check(int(joined.get("status", 0)) == 200, "party fill %d -> 200" % i)
	var sixth := await _join_party(code, "m5", "p3-5")
	_check(int(sixth.get("status", 0)) == 409, "sixth member -> 409 (got %d)" %
			int(sixth.get("status", 0)))
	_check(str(sixth.get("data", {}).get("error", "")) == "party_full",
			"sixth member error=party_full")


# ---------------------------------------------------------------- phase 4

func _phase_four() -> void:
	print("TEST phase 4: leader transfer / disband")
	var a := "p4-a"
	var b := "p4-b"
	var c := "p4-c"
	var p := await _create_party("leaving", a)
	var code := str(p.get("code", ""))
	await _join_party(code, "B", b)
	await _join_party(code, "C", c)
	var q := await _http("POST", "/parties/%s/queue" % code, {"client_id": a})
	_check(int(q.get("status", 0)) == 200, "leader queued the party")
	var health := await _http("GET", "/health")
	_check(int(health.get("data", {}).get("queue", -1)) >= 3, "queue counts the party members")

	var left := await _http("DELETE", "/parties/%s/members/%s" % [code, a])
	_check(int(left.get("status", 0)) == 200, "leader left")
	var view := await _get_party(code, b)
	_check(str(view.get("leader_id", "")) == b, "leadership transferred to the earliest member")
	_check(bool(view.get("leader", false)), "new leader sees leader=true")

	await _http("DELETE", "/parties/%s/members/%s" % [code, b])
	await _http("DELETE", "/parties/%s/members/%s" % [code, c])
	var gone := await _http("GET", "/parties/" + code)
	_check(int(gone.get("status", 0)) == 404, "empty party is gone")
	health = await _http("GET", "/health")
	_check(int(health.get("data", {}).get("queue", -1)) == 0, "queue has no party residue")


# ---------------------------------------------------------------- phase 5

func _phase_join_tickets() -> void:
	print("TEST phase 5: JOIN tickets")
	var created := await _http("POST", "/rooms", {"name": "ticket-room"})
	var room: Dictionary = created.get("data", {})
	var code := str(room.get("code", ""))
	var host := str(room.get("host", "127.0.0.1"))
	var port := int(room.get("port", 0))
	var listed := await _wait_room(code, 6.0)
	_check(not listed.is_empty(), "ticket room registered")
	var spawn := _parse_spawn_log(_read_log(dir_log), code)
	var room_id := str(spawn.get("room_id", ""))
	_check(room_id != "", "parsed room id %s" % room_id)
	var exp := int(Time.get_unix_time_from_system()) + 600

	var good := JoinTicket.encode(SECRET, room_id, "ticket-good", 1, exp)
	var good_log := _tmp_log("ticket-good")
	var good_pid := _spawn_fake(host, port, good_log, "ticket-good", good, 1, 0, 5.0)
	_check(await _wait_pids_gone([good_pid], 15.0), "valid-ticket client left")
	var good_txt := _read_log(good_log)
	_check(good_txt.contains("FAKE welcome slot="), "valid ticket accepted")
	var good_slot := _welcome_slot(good_txt)
	_check(good_slot >= 5, "valid team-1 ticket got a DUSK slot (%d)" % good_slot)

	var tamper_team := _tamper_team(good)
	var tamper_log := _tmp_log("ticket-team")
	var tamper_pid := _spawn_fake(host, port, tamper_log, "ticket-team", tamper_team, -1, 0, 4.0)
	_check(await _wait_pids_gone([tamper_pid], 15.0), "tampered-team client left")
	_check(_read_log(tamper_log).contains("FAKE FAIL join ticket rejected"),
			"tampered team -> REJECT 5")

	var bad_mac := _flip_last(good)
	var mac_log := _tmp_log("ticket-mac")
	var mac_pid := _spawn_fake(host, port, mac_log, "ticket-mac", bad_mac, -1, 0, 4.0)
	_check(await _wait_pids_gone([mac_pid], 15.0), "bad-signature client left")
	_check(_read_log(mac_log).contains("FAKE FAIL join ticket rejected"),
			"bad signature -> REJECT 5")

	var expired := JoinTicket.encode(SECRET, room_id, "ticket-old", 0,
			int(Time.get_unix_time_from_system()) - 5)
	var old_log := _tmp_log("ticket-expired")
	var old_pid := _spawn_fake(host, port, old_log, "ticket-expired", expired, -1, 0, 4.0)
	_check(await _wait_pids_gone([old_pid], 15.0), "expired-ticket client left")
	_check(_read_log(old_log).contains("FAKE FAIL join ticket rejected"),
			"expired ticket -> REJECT 5")

	var still := await _wait_room(code, 3.0)
	_check(not still.is_empty(), "room survives bad tickets")
	var health := await _http("GET", "/health")
	_check(int(health.get("status", 0)) == 200, "directory survives bad tickets")
	# A correct ticket still works after the rejects (server is not wedged).
	var again := _tmp_log("ticket-again")
	var again_pid := _spawn_fake(host, port, again, "ticket-again",
			JoinTicket.encode(SECRET, room_id, "ticket-again", 0, exp), 0, 0, 5.0)
	_check(await _wait_pids_gone([again_pid], 15.0), "post-reject valid ticket left")
	_check(_read_log(again).contains("FAKE welcome slot="), "valid ticket accepted after rejects")


# ---------------------------------------------------------------- phase 6

func _phase_legacy() -> void:
	print("TEST phase 6: legacy clients without JOIN")
	var created := await _http("POST", "/rooms", {"name": "legacy-room"})
	var room: Dictionary = created.get("data", {})
	var code := str(room.get("code", ""))
	var host := str(room.get("host", "127.0.0.1"))
	var port := int(room.get("port", 0))
	_check(not (await _wait_room(code, 6.0)).is_empty(), "legacy room registered")
	var log0 := _tmp_log("legacy-0")
	var log1 := _tmp_log("legacy-1")
	var pid0 := _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
			"host=%s" % host, "port=%d" % port, "auto=1", "start=1", "start_delay=5",
			"ready_delay=60", "timeout=25", "quit_delay=500", "name=old0"], log0)
	# Both clients arm START: only slot 0 actually sends it, so whichever connects first as
	# host waits 5 s and both peers are in the lobby before the match starts.
	var pid1 := _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
			"host=%s" % host, "port=%d" % port, "auto=1", "start=1", "start_delay=5",
			"ready_delay=60", "timeout=25", "quit_delay=500", "name=old1"], log1)
	_check(await _wait_logs([log0, log1], "FAKE MATCH_START", 25.0),
			"legacy clients start a match without JOIN")
	_check(_read_log(log0).contains("FAKE welcome slot="), "legacy welcome ok")
	for pid in [pid0, pid1]:
		if pid > 0 and _alive(pid):
			OS.kill(pid)


# ---------------------------------------------------------------- phase 7

func _phase_ten_clients() -> void:
	print("TEST phase 7: 10 clients, 3-person party")
	dir2_log = _tmp_log("party-dir-b")
	dir2_pid = _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/directory.gd", "--",
			"port=%d" % DIR_PORT_2, "ports=" + ROOM_PORTS_2, "cap=4", "idle=20",
			"queue_timeout=%d" % QUEUE_TIMEOUT_S, "party_ttl=%d" % PARTY_TTL_S,
			"public_host=127.0.0.1", "secret=" + SECRET,
			"tiebreak=40", "sudden_death=30", "report=5"], dir2_log)
	var old_base := base_url
	base_url = "http://127.0.0.1:%d" % DIR_PORT_2
	if not await _wait_health(10.0):
		_fail("directory B did not start")
		base_url = old_base
		return
	var party_ids: Array[String] = ["p7-a", "p7-b", "p7-c"]
	var p := await _create_party("ten", party_ids[0])
	var code := str(p.get("code", ""))
	for i in range(1, 3):
		await _join_party(code, "p7m%d" % i, party_ids[i])
	await _queue_party(code, party_ids[0])
	var solo_tickets: Array[String] = []
	for i in 7:
		var q := await _http("POST", "/queue", {"name": "p7solo%d" % i, "client_id": "p7-solo-%d" % i})
		solo_tickets.append(str(q.get("data", {}).get("ticket", "")))
	var state := await _wait_party_state(code, party_ids[0], ["MATCHED"], 25.0)
	_check(str(state.get("state", "")) == "MATCHED", "ten-client party matched")
	var room: Dictionary = state.get("room", {}) if typeof(state.get("room")) == TYPE_DICTIONARY else {}
	var host := str(room.get("host", "127.0.0.1"))
	var port := int(room.get("port", 0))
	var room_code := str(room.get("code", ""))
	var entries: Array = []
	for cid in party_ids:
		var view := await _get_party(code, cid)
		entries.append({"name": cid, "team": int(view.get("team", -1)),
				"ticket": str(view.get("join_ticket", ""))})
	var matched_solos := 0
	for i in solo_tickets.size():
		var st := await _wait_ticket(solo_tickets[i], 10.0)
		if str(st.get("state", "")) == "matched" \
				and str(st.get("room", {}).get("code", "")) == room_code:
			matched_solos += 1
			entries.append({"name": "p7-solo-%d" % i, "team": int(st.get("team", -1)),
					"ticket": str(st.get("join_ticket", ""))})
	_check(entries.size() == 10 and matched_solos == 7,
			"10 players matched (party 3 + solos %d)" % matched_solos)

	var logs: Array[String] = []
	var pids: Array[int] = []
	for i in entries.size():
		var e: Dictionary = entries[i]
		var log_path := _tmp_log("ten-%d" % i)
		var pid := _spawn_logged(godot,
				["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
				"host=%s" % host, "port=%d" % port, "auto=1", "start=0",
				"name=%s" % str(e["name"]), "join_ticket=%s" % str(e["ticket"]),
				"team=%d" % int(e["team"]), "timeout=180", "quit_delay=500",
				"move_ms=80"], log_path)
		logs.append(log_path)
		pids.append(pid)
	_check(entries.size() == 10 and pids.size() == 10, "10 fake clients spawned")

	var all_over := await _wait_logs(logs, "FAKE MATCH_OVER", 160.0)
	_check(all_over, "all 10 clients reached MATCH_OVER")
	var dawn := 0
	var dusk := 0
	var fails := 0
	for i in logs.size():
		var txt := _read_log(logs[i])
		if txt.contains("FAKE FAIL") or txt.contains("FAKE timeout"):
			fails += 1
		var s := _welcome_slot(txt)
		if s >= 0 and s < 5:
			dawn += 1
		elif s >= 5:
			dusk += 1
	_check(fails == 0, "no fake-client failures in the ten-client match")
	_check(dawn == 5 and dusk == 5, "live teams are 5/5: %d/%d" % [dawn, dusk])
	for pid in pids:
		if pid > 0 and _alive(pid):
			OS.kill(pid)
	var dir_txt := _read_log(dir2_log)
	var err_zero := 0
	for line in dir_txt.split("\n"):
		if line.begins_with("SERVE ") and line.contains("err=0"):
			err_zero += 1
	_check(err_zero > 0, "room reported server err=0")
	_check(not dir_txt.contains("SEND_FAIL"), "room logged no SEND_FAIL")
	base_url = old_base


# ---------------------------------------------------------------- party helpers

func _create_party(name: String, cid: String) -> Dictionary:
	var r := await _http("POST", "/parties", {"name": name, "client_id": cid})
	_check(int(r.get("status", 0)) == 200, "create party %s -> 200 (got %d)" %
			[name, int(r.get("status", 0))])
	return r.get("data", {})


func _join_party(code: String, name: String, cid: String) -> Dictionary:
	return await _http("POST", "/parties/join",
			{"code": code, "name": name, "client_id": cid})


func _queue_party(code: String, cid: String) -> Dictionary:
	return await _http("POST", "/parties/%s/queue" % code, {"client_id": cid})


func _get_party(code: String, cid: String) -> Dictionary:
	var r := await _http("GET", "/parties/%s?client_id=%s" % [code, cid.uri_encode()])
	return r.get("data", {})


func _wait_party_state(code: String, cid: String, states: Array, seconds: float) -> Dictionary:
	var deadline := Time.get_ticks_msec() + int(seconds * 1000.0)
	var last := {}
	while Time.get_ticks_msec() < deadline:
		last = await _get_party(code, cid)
		if states.has(str(last.get("state", ""))):
			return last
		await _wait(0.25)
	return last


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


func _all_equal(values: Array[int]) -> bool:
	if values.is_empty():
		return false
	var first := values[0]
	for v in values:
		if v != first:
			return false
	return first >= 0


func _welcome_slot(text: String) -> int:
	for line in text.split("\n"):
		var at := line.find("FAKE welcome slot=")
		if at < 0:
			continue
		var rest := line.substr(at + len("FAKE welcome slot="))
		var head := rest.split(" ", true, 1)[0]
		if head.is_valid_int():
			return int(head)
	return -1


func _tamper_team(ticket: String) -> String:
	var raw := JoinTicket.b64url_decode(ticket).get_string_from_utf8()
	var cut := raw.rfind("|")
	var body := raw.substr(0, cut)
	var mac := raw.substr(cut + 1)
	var parts := body.split("|")
	if parts.size() != 4:
		return ticket
	parts[2] = "0" if parts[2] != "0" else "1"
	return JoinTicket.b64url_encode(("|".join(parts) + "|" + mac).to_utf8_buffer())


## Flips one hex digit of the MAC (not the last base64 char: its padding bits may be unused).
func _flip_last(ticket: String) -> String:
	var raw := JoinTicket.b64url_decode(ticket).get_string_from_utf8()
	var cut := raw.rfind("|")
	if cut < 0 or cut + 1 >= raw.length():
		return ticket
	var body := raw.substr(0, cut)
	var mac := raw.substr(cut + 1)
	var first := mac.substr(0, 1)
	mac = ("0" if first != "0" else "1") + mac.substr(1)
	return JoinTicket.b64url_encode((body + "|" + mac).to_utf8_buffer())


func _spawn_fake(host: String, port: int, log_path: String, name: String, ticket: String,
		team: int, auto: int, exit_s: float) -> int:
	return _spawn_logged(godot,
			["--headless", "--path", proj, "-s", "tools/fake_client.gd", "--",
			"host=%s" % host, "port=%d" % port, "auto=%d" % auto,
			"join_ticket=%s" % ticket, "team=%d" % team,
			"timeout=30", "exit_ms=%d" % int(exit_s * 1000.0), "name=%s" % name], log_path)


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
	for path in [dir_log, dir2_log]:
		_kill_logged_rooms(path)
	for pid in [dir_pid, dir2_pid]:
		if int(pid) > 0 and _alive(int(pid)):
			OS.kill(int(pid))
	if failures.is_empty():
		print("TEST_PARTY PASS")
		quit(0)
	else:
		print("TEST_PARTY FAIL %d" % failures.size())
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
		await _wait(0.4)
	return false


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
	return "/tmp/opencode/party-test-%d-%d-%s.log" % [OS.get_process_id(), _log_seq, tag]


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
			return {"pid": int(kv.get("pid", 0)), "port": int(kv.get("port", 0)),
					"room_id": str(kv.get("room", ""))}
	return {}


func _kill_logged_rooms(log_path: String) -> void:
	for line in _read_log(log_path).split("\n"):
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
