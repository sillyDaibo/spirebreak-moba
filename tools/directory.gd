extends SceneTree
## Minimal in-memory room directory + quick-match queue for Spirebreak.
##
##   godot --headless --path . -s tools/directory.gd -- port=8088 public_host=39.102.82.181
##
## It speaks a tiny HTTP/1.1 subset over a TCPServer (GET/POST/DELETE, Connection: close),
## spawns one tools/serve.gd process per room and owns the UDP port pool. No persistence:
## a restart forgets every room, ticket and pid. Rooms are the only writers of live state;
## they POST /internal/room every 2 s and the directory answers with a reap hint.
##
## Options:
##   port=8088               HTTP listen port
##   public_host=...         host returned to clients (default: best local IPv4)
##   ports=27016-27020       room UDP port pool
##   cap=4                   maximum concurrent rooms
##   idle=300                seconds with 0 players in LOBBY/POST_MATCH before a room is killed
##   queue_timeout=20        seconds before the oldest waiting group starts with fewer than 10
##   party_ttl=900           seconds a party may stay idle before it is dissolved
##   secret=...              shared secret for /internal/* and JOIN tickets (random if empty)
##   proj=<path>             project path passed to spawned rooms (default: res:// root)
##   tiebreak=0              passed to rooms (test/tuning; 0 = keep match_config)
##   sudden_death=0          passed to rooms (test/tuning; 0 = keep match_config)
##   duration=0              quit after N seconds (0 = run forever)
##   report=2                seconds between DIR stat lines
##
## API contract lives in docs/net/ROOMS.md.

const MAX_CONNS := 32
const MAX_BODY := 8192
const MAX_HEADER := 16384
const REQUEST_TIMEOUT_MS := 5000
const STALE_MS := 10000
const TICKET_TTL_MS := 120000
const JOIN_TICKET_TTL_S := 1800
const MATCH_SIZE := 10
const TEAM_SIZE := 5
const MAX_PARTY_MEMBERS := 5
const CODE_ALPHABET := "abcdefghjkmnpqrstuvwxyz23456789"

const JoinTicket := preload("res://scripts/net/join_ticket.gd")

var opts := {
	"port": "8088",
	"public_host": "",
	"ports": "27016-27020",
	"cap": "4",
	"idle": "300",
	"queue_timeout": "20",
	"party_ttl": "900",
	"secret": "",
	"proj": "",
	"tiebreak": "0",
	"sudden_death": "0",
	"duration": "0",
	"report": "2",
}

var _tcp := TCPServer.new()
var _conns: Array = []
var _rooms := {}
var _room_id_by_port := {}
var _free_ports: Array[int] = []
## Queue entries are groups, never players: a solo group has one member, a party group two
## to five. Matching always yields whole groups so a party is never split.
var _queue: Array[Dictionary] = []
var _tickets := {}
var _parties := {}

var _port := 8088
var _public_host := "127.0.0.1"
var _cap := 4
var _idle_s := 300
var _queue_timeout_s := 20
var _queue_timeout_ms := 20000
var _party_ttl_s := 900
var _secret := ""
var _tiebreak := "0"
var _sudden_death := "0"
var _proj := ""
var _report_s := 2.0

var _started_ms := 0
var _last_report_ms := 0
var _last_queue_tick_ms := 0
var _spawns := 0
var _reaped := 0
var _dead := false


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"

	_port = int(opts["port"])
	_cap = maxi(0, int(opts["cap"]))
	_idle_s = maxi(1, int(opts["idle"]))
	_queue_timeout_s = maxi(1, int(opts["queue_timeout"]))
	_queue_timeout_ms = _queue_timeout_s * 1000
	_party_ttl_s = maxi(1, int(opts["party_ttl"]))
	_tiebreak = str(opts["tiebreak"])
	_sudden_death = str(opts["sudden_death"])
	_report_s = maxf(0.5, float(opts["report"]))
	_secret = str(opts["secret"])
	if _secret == "":
		_secret = _rand_hex(8)
	_public_host = str(opts["public_host"])
	if _public_host == "":
		_public_host = _detect_public_host()
	_proj = str(opts["proj"])
	if _proj == "":
		_proj = ProjectSettings.globalize_path("res://").trim_suffix("/")
	_parse_ports(str(opts["ports"]))

	Engine.max_fps = 60
	_started_ms = Time.get_ticks_msec()
	_last_report_ms = _started_ms
	_last_queue_tick_ms = _started_ms

	var err := _tcp.listen(_port, "*")
	if err != OK:
		push_error("DIRECTORY: listen(%d) failed: %s" % [_port, error_string(err)])
		_dead = true
		quit(1)
		return
	print("DIRECTORY listening port=%d public_host=%s cap=%d ports=%d..%d idle=%ds queue_timeout=%ds party_ttl=%ds secret=%s" %
			[_port, _public_host, _cap, _free_ports[0] if not _free_ports.is_empty() else 0,
			_free_ports[-1] if not _free_ports.is_empty() else 0, _idle_s, _queue_timeout_s,
			_party_ttl_s, _secret])


func _process(_delta: float) -> bool:
	if _dead:
		return true
	var now := Time.get_ticks_msec()
	_accept_connections()
	_poll_connections(now)
	_expire_tickets(now)
	_expire_parties(now)
	_process_queue(now)
	_reap_tick(now)
	_report(now)
	var duration := float(opts["duration"])
	if duration > 0.0 and now - _started_ms >= int(duration * 1000.0):
		print("DIR shutdown duration reached")
		_shutdown()
		quit(0)
		return true
	return false


func _shutdown() -> void:
	for id in _rooms.keys():
		var r: Dictionary = _rooms[id]
		var pid := int(r["pid"])
		if pid > 0 and OS.is_process_running(pid):
			OS.kill(pid)
	_rooms.clear()
	for c in _conns:
		var p: StreamPeerTCP = c["peer"]
		if p != null:
			p.disconnect_from_host()
	_conns.clear()
	if _tcp != null:
		_tcp.stop()


# ---------------------------------------------------------------- HTTP socket

func _accept_connections() -> void:
	while _tcp != null and _tcp.is_connection_available():
		var peer := _tcp.take_connection()
		if peer == null:
			return
		if _conns.size() >= MAX_CONNS:
			peer.disconnect_from_host()
			continue
		peer.set_no_delay(true)
		_conns.append({
			"peer": peer,
			"buf": PackedByteArray(),
			"opened_ms": Time.get_ticks_msec(),
			"parsed": false,
			"head": "",
			"body_start": 0,
			"content_length": 0,
			"method": "",
			"path": "",
			"closed": false,
			"bad_request": false,
		})


func _poll_connections(now: int) -> void:
	var keep: Array = []
	for c in _conns:
		var peer: StreamPeerTCP = c["peer"]
		if peer == null or bool(c["closed"]):
			continue
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			peer.disconnect_from_host()
			continue
		var avail := peer.get_available_bytes()
		if avail > 0:
			var got: Array = peer.get_partial_data(avail)
			if int(got[0]) == OK:
				var buf: PackedByteArray = c["buf"]
				buf.append_array(got[1])
				c["buf"] = buf
		var buf2: PackedByteArray = c["buf"]
		if buf2.size() > MAX_HEADER + MAX_BODY:
			_respond(c, 413, {"error": "request too large"})
			continue
		if not bool(c["parsed"]) and bool(c["bad_request"]):
			_respond(c, 400, {"error": "bad request"})
			continue
		if not bool(c["parsed"]):
			var end := _header_end(buf2)
			if end < 0:
				if now - int(c["opened_ms"]) > REQUEST_TIMEOUT_MS:
					_respond(c, 408, {"error": "timeout"})
				else:
					keep.append(c)
				continue
			_parse_head(c, buf2, end)
			if bool(c["bad_request"]):
				_respond(c, 400, {"error": "bad request"})
				continue
		var need := int(c["body_start"]) + int(c["content_length"])
		if need > MAX_HEADER + MAX_BODY:
			_respond(c, 413, {"error": "body too large"})
			continue
		if buf2.size() >= need:
			var body := buf2.slice(int(c["body_start"]), need)
			_handle_request(c, body)
			continue
		if now - int(c["opened_ms"]) > REQUEST_TIMEOUT_MS:
			_respond(c, 408, {"error": "timeout"})
			continue
		keep.append(c)
	_conns = keep


func _header_end(buf: PackedByteArray) -> int:
	for i in range(0, maxi(0, buf.size() - 3)):
		if buf[i] == 13 and buf[i + 1] == 10 and buf[i + 2] == 13 and buf[i + 3] == 10:
			return i
	return -1


func _parse_head(c: Dictionary, buf: PackedByteArray, end: int) -> void:
	var head := buf.slice(0, end).get_string_from_utf8()
	var lines := head.split("\r\n")
	if lines.is_empty():
		c["bad_request"] = true
		return
	var parts := lines[0].split(" ", false)
	if parts.size() < 2:
		c["bad_request"] = true
		return
	c["method"] = parts[0]
	c["path"] = parts[1]
	c["body_start"] = end + 4
	var clen := 0
	for i in range(1, lines.size()):
		var line := lines[i]
		var colon := line.find(":")
		if colon < 0:
			continue
		var key := line.substr(0, colon).strip_edges().to_lower()
		var val := line.substr(colon + 1).strip_edges()
		if key == "content-length":
			if not val.is_valid_int():
				c["bad_request"] = true
				return
			clen = int(val)
		elif key == "transfer-encoding":
			c["bad_request"] = true
			return
	if clen < 0 or clen > MAX_BODY:
		c["bad_request"] = true
		return
	c["content_length"] = clen
	c["parsed"] = true


func _respond(c: Dictionary, status: int, data: Dictionary) -> void:
	if bool(c["closed"]):
		return
	c["closed"] = true
	var peer: StreamPeerTCP = c["peer"]
	if peer == null:
		return
	var body := JSON.stringify(data).to_utf8_buffer()
	var reason: String = {
		200: "OK", 201: "Created", 204: "No Content", 400: "Bad Request",
		403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed",
		408: "Request Timeout", 409: "Conflict", 413: "Payload Too Large",
		500: "Internal Server Error", 503: "Service Unavailable",
	}.get(status, "OK")
	var head := "HTTP/1.1 %d %s\r\n" % [status, reason]
	head += "Content-Type: application/json\r\n"
	head += "Content-Length: %d\r\n" % body.size()
	head += "Access-Control-Allow-Origin: *\r\n"
	head += "Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\n"
	head += "Access-Control-Allow-Headers: Content-Type\r\n"
	head += "Connection: close\r\n\r\n"
	var bytes := head.to_utf8_buffer()
	bytes.append_array(body)
	peer.put_data(bytes)
	peer.disconnect_from_host()


# ---------------------------------------------------------------- routing

func _handle_request(c: Dictionary, body: PackedByteArray) -> void:
	var method := str(c["method"])
	var path := str(c["path"])
	var query := ""
	var q := path.find("?")
	if q >= 0:
		query = path.substr(q + 1)
		path = path.substr(0, q)
	if method == "OPTIONS":
		_respond(c, 204, {})
		return
	var data := {}
	if body.size() > 0:
		var txt := body.get_string_from_utf8()
		if txt.strip_edges() != "":
			var parsed = JSON.parse_string(txt)
			if typeof(parsed) != TYPE_DICTIONARY:
				_respond(c, 400, {"error": "invalid json"})
				return
			data = parsed
	var ok_method := method == "GET" or method == "POST" or method == "DELETE"
	if not ok_method:
		_respond(c, 405, {"error": "method not allowed"})
		return

	if method == "GET" and path == "/health":
		_health(c)
		return
	if method == "GET" and path == "/rooms":
		_list_rooms(c)
		return
	if method == "POST" and path == "/rooms":
		_create_room(c, data)
		return
	if method == "POST" and path == "/queue":
		_enqueue(c, data)
		return
	if method == "POST" and path == "/parties":
		_party_create(c, data)
		return
	if method == "POST" and path == "/parties/join":
		_party_join(c, data)
		return
	if path.begins_with("/parties/"):
		_route_party(c, method, path.substr(9), query, data)
		return
	if path.begins_with("/queue/"):
		var ticket := path.substr(7)
		if method == "GET":
			_queue_state(c, ticket)
			return
		if method == "DELETE":
			_cancel_queue(c, ticket)
			return
	if method == "POST" and path == "/internal/room-ready":
		_room_ready(c, data)
		return
	if method == "POST" and path == "/internal/room":
		_room_heartbeat(c, data)
		return
	_respond(c, 404, {"error": "not found"})


func _health(c: Dictionary) -> void:
	_respond(c, 200, {"ok": true, "version": 1, "rooms": _ready_room_count(),
			"queue": _queue_people(), "parties": _parties.size()})


func _list_rooms(c: Dictionary) -> void:
	var now := Time.get_ticks_msec()
	var arr: Array = []
	for id in _rooms.keys():
		var r: Dictionary = _rooms[id]
		if not bool(r["ready"]):
			continue
		if now - int(r["last_hb"]) > STALE_MS:
			continue
		var ref := _room_ref(r)
		ref["players"] = int(r["players"])
		ref["humans"] = int(r["humans"])
		ref["state"] = str(r["state"])
		ref["rss_mb"] = _rss_mb(int(r["pid"]))
		ref["age_s"] = int((now - int(r["spawned_ms"])) / 1000)
		arr.append(ref)
	arr.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return str(a["code"]) < str(b["code"]))
	_respond(c, 200, {"capacity": _cap, "rooms": arr})


func _create_room(c: Dictionary, data: Dictionary) -> void:
	if _rooms.size() >= _cap:
		_respond(c, 503, {"error": "capacity"})
		return
	var room_name := str(data.get("name", "room"))
	var room := _spawn_room(room_name, 0, false)
	if room.is_empty():
		_respond(c, 503, {"error": "no_port"})
		return
	_respond(c, 201, _room_ref(room))


func _room_ready(c: Dictionary, data: Dictionary) -> void:
	if not _check_secret(c, data):
		return
	var rid := str(data.get("room_id", ""))
	if not _rooms.has(rid):
		_respond(c, 404, {"error": "unknown room"})
		return
	var r: Dictionary = _rooms[rid]
	r["ready"] = true
	r["last_hb"] = Time.get_ticks_msec()
	if int(r["idle_since"]) == 0:
		r["idle_since"] = Time.get_ticks_msec()
	print("DIR ready code=%s room=%s port=%d pid=%d" %
			[r["code"], rid, int(r["port"]), int(r["pid"])])
	_respond(c, 200, {"ok": true})


func _room_heartbeat(c: Dictionary, data: Dictionary) -> void:
	if not _check_secret(c, data):
		return
	var rid := str(data.get("room_id", ""))
	if not _rooms.has(rid):
		_respond(c, 404, {"error": "unknown room"})
		return
	var now := Time.get_ticks_msec()
	var r: Dictionary = _rooms[rid]
	r["players"] = maxi(0, int(data.get("players", 0)))
	r["humans"] = maxi(0, int(data.get("humans", r["players"])))
	r["state"] = str(data.get("state", "LOBBY"))
	r["last_hb"] = now
	var reap := _heartbeat_reap(r, now)
	_respond(c, 200, {"ok": true, "reap": reap})


func _check_secret(c: Dictionary, data: Dictionary) -> bool:
	if str(data.get("secret", "")) != _secret:
		_respond(c, 403, {"error": "secret"})
		return false
	return true


# ---------------------------------------------------------------- rooms

func _spawn_room(room_name: String, expected_players: int, auto_start: bool) -> Dictionary:
	var port := _take_port()
	if port < 0:
		return {}
	var code := _new_code()
	var room_id := code + "-" + _rand_hex(4)
	var now := Time.get_ticks_msec()
	var room := {
		"room_id": room_id,
		"code": code,
		"port": port,
		"pid": 0,
		"name": room_name,
		"ready": false,
		"players": 0,
		"humans": 0,
		"state": "LOBBY",
		"spawned_ms": now,
		"last_hb": now,
		"idle_since": now,
	}
	var args := [
		"--headless",
		"--path", _proj,
		"-s", "tools/serve.gd",
		"--",
		"port=%d" % port,
		"room_id=%s" % room_id,
		"directory_url=http://127.0.0.1:%d" % _port,
		"secret=%s" % _secret,
		"expected_players=%d" % expected_players,
		"autostart_wait=10",
		"speed=1",
		"tiebreak=%s" % _tiebreak,
		"sudden_death=%s" % _sudden_death,
	]
	if auto_start:
		args.append("auto_start=1")
	var pid := OS.create_process(OS.get_executable_path(), args)
	if pid <= 0:
		_free_port(port)
		return {}
	room["pid"] = pid
	_rooms[room_id] = room
	_room_id_by_port[port] = room_id
	_spawns += 1
	print("DIR spawn code=%s room=%s port=%d pid=%d expected=%d auto_start=%s" %
			[code, room_id, port, pid, expected_players, str(auto_start)])
	return room


func _room_ref(r: Dictionary) -> Dictionary:
	return {"code": str(r["code"]), "host": _public_host, "port": int(r["port"])}


func _ready_room_count() -> int:
	var n := 0
	for id in _rooms.keys():
		if bool(_rooms[id]["ready"]):
			n += 1
	return n


func _heartbeat_reap(r: Dictionary, now: int) -> bool:
	var st := str(r["state"])
	if st == "PLAYING":
		r["idle_since"] = 0
		return false
	if st != "LOBBY" and st != "POST_MATCH":
		return false
	if int(r["players"]) > 0:
		r["idle_since"] = 0
		return false
	if int(r["idle_since"]) == 0:
		r["idle_since"] = now
	if now - int(r["idle_since"]) >= _idle_s * 1000:
		_reap(r)
		return true
	return false


func _reap_tick(now: int) -> void:
	for id in _rooms.keys():
		if not _rooms.has(id):
			continue
		var r: Dictionary = _rooms[id]
		if not bool(r["ready"]):
			if now - int(r["spawned_ms"]) > 15000:
				_reap(r)
			continue
		var stale := now - int(r["last_hb"]) > STALE_MS
		if stale and now - int(r["last_hb"]) >= _idle_s * 1000:
			_reap(r)
			continue
		_heartbeat_reap(r, now)


func _reap(r: Dictionary) -> void:
	var rid := str(r["room_id"])
	var pid := int(r["pid"])
	var port := int(r["port"])
	if pid > 0 and OS.is_process_running(pid):
		OS.kill(pid)
	_rooms.erase(rid)
	_room_id_by_port.erase(port)
	_free_port(port)
	_reaped += 1
	print("DIR reap code=%s room=%s pid=%d port=%d idle=%ds" %
			[r["code"], rid, pid, port, _idle_s])


func _take_port() -> int:
	if _free_ports.is_empty():
		return -1
	return _free_ports.pop_front()


func _free_port(port: int) -> void:
	if _free_ports.has(port):
		return
	_free_ports.append(port)
	_free_ports.sort()


func _parse_ports(spec: String) -> void:
	_free_ports.clear()
	var parts := spec.split("-", true, 1)
	var a := int(parts[0]) if parts.size() > 0 and parts[0].is_valid_int() else 27016
	var b := int(parts[1]) if parts.size() > 1 and parts[1].is_valid_int() else a
	for p in range(mini(a, b), maxi(a, b) + 1):
		_free_ports.append(p)
	_free_ports.sort()


func _new_code() -> String:
	for i in 512:
		var s := ""
		for j in 4:
			s += CODE_ALPHABET.substr(randi() % CODE_ALPHABET.length(), 1)
		if not _code_active(s):
			return s
	return _rand_hex(2)


func _code_active(code: String) -> bool:
	for id in _rooms.keys():
		if str(_rooms[id]["code"]) == code:
			return true
	return false


# ---------------------------------------------------------------- queue (groups)

func _queue_people() -> int:
	var n := 0
	for g in _queue:
		n += int(g["size"])
	return n


func _queue_group(ticket: String) -> Dictionary:
	for g in _queue:
		if str(g["ticket"]) == ticket:
			return g
	return {}


func _remove_queue_group(group: Dictionary) -> void:
	if group.is_empty():
		return
	for i in range(_queue.size() - 1, -1, -1):
		if str(_queue[i]["ticket"]) == str(group["ticket"]):
			_queue.remove_at(i)
			return


## Solo quick match. It is one group of size 1, so the solo and party paths run the same
## matching code; the response keeps the old fields and adds team / join_ticket.
func _enqueue(c: Dictionary, data: Dictionary) -> void:
	var ticket := _rand_hex(16)
	var now := Time.get_ticks_msec()
	var name := str(data.get("name", "player"))
	var client_id := _norm_client_id(data)
	if client_id == "":
		client_id = "solo-" + ticket
	_tickets[ticket] = {
		"ticket": ticket,
		"name": name,
		"created_ms": now,
		"state": "waiting",
		"matched_at": 0,
		"expired_at": 0,
		"room": {},
		"team": -1,
		"join_ticket": "",
	}
	_queue.append({
		"ticket": ticket,
		"kind": "solo",
		"party_code": "",
		"members": [{"id": client_id, "name": name}],
		"size": 1,
		"created_ms": now,
		"mmr": 1000,
		"team": -1,
	})
	_respond(c, 200, {
		"ticket": ticket,
		"position": _queue.size(),
		"eta_s": _queue_timeout_s,
	})
	print("DIR queue add ticket=%s name=%s size=%d groups=%d" %
			[ticket, name, _queue_people(), _queue.size()])


func _queue_state(c: Dictionary, ticket: String) -> void:
	if not _tickets.has(ticket):
		_respond(c, 404, {"error": "unknown ticket"})
		return
	var now := Time.get_ticks_msec()
	var t: Dictionary = _tickets[ticket]
	if str(t["state"]) == "waiting" and now - int(t["created_ms"]) >= TICKET_TTL_MS:
		t["state"] = "expired"
		t["expired_at"] = now
		_remove_queue_group(_queue_group(ticket))
	if str(t["state"]) == "waiting":
		var pos := 1
		for i in _queue.size():
			if str(_queue[i]["ticket"]) == ticket:
				pos = i + 1
				break
		_respond(c, 200, {
			"state": "waiting",
			"position": maxi(1, pos),
			"elapsed_s": int((now - int(t["created_ms"])) / 1000),
		})
		return
	if str(t["state"]) == "matched":
		if now - int(t["matched_at"]) >= TICKET_TTL_MS:
			t["state"] = "expired"
			t["expired_at"] = now
			_respond(c, 200, {"state": "expired"})
			return
		_respond(c, 200, {
			"state": "matched",
			"room": t["room"],
			"team": int(t["team"]),
			"join_ticket": str(t["join_ticket"]),
		})
		return
	_respond(c, 200, {"state": "expired"})


func _cancel_queue(c: Dictionary, ticket: String) -> void:
	if _tickets.has(ticket):
		var t: Dictionary = _tickets[ticket]
		if str(t["state"]) == "waiting":
			t["state"] = "expired"
			t["expired_at"] = Time.get_ticks_msec()
			_remove_queue_group(_queue_group(ticket))
	_respond(c, 200, {"ok": true})


func _expire_tickets(now: int) -> void:
	for ticket in _tickets.keys():
		var t: Dictionary = _tickets[ticket]
		var st := str(t["state"])
		if st == "waiting" and now - int(t["created_ms"]) >= TICKET_TTL_MS:
			t["state"] = "expired"
			t["expired_at"] = now
			_remove_queue_group(_queue_group(ticket))
		elif st != "waiting":
			var base := int(t["expired_at"]) if int(t["expired_at"]) > 0 else int(t["matched_at"])
			if base > 0 and now - base >= TICKET_TTL_MS:
				_tickets.erase(ticket)


func _process_queue(now: int) -> void:
	if now - _last_queue_tick_ms < 1000:
		return
	_last_queue_tick_ms = now
	if _queue.is_empty():
		return
	# Oldest first; whole groups only. A group that does not fit in the remaining ten slots
	# is skipped (not split), and later smaller groups may still fill the room.
	var selected: Array = []
	var total := 0
	for g in _queue:
		if total + int(g["size"]) <= MATCH_SIZE:
			selected.append(g)
			total += int(g["size"])
	var oldest := int(_queue[0]["created_ms"])
	var expired_by_time := now - oldest >= _queue_timeout_ms
	if total < MATCH_SIZE and not expired_by_time:
		return
	if selected.is_empty():
		return
	if _rooms.size() >= _cap:
		return
	var split := _split_teams(selected)
	var fit: Array = split["fit"]
	if fit.is_empty():
		return
	var expected := int(split["counts"][0]) + int(split["counts"][1])
	var room := _spawn_room("quick match", expected, true)
	if room.is_empty():
		print("DIR queue start deferred: no room slot/port (waiting=%d)" % _queue_people())
		return
	for g in fit:
		_match_group(g, room, now)
	print("DIR queue match room=%s code=%s players=%d teams=%d/%d groups=%d left=%d" %
			[room["room_id"], room["code"], expected, int(split["counts"][0]),
			int(split["counts"][1]), fit.size(), _queue.size()])


## Greedy by descending group size into the currently smaller team, never above five. A group
## that fits in neither half stays queued for the next round.
func _split_teams(groups: Array) -> Dictionary:
	var sorted := groups.duplicate()
	sorted.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		if int(a["size"]) == int(b["size"]):
			return int(a["created_ms"]) < int(b["created_ms"])
		return int(a["size"]) > int(b["size"]))
	var counts := [0, 0]
	var fit: Array = []
	for g in sorted:
		var size := int(g["size"])
		var team := 0 if counts[0] <= counts[1] else 1
		if counts[team] + size > TEAM_SIZE:
			team = 1 - team
		if counts[team] + size > TEAM_SIZE:
			continue
		counts[team] += size
		g["team"] = team
		fit.append(g)
	return {"fit": fit, "counts": counts}


func _match_group(g: Dictionary, room: Dictionary, now: int) -> void:
	var ref := _room_ref(room)
	var team := int(g.get("team", 0))
	var exp := int(Time.get_unix_time_from_system()) + JOIN_TICKET_TTL_S
	if str(g["kind"]) == "party":
		var code := str(g["party_code"])
		if not _parties.has(code):
			_remove_queue_group(g)
			return
		var p: Dictionary = _parties[code]
		p["state"] = "MATCHED"
		p["queued"] = false
		p["queue_ticket"] = ""
		p["room"] = ref
		p["matched_at"] = now
		p["last_active_ms"] = now
		p["teams"] = {}
		p["join_tickets"] = {}
		for m in p["members"]:
			var cid := str(m["id"])
			p["teams"][cid] = team
			p["join_tickets"][cid] = JoinTicket.encode(_secret, str(room["room_id"]), cid, team, exp)
		_remove_queue_group(g)
		return
	var ticket := str(g["ticket"])
	if _tickets.has(ticket):
		var t: Dictionary = _tickets[ticket]
		t["state"] = "matched"
		t["matched_at"] = now
		t["room"] = ref
		t["team"] = team
		t["join_ticket"] = JoinTicket.encode(_secret, str(room["room_id"]),
				str(g["members"][0]["id"]), team, exp)
	_remove_queue_group(g)


# ---------------------------------------------------------------- parties

func _norm_client_id(data: Dictionary) -> String:
	var cid := str(data.get("client_id", "")).strip_edges().to_lower().replace("|", "")
	if cid.length() > 64:
		cid = cid.substr(0, 64)
	return cid


func _norm_path_id(value: String) -> String:
	return value.strip_edges().to_lower().replace("|", "").substr(0, 64)


func _party_members_view(p: Dictionary) -> Array:
	var out: Array = []
	for m in p["members"]:
		out.append({"id": str(m["id"]), "name": str(m["name"])})
	return out


func _new_party_code() -> String:
	for i in 512:
		var s := ""
		for j in 4:
			s += CODE_ALPHABET.substr(randi() % CODE_ALPHABET.length(), 1)
		if not _parties.has(s) and not _code_active(s):
			return s
	return _rand_hex(2)


func _party_create(c: Dictionary, data: Dictionary) -> void:
	var cid := _norm_client_id(data)
	if cid == "":
		_respond(c, 400, {"error": "client_id required"})
		return
	var name := str(data.get("name", "player")).strip_edges()
	if name == "":
		name = "player"
	if name.length() > 24:
		name = name.substr(0, 24)
	var code := _new_party_code()
	var now := Time.get_ticks_msec()
	_parties[code] = {
		"code": code,
		"name": name,
		"leader_id": cid,
		"members": [{"id": cid, "name": name}],
		"created_ms": now,
		"last_active_ms": now,
		"queued": false,
		"state": "IDLE",
		"queue_ticket": "",
		"room": {},
		"matched_at": 0,
		"teams": {},
		"join_tickets": {},
	}
	var p: Dictionary = _parties[code]
	_respond(c, 200, {
		"code": code,
		"member_id": cid,
		"leader": true,
		"members": _party_members_view(p),
	})
	print("DIR party create code=%s client=%s name=%s" % [code, cid, name])


func _party_join(c: Dictionary, data: Dictionary) -> void:
	var cid := _norm_client_id(data)
	if cid == "":
		_respond(c, 400, {"error": "client_id required"})
		return
	var code := str(data.get("code", "")).strip_edges().to_lower()
	if not _parties.has(code):
		_respond(c, 404, {"error": "unknown party"})
		return
	var p: Dictionary = _parties[code]
	for m in p["members"]:
		if str(m["id"]) == cid:
			_respond(c, 409, {"error": "already_member"})
			return
	if p["members"].size() >= MAX_PARTY_MEMBERS:
		_respond(c, 409, {"error": "party_full"})
		return
	if str(p["state"]) != "IDLE":
		_respond(c, 409, {"error": "party_busy"})
		return
	var name := str(data.get("name", "player")).strip_edges()
	if name == "":
		name = "player"
	if name.length() > 24:
		name = name.substr(0, 24)
	p["members"].append({"id": cid, "name": name})
	p["last_active_ms"] = Time.get_ticks_msec()
	_respond(c, 200, {
		"code": code,
		"member_id": cid,
		"leader": false,
		"members": _party_members_view(p),
	})
	print("DIR party join code=%s client=%s size=%d" % [code, cid, p["members"].size()])


func _route_party(c: Dictionary, method: String, rest: String, query: String, data: Dictionary) -> void:
	var seg := rest.split("/", true)
	var code := _norm_path_id(seg[0]) if seg.size() > 0 else ""
	if code == "":
		_respond(c, 404, {"error": "not found"})
		return
	if seg.size() == 1 and method == "GET":
		_party_get(c, code, query)
		return
	if seg.size() == 2 and seg[1] == "queue":
		if method == "POST":
			_party_queue(c, code, data)
			return
		if method == "DELETE":
			_party_cancel_queue(c, code)
			return
		_respond(c, 405, {"error": "method not allowed"})
		return
	if seg.size() == 3 and seg[1] == "members" and method == "DELETE":
		_party_leave(c, code, _norm_path_id(seg[2]))
		return
	_respond(c, 404, {"error": "not found"})


func _query_value(query: String, key: String) -> String:
	for part in query.split("&", false):
		var kv := part.split("=", true, 1)
		if kv.size() == 2 and kv[0] == key:
			return kv[1].uri_decode()
	return ""


func _party_get(c: Dictionary, code: String, query: String) -> void:
	if not _parties.has(code):
		_respond(c, 404, {"error": "unknown party"})
		return
	var p: Dictionary = _parties[code]
	p["last_active_ms"] = Time.get_ticks_msec()
	var view := {
		"code": code,
		"members": _party_members_view(p),
		"leader_id": str(p["leader_id"]),
		"queued": bool(p["queued"]),
		"state": str(p["state"]),
		"room": p["room"] if str(p["state"]) == "MATCHED" else null,
	}
	var cid := _query_value(query, "client_id").strip_edges().to_lower()
	if cid != "":
		view["member_id"] = cid
		view["leader"] = cid == str(p["leader_id"])
		if str(p["state"]) == "MATCHED":
			view["team"] = int(p["teams"].get(cid, -1))
			view["join_ticket"] = str(p["join_tickets"].get(cid, ""))
	_respond(c, 200, view)


func _party_queue(c: Dictionary, code: String, data: Dictionary) -> void:
	if not _parties.has(code):
		_respond(c, 404, {"error": "unknown party"})
		return
	var p: Dictionary = _parties[code]
	var cid := _norm_client_id(data)
	if cid != str(p["leader_id"]):
		_respond(c, 403, {"error": "leader_only"})
		return
	if str(p["state"]) == "MATCHED":
		_respond(c, 409, {"error": "party_matched"})
		return
	if bool(p["queued"]):
		_respond(c, 200, {"ticket": str(p["queue_ticket"]), "state": "QUEUED"})
		return
	var now := Time.get_ticks_msec()
	var ticket := _rand_hex(16)
	var members: Array = []
	for m in p["members"]:
		members.append({"id": str(m["id"]), "name": str(m["name"])})
	_queue.append({
		"ticket": ticket,
		"kind": "party",
		"party_code": code,
		"members": members,
		"size": members.size(),
		"created_ms": now,
		"mmr": 1000,
		"team": -1,
	})
	p["queued"] = true
	p["state"] = "QUEUED"
	p["queue_ticket"] = ticket
	p["last_active_ms"] = now
	_respond(c, 200, {"ticket": ticket, "state": "QUEUED"})
	print("DIR party queue code=%s size=%d ticket=%s waiting=%d" %
			[code, members.size(), ticket, _queue_people()])


func _party_cancel_queue(c: Dictionary, code: String) -> void:
	if not _parties.has(code):
		_respond(c, 404, {"error": "unknown party"})
		return
	var p: Dictionary = _parties[code]
	_remove_queue_group(_party_group(code))
	if str(p["state"]) != "MATCHED":
		p["state"] = "IDLE"
	p["queued"] = false
	p["queue_ticket"] = ""
	p["last_active_ms"] = Time.get_ticks_msec()
	_respond(c, 200, {"ok": true})


func _party_group(code: String) -> Dictionary:
	for g in _queue:
		if str(g["party_code"]) == code:
			return g
	return {}


func _party_leave(c: Dictionary, code: String, cid: String) -> void:
	if not _parties.has(code):
		_respond(c, 404, {"error": "unknown party"})
		return
	var p: Dictionary = _parties[code]
	var idx := -1
	for i in p["members"].size():
		if str(p["members"][i]["id"]) == cid:
			idx = i
			break
	if idx < 0:
		_respond(c, 404, {"error": "not_member"})
		return
	p["members"].remove_at(idx)
	p["last_active_ms"] = Time.get_ticks_msec()
	if p["members"].is_empty():
		_remove_queue_group(_party_group(code))
		_parties.erase(code)
		_respond(c, 200, {"ok": true})
		print("DIR party disband code=%s" % code)
		return
	if cid == str(p["leader_id"]):
		p["leader_id"] = str(p["members"][0]["id"])
		print("DIR party leader code=%s -> %s" % [code, p["leader_id"]])
	var g := _party_group(code)
	if not g.is_empty():
		var members: Array = []
		for m in p["members"]:
			members.append({"id": str(m["id"]), "name": str(m["name"])})
		g["members"] = members
		g["size"] = members.size()
		if members.is_empty():
			_remove_queue_group(g)
	_respond(c, 200, {"ok": true, "leader_id": str(p["leader_id"])})


func _expire_parties(now: int) -> void:
	for code in _parties.keys():
		var p: Dictionary = _parties[code]
		if now - int(p["last_active_ms"]) < _party_ttl_s * 1000:
			continue
		_remove_queue_group(_party_group(str(code)))
		_parties.erase(code)
		print("DIR party expire code=%s idle=%ds" % [code, _party_ttl_s])


# ---------------------------------------------------------------- stats / helpers

func _report(now: int) -> void:
	if now - _last_report_ms < int(_report_s * 1000.0):
		return
	_last_report_ms = now
	print("DIR t=%.1fs rooms=%d queue=%d parties=%d spawns=%d reaped=%d rss=%.0fMB" %
			[(now - _started_ms) / 1000.0, _ready_room_count(), _queue_people(),
			_parties.size(), _spawns, _reaped, _rss_mb(OS.get_process_id())])


func _rss_mb(pid: int) -> float:
	if pid <= 0:
		return 0.0
	var out: Array = []
	if OS.execute("cat", ["/proc/%d/statm" % pid], out) != 0 or out.is_empty():
		return 0.0
	var parts := str(out[0]).split(" ", false)
	if parts.size() < 2:
		return 0.0
	return float(int(parts[1])) * 4096.0 / (1024.0 * 1024.0)


func _rand_hex(bytes: int) -> String:
	var s := ""
	for i in bytes:
		s += "%02x" % (randi() & 0xFF)
	return s


func _detect_public_host() -> String:
	for addr in IP.get_local_addresses():
		var a := str(addr)
		if a.begins_with("127.") or a.begins_with("169.254.") or a == "::1":
			continue
		if a.contains(":"):
			continue
		return a
	return "127.0.0.1"
