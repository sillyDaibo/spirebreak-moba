extends Control
## Room browser: live room list, quick match queue, create room and join-by-code.
##
## Everything talks to tools/directory.gd through DirectoryClient (HTTP). Once a room is
## chosen, the normal NetClient ENet path takes over and net_lobby.tscn is shown. DIRECT IP
## goes straight to the old lobby, so the manual host:port path is never removed.

const DEFAULT_DIRECTORY := "http://39.102.82.181:8088"
const MAX_MATCH_SLOTS := 10
const REFRESH_MS := 2000
const QUEUE_POLL_MS := 1000
const JOIN_TIMEOUT_MS := 12000
const JOIN_RETRY_MS := 700

var directory: DirectoryClient
var client: NetClient = null

var status: Label
var rooms_box: VBoxContainer
var capacity_label: Label
var queue_btn: Button
var create_btn: Button
var code_input: LineEdit
var join_code_btn: Button
var refresh_btn: Button
var directory_input: LineEdit

var _ticket := ""
var _queue_started_ms := 0
var _next_refresh_ms := 0
var _next_poll_ms := 0

var _joining := false
var _join_host := ""
var _join_port := 0
var _join_attempts := 0
var _join_next_ms := 0
var _join_deadline_ms := 0
var _wired := false


func _ready() -> void:
	directory = DirectoryClient.new()
	directory.name = "DirectoryClient"
	directory.set_base_url(_directory_url())
	add_child(directory)
	_build_ui()
	_refresh_rooms()
	_next_refresh_ms = Time.get_ticks_msec() + REFRESH_MS


func _exit_tree() -> void:
	_unwire_client()


## Priority: -- --directory=URL > saved settings > public default.
func _directory_url() -> String:
	var game := get_node_or_null("/root/Game")
	if game != null:
		var args: Dictionary = game.debug_args
		for key in ["directory", "--directory"]:
			if args.has(key):
				var cli := str(args[key]).strip_edges()
				if cli != "":
					return cli
		var saved := str(game.get("net_directory")).strip_edges()
		if saved != "":
			return saved
	return DEFAULT_DIRECTORY


## Priority: saved settings > -- --name= > "Player".
func _player_name() -> String:
	var game := get_node_or_null("/root/Game")
	if game != null:
		var saved := str(game.get("player_name")).strip_edges()
		if saved != "":
			return saved
		var args: Dictionary = game.debug_args
		for key in ["name", "--name"]:
			if args.has(key):
				var cli := str(args[key]).strip_edges()
				if cli != "":
					return cli
	return "Player"


func _build_ui() -> void:
	var bg := ColorRect.new()
	bg.color = Color("0b101c")
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	add_child(bg)
	var margin := MarginContainer.new()
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	margin.add_theme_constant_override("margin_left", 36)
	margin.add_theme_constant_override("margin_right", 36)
	margin.add_theme_constant_override("margin_top", 24)
	margin.add_theme_constant_override("margin_bottom", 24)
	add_child(margin)
	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 12)
	margin.add_child(col)

	var head := HBoxContainer.new()
	head.add_theme_constant_override("separation", 16)
	col.add_child(head)
	var title := MatchHud.make_label("ROOM BROWSER", 42, Color("ffd36b"))
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	head.add_child(title)
	var direct := MatchHud.make_button("DIRECT IP", Color("3d4a6b"), 170.0)
	direct.custom_minimum_size = Vector2(170, 46)
	direct.add_theme_font_size_override("font_size", 20)
	direct.pressed.connect(_on_direct_ip)
	head.add_child(direct)
	var back := MatchHud.make_button("Back", Color("4a4f63"), 120.0)
	back.custom_minimum_size = Vector2(120, 46)
	back.add_theme_font_size_override("font_size", 20)
	back.pressed.connect(func() -> void:
		get_tree().change_scene_to_file("res://scenes/title.tscn"))
	head.add_child(back)

	var server_row := HBoxContainer.new()
	server_row.add_theme_constant_override("separation", 10)
	col.add_child(server_row)
	var server_label := MatchHud.make_label("SERVER", 18, Color(1, 1, 1, 0.65))
	server_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	server_label.custom_minimum_size = Vector2(76, 40)
	server_row.add_child(server_label)
	directory_input = LineEdit.new()
	directory_input.text = directory.base_url
	directory_input.custom_minimum_size = Vector2(0, 40)
	directory_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	directory_input.add_theme_font_size_override("font_size", 18)
	directory_input.text_submitted.connect(func(_t: String) -> void: _on_apply_directory())
	server_row.add_child(directory_input)
	var apply_btn := MatchHud.make_button("APPLY", Color("2f7d9d"), 110.0)
	apply_btn.custom_minimum_size = Vector2(110, 40)
	apply_btn.add_theme_font_size_override("font_size", 18)
	apply_btn.pressed.connect(_on_apply_directory)
	server_row.add_child(apply_btn)

	var body := HBoxContainer.new()
	body.add_theme_constant_override("separation", 28)
	body.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(body)

	var left := VBoxContainer.new()
	left.add_theme_constant_override("separation", 8)
	left.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	body.add_child(left)
	var list_head := HBoxContainer.new()
	list_head.add_theme_constant_override("separation", 12)
	left.add_child(list_head)
	var list_title := MatchHud.make_label("OPEN ROOMS", 22, Color(1, 1, 1, 0.9))
	list_title.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	list_title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	list_head.add_child(list_title)
	capacity_label = MatchHud.make_label("", 16, Color(1, 1, 1, 0.55))
	capacity_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	list_head.add_child(capacity_label)
	refresh_btn = MatchHud.make_button("Refresh", Color("3d4a6b"), 110.0)
	refresh_btn.custom_minimum_size = Vector2(110, 36)
	refresh_btn.add_theme_font_size_override("font_size", 16)
	refresh_btn.pressed.connect(_refresh_rooms)
	list_head.add_child(refresh_btn)
	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	left.add_child(scroll)
	rooms_box = VBoxContainer.new()
	rooms_box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	rooms_box.add_theme_constant_override("separation", 8)
	scroll.add_child(rooms_box)

	var right := VBoxContainer.new()
	right.custom_minimum_size = Vector2(320, 0)
	right.add_theme_constant_override("separation", 10)
	body.add_child(right)
	var quick := MatchHud.make_label("QUICK MATCH", 22, Color("7cc0ff"))
	quick.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	right.add_child(quick)
	queue_btn = MatchHud.make_button("QUICK MATCH", Color("2f9d5a"), 320.0)
	queue_btn.pressed.connect(_on_queue_pressed)
	right.add_child(queue_btn)
	var create := MatchHud.make_label("PRIVATE ROOM", 22, Color("7cc0ff"))
	create.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	right.add_child(create)
	create_btn = MatchHud.make_button("CREATE ROOM", Color("d0762f"), 320.0)
	create_btn.pressed.connect(_on_create_pressed)
	right.add_child(create_btn)
	var code_head := MatchHud.make_label("JOIN BY CODE", 22, Color("7cc0ff"))
	code_head.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	right.add_child(code_head)
	code_input = LineEdit.new()
	code_input.custom_minimum_size = Vector2(320, 46)
	code_input.max_length = 4
	code_input.placeholder_text = "ab12"
	code_input.add_theme_font_size_override("font_size", 24)
	code_input.text_submitted.connect(func(_t: String) -> void: _on_join_code())
	right.add_child(code_input)
	join_code_btn = MatchHud.make_button("JOIN", Color("2f7d9d"), 320.0)
	join_code_btn.custom_minimum_size = Vector2(320, 52)
	join_code_btn.pressed.connect(_on_join_code)
	right.add_child(join_code_btn)

	status = MatchHud.make_label("Connecting to directory...", 18, Color(1, 1, 1, 0.75))
	status.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	col.add_child(status)


func _process(_delta: float) -> void:
	var now := Time.get_ticks_msec()
	if now >= _next_refresh_ms:
		_next_refresh_ms = now + REFRESH_MS
		_refresh_rooms()
	if _ticket != "" and now >= _next_poll_ms:
		_next_poll_ms = now + QUEUE_POLL_MS
		_poll_ticket()
	if _joining and now >= _join_next_ms and _join_attempts < 10:
		_join_next_ms = now + JOIN_RETRY_MS
		if client != null and not client.online and not client.connecting:
			_join_attempts += 1
			client.connect_to(_join_host, _join_port)
	if _joining and now >= _join_deadline_ms:
		_abort_join("Could not reach the room — it may still be starting")


# ---------------------------------------------------------------- room list

func _refresh_rooms() -> void:
	directory.list_rooms(_on_rooms)


func _on_apply_directory() -> void:
	var url := directory_input.text.strip_edges()
	if url == "" or not (url.begins_with("http://") or url.begins_with("https://")):
		status.text = "Server URL must start with http:// or https://"
		return
	url = url.trim_suffix("/")
	directory_input.text = url
	directory.set_base_url(url)
	var game := get_node_or_null("/root/Game")
	if game != null and game.has_method("set_net_directory"):
		game.set_net_directory(url)
	status.text = "Using directory " + url
	_next_refresh_ms = Time.get_ticks_msec() + REFRESH_MS
	_refresh_rooms()


func _on_rooms(ok: bool, data: Dictionary, _code: int) -> void:
	if not ok:
		capacity_label.text = ""
		_clear_rooms()
		var err := str(data.get("error", "directory unreachable"))
		_add_room_row("Directory offline: " + err, false, {})
		if _ticket == "":
			status.text = "Directory offline — Direct IP still works"
		return
	var rooms: Array = data.get("rooms", [])
	capacity_label.text = "%d / %d rooms" % [rooms.size(), int(data.get("capacity", 0))]
	_clear_rooms()
	if rooms.is_empty():
		_add_room_row("No open rooms — create one or quick match", false, {})
		return
	for r in rooms:
		var rd: Dictionary = r
		var text := "%s   %d/%d players   %s" % [
			str(rd.get("code", "????")), int(rd.get("players", 0)), MAX_MATCH_SLOTS,
			str(rd.get("state", "LOBBY"))]
		_add_room_row(text, true, rd)


func _clear_rooms() -> void:
	for child in rooms_box.get_children():
		child.queue_free()


func _add_room_row(text: String, enabled: bool, room: Dictionary) -> void:
	if enabled:
		var b := MatchHud.make_button(text, Color("25324f"), 0.0)
		b.custom_minimum_size = Vector2(0, 52)
		b.add_theme_font_size_override("font_size", 20)
		b.alignment = HORIZONTAL_ALIGNMENT_LEFT
		b.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		b.pressed.connect(_on_room_pressed.bind(room))
		rooms_box.add_child(b)
	else:
		var lbl := MatchHud.make_label(text, 18, Color(1, 1, 1, 0.5))
		lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		lbl.custom_minimum_size = Vector2(0, 52)
		rooms_box.add_child(lbl)


func _on_room_pressed(room: Dictionary) -> void:
	Sfx.play("click", -4.0)
	_begin_join(str(room.get("host", "")), int(room.get("port", 0)), str(room.get("code", "")))


# ---------------------------------------------------------------- quick match

func _on_queue_pressed() -> void:
	Sfx.play("click", -4.0)
	if _ticket != "":
		var cancel_ticket := _ticket
		_ticket = ""
		queue_btn.text = "QUICK MATCH"
		queue_btn.disabled = false
		status.text = "Queue cancelled"
		directory.cancel_queue(cancel_ticket)
		return
	queue_btn.disabled = true
	status.text = "Joining the queue..."
	directory.queue(_player_name(), _on_queued)


func _on_queued(ok: bool, data: Dictionary, _code: int) -> void:
	queue_btn.disabled = false
	if not ok:
		status.text = "Queue failed: " + str(data.get("error", "directory unreachable"))
		return
	_ticket = str(data.get("ticket", ""))
	_queue_started_ms = Time.get_ticks_msec()
	_next_poll_ms = _queue_started_ms + QUEUE_POLL_MS
	queue_btn.text = "CANCEL SEARCH"
	status.text = "Searching... (0s)"


func _poll_ticket() -> void:
	if _ticket == "":
		return
	directory.poll_queue(_ticket, _on_ticket)


func _on_ticket(ok: bool, data: Dictionary, _code: int) -> void:
	if not ok:
		_ticket = ""
		queue_btn.text = "QUICK MATCH"
		status.text = "Queue ticket expired"
		return
	var state := str(data.get("state", ""))
	if state == "waiting":
		var elapsed := int(data.get("elapsed_s", (Time.get_ticks_msec() - _queue_started_ms) / 1000))
		status.text = "Searching... (%ds) — position %d" % [elapsed, int(data.get("position", 1))]
		return
	if state == "matched":
		_ticket = ""
		queue_btn.text = "QUICK MATCH"
		var room: Dictionary = data.get("room", {})
		status.text = "Match found! Joining room %s..." % str(room.get("code", ""))
		_begin_join(str(room.get("host", "")), int(room.get("port", 0)), str(room.get("code", "")))
		return
	_ticket = ""
	queue_btn.text = "QUICK MATCH"
	status.text = "Search expired — try again"


# ---------------------------------------------------------------- create / code

func _on_create_pressed() -> void:
	Sfx.play("click", -4.0)
	create_btn.disabled = true
	status.text = "Creating room..."
	directory.create_room("%s's room" % _player_name(), _on_created)


func _on_created(ok: bool, data: Dictionary, _code: int) -> void:
	create_btn.disabled = false
	if not ok:
		var why := str(data.get("error", "create failed"))
		status.text = "Create failed: " + ("server at capacity" if why == "capacity" else why)
		return
	status.text = "Room %s created — connecting..." % str(data.get("code", ""))
	_begin_join(str(data.get("host", "")), int(data.get("port", 0)), str(data.get("code", "")))


func _on_join_code() -> void:
	Sfx.play("click", -4.0)
	var code := code_input.text.strip_edges().to_lower()
	if code.length() != 4:
		status.text = "Room code is 4 characters"
		return
	join_code_btn.disabled = true
	status.text = "Looking up room %s..." % code
	directory.list_rooms(func(ok: bool, data: Dictionary, _c: int) -> void:
		join_code_btn.disabled = false
		if not ok:
			status.text = "Directory offline"
			return
		for r in data.get("rooms", []):
			var room: Dictionary = r
			if str(room.get("code", "")) == code:
				_begin_join(str(room.get("host", "")), int(room.get("port", "")), code)
				return
		status.text = "No open room with code " + code)


# ---------------------------------------------------------------- ENet handoff

func _begin_join(host: String, port: int, room_code: String) -> void:
	if _joining:
		return
	if host == "" or port <= 0:
		status.text = "Directory returned an invalid room address"
		return
	client = NetClient.ensure(get_tree().root)
	client.auto_play = false
	client.room_code = room_code
	_wire_client()
	_joining = true
	_join_host = host
	_join_port = port
	_join_attempts = 0
	_join_next_ms = Time.get_ticks_msec() + JOIN_RETRY_MS
	_join_deadline_ms = Time.get_ticks_msec() + JOIN_TIMEOUT_MS
	var tag := (" (room %s)" % room_code) if room_code != "" else ""
	status.text = "Connecting to %s:%d%s..." % [host, port, tag]
	client.connect_to(host, port)


func _wire_client() -> void:
	if _wired or client == null:
		return
	_wired = true
	client.connected.connect(_on_join_connected)
	client.disconnected.connect(_on_join_disconnected)


func _unwire_client() -> void:
	if not _wired or client == null or not is_instance_valid(client):
		return
	_wired = false
	if client.connected.is_connected(_on_join_connected):
		client.connected.disconnect(_on_join_connected)
	if client.disconnected.is_connected(_on_join_disconnected):
		client.disconnected.disconnect(_on_join_disconnected)


func _on_join_connected() -> void:
	if not _joining:
		return
	_joining = false
	_unwire_client()
	status.text = "Connected — entering lobby..."
	get_tree().call_deferred("change_scene_to_file", "res://scenes/net_lobby.tscn")


func _on_join_disconnected() -> void:
	if not _joining:
		return
	status.text = "Room not ready yet — retrying..."


func _abort_join(reason: String) -> void:
	_joining = false
	_unwire_client()
	if client != null:
		client.disconnect_from()
	status.text = reason


# ---------------------------------------------------------------- direct IP

func _on_direct_ip() -> void:
	Sfx.play("click", -4.0)
	if client != null:
		client.room_code = ""
	get_tree().change_scene_to_file("res://scenes/net_lobby.tscn")
