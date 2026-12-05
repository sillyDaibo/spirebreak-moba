extends SceneTree
## Room-browser account screenshots for docs/net/rooms-account.png (needs a display):
##   xvfb-run -a godot --path . --resolution 1136x640 -s tools/shots_accounts.gd -- \
##       out=docs/net/rooms-account.png directory=http://127.0.0.1:28899
##
## Spawns a throwaway directory with seeded accounts, captures the login panel, the logged-in
## header and the leaderboard, then composes them side by side.

const DIR_PORT := 28899
const SECRET := "screenshot"
const SESSION := "screenshot-session"

var opts := {"out": "docs/net/rooms-account.png",
		"directory": "http://127.0.0.1:28899"}
var frames := 0
var phase := 0
var shots: Array[Image] = []
var dir_pid := 0
var data_path := ""


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var kv := a.split("=", true, 1)
		if kv.size() == 2:
			opts[kv[0]] = kv[1]
	_seed()
	dir_pid = OS.create_process(OS.get_executable_path(), [
		"--headless", "--path", ProjectSettings.globalize_path("res://").trim_suffix("/"),
		"-s", "tools/directory.gd", "--", "port=%d" % DIR_PORT,
		"ports=28850-28855", "cap=1", "public_host=127.0.0.1",
		"secret=" + SECRET, "data=" + data_path, "report=30", "idle=600",
	])


func _seed() -> void:
	data_path = "/tmp/opencode/shots-accounts.json"
	DirAccess.remove_absolute(data_path)
	var names := ["veteran", "nova", "ember", "kestrel", "mira", "rook", "sable",
			"thorn", "vesper", "wren", "ash", "brine", "cinder", "dusk", "echo",
			"flint", "gale", "hollow", "ivory", "jade"]
	var accounts := {}
	var sessions := {}
	var now := int(Time.get_unix_time_from_system())
	for i in names.size():
		var id := "shotacct%02d" % i
		var mmr := 1234 - i * 17
		accounts[id] = {"id": id, "name": names[i], "mmr": mmr,
				"wins": 30 - i, "losses": 4 + i, "salt": "00".repeat(16),
				"k_hex": "00".repeat(32), "created_at": now,
				"history": []}
		sessions["shot-session-%02d" % i] = {"account_id": id, "exp": now + 3600}
	sessions[SESSION] = {"account_id": "shotacct00", "exp": now + 3600}
	var f := FileAccess.open(data_path, FileAccess.WRITE)
	f.store_string(JSON.stringify({"version": 1, "accounts": accounts,
			"sessions": sessions}))
	f.close()


func _process(_d: float) -> bool:
	frames += 1
	if frames == 100:
		var game := root.get_node_or_null("Game")
		if game != null:
			game.session = ""
			game.account_name = ""
		change_scene_to_file("res://scenes/room_browser.tscn")
		phase = 1
		return false
	if phase == 0:
		return false
	if phase == 1 and frames > 160:
		var scene = current_scene
		if scene == null:
			return false
		scene.auth_user.text = "veteran"
		scene.auth_pass.text = "hunter2"
		scene._open_auth()
		phase = 2
		frames = 0
		return false
	if phase == 2 and frames > 20:
		_capture()
		var scene2 = current_scene
		scene2._apply_account({"id": "shotacct00", "name": "veteran", "mmr": 1234,
				"wins": 30, "losses": 4})
		scene2.directory.set_session(SESSION)
		scene2.auth_overlay.visible = false
		phase = 3
		frames = 0
		return false
	if phase == 3 and frames > 20:
		_capture()
		current_scene._open_leaderboard()
		phase = 4
		frames = 0
		return false
	if phase == 4 and frames > 70:
		_capture()
		phase = 5
		frames = 0
		return false
	if phase == 5 and frames > 5:
		_compose()
		return true
	return false


func _capture() -> void:
	var img := root.get_texture().get_image()
	if img != null and not img.is_empty():
		shots.append(img)
	print("capture %d %s" % [shots.size(), str(img.get_size()) if img != null else "null"])


func _compose() -> void:
	if shots.is_empty():
		return
	var w := shots[0].get_width()
	var h := shots[0].get_height()
	var sheet := Image.create(w * shots.size(), h, false, shots[0].get_format())
	for i in shots.size():
		sheet.blit_rect(shots[i], Rect2i(0, 0, w, h), Vector2i(i * w, 0))
	var out := ProjectSettings.globalize_path("res://").trim_suffix("/") + "/" + str(opts["out"])
	sheet.save_png(out)
	print("saved %s %dx%d" % [out, sheet.get_width(), sheet.get_height()])
	if dir_pid > 0 and OS.is_process_running(dir_pid):
		OS.kill(dir_pid)
	quit(0)
