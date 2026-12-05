extends Control
## Net lobby: connect, see all ten slots, pick a hero, ready up, host starts.
## The actual protocol lives in scripts/net/client.gd; this screen is only wiring.

const HERO_RANDOM := 255

var client: NetClient = null
var status: Label
var room_label: Label
var address: LineEdit
var connect_btn: Button
var slot_labels: Array[Label] = []
var pick_label: Label
var ready_btn: Button
var start_btn: Button
var retry_btn: Button
var _selected_pick := -1
var _is_ready := false
var cfg: MatchConfig


func _ready() -> void:
	cfg = load("res://data/match_config.tres")
	_build_ui()
	# /root may still be busy adding this scene; bind the client after setup finishes.
	call_deferred("_bind_client")


func _bind_client() -> void:
	client = NetClient.ensure(get_tree().root)
	client.auto_play = false
	_wire_signals()
	_refresh()
	if client.online:
		_on_connected()
	elif client.connecting:
		status.text = "Connecting to %s:%d..." % [client.host, client.port]
	elif client.resume_fail_code != 0:
		status.text = "Reconnect failed (%s) — join a lobby when the match ends" % {
			1: "unknown session", 2: "session expired", 3: "timed out",
		}.get(client.resume_fail_code, "code %d" % client.resume_fail_code)
		connect_btn.disabled = false


func _wire_signals() -> void:
	client.connected.connect(_on_connected)
	client.disconnected.connect(_on_disconnected)
	client.lobby_updated.connect(_on_lobby)
	# logged runs before rejected so the friendly REJECT text is not overwritten.
	client.logged.connect(_on_logged)
	client.rejected.connect(_on_rejected)
	client.match_started.connect(_on_match_started)


func _exit_tree() -> void:
	if client == null or not is_instance_valid(client):
		return
	for sig in [
		["connected", _on_connected],
		["disconnected", _on_disconnected],
		["lobby_updated", _on_lobby],
		["rejected", _on_rejected],
		["logged", _on_logged],
		["match_started", _on_match_started],
	]:
		var s := str(sig[0])
		var c := sig[1] as Callable
		if client.is_connected(s, c):
			client.disconnect(s, c)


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
	col.add_theme_constant_override("separation", 10)
	margin.add_child(col)

	var title_row := HBoxContainer.new()
	title_row.add_theme_constant_override("separation", 16)
	col.add_child(title_row)
	var title := MatchHud.make_label("ONLINE LOBBY", 42, Color("ffd36b"))
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	title_row.add_child(title)
	# net: room code comes from DirectoryClient (display metadata only; protocol unchanged).
	room_label = MatchHud.make_label("", 22, Color("7cc0ff"))
	room_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	title_row.add_child(room_label)

	var conn := HBoxContainer.new()
	conn.add_theme_constant_override("separation", 10)
	address = LineEdit.new()
	address.custom_minimum_size = Vector2(320, 46)
	address.add_theme_font_size_override("font_size", 22)
	var game := get_node_or_null("/root/Game")
	var prefill := "127.0.0.1:27015"
	if game != null:
		var args: Dictionary = game.debug_args
		var cli: String = str(args.get("connect", args.get("--connect", "")))
		if cli != "":
			prefill = cli
	address.text = prefill
	conn.add_child(address)
	connect_btn = MatchHud.make_button("Connect", Color("2f7d9d"), 150.0)
	connect_btn.custom_minimum_size = Vector2(150, 46)
	connect_btn.pressed.connect(_on_connect)
	conn.add_child(connect_btn)
	status = MatchHud.make_label("Not connected", 18, Color(1, 1, 1, 0.75))
	status.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	status.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	conn.add_child(status)
	col.add_child(conn)

	var slots := HBoxContainer.new()
	slots.add_theme_constant_override("separation", 24)
	slots.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(slots)
	for team in 2:
		var box := VBoxContainer.new()
		box.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		box.add_theme_constant_override("separation", 4)
		var head := MatchHud.make_label("TEAM DAWN" if team == 0 else "TEAM DUSK", 22,
				Art.team_color(team))
		head.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		box.add_child(head)
		for i in 5:
			var lbl := MatchHud.make_label("", 18, Color(1, 1, 1, 0.85))
			lbl.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
			lbl.custom_minimum_size = Vector2(0, 30)
			box.add_child(lbl)
			slot_labels.append(lbl)
		slots.add_child(box)

	var pick_box := VBoxContainer.new()
	pick_box.add_theme_constant_override("separation", 6)
	col.add_child(pick_box)
	pick_label = MatchHud.make_label("Pick a hero", 20, Color(1, 1, 1, 0.85))
	pick_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	pick_box.add_child(pick_label)
	var grid := GridContainer.new()
	grid.columns = 4
	grid.add_theme_constant_override("h_separation", 8)
	grid.add_theme_constant_override("v_separation", 8)
	pick_box.add_child(grid)
	for i in cfg.roster.size():
		var d: HeroData = cfg.roster[i]
		if d == null:
			continue
		var b := MatchHud.make_button(d.display_name, Color("3d4a6b"), 170.0)
		b.custom_minimum_size = Vector2(170, 44)
		b.add_theme_font_size_override("font_size", 18)
		b.pressed.connect(_on_pick.bind(i))
		grid.add_child(b)
	var rnd := MatchHud.make_button("Random", Color("4a4f63"), 170.0)
	rnd.custom_minimum_size = Vector2(170, 44)
	rnd.add_theme_font_size_override("font_size", 18)
	rnd.pressed.connect(_on_pick.bind(HERO_RANDOM))
	grid.add_child(rnd)

	var actions := HBoxContainer.new()
	actions.add_theme_constant_override("separation", 12)
	col.add_child(actions)
	ready_btn = MatchHud.make_button("READY", Color("2f9d5a"), 220.0)
	ready_btn.pressed.connect(_on_ready)
	actions.add_child(ready_btn)
	start_btn = MatchHud.make_button("START MATCH", Color("d0762f"), 260.0)
	start_btn.pressed.connect(_on_start)
	actions.add_child(start_btn)
	# net: shown after REJECT 4 (post-match window) instead of dying / silently hanging.
	retry_btn = MatchHud.make_button("RETRY", Color("2f7d9d"), 150.0)
	retry_btn.pressed.connect(_on_retry)
	retry_btn.visible = false
	actions.add_child(retry_btn)
	var back := MatchHud.make_button("Back", Color("4a4f63"), 150.0)
	back.pressed.connect(func() -> void:
		if client != null:
			client.disconnect_from()
		get_tree().change_scene_to_file("res://scenes/title.tscn"))
	actions.add_child(back)


func _on_connect() -> void:
	if client == null:
		return
	var target := address.text.strip_edges()
	var parts := target.split(":", true, 1)
	var host := parts[0] if parts.size() > 0 and parts[0] != "" else NetClient.DEFAULT_HOST
	var port := int(parts[1]) if parts.size() > 1 and parts[1].is_valid_int() else NetClient.DEFAULT_PORT
	client.connect_to(host, port)
	status.text = "Connecting to %s:%d..." % [host, port]


func _on_connected() -> void:
	status.text = "Connected. Joining..."
	client.send_hello("player")
	connect_btn.disabled = true
	retry_btn.visible = false


func _on_disconnected() -> void:
	if retry_btn.visible:
		status.text = "Connection closed — tap Retry when the match ends"
	else:
		status.text = "Disconnected"
	connect_btn.disabled = false
	_is_ready = false
	_refresh()


func _on_lobby(_lobby: Dictionary) -> void:
	var me := client.player_at(client.slot)
	if not me.is_empty():
		_selected_pick = int(me["pick"])
		_is_ready = bool(me["ready"])
	_refresh()


func _on_rejected(code: int) -> void:
	var why := {
		1: "Room is full",
		2: "Version mismatch",
		3: "Only the host can start",
		4: "Match in progress — please wait",
		5: "Match ticket rejected",
	}
	status.text = "Rejected: " + str(why.get(code, "code %d" % code))
	connect_btn.disabled = false
	# The server drops rejected peers after a short flush delay; let the player retry.
	retry_btn.visible = true


func _on_retry() -> void:
	if client == null:
		return
	retry_btn.visible = false
	var target := address.text.strip_edges()
	var parts := target.split(":", true, 1)
	var host := parts[0] if parts.size() > 0 and parts[0] != "" else NetClient.DEFAULT_HOST
	var port := int(parts[1]) if parts.size() > 1 and parts[1].is_valid_int() else NetClient.DEFAULT_PORT
	status.text = "Retrying %s:%d..." % [host, port]
	client.connect_to(host, port)


func _on_logged(text: String) -> void:
	if text.begins_with("net: "):
		text = text.substr(5)
	status.text = text


func _on_match_started(_data: Dictionary) -> void:
	status.text = "Match starting..."


func _on_pick(index: int) -> void:
	if client == null:
		return
	client.send_pick(index)
	if index != HERO_RANDOM:
		_selected_pick = index
	_refresh()


func _on_ready() -> void:
	if client == null:
		return
	_is_ready = not _is_ready
	client.send_ready(_is_ready)
	_refresh()


func _on_start() -> void:
	if client != null:
		client.send_start()


func _refresh() -> void:
	if client == null:
		return
	if room_label != null:
		room_label.text = ("ROOM " + client.room_code.to_upper()) if client.room_code != "" else ""
	var by_slot: Dictionary = client.lobby.get("by_slot", {})
	for i in slot_labels.size():
		var lbl := slot_labels[i]
		var e: Dictionary = by_slot.get(i, {})
		if e.is_empty():
			lbl.text = "slot %d   — empty —" % i
			lbl.add_theme_color_override("font_color", Color(1, 1, 1, 0.35))
			continue
		var hero_name := "random"
		var pick := int(e.get("pick", 255))
		if pick >= 0 and pick < cfg.roster.size() and cfg.roster[pick] != null:
			hero_name = cfg.roster[pick].display_name
		var tags: Array[String] = []
		if i == client.slot:
			tags.append("YOU")
		if bool(e.get("bot", false)):
			tags.append("BOT")
		if i == 0:
			tags.append("HOST")
		if bool(e.get("ready", false)):
			tags.append("READY")
		lbl.text = "slot %d   %-10s  %-8s  %s" % [i, str(e.get("name", "")), hero_name,
				" · ".join(tags)]
		lbl.add_theme_color_override("font_color", Art.team_color(int(e.get("team", i / 5))) if i == client.slot else Color(1, 1, 1, 0.85))

	if _selected_pick >= 0 and _selected_pick < cfg.roster.size() and cfg.roster[_selected_pick] != null:
		pick_label.text = "Your pick: " + cfg.roster[_selected_pick].display_name
	else:
		pick_label.text = "Your pick: random" if _selected_pick == HERO_RANDOM else "Pick a hero"
	ready_btn.text = "CANCEL READY" if _is_ready else "READY"
	start_btn.visible = client.is_host
	start_btn.disabled = client.lobby.is_empty()


func _process(_delta: float) -> void:
	if client != null and client.connecting:
		status.text = "Connecting to %s:%d..." % [client.host, client.port]
