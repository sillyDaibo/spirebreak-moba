extends SceneTree
## Headless inventory replication check: one in-process server + one auto-playing client.
## Buys three catalog items through the real BUY command, then checks that INVENTORY (0x16)
## rebuilt the client hero's item list and that the active (Blink) item still works.
##
##   godot --headless --path . -s tools/test_inventory.gd -- port=27150
##
## Exits 0 on success.

const DEFAULT_PORT := 27150

var opts := {
	"host": "127.0.0.1",
	"port": str(DEFAULT_PORT),
	"shot": "",
	"shop": "0",
}

var server: GameServer = null
var client: NetClient = null
var failures: Array[String] = []


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"
	call_deferred("_run")


func _run() -> void:
	var host := str(opts["host"])
	var port := int(opts["port"])
	print("TEST inventory server=%s:%d" % [host, port])

	server = GameServer.new()
	server.port = port
	server.server_name = "inventory-test"
	root.add_child(server)
	await _wait(0.25)
	if server.api == null:
		_fail("server failed to bind %d" % port)
		_finish()
		return

	client = NetClient.ensure(root)
	client.auto_play = true
	client.auto_hero = &"lumi"
	client.connect_to(host, port)
	if not await _wait_until(func() -> bool: return client.online, 8.0):
		_fail("client did not connect")
		_finish()
		return
	if not await _wait_until(func() -> bool: return _ready_for_match(), 12.0):
		_fail("match did not start")
		_finish()
		return

	var arena: Arena = server.room.arena
	var srv_hero: Hero = arena.heroes[0]
	srv_hero.gold = 5000
	var cat := arena.config.item_catalog
	var catalog := cat.all_items()
	var wanted := ["swift_boots", "iron_blade", "blink_charm"]
	var bought: Array[ItemData] = []
	for id in wanted:
		for it in catalog:
			if String(it.id) == id:
				bought.append(it)
				break
	if bought.size() != wanted.size():
		_fail("catalog missing test items")
		_finish()
		return
	for it in bought:
		if not client.send_buy_item(it):
			_fail("send_buy_item failed for %s" % String(it.id))
	if not await _wait_until(func() -> bool: return _inventory_matches(arena, srv_hero), 5.0):
		_fail("client inventory did not match server: client=%s server=%s" %
				[_ids(client.arena.player.items), _ids(srv_hero.items)])
		_finish()
		return

	var local: Hero = client.arena.player
	print("TEST client items=%s server items=%s" % [_ids(local.items), _ids(srv_hero.items)])
	var active := local.active_item()
	if active == null or active.active != "blink":
		_fail("client active_item() did not resolve Blink: %s" % str(active))
	else:
		print("TEST active item=%s" % String(active.id))
		var before := srv_hero.position
		local.use_item({"point": local.position + Vector2(400.0, 0.0)})
		if not await _wait_until(func() -> bool: return before.distance_to(srv_hero.position) > 100.0, 2.0):
			_fail("Blink ITEM command did not move the server hero (from %s to %s)" %
					[before, srv_hero.position])
		else:
			print("TEST blink moved server hero %.0f px" % before.distance_to(srv_hero.position))

	if str(opts["shot"]) != "":
		await _capture(str(opts["shot"]))

	# Let bot shopping produce a few more syncs so the bandwidth counters mean something.
	await _wait(6.0)
	print("TEST inventory events=%d bytes=%d" % [server.room.inventory_sent, server.room.inventory_bytes])
	_finish()


## Screenshot helper (only meaningful under a display). Opens the shop when shop=1.
func _capture(path: String) -> void:
	if opts["shop"] == "1" and client.arena.hud != null:
		var canvas = client.arena.hud.canvas
		if canvas != null and canvas.shop != null:
			canvas.shop.open()
	await _wait(0.5)
	await RenderingServer.frame_post_draw
	var img := root.get_texture().get_image()
	img.save_png(path)
	print("TEST screenshot %s" % path)


func _ready_for_match() -> bool:
	if server.room == null or server.room.arena == null:
		return false
	if client.arena == null or not is_instance_valid(client.arena):
		return false
	return client.arena.player != null


func _inventory_matches(arena: Arena, srv_hero: Hero) -> bool:
	if client.arena == null or client.arena.player == null:
		return false
	var want := _ids(srv_hero.items)
	var got := _ids(client.arena.player.items)
	return want == got and got.size() >= 3


func _ids(items: Array) -> Array:
	var out: Array = []
	for it in items:
		out.append(String(it.id) if it != null else "")
	return out


func _wait_until(cond: Callable, timeout: float) -> bool:
	var t := 0.0
	while t < timeout:
		if cond.call():
			return true
		await _wait(0.05)
		t += 0.05
	return bool(cond.call())


func _finish() -> void:
	if client != null:
		client.disconnect_from()
	if server != null:
		server.shutdown()
	await _wait(0.2)
	if failures.is_empty():
		print("PASS inventory replication")
		quit(0)
	else:
		for f in failures:
			printerr("FAIL " + f)
		quit(1)


func _wait(seconds: float) -> void:
	await create_timer(seconds).timeout


func _fail(text: String) -> void:
	failures.append(text)
	printerr("FAIL " + text)
