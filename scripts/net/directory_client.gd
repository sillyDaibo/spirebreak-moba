class_name DirectoryClient
extends Node
## Async client for the room directory HTTP API.
##
## One HTTPRequest is reused and requests are serialized in a small queue, so callers can
## fire a refresh every 2 s without overlapping requests. `base_url` is injectable for tests.
##
##   var dir := DirectoryClient.new()
##   add_child(dir)
##   dir.set_base_url("http://127.0.0.1:8088")
##   dir.list_rooms(func(ok: bool, data: Dictionary, code: int) -> void: ...)

const DEFAULT_BASE_URL := "http://127.0.0.1:8088"

var base_url := DEFAULT_BASE_URL

var _http: HTTPRequest
var _jobs: Array = []
var _current := {}
var _busy := false


func _ready() -> void:
	_http = HTTPRequest.new()
	_http.timeout = 5.0
	_http.request_completed.connect(_on_completed)
	add_child(_http)


func set_base_url(url: String) -> void:
	base_url = url.strip_edges().trim_suffix("/")


func list_rooms(cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_GET, "/rooms", "", cb)


func create_room(name: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_POST, "/rooms", JSON.stringify({"name": name}), cb)


func queue(name: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_POST, "/queue", JSON.stringify({"name": name}), cb)


func poll_queue(ticket: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_GET, "/queue/" + ticket.uri_encode(), "", cb)


func cancel_queue(ticket: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_DELETE, "/queue/" + ticket.uri_encode(), "", cb)


func health(cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_GET, "/health", "", cb)


# ---------------- parties ----------------

func create_party(name: String, client_id: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_POST, "/parties",
			JSON.stringify({"name": name, "client_id": client_id}), cb)


func join_party(code: String, name: String, client_id: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_POST, "/parties/join",
			JSON.stringify({"code": code, "name": name, "client_id": client_id}), cb)


## `client_id` asks the directory for this member's team / join_ticket once matched.
func get_party(code: String, client_id: String, cb: Callable = Callable()) -> void:
	var path := "/parties/" + code.uri_encode()
	if client_id != "":
		path += "?client_id=" + client_id.uri_encode()
	_enqueue(HTTPClient.METHOD_GET, path, "", cb)


func leave_party(code: String, client_id: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_DELETE,
			"/parties/%s/members/%s" % [code.uri_encode(), client_id.uri_encode()], "", cb)


func queue_party(code: String, client_id: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_POST, "/parties/" + code.uri_encode() + "/queue",
			JSON.stringify({"client_id": client_id}), cb)


func cancel_party_queue(code: String, cb: Callable = Callable()) -> void:
	_enqueue(HTTPClient.METHOD_DELETE, "/parties/" + code.uri_encode() + "/queue", "", cb)


func _enqueue(method: int, path: String, body: String, cb: Callable) -> void:
	_jobs.append({"method": method, "path": path, "body": body, "cb": cb})
	_pump()


func _pump() -> void:
	if _busy or _http == null or _jobs.is_empty():
		return
	_busy = true
	_current = _jobs.pop_front()
	var url := base_url + str(_current["path"])
	var headers := PackedStringArray(["Content-Type: application/json"])
	var err := _http.request(url, headers, int(_current["method"]), str(_current["body"]))
	if err != OK:
		var job := _current
		_current = {}
		_busy = false
		_deliver(job, false, {"error": "request failed: %s" % error_string(err)}, 0)
		_pump()


func _on_completed(_result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if _current.is_empty():
		_busy = false
		return
	var job := _current
	_current = {}
	_busy = false
	var data := {}
	if body.size() > 0:
		var parsed = JSON.parse_string(body.get_string_from_utf8())
		if typeof(parsed) == TYPE_DICTIONARY:
			data = parsed
		else:
			data = {"error": "invalid json"}
	var ok := code >= 200 and code < 300
	_deliver(job, ok, data, code)
	_pump()


func _deliver(job: Dictionary, ok: bool, data: Dictionary, code: int) -> void:
	var cb: Callable = job["cb"]
	if cb.is_valid():
		cb.call(ok, data, code)
