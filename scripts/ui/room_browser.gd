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
const PARTY_POLL_MS := 2000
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

var account_btn: Button
var account_hint: Label
var auth_overlay: Control
var auth_user: LineEdit
var auth_pass: LineEdit
var auth_status: Label
var auth_login_btn: Button
var auth_register_btn: Button
var auth_logout_btn: Button
var lb_overlay: Control
var lb_list: VBoxContainer
var lb_status: Label

var party_idle_box: VBoxContainer
var party_active_box: VBoxContainer
var party_code_input: LineEdit
var party_create_btn: Button
var party_join_btn: Button
var party_leave_btn: Button
var party_queue_btn: Button
var party_code_label: Label
var party_members_label: Label

var _ticket := ""
var _queue_started_ms := 0
var _next_refresh_ms := 0
var _next_poll_ms := 0

var _party_code := ""
var _party_leader := false
var _party_state := ""
var _party_members: Array = []
var _party_matched := false
var _next_party_poll_ms := 0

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
	var game := get_node_or_null("/root/Game")
	if game != null:
		directory.set_session(str(game.get("session")))
	add_child(directory)
	_build_ui()
	_refresh_rooms()
	_next_refresh_ms = Time.get_ticks_msec() + REFRESH_MS
	if directory.auth_token != "":
		directory.auth_me(_on_auth_me_boot)


func _exit_tree() -> void:
	_unwire_client()
	# Best effort: tell the directory this member is gone. A crash/exit without this request
	# leaves the party to the --party-ttl expiry (see docs/net/ROOMS.md).
	if _party_code != "" and not _party_matched and is_instance_valid(directory):
		directory.leave_party(_party_code, _client_id())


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
		var acct := str(game.get("account_name")).strip_edges()
		if acct != "":
			return acct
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


## Persistent anonymous identity; every party / queue request carries it.
func _client_id() -> String:
	var game := get_node_or_null("/root/Game")
	if game != null:
		var cid := str(game.get("client_id")).strip_edges()
		if cid != "":
			return cid
	return "local"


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
	var acct_box := VBoxContainer.new()
	acct_box.add_theme_constant_override("separation", 0)
	head.add_child(acct_box)
	account_btn = MatchHud.make_button("Guest", Color("2b3a57"), 210.0)
	account_btn.custom_minimum_size = Vector2(210, 36)
	account_btn.add_theme_font_size_override("font_size", 17)
	account_btn.pressed.connect(_open_auth)
	acct_box.add_child(account_btn)
	account_hint = MatchHud.make_label("Guest: MMR not saved", 12, Color(1, 1, 1, 0.5))
	account_hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	acct_box.add_child(account_hint)
	var top_btn := MatchHud.make_button("TOP 20", Color("6b3fb0"), 110.0)
	top_btn.custom_minimum_size = Vector2(110, 46)
	top_btn.add_theme_font_size_override("font_size", 17)
	top_btn.pressed.connect(_open_leaderboard)
	head.add_child(top_btn)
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

	var party_head := MatchHud.make_label("PARTY", 22, Color("c48bff"))
	party_head.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	right.add_child(party_head)

	party_idle_box = VBoxContainer.new()
	party_idle_box.add_theme_constant_override("separation", 8)
	right.add_child(party_idle_box)
	party_create_btn = MatchHud.make_button("CREATE PARTY", Color("6b3fb0"), 320.0)
	party_create_btn.custom_minimum_size = Vector2(320, 44)
	party_create_btn.add_theme_font_size_override("font_size", 20)
	party_create_btn.pressed.connect(_on_party_create)
	party_idle_box.add_child(party_create_btn)
	var party_join_row := HBoxContainer.new()
	party_join_row.add_theme_constant_override("separation", 8)
	party_idle_box.add_child(party_join_row)
	party_code_input = LineEdit.new()
	party_code_input.custom_minimum_size = Vector2(0, 44)
	party_code_input.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	party_code_input.max_length = 4
	party_code_input.placeholder_text = "party code"
	party_code_input.add_theme_font_size_override("font_size", 20)
	party_code_input.text_submitted.connect(func(_t: String) -> void: _on_party_join())
	party_join_row.add_child(party_code_input)
	party_join_btn = MatchHud.make_button("JOIN PARTY", Color("6b3fb0"), 150.0)
	party_join_btn.custom_minimum_size = Vector2(150, 44)
	party_join_btn.add_theme_font_size_override("font_size", 18)
	party_join_btn.pressed.connect(_on_party_join)
	party_join_row.add_child(party_join_btn)

	party_active_box = VBoxContainer.new()
	party_active_box.add_theme_constant_override("separation", 6)
	party_active_box.visible = false
	right.add_child(party_active_box)
	var code_row := HBoxContainer.new()
	code_row.add_theme_constant_override("separation", 8)
	party_active_box.add_child(code_row)
	party_code_label = MatchHud.make_label("", 20, Color("c48bff"))
	party_code_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	party_code_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	code_row.add_child(party_code_label)
	var copy_btn := MatchHud.make_button("COPY", Color("4a3a6b"), 82.0)
	copy_btn.custom_minimum_size = Vector2(82, 34)
	copy_btn.add_theme_font_size_override("font_size", 15)
	copy_btn.pressed.connect(_on_party_copy)
	code_row.add_child(copy_btn)
	party_members_label = MatchHud.make_label("", 16, Color(1, 1, 1, 0.8))
	party_members_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	party_members_label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	party_members_label.custom_minimum_size = Vector2(320, 0)
	party_active_box.add_child(party_members_label)
	var party_actions := HBoxContainer.new()
	party_actions.add_theme_constant_override("separation", 8)
	party_active_box.add_child(party_actions)
	party_queue_btn = MatchHud.make_button("QUEUE AS PARTY", Color("2f9d5a"), 200.0)
	party_queue_btn.custom_minimum_size = Vector2(200, 44)
	party_queue_btn.add_theme_font_size_override("font_size", 17)
	party_queue_btn.pressed.connect(_on_party_queue)
	party_actions.add_child(party_queue_btn)
	party_leave_btn = MatchHud.make_button("LEAVE", Color("8a3b3b"), 108.0)
	party_leave_btn.custom_minimum_size = Vector2(108, 44)
	party_leave_btn.add_theme_font_size_override("font_size", 17)
	party_leave_btn.pressed.connect(_on_party_leave)
	party_actions.add_child(party_leave_btn)
	_refresh_party_ui()

	status = MatchHud.make_label("Connecting to directory...", 18, Color(1, 1, 1, 0.75))
	status.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	col.add_child(status)
	_build_auth_ui()
	_build_leaderboard_ui()
	_refresh_account_label({})


func _build_auth_ui() -> void:
	auth_overlay = ColorRect.new()
	(auth_overlay as ColorRect).color = Color(0.02, 0.03, 0.06, 0.82)
	auth_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	auth_overlay.mouse_filter = Control.MOUSE_FILTER_STOP
	auth_overlay.visible = false
	add_child(auth_overlay)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	auth_overlay.add_child(center)
	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(440, 0)
	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 22)
	panel.add_child(margin)
	center.add_child(panel)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 10)
	margin.add_child(box)
	var title := MatchHud.make_label("ACCOUNT", 30, Color("ffd36b"))
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	box.add_child(title)
	var note := MatchHud.make_label("Password stays on this device (PBKDF2).",
			14, Color(1, 1, 1, 0.55))
	note.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	box.add_child(note)
	var user_head := MatchHud.make_label("USERNAME", 14, Color(1, 1, 1, 0.65))
	user_head.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	box.add_child(user_head)
	auth_user = LineEdit.new()
	auth_user.custom_minimum_size = Vector2(390, 42)
	auth_user.max_length = 16
	auth_user.placeholder_text = "3-16 chars: a-z 0-9 _"
	auth_user.add_theme_font_size_override("font_size", 20)
	box.add_child(auth_user)
	var pass_head := MatchHud.make_label("PASSWORD", 14, Color(1, 1, 1, 0.65))
	pass_head.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	box.add_child(pass_head)
	auth_pass = LineEdit.new()
	auth_pass.custom_minimum_size = Vector2(390, 42)
	auth_pass.secret = true
	auth_pass.placeholder_text = "at least 6 characters"
	auth_pass.add_theme_font_size_override("font_size", 20)
	auth_pass.text_submitted.connect(func(_t: String) -> void: _on_auth_login())
	box.add_child(auth_pass)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 10)
	box.add_child(row)
	auth_login_btn = MatchHud.make_button("LOGIN", Color("2f9d5a"), 170.0)
	auth_login_btn.custom_minimum_size = Vector2(170, 46)
	auth_login_btn.add_theme_font_size_override("font_size", 20)
	auth_login_btn.pressed.connect(_on_auth_login)
	row.add_child(auth_login_btn)
	auth_register_btn = MatchHud.make_button("REGISTER", Color("2f7d9d"), 170.0)
	auth_register_btn.custom_minimum_size = Vector2(170, 46)
	auth_register_btn.add_theme_font_size_override("font_size", 20)
	auth_register_btn.pressed.connect(_on_auth_register)
	row.add_child(auth_register_btn)
	auth_logout_btn = MatchHud.make_button("LOGOUT", Color("8a3b3b"), 390.0)
	auth_logout_btn.custom_minimum_size = Vector2(390, 40)
	auth_logout_btn.add_theme_font_size_override("font_size", 18)
	auth_logout_btn.pressed.connect(_on_logout)
	box.add_child(auth_logout_btn)
	auth_status = MatchHud.make_label("", 15, Color(1, 1, 1, 0.8))
	auth_status.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	auth_status.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	auth_status.custom_minimum_size = Vector2(390, 0)
	box.add_child(auth_status)
	var close := MatchHud.make_button("CLOSE", Color("4a4f63"), 390.0)
	close.custom_minimum_size = Vector2(390, 40)
	close.add_theme_font_size_override("font_size", 18)
	close.pressed.connect(func() -> void: auth_overlay.visible = false)
	box.add_child(close)


func _build_leaderboard_ui() -> void:
	lb_overlay = ColorRect.new()
	(lb_overlay as ColorRect).color = Color(0.02, 0.03, 0.06, 0.82)
	lb_overlay.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	lb_overlay.mouse_filter = Control.MOUSE_FILTER_STOP
	lb_overlay.visible = false
	add_child(lb_overlay)
	var center := CenterContainer.new()
	center.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	lb_overlay.add_child(center)
	var panel := PanelContainer.new()
	panel.custom_minimum_size = Vector2(560, 0)
	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 14)
	panel.add_child(margin)
	center.add_child(panel)
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 4)
	margin.add_child(box)
	var title := MatchHud.make_label("LEADERBOARD · TOP 20", 24, Color("ffd36b"))
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	box.add_child(title)
	lb_status = MatchHud.make_label("Loading...", 13, Color(1, 1, 1, 0.6))
	lb_status.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	box.add_child(lb_status)
	lb_list = VBoxContainer.new()
	lb_list.add_theme_constant_override("separation", 1)
	box.add_child(lb_list)
	var close := MatchHud.make_button("CLOSE", Color("4a4f63"), 500.0)
	close.custom_minimum_size = Vector2(500, 34)
	close.add_theme_font_size_override("font_size", 16)
	close.pressed.connect(func() -> void: lb_overlay.visible = false)
	box.add_child(close)


func _process(_delta: float) -> void:
	var now := Time.get_ticks_msec()
	if now >= _next_refresh_ms:
		_next_refresh_ms = now + REFRESH_MS
		_refresh_rooms()
	if _ticket != "" and now >= _next_poll_ms:
		_next_poll_ms = now + QUEUE_POLL_MS
		_poll_ticket()
	if _party_code != "" and not _party_matched and now >= _next_party_poll_ms:
		_next_party_poll_ms = now + PARTY_POLL_MS
		_poll_party()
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
	if _party_code != "":
		status.text = "You are in a party — the leader queues it, or leave it first"
		return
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
	directory.queue(_player_name(), _client_id(), _on_queued)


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


func _on_ticket(ok: bool, data: Dictionary, code: int) -> void:
	if not ok:
		_ticket = ""
		queue_btn.text = "QUICK MATCH"
		if code == 404:
			status.text = "Directory restarted — please queue again"
		else:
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
		_begin_join(str(room.get("host", "")), int(room.get("port", 0)), str(room.get("code", "")),
				int(data.get("team", -1)), str(data.get("join_ticket", "")))
		return
	_ticket = ""
	queue_btn.text = "QUICK MATCH"
	status.text = "Search expired — try again"


# ---------------------------------------------------------------- party

func _on_party_create() -> void:
	Sfx.play("click", -4.0)
	party_create_btn.disabled = true
	status.text = "Creating party..."
	directory.create_party(_player_name(), _client_id(), _on_party_created)


func _on_party_created(ok: bool, data: Dictionary, _code: int) -> void:
	party_create_btn.disabled = false
	if not ok:
		status.text = "Create party failed: " + str(data.get("error", "directory unreachable"))
		return
	_party_code = str(data.get("code", "")).to_lower()
	_party_leader = bool(data.get("leader", true))
	_party_state = "IDLE"
	_party_matched = false
	_apply_party_members(data)
	_next_party_poll_ms = Time.get_ticks_msec() + PARTY_POLL_MS
	_refresh_party_ui()
	status.text = "Party %s created — share the code" % _party_code.to_upper()


func _on_party_join() -> void:
	Sfx.play("click", -4.0)
	var code := party_code_input.text.strip_edges().to_lower()
	if code.length() != 4:
		status.text = "Party code is 4 characters"
		return
	party_join_btn.disabled = true
	status.text = "Joining party %s..." % code.to_upper()
	directory.join_party(code, _player_name(), _client_id(), _on_party_joined)


func _on_party_joined(ok: bool, data: Dictionary, _code: int) -> void:
	party_join_btn.disabled = false
	if not ok:
		var why := str(data.get("error", "join failed"))
		status.text = "Join party failed: " + ("party is full" if why == "party_full" else why)
		return
	_party_code = str(data.get("code", "")).to_lower()
	_party_leader = bool(data.get("leader", false))
	_party_state = "IDLE"
	_party_matched = false
	_apply_party_members(data)
	_next_party_poll_ms = Time.get_ticks_msec() + PARTY_POLL_MS
	_refresh_party_ui()
	status.text = "Joined party %s" % _party_code.to_upper()


func _poll_party() -> void:
	if _party_code == "":
		return
	directory.get_party(_party_code, _client_id(), _on_party_state)


func _on_party_state(ok: bool, data: Dictionary, code: int) -> void:
	if not ok:
		if code == 404:
			_reset_party()
			status.text = "Party ended"
		return
	_party_state = str(data.get("state", "IDLE"))
	_party_leader = bool(data.get("leader", false))
	_apply_party_members(data)
	_refresh_party_ui()
	if _party_state != "MATCHED" or _party_matched:
		return
	var room = data.get("room", null)
	if typeof(room) != TYPE_DICTIONARY:
		return
	var rd: Dictionary = room
	if str(rd.get("host", "")) == "" or int(rd.get("port", 0)) <= 0:
		return
	_party_matched = true
	var team := int(data.get("team", -1))
	var ticket := str(data.get("join_ticket", ""))
	var side := "DAWN" if team == 0 else ("DUSK" if team == 1 else "?")
	status.text = "Party match found! Joining room %s on team %s..." % [str(rd.get("code", "")), side]
	_begin_join(str(rd.get("host", "")), int(rd.get("port", 0)), str(rd.get("code", "")),
			team, ticket)


func _apply_party_members(data: Dictionary) -> void:
	_party_members = data.get("members", [])
	if data.has("leader"):
		_party_leader = bool(data["leader"])
	elif data.has("leader_id"):
		_party_leader = str(data["leader_id"]) == _client_id()


func _refresh_party_ui() -> void:
	if party_idle_box == null or party_active_box == null:
		return
	var active := _party_code != ""
	party_idle_box.visible = not active
	party_active_box.visible = active
	if not active:
		return
	party_code_label.text = "PARTY %s" % _party_code.to_upper()
	var lines: Array[String] = []
	for m in _party_members:
		var md: Dictionary = m
		var tags: Array[String] = []
		if str(md.get("id", "")) == _client_id():
			tags.append("YOU")
		if str(md.get("id", "")) == _leader_id():
			tags.append("LEADER")
		var suffix := ("  · " + " · ".join(tags)) if not tags.is_empty() else ""
		lines.append("%s%s" % [str(md.get("name", "?")), suffix])
	party_members_label.text = "\n".join(lines)
	party_leave_btn.visible = not _party_matched
	party_queue_btn.visible = _party_leader and not _party_matched
	party_queue_btn.text = "CANCEL QUEUE" if _party_state == "QUEUED" else "QUEUE AS PARTY"
	party_queue_btn.disabled = _party_matched


## The directory keeps members in join order and always promotes the earliest remaining
## member, so the first entry is the leader.
func _leader_id() -> String:
	if _party_members.is_empty():
		return ""
	return str((_party_members[0] as Dictionary).get("id", ""))


func _on_party_queue() -> void:
	Sfx.play("click", -4.0)
	if _party_state == "QUEUED":
		directory.cancel_party_queue(_party_code, _on_party_cancelled)
		status.text = "Leaving the party queue..."
		return
	directory.queue_party(_party_code, _client_id(), _on_party_queued)


func _on_party_queued(ok: bool, data: Dictionary, _code: int) -> void:
	if not ok:
		status.text = "Party queue failed: " + str(data.get("error", "party busy"))
		return
	_party_state = "QUEUED"
	_refresh_party_ui()
	status.text = "Party queued — waiting for a match..."


func _on_party_cancelled(ok: bool, _data: Dictionary, _code: int) -> void:
	if ok:
		_party_state = "IDLE"
		_refresh_party_ui()
		status.text = "Party queue cancelled"


func _on_party_leave() -> void:
	Sfx.play("click", -4.0)
	if _party_code == "":
		return
	directory.leave_party(_party_code, _client_id(), _on_party_left)


func _on_party_left(_ok: bool, _data: Dictionary, _code: int) -> void:
	_reset_party()
	status.text = "Left the party"


func _on_party_copy() -> void:
	if _party_code != "":
		DisplayServer.clipboard_set(_party_code.to_upper())
		status.text = "Party code copied"


func _reset_party() -> void:
	_party_code = ""
	_party_leader = false
	_party_state = ""
	_party_members = []
	_party_matched = false
	_refresh_party_ui()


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

func _begin_join(host: String, port: int, room_code: String, team := -1, ticket := "") -> void:
	if _joining:
		return
	if host == "" or port <= 0:
		status.text = "Directory returned an invalid room address"
		return
	# A normal room join leaves an idle party; a party match (ticket != "") keeps it.
	if ticket == "" and _party_code != "" and not _party_matched:
		directory.leave_party(_party_code, _client_id())
		_reset_party()
	client = NetClient.ensure(get_tree().root)
	client.auto_play = false
	client.room_code = room_code
	client.join_team = team
	client.join_ticket = ticket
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
		client.clear_join_ticket()
		client.disconnect_from()
	status.text = reason


# ---------------------------------------------------------------- account / leaderboard

func _open_auth() -> void:
	Sfx.play("click", -4.0)
	auth_overlay.visible = true
	lb_overlay.visible = false
	auth_status.text = ""
	var game := get_node_or_null("/root/Game")
	var logged := game != null and str(game.get("session")) != ""
	auth_logout_btn.visible = logged
	auth_login_btn.visible = not logged
	auth_register_btn.visible = not logged
	auth_user.editable = not logged
	auth_pass.editable = not logged
	if logged:
		auth_status.text = "Signed in as %s · tap LOGOUT to switch." % str(game.get("account_name"))
	auth_user.grab_focus()


func _on_auth_me_boot(ok: bool, data: Dictionary, code: int) -> void:
	if ok:
		_apply_account(data.get("account", {}))
		return
	if code == 401:
		_session_clear("Session expired — playing as Guest")
	elif str(data.get("error", "")) != "":
		status.text = "Directory offline — account check skipped"


func _on_auth_login() -> void:
	_auth_submit(false)


func _on_auth_register() -> void:
	_auth_submit(true)


func _auth_submit(register: bool) -> void:
	var user := auth_user.text.strip_edges().to_lower()
	var password := auth_pass.text
	if user.length() < 3 or user.length() > 16:
		auth_status.text = "Username must be 3-16 chars (a-z 0-9 _)"
		return
	if password.length() < 6:
		auth_status.text = "Password must be at least 6 characters"
		return
	auth_login_btn.disabled = true
	auth_register_btn.disabled = true
	auth_status.text = "Deriving key..." if not register else "Creating account..."
	var done := func(ok: bool, data: Dictionary, code: int) -> void:
		auth_login_btn.disabled = false
		auth_register_btn.disabled = false
		if ok:
			var acc: Dictionary = data.get("account", {})
			var game := get_node_or_null("/root/Game")
			if game != null:
				game.set_account_session(directory.auth_token, str(acc.get("name", user)))
			_apply_account(acc)
			auth_pass.text = ""
			auth_overlay.visible = false
			status.text = "Logged in as %s · %d MMR" % [str(acc.get("name", user)),
					int(acc.get("mmr", 1000))]
			return
		auth_status.text = _auth_error_text(code, data)
	if register:
		directory.auth_register(user, password, done)
	else:
		directory.auth_login(user, password, done)


func _auth_error_text(code: int, data: Dictionary) -> String:
	var why := str(data.get("error", ""))
	if code == 409 or why == "user_taken":
		return "That username is already taken."
	if code == 401:
		return "Wrong username or password."
	if code == 429 and why == "locked":
		return "Too many failures — locked for 60 seconds."
	if code == 429:
		return "Too many attempts — wait a moment."
	if code == 400 or why == "weak":
		return "Username or password was rejected."
	return "Login failed: " + (why if why != "" else "directory unreachable")


func _on_logout() -> void:
	var game := get_node_or_null("/root/Game")
	if game != null:
		game.clear_account_session()
	directory.set_session("")
	_refresh_account_label({})
	auth_overlay.visible = false
	status.text = "Logged out — playing as Guest"


func _session_clear(message: String) -> void:
	var game := get_node_or_null("/root/Game")
	if game != null:
		game.clear_account_session()
	directory.set_session("")
	_refresh_account_label({})
	status.text = message


func _apply_account(acc: Dictionary) -> void:
	_refresh_account_label(acc)


func _refresh_account_label(acc: Dictionary) -> void:
	if account_btn == null:
		return
	if acc.is_empty() or int(acc.get("mmr", 0)) <= 0:
		account_btn.text = "Guest"
		account_hint.text = "Guest: MMR not saved"
		account_btn.remove_theme_color_override("font_color")
		account_btn.add_theme_color_override("font_color", Color(1, 1, 1, 0.85))
		return
	account_btn.text = "%s · %d MMR" % [str(acc.get("name", "?")), int(acc.get("mmr", 1000))]
	account_hint.text = "%dW · %dL" % [int(acc.get("wins", 0)), int(acc.get("losses", 0))]
	account_btn.remove_theme_color_override("font_color")
	account_btn.add_theme_color_override("font_color", Color("7cc0ff"))


func _open_leaderboard() -> void:
	Sfx.play("click", -4.0)
	lb_overlay.visible = true
	auth_overlay.visible = false
	lb_status.text = "Loading..."
	for child in lb_list.get_children():
		child.queue_free()
	directory.leaderboard(20, _on_leaderboard)


func _on_leaderboard(ok: bool, data: Dictionary, _code: int) -> void:
	if not ok:
		lb_status.text = "Leaderboard unavailable: " + str(data.get("error", "offline"))
		return
	var players: Array = data.get("players", [])
	lb_status.text = "%d ranked players" % players.size() if not players.is_empty() else "No ranked players yet"
	for p in players:
		var row := HBoxContainer.new()
		row.add_theme_constant_override("separation", 12)
		var rank := MatchHud.make_label("%2d" % int(p.get("rank", 0)), 15, Color("ffd36b"))
		rank.custom_minimum_size = Vector2(40, 20)
		rank.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		row.add_child(rank)
		var nm := MatchHud.make_label(str(p.get("name", "?")), 15, Color(1, 1, 1, 0.9))
		nm.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		nm.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		row.add_child(nm)
		var mmr := MatchHud.make_label("%d MMR" % int(p.get("mmr", 0)), 15, Color("7cc0ff"))
		mmr.custom_minimum_size = Vector2(96, 20)
		mmr.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		row.add_child(mmr)
		var wl := MatchHud.make_label("%dW %dL" % [int(p.get("wins", 0)),
				int(p.get("losses", 0))], 13, Color(1, 1, 1, 0.55))
		wl.custom_minimum_size = Vector2(86, 20)
		wl.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		row.add_child(wl)
		lb_list.add_child(row)


# ---------------------------------------------------------------- direct IP

func _on_direct_ip() -> void:
	Sfx.play("click", -4.0)
	if client != null:
		client.room_code = ""
		client.clear_join_ticket()
	get_tree().change_scene_to_file("res://scenes/net_lobby.tscn")
