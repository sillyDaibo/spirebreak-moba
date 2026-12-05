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
##   queue_timeout=20        seconds before a waiting party starts with fewer than 10 players
##   secret=...              shared secret for /internal/* (default: random, printed once)
##   proj=<path>             project path passed to spawned rooms (default: res:// root)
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
const MATCH_SIZE := 10
const CODE_ALPHABET := "abcdefghjkmnpqrstuvwxyz23456789"

var opts := {
	"port": "8088",
	"public_host": "",
	"ports": "27016-27020",
	"cap": "4",
	"idle": "300",
	"queue_timeout": "20",
	"secret": "",
	"proj": "",
	"duration": "0",
	"report": "2",
}

var _tcp := TCPServer.new()
var _conns: Array = []
var _rooms := {}
var _room_id_by_port := {}
var _free_ports: Array[int] = []
var _queue: Array[String] = []
var _tickets := {}

var _port := 8088
var _public_host := "127.0.0.1"
var _cap := 4
var _idle_s := 300
var _queue_timeout_s := 20
var _queue_timeout_ms := 20000
var _secret := ""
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
	print("DIRECTORY listening port=%d public_host=%s cap=%d ports=%d..%d idle=%ds queue_timeout=%ds secret=%s" %
			[_port, _public_host, _cap, _free_ports[0] if not _free_ports.is_empty() else 0,
			_free_ports[-1] if not _free_ports.is_empty() else 0, _idle_s, _queue_timeout_s, _secret])


func _process(_delta: float) -> bool:
	if _dead:
		return true
	var now := Time.get_ticks_msec()
	_accept_connections()
	_poll_connections(now)
	_expire_tickets(now)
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
		408: "Request Timeout", 413: "Payload Too Large", 500: "Internal Server Error",
		503: "Service Unavailable",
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
	var q := path.find("?")
	if q >= 0:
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
	_respond(c, 200, {"ok": true, "version": 1, "rooms": _ready_room_count(), "queue": _queue.size()})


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


# ---------------------------------------------------------------- queue

func _enqueue(c: Dictionary, data: Dictionary) -> void:
	var ticket := _rand_hex(16)
	var now := Time.get_ticks_msec()
	var name := str(data.get("name", "player"))
	_tickets[ticket] = {
		"ticket": ticket,
		"name": name,
		"created_ms": now,
		"state": "waiting",
		"matched_at": 0,
		"expired_at": 0,
		"room": {},
	}
	_queue.append(ticket)
	_respond(c, 200, {
		"ticket": ticket,
		"position": _queue.size(),
		"eta_s": _queue_timeout_s,
	})
	print("DIR queue add ticket=%s name=%s size=%d" % [ticket, name, _queue.size()])


func _queue_state(c: Dictionary, ticket: String) -> void:
	if not _tickets.has(ticket):
		_respond(c, 404, {"error": "unknown ticket"})
		return
	var now := Time.get_ticks_msec()
	var t: Dictionary = _tickets[ticket]
	if str(t["state"]) == "waiting" and now - int(t["created_ms"]) >= TICKET_TTL_MS:
		t["state"] = "expired"
		t["expired_at"] = now
		_queue.erase(ticket)
	if str(t["state"]) == "waiting":
		var pos := _queue.find(ticket) + 1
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
		_respond(c, 200, {"state": "matched", "room": t["room"]})
		return
	_respond(c, 200, {"state": "expired"})


func _cancel_queue(c: Dictionary, ticket: String) -> void:
	if _tickets.has(ticket):
		var t: Dictionary = _tickets[ticket]
		if str(t["state"]) == "waiting":
			t["state"] = "expired"
			t["expired_at"] = Time.get_ticks_msec()
			_queue.erase(ticket)
	_respond(c, 200, {"ok": true})


func _expire_tickets(now: int) -> void:
	for ticket in _tickets.keys():
		var t: Dictionary = _tickets[ticket]
		var st := str(t["state"])
		if st == "waiting" and now - int(t["created_ms"]) >= TICKET_TTL_MS:
			t["state"] = "expired"
			t["expired_at"] = now
			_queue.erase(ticket)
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
	var humans := _queue.size()
	var oldest := int(_tickets[_queue[0]]["created_ms"])
	var expired_by_time := now - oldest >= _queue_timeout_ms
	if humans < MATCH_SIZE and not expired_by_time:
		return
	if _rooms.size() >= _cap:
		return
	var count := mini(humans, MATCH_SIZE)
	var party: Array[String] = []
	for i in count:
		party.append(_queue[i])
	var room := _spawn_room("quick match", party.size(), true)
	if room.is_empty():
		print("DIR queue start deferred: no room slot/port (waiting=%d)" % humans)
		return
	var ref := _room_ref(room)
	for t in party:
		_tickets[t]["state"] = "matched"
		_tickets[t]["matched_at"] = now
		_tickets[t]["room"] = ref
		_queue.erase(t)
	print("DIR queue match room=%s code=%s players=%d" %
			[room["room_id"], room["code"], party.size()])


# ---------------------------------------------------------------- stats / helpers

func _report(now: int) -> void:
	if now - _last_report_ms < int(_report_s * 1000.0):
		return
	_last_report_ms = now
	print("DIR t=%.1fs rooms=%d queue=%d spawns=%d reaped=%d rss=%.0fMB" %
			[(now - _started_ms) / 1000.0, _ready_room_count(), _queue.size(),
			_spawns, _reaped, _rss_mb(OS.get_process_id())])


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
