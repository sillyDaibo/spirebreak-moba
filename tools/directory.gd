extends SceneTree
## Minimal in-memory room directory + quick-match queue for Spirebreak.
##
##   godot --headless --path . -s tools/directory.gd -- port=8088 public_host=39.102.82.181
##
## It speaks a tiny HTTP/1.1 subset over a TCPServer (GET/POST/DELETE, Connection: close),
## spawns one tools/serve.gd process per room and owns the UDP port pool. Rooms, tickets and
## parties are memory-only; accounts, MMR and match history persist to --data (atomic write).
##
## Options:
##   port=8088               HTTP listen port
##   public_host=...         host returned to clients (default: best local IPv4)
##   ports=27016-27020       room UDP port pool
##   cap=4                   maximum concurrent rooms
##   idle=300                seconds with 0 players in LOBBY/POST_MATCH before a room is killed
##   queue_timeout=20        seconds before the oldest waiting group starts with fewer than 10
##   autostart_wait=10       seconds a quick-match room waits for more humans before starting
##   party_ttl=900           seconds a party may stay idle before it is dissolved
##   secret=...              shared secret for /internal/*, JOIN tickets and sessions
##   data=user://directory.json  accounts / MMR / history / sessions (atomic JSON)
##   auth_ip_per_min=10      auth requests per remote IP per minute
##   auth_user_per_s=1       auth requests per username per second
##   auth_max_fail=5         bad password attempts before a 60 s lock
##   auth_lock_s=60          seconds a username stays locked after auth_max_fail failures
##   nonce_ttl_s=60          lifetime of a one-shot /auth/challenge nonce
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

const DATA_VERSION := 1
const MMR_INITIAL := 1000
const MMR_K := 32
const HISTORY_LIMIT := 20
const SESSION_TTL_S := 14 * 24 * 3600
const SAVE_IDLE_MS := 2000
const SAVE_PERIOD_MS := 30000

const JoinTicket := preload("res://scripts/net/join_ticket.gd")
const NetCrypto := preload("res://scripts/net/crypto.gd")

var opts := {
	"port": "8088",
	"public_host": "",
	"ports": "27016-27020",
	"cap": "4",
	"idle": "300",
	"queue_timeout": "20",
	"autostart_wait": "10",
	"party_ttl": "900",
	"secret": "",
	"data": "user://directory.json",
	"auth_ip_per_min": "10",
	"auth_user_per_s": "1",
	"auth_max_fail": "5",
	"auth_lock_s": "60",
	"nonce_ttl_s": "60",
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
## Accounts keyed by id; history is newest-first and capped at HISTORY_LIMIT.
var _accounts := {}
var _account_by_name := {}
## Opaque session token -> {"account_id": String, "exp": int}.
var _sessions := {}
## One-shot challenge nonce -> unix ms expiry.
var _nonces := {}
## Remote IP -> Array[int] of recent auth request timestamps.
var _auth_ip := {}
## Lowercase name -> unix ms of the last auth request.
var _auth_user := {}
## Lowercase name -> {"count": int, "locked_until": int (unix ms)}.
var _auth_fail := {}
## room_id -> {"sig": String, "response": Dictionary} for idempotent result reports.
var _results := {}

var _port := 8088
var _public_host := "127.0.0.1"
var _cap := 4
var _idle_s := 300
var _queue_timeout_s := 20
var _queue_timeout_ms := 20000
var _autostart_wait_s := 10.0
var _party_ttl_s := 900
var _secret := ""
var _tiebreak := "0"
var _sudden_death := "0"
var _proj := ""
var _report_s := 2.0
var _data_path := ""
var _auth_ip_per_min := 10
var _auth_user_per_s := 1.0
var _auth_max_fail := 5
var _auth_lock_s := 60
var _nonce_ttl_ms := 60000
var _dirty := false
var _dirty_ms := 0
var _last_save_ms := 0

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
	_autostart_wait_s = maxf(0.0, float(opts["autostart_wait"]))
	_party_ttl_s = maxi(1, int(opts["party_ttl"]))
	_tiebreak = str(opts["tiebreak"])
	_sudden_death = str(opts["sudden_death"])
	_report_s = maxf(0.5, float(opts["report"]))
	_secret = str(opts["secret"])
	if _secret == "":
		_secret = _rand_hex(8)
	_data_path = str(opts["data"])
	if _data_path == "":
		_data_path = "user://directory.json"
	_auth_ip_per_min = maxi(1, int(opts["auth_ip_per_min"]))
	_auth_user_per_s = maxf(0.0, float(opts["auth_user_per_s"]))
	_auth_max_fail = maxi(1, int(opts["auth_max_fail"]))
	_auth_lock_s = maxi(1, int(opts["auth_lock_s"]))
	_nonce_ttl_ms = maxi(1, int(float(opts["nonce_ttl_s"]) * 1000.0))
	_public_host = str(opts["public_host"])
	if _public_host == "":
		_public_host = _detect_public_host()
	_proj = str(opts["proj"])
	if _proj == "":
		_proj = ProjectSettings.globalize_path("res://").trim_suffix("/")
	_parse_ports(str(opts["ports"]))
	_load_data()

	Engine.max_fps = 60
	_started_ms = Time.get_ticks_msec()
	_last_report_ms = _started_ms
	_last_queue_tick_ms = _started_ms
	_last_save_ms = _started_ms

	var err := _tcp.listen(_port, "*")
	if err != OK:
		push_error("DIRECTORY: listen(%d) failed: %s" % [_port, error_string(err)])
		_dead = true
		quit(1)
		return
	print("DIRECTORY listening port=%d public_host=%s cap=%d ports=%d..%d idle=%ds queue_timeout=%ds party_ttl=%ds accounts=%d data=%s secret=%s" %
			[_port, _public_host, _cap, _free_ports[0] if not _free_ports.is_empty() else 0,
			_free_ports[-1] if not _free_ports.is_empty() else 0, _idle_s, _queue_timeout_s,
			_party_ttl_s, _accounts.size(), _data_path, _secret])


func _process(_delta: float) -> bool:
	if _dead:
		return true
	var now := Time.get_ticks_msec()
	_accept_connections()
	_poll_connections(now)
	_expire_tickets(now)
	_expire_parties(now)
	_expire_nonces(now)
	_process_queue(now)
	_reap_tick(now)
	_save_tick(now)
	_report(now)
	var duration := float(opts["duration"])
	if duration > 0.0 and now - _started_ms >= int(duration * 1000.0):
		print("DIR shutdown duration reached")
		_save_data()
		_shutdown()
		quit(0)
		return true
	return false


func _shutdown() -> void:
	_save_data()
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
			"ip": peer.get_connected_host(),
			"buf": PackedByteArray(),
			"opened_ms": Time.get_ticks_msec(),
			"parsed": false,
			"head": "",
			"headers": {},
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
	var headers := {}
	for i in range(1, lines.size()):
		var line := lines[i]
		var colon := line.find(":")
		if colon < 0:
			continue
		var key := line.substr(0, colon).strip_edges().to_lower()
		var val := line.substr(colon + 1).strip_edges()
		headers[key] = val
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
	c["headers"] = headers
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
		401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
		405: "Method Not Allowed",
		408: "Request Timeout", 409: "Conflict", 413: "Payload Too Large",
		429: "Too Many Requests", 500: "Internal Server Error", 503: "Service Unavailable",
	}.get(status, "OK")
	var head := "HTTP/1.1 %d %s\r\n" % [status, reason]
	head += "Content-Type: application/json\r\n"
	head += "Content-Length: %d\r\n" % body.size()
	head += "Access-Control-Allow-Origin: *\r\n"
	head += "Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\n"
	head += "Access-Control-Allow-Headers: Content-Type, Authorization\r\n"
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
	if method == "GET" and path == "/auth/salt":
		_auth_salt(c, query)
		return
	if method == "GET" and path == "/auth/challenge":
		_auth_challenge(c)
		return
	if method == "POST" and path == "/auth/register":
		_auth_register(c, data)
		return
	if method == "POST" and path == "/auth/login":
		_auth_login(c, data)
		return
	if method == "GET" and path == "/auth/me":
		_auth_me(c)
		return
	if method == "GET" and path == "/leaderboard":
		_leaderboard(c, query)
		return
	if method == "GET" and path == "/history":
		_history(c)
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
	if method == "POST" and path == "/internal/result":
		_internal_result(c, data)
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
		"autostart_wait=%.0f" % _autostart_wait_s,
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
## A logged-in caller (Authorization: Bearer) queues as a:<account_id> with the account MMR;
## guests keep g:<client_id> and MMR 1000 and never touch persisted state.
func _enqueue(c: Dictionary, data: Dictionary) -> void:
	var ticket := _rand_hex(16)
	var now := Time.get_ticks_msec()
	var name := str(data.get("name", "player"))
	var client_id := _norm_client_id(data)
	if client_id == "":
		client_id = "solo-" + ticket
	var ident := _caller_identity(c, client_id)
	if ident.is_empty():
		return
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
		"members": [{"id": client_id, "name": name, "key": str(ident["key"]),
				"mmr": int(ident["mmr"])}],
		"size": 1,
		"created_ms": now,
		"mmr": int(ident["mmr"]),
		"team": -1,
	})
	_respond(c, 200, {
		"ticket": ticket,
		"position": _queue.size(),
		"eta_s": _queue_timeout_s,
	})
	print("DIR queue add ticket=%s name=%s key=%s mmr=%d waiting=%d groups=%d" %
			[ticket, name, str(ident["key"]), int(ident["mmr"]), _queue_people(), _queue.size()])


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
	# Oldest group is the MMR anchor. Only groups whose average is within the tolerance are
	# considered; the window grows with the anchor's wait time so nobody is skipped forever.
	# Whole groups only: a group that does not fit in the remaining ten slots is skipped
	# (not split), and later smaller groups may still fill the room.
	var anchor: Dictionary = _queue[0]
	var oldest := int(anchor["created_ms"])
	var wait_s := maxf(0.0, (now - oldest) / 1000.0)
	var tol := mini(1000, 100 + 100 * int(wait_s / 10.0))
	var anchor_mmr := int(anchor["mmr"])
	var selected: Array = []
	var total := 0
	for g in _queue:
		if absi(int(g["mmr"]) - anchor_mmr) > tol:
			continue
		if total + int(g["size"]) <= MATCH_SIZE:
			selected.append(g)
			total += int(g["size"])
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
	print("DIR queue match room=%s code=%s players=%d teams=%d/%d groups=%d tol=%d anchor_mmr=%d left=%d" %
			[room["room_id"], room["code"], expected, int(split["counts"][0]),
			int(split["counts"][1]), fit.size(), tol, anchor_mmr, _queue.size()])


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
			var key := str(m.get("key", "g:" + cid))
			p["teams"][cid] = team
			p["join_tickets"][cid] = JoinTicket.encode(_secret, str(room["room_id"]), key, team, exp)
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
				str(g["members"][0].get("key", g["members"][0]["id"])), team, exp)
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
	var ident := _caller_identity(c, cid)
	if ident.is_empty():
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
		"members": [{"id": cid, "name": name, "key": str(ident["key"]),
				"mmr": int(ident["mmr"])}],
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
	var ident := _caller_identity(c, cid)
	if ident.is_empty():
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
	p["members"].append({"id": cid, "name": name, "key": str(ident["key"]),
			"mmr": int(ident["mmr"])})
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
	var total_mmr := 0
	for m in p["members"]:
		var key := str(m.get("key", "g:" + str(m["id"])))
		var mmr := int(m.get("mmr", MMR_INITIAL))
		members.append({"id": str(m["id"]), "name": str(m["name"]), "key": key, "mmr": mmr})
		total_mmr += mmr
	_queue.append({
		"ticket": ticket,
		"kind": "party",
		"party_code": code,
		"members": members,
		"size": members.size(),
		"created_ms": now,
		"mmr": int(round(float(total_mmr) / maxf(1.0, members.size()))),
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
			members.append({"id": str(m["id"]), "name": str(m["name"]),
					"key": str(m.get("key", "g:" + str(m["id"]))),
					"mmr": int(m.get("mmr", MMR_INITIAL))})
		g["members"] = members
		g["size"] = members.size()
		var total_mmr := 0
		for m in members:
			total_mmr += int(m["mmr"])
		g["mmr"] = int(round(float(total_mmr) / maxf(1.0, members.size())))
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


# ---------------------------------------------------------------- accounts / auth

## Resolves the Authorization header. Missing header = guest (`g:<client_id>`, MMR 1000);
## a present but invalid/expired token answers 401 and returns {}. Registered calls become
## `a:<account_id>` with the account's stored MMR.
func _caller_identity(c: Dictionary, fallback_id: String) -> Dictionary:
	var token := _bearer(c)
	if token == "":
		var gid := fallback_id if fallback_id != "" else "guest"
		return {"key": "g:" + gid, "mmr": MMR_INITIAL, "account": {}}
	var acc := _session_account(token)
	if acc.is_empty():
		_respond(c, 401, {"error": "unauthorized"})
		return {}
	return {"key": "a:" + str(acc["id"]), "mmr": int(acc["mmr"]), "account": acc}


func _bearer(c: Dictionary) -> String:
	var headers: Dictionary = c.get("headers", {})
	var h := str(headers.get("authorization", "")).strip_edges()
	if h.length() < 7 or h.substr(0, 7).to_lower() != "bearer ":
		return ""
	return h.substr(7).strip_edges()


func _session_account(token: String) -> Dictionary:
	if token == "" or not _sessions.has(token):
		return {}
	var s: Dictionary = _sessions[token]
	if int(s.get("exp", 0)) <= int(Time.get_unix_time_from_system()):
		_sessions.erase(token)
		_mark_dirty()
		return {}
	return _accounts.get(str(s.get("account_id", "")), {})


func _require_account(c: Dictionary) -> Dictionary:
	var acc := _session_account(_bearer(c))
	if acc.is_empty():
		_respond(c, 401, {"error": "unauthorized"})
	return acc


func _valid_name(name: String) -> bool:
	if name.length() < 3 or name.length() > 16:
		return false
	for i in name.length():
		var ch := name.unicode_at(i)
		var ok := (ch >= 48 and ch <= 57) or (ch >= 97 and ch <= 122) or ch == 95
		if not ok:
			return false
	return true


func _valid_hex(value: String, length: int) -> bool:
	if value.length() != length:
		return false
	for i in value.length():
		var ch := value.unicode_at(i)
		var digit := (ch >= 48 and ch <= 57) or (ch >= 97 and ch <= 102)
		if not digit:
			return false
	return true


func _account_view(acc: Dictionary) -> Dictionary:
	return {"id": str(acc["id"]), "name": str(acc["name"]), "mmr": int(acc["mmr"]),
			"wins": int(acc["wins"]), "losses": int(acc["losses"])}


## Rate limits every /auth/* request. Returns false (and answers 429) when over budget.
func _auth_limit(c: Dictionary, name: String) -> bool:
	if not name.is_empty() and _auth_user.has(name):
		var last := int(_auth_user[name])
		if Time.get_ticks_msec() - last < int(_auth_user_per_s * 1000.0):
			_respond(c, 429, {"error": "rate_limited"})
			return false
	var ip := str(c.get("ip", "?"))
	var now := Time.get_ticks_msec()
	var recent: Array = _auth_ip.get(ip, [])
	var keep: Array = []
	for t in recent:
		if now - int(t) < 60000:
			keep.append(int(t))
	if keep.size() >= _auth_ip_per_min:
		_auth_ip[ip] = keep
		_respond(c, 429, {"error": "rate_limited"})
		return false
	keep.append(now)
	_auth_ip[ip] = keep
	if not name.is_empty():
		_auth_user[name] = now
	return true


func _new_nonce() -> String:
	var nonce := _rand_hex(16)
	_nonces[nonce] = Time.get_ticks_msec() + _nonce_ttl_ms
	return nonce


func _consume_nonce(nonce: String) -> bool:
	if not _nonces.has(nonce):
		return false
	var exp := int(_nonces[nonce])
	_nonces.erase(nonce)
	return Time.get_ticks_msec() <= exp


func _expire_nonces(now: int) -> void:
	for nonce in _nonces.keys():
		if int(_nonces[nonce]) < now:
			_nonces.erase(nonce)


func _new_account_id() -> String:
	for i in 64:
		var id := _rand_hex(8)
		if not _accounts.has(id):
			return id
	return _rand_hex(16)


func _issue_session(account_id: String) -> Dictionary:
	var exp := int(Time.get_unix_time_from_system()) + SESSION_TTL_S
	var token := NetCrypto.hmac_hex(_secret.to_utf8_buffer(),
			("sess|%s|%d" % [account_id, exp]).to_utf8_buffer())
	_sessions[token] = {"account_id": account_id, "exp": exp}
	_mark_dirty()
	return {"session": token, "expires_at": exp}


func _note_auth_fail(name: String) -> void:
	var rec: Dictionary = _auth_fail.get(name, {"count": 0, "locked_until": 0})
	var now := Time.get_ticks_msec()
	rec["count"] = int(rec["count"]) + 1
	if int(rec["count"]) >= _auth_max_fail:
		rec["count"] = 0
		rec["locked_until"] = now + _auth_lock_s * 1000
	_auth_fail[name] = rec


func _is_locked(name: String) -> bool:
	if not _auth_fail.has(name):
		return false
	var until := int(_auth_fail[name].get("locked_until", 0))
	return until > Time.get_ticks_msec()


func _auth_salt(c: Dictionary, query: String) -> void:
	var name := _query_value(query, "user").strip_edges().to_lower()
	if not _auth_limit(c, ""):
		return
	_respond(c, 200, {"salt": NetCrypto.salt_for(name)})


func _auth_challenge(c: Dictionary) -> void:
	if not _auth_limit(c, ""):
		return
	var nonce := _new_nonce()
	_respond(c, 200, {"nonce": nonce,
			"expires_at": int(Time.get_unix_time_from_system()) + int(_nonce_ttl_ms / 1000.0)})


func _auth_register(c: Dictionary, data: Dictionary) -> void:
	var name := str(data.get("user", "")).strip_edges().to_lower()
	if not _auth_limit(c, name):
		return
	var k_hex := str(data.get("k_hex", "")).strip_edges().to_lower()
	var nonce := str(data.get("nonce", "")).strip_edges().to_lower()
	var proof := str(data.get("proof", "")).strip_edges().to_lower()
	if not _valid_name(name) or not _valid_hex(k_hex, 64) or not _valid_hex(proof, 64):
		_respond(c, 400, {"error": "weak"})
		return
	if not _consume_nonce(nonce):
		_respond(c, 401, {"error": "bad_nonce"})
		return
	if _account_by_name.has(name):
		_respond(c, 409, {"error": "user_taken"})
		return
	if not NetCrypto.hex_equal(NetCrypto.proof_hex(k_hex, nonce), proof):
		_respond(c, 401, {"error": "bad_credentials"})
		return
	var id := _new_account_id()
	var acc := {
		"id": id,
		"name": name,
		"mmr": MMR_INITIAL,
		"wins": 0,
		"losses": 0,
		"salt": NetCrypto.salt_for(name),
		"k_hex": k_hex,
		"created_at": int(Time.get_unix_time_from_system()),
		"history": [],
	}
	_accounts[id] = acc
	_account_by_name[name] = id
	_mark_dirty()
	var session := _issue_session(id)
	print("DIR auth register user=%s id=%s" % [name, id])
	_respond(c, 201, {"account": _account_view(acc), "session": session["session"],
			"expires_at": session["expires_at"]})


func _auth_login(c: Dictionary, data: Dictionary) -> void:
	var name := str(data.get("user", "")).strip_edges().to_lower()
	if not _auth_limit(c, name):
		return
	var k_hex := str(data.get("k_hex", "")).strip_edges().to_lower()
	var nonce := str(data.get("nonce", "")).strip_edges().to_lower()
	var proof := str(data.get("proof", "")).strip_edges().to_lower()
	if _is_locked(name):
		_respond(c, 429, {"error": "locked"})
		return
	if not _valid_hex(k_hex, 64) or not _valid_hex(proof, 64) or not _consume_nonce(nonce):
		_note_auth_fail(name)
		_respond(c, 401, {"error": "bad_credentials"})
		return
	var id := str(_account_by_name.get(name, ""))
	var acc: Dictionary = _accounts.get(id, {})
	if acc.is_empty() or not NetCrypto.hex_equal(NetCrypto.proof_hex(k_hex, nonce), proof) \
			or not NetCrypto.hex_equal(str(acc.get("k_hex", "")), k_hex):
		_note_auth_fail(name)
		_respond(c, 401, {"error": "bad_credentials"})
		return
	_auth_fail.erase(name)
	var session := _issue_session(id)
	print("DIR auth login user=%s id=%s" % [name, id])
	_respond(c, 200, {"account": _account_view(acc), "session": session["session"],
			"expires_at": session["expires_at"]})


func _auth_me(c: Dictionary) -> void:
	var acc := _require_account(c)
	if acc.is_empty():
		return
	_respond(c, 200, {"account": _account_view(acc)})


func _leaderboard(c: Dictionary, query: String) -> void:
	var limit := int(_query_value(query, "limit")) if _query_value(query, "limit") != "" else 20
	limit = clampi(limit, 1, 100)
	var all: Array = []
	for id in _accounts.keys():
		var acc: Dictionary = _accounts[id]
		all.append({"id": str(acc["id"]), "name": str(acc["name"]), "mmr": int(acc["mmr"]),
				"wins": int(acc["wins"]), "losses": int(acc["losses"])})
	all.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		if int(a["mmr"]) != int(b["mmr"]):
			return int(a["mmr"]) > int(b["mmr"])
		if int(a["wins"]) != int(b["wins"]):
			return int(a["wins"]) > int(b["wins"])
		return str(a["name"]) < str(b["name"]))
	var players: Array = []
	for i in mini(limit, all.size()):
		var row: Dictionary = all[i].duplicate()
		row["rank"] = i + 1
		players.append(row)
	_respond(c, 200, {"players": players})


func _history(c: Dictionary) -> void:
	var acc := _require_account(c)
	if acc.is_empty():
		return
	_respond(c, 200, {"matches": acc.get("history", [])})


# ---------------------------------------------------------------- persistence

func _abs_data_path() -> String:
	if _data_path.begins_with("user://") or _data_path.begins_with("res://"):
		return ProjectSettings.globalize_path(_data_path)
	return _data_path


func _mark_dirty() -> void:
	_dirty = true
	_dirty_ms = Time.get_ticks_msec()


func _load_data() -> void:
	var path := _abs_data_path()
	if not FileAccess.file_exists(path):
		return
	var text := FileAccess.get_file_as_string(path)
	var parsed = JSON.parse_string(text)
	var bad := typeof(parsed) != TYPE_DICTIONARY
	if not bad:
		var doc: Dictionary = parsed
		bad = int(doc.get("version", 0)) != DATA_VERSION \
				or typeof(doc.get("accounts", null)) != TYPE_DICTIONARY
	if bad:
		var backup := "%s.corrupt-%d" % [path, int(Time.get_unix_time_from_system())]
		DirAccess.rename_absolute(path, backup)
		push_error("DIRECTORY: corrupt data file %s, backup=%s, starting empty" % [path, backup])
		print("DIRECTORY data corrupt backup=%s" % backup)
		return
	var doc2: Dictionary = parsed
	var accounts: Dictionary = doc2["accounts"]
	for id in accounts.keys():
		var acc = accounts[id]
		if typeof(acc) != TYPE_DICTIONARY:
			continue
		if not acc.has("id") or not acc.has("name"):
			continue
		acc["mmr"] = int(acc.get("mmr", MMR_INITIAL))
		acc["wins"] = int(acc.get("wins", 0))
		acc["losses"] = int(acc.get("losses", 0))
		if typeof(acc.get("history", [])) != TYPE_ARRAY:
			acc["history"] = []
		acc["salt"] = str(acc.get("salt", NetCrypto.salt_for(str(acc["name"]))))
		acc["k_hex"] = str(acc.get("k_hex", ""))
		_accounts[str(id)] = acc
		_account_by_name[str(acc["name"]).to_lower()] = str(id)
	var sessions = doc2.get("sessions", {})
	if typeof(sessions) == TYPE_DICTIONARY:
		var now := int(Time.get_unix_time_from_system())
		for token in sessions.keys():
			var s = sessions[token]
			if typeof(s) != TYPE_DICTIONARY:
				continue
			if int(s.get("exp", 0)) <= now or not _accounts.has(str(s.get("account_id", ""))):
				continue
			_sessions[str(token)] = s
	print("DIRECTORY data loaded accounts=%d sessions=%d path=%s" %
			[_accounts.size(), _sessions.size(), path])


func _save_data() -> void:
	var path := _abs_data_path()
	var dir := path.get_base_dir()
	if dir != "":
		DirAccess.make_dir_recursive_absolute(dir)
	var doc := {"version": DATA_VERSION, "accounts": _accounts, "sessions": _sessions}
	var tmp := path + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		push_error("DIRECTORY: cannot write %s (%s)" % [tmp, error_string(FileAccess.get_open_error())])
		return
	f.store_string(JSON.stringify(doc))
	f.flush()
	f.close()
	if DirAccess.rename_absolute(tmp, path) != OK:
		DirAccess.remove_absolute(path)
		if DirAccess.rename_absolute(tmp, path) != OK:
			push_error("DIRECTORY: atomic rename failed for %s" % path)
			return
	_dirty = false
	_last_save_ms = Time.get_ticks_msec()


func _save_tick(now: int) -> void:
	if not _dirty:
		return
	if now - _dirty_ms >= SAVE_IDLE_MS or now - _last_save_ms >= SAVE_PERIOD_MS:
		_save_data()


# ---------------------------------------------------------------- match results / MMR

## Room -> directory match report. Idempotent for the same room_id + batch of player keys:
## the stored response is replayed and no MMR is applied twice.
func _internal_result(c: Dictionary, data: Dictionary) -> void:
	if not _check_secret(c, data):
		return
	var room_id := str(data.get("room_id", "")).strip_edges()
	if room_id == "":
		_respond(c, 400, {"error": "room_id required"})
		return
	var winner := clampi(int(data.get("winner", 0)), 0, 1)
	var duration_s := maxi(0, int(data.get("duration_s", 0)))
	var raw_players = data.get("players", [])
	if typeof(raw_players) != TYPE_ARRAY:
		_respond(c, 400, {"error": "players required"})
		return
	var entries: Array = []
	var sig_keys: Array[String] = []
	for p in raw_players:
		if typeof(p) != TYPE_DICTIONARY:
			continue
		var key := str(p.get("key", "")).strip_edges()
		if key == "":
			continue
		var team := clampi(int(p.get("team", 0)), 0, 1)
		entries.append({"key": key, "team": team})
		sig_keys.append(key)
	sig_keys.sort()
	# Idempotency is room + the batch of player keys (docs/net/ROOMS.md). A rematch in the
	# same long-lived room with an identical key batch is deliberately ignored.
	var sig := ",".join(sig_keys)
	if _results.has(room_id) and str(_results[room_id]["sig"]) == sig:
		var replay: Dictionary = (_results[room_id]["response"] as Dictionary).duplicate(true)
		replay["duplicate"] = true
		_respond(c, 200, replay)
		print("DIR result duplicate room=%s keys=%d" % [room_id, entries.size()])
		return

	var team_keys: Array = [[], []]
	var team_ids: Array = [[], []]
	for e in entries:
		var team := int(e["team"])
		var key := str(e["key"])
		team_keys[team].append(key)
		if key.begins_with("a:"):
			var id := key.substr(2)
			if _accounts.has(id):
				team_ids[team].append(id)

	var avg := [0.0, 0.0]
	for team in 2:
		var total := 0.0
		for key in team_keys[team]:
			var id := str(key).substr(2) if str(key).begins_with("a:") else ""
			total += float(_accounts[id]["mmr"]) if _accounts.has(id) else float(MMR_INITIAL)
		avg[team] = total / maxf(1.0, team_keys[team].size())

	var delta := 0
	if not team_keys[0].is_empty() and not team_keys[1].is_empty():
		var expected := 1.0 / (1.0 + pow(10.0, (avg[1] - avg[0]) / 400.0))
		delta = int(round(MMR_K * (1.0 - expected)))
		delta = maxi(0, delta)

	var updates: Array = []
	var now_s := int(Time.get_unix_time_from_system())
	# History shows the short room code clients saw; unknown/test rooms keep their id.
	var room_label := str(_rooms[room_id]["code"]) if _rooms.has(room_id) else room_id
	var history_entry_base := {"ts": now_s, "winner": winner, "room": room_label}
	for team in 2:
		var signed := delta if team == winner else -delta
		for id in team_ids[team]:
			var acc: Dictionary = _accounts[id]
			var before := int(acc["mmr"])
			var after := before + signed
			acc["mmr"] = after
			if team == winner:
				acc["wins"] = int(acc["wins"]) + 1
			else:
				acc["losses"] = int(acc["losses"]) + 1
			var entry := history_entry_base.duplicate()
			entry["team"] = team
			entry["mmr_before"] = before
			entry["mmr_after"] = after
			entry["delta"] = after - before
			var history: Array = acc.get("history", [])
			history.push_front(entry)
			if history.size() > HISTORY_LIMIT:
				history.resize(HISTORY_LIMIT)
			acc["history"] = history
			updates.append({"key": "a:" + id, "before": before, "after": after})
			print("DIR mmr user=%s team=%d before=%d after=%d delta=%d room=%s" %
					[str(acc["name"]), team, before, after, after - before, room_id])
	var response := {"ok": true, "updated": updates.size(), "mmr": updates}
	_results[room_id] = {"sig": sig, "response": response}
	_mark_dirty()
	print("DIR result room=%s winner=%d players=%d updated=%d delta=%d duration=%ds" %
			[room_id, winner, entries.size(), updates.size(), delta, duration_s])
	_respond(c, 200, response)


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
