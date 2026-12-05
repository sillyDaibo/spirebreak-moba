class_name DirectoryReporter
extends Node
## Non-blocking directory heartbeat for a room server.
##
## One HTTPClient instance is reused for every request; nothing here allocates per frame or
## blocks the game loop. A room works normally when the directory is down: failures only log
## a single warning per outage and retry on the next interval.
##
## Usage (see tools/serve.gd):
##   var reporter := DirectoryReporter.new()
##   reporter.setup(server, "http://127.0.0.1:8088", secret, room_id, port)
##   add_child(reporter)

const READY_PATH := "/internal/room-ready"
const ROOM_PATH := "/internal/room"
const RESULT_PATH := "/internal/result"
const TIMEOUT_MS := 3000

var server: GameServer = null
var base_url := ""
var secret := ""
var room_id := ""
var room_port := 0
var interval_s := 2.0

var _client: HTTPClient = null
var _host := "127.0.0.1"
var _http_port := 8088
var _phase := 0
var _path := ""
var _body := ""
var _deadline_ms := 0
var _next_send_ms := 0
var _ready_acked := false
var _outage_warned := false
var _response_bytes := PackedByteArray()
## Queued match results, sent ahead of the next heartbeat so a room that is about to be
## reaped still reports its MMR updates.
var _results: Array[String] = []
var _sending_result := false
var _sent_result := ""


func setup(srv: GameServer, url: String, shared_secret: String, id: String, port: int) -> void:
	server = srv
	base_url = url
	secret = shared_secret
	room_id = id
	room_port = port
	var rest := url.strip_edges()
	if rest.begins_with("http://"):
		rest = rest.substr(7)
	elif rest.begins_with("https://"):
		rest = rest.substr(8)
	var slash := rest.find("/")
	if slash >= 0:
		rest = rest.substr(0, slash)
	var colon := rest.rfind(":")
	if colon >= 0:
		_host = rest.substr(0, colon)
		_http_port = int(rest.substr(colon + 1))
	else:
		_host = rest
		_http_port = 80
	_next_send_ms = 0


func _process(_delta: float) -> void:
	if server == null or base_url == "":
		return
	var now := Time.get_ticks_msec()
	_poll(now)
	if _phase == 0 and now >= _next_send_ms:
		_send(now)


## Called from tools/serve.gd on match_finished. The body is sent before the next heartbeat.
func queue_result(winner: int, players: Array, duration_s: int) -> void:
	_results.append(JSON.stringify({
		"room_id": room_id,
		"secret": secret,
		"winner": clampi(winner, 0, 1),
		"duration_s": maxi(0, duration_s),
		"players": players,
	}))
	_next_send_ms = 0


func _send(now: int) -> void:
	if _client == null:
		_client = HTTPClient.new()
	_sending_result = not _results.is_empty()
	if _sending_result:
		_path = RESULT_PATH
		_sent_result = _results.pop_front()
		_body = _sent_result
	else:
		_path = ROOM_PATH if _ready_acked else READY_PATH
		if _ready_acked:
			_body = JSON.stringify({
				"room_id": room_id,
				"port": room_port,
				"players": server.peers.size(),
				"humans": server.human_count(),
				"state": server.room_state_name(),
				"secret": secret,
			})
		else:
			_body = JSON.stringify({
				"room_id": room_id,
				"port": room_port,
				"secret": secret,
			})
	_response_bytes.clear()
	var err := _client.connect_to_host(_host, _http_port)
	if err != OK:
		_fail(now, "connect %s" % error_string(err))
		return
	_phase = 1
	_deadline_ms = now + TIMEOUT_MS


func _poll(now: int) -> void:
	if _phase == 0:
		return
	if now > _deadline_ms:
		_fail(now, "timeout")
		return
	if _client == null:
		_phase = 0
		return
	_client.poll()
	var status := _client.get_status()
	if _phase == 1:
		if status == HTTPClient.STATUS_CONNECTED:
			var err := _client.request(HTTPClient.METHOD_POST, _path,
					["Content-Type: application/json"], _body)
			if err != OK:
				_fail(now, "request %s" % error_string(err))
				return
			_phase = 2
		elif _is_error_status(status):
			_fail(now, "connect status %d" % status)
		return
	if status == HTTPClient.STATUS_BODY:
		while true:
			var chunk := _client.read_response_body_chunk()
			if chunk.is_empty():
				break
			_response_bytes.append_array(chunk)
		var length := _client.get_response_body_length()
		if length >= 0 and _response_bytes.size() >= length:
			_finish(now)
		return
	if status == HTTPClient.STATUS_CONNECTED or status == HTTPClient.STATUS_REQUESTING:
		if _client.has_response():
			_finish(now)
		return
	if _is_error_status(status):
		_fail(now, "response status %d" % status)
		return
	_finish(now)


func _is_error_status(status: int) -> bool:
	return status == HTTPClient.STATUS_CANT_CONNECT \
			or status == HTTPClient.STATUS_CANT_RESOLVE \
			or status == HTTPClient.STATUS_CONNECTION_ERROR \
			or status == HTTPClient.STATUS_DISCONNECTED


func _finish(now: int) -> void:
	var code := _client.get_response_code()
	var ok := code >= 200 and code < 300
	if ok and _path == READY_PATH:
		_ready_acked = true
		print("DIRREPORT room-ready room=%s port=%d" % [room_id, room_port])
	elif not ok:
		_fail(now, "http %d" % code)
		return
	if _sending_result:
		_log_result()
		_sending_result = false
		_sent_result = ""
	elif ok:
		_outage_warned = false
	_phase = 0
	_client.close()
	_next_send_ms = now + int(interval_s * 1000.0)


## Parses the directory response so the room log carries the MMR deltas (ACCT line).
func _log_result() -> void:
	var text := _response_bytes.get_string_from_utf8()
	var parsed = JSON.parse_string(text)
	var updated := 0
	var dup := false
	var pairs: Array[String] = []
	if typeof(parsed) == TYPE_DICTIONARY:
		updated = int(parsed.get("updated", 0))
		dup = bool(parsed.get("duplicate", false))
		for row in parsed.get("mmr", []):
			pairs.append("%s:%d->%d" % [str(row.get("key", "")),
					int(row.get("before", 0)), int(row.get("after", 0))])
	print("ACCT reported=%d duplicate=%s mmr=%s" % [updated, str(dup), " ".join(pairs)])


func _fail(now: int, why: String) -> void:
	if _sending_result and _sent_result != "":
		_results.push_front(_sent_result)
		_sent_result = ""
	_sending_result = false
	if not _outage_warned:
		_outage_warned = true
		push_warning("DIRREPORT directory unavailable (%s); room keeps running" % why)
	if _client != null:
		_client.close()
	_phase = 0
	_next_send_ms = now + int(interval_s * 1000.0)
