extends SceneTree
## Display client used for FX screenshot verification. It connects to a running server and
## walks its hero into the lane so projectiles and skill effects become visible.
##
##   xvfb-run -a godot --path . --resolution 1600x900 -s tools/fx_shot.gd -- \
##       host=127.0.0.1 port=27015 hero=kestrel
##
## Screenshots are taken externally (e.g. ImageMagick `import -window root`).

var opts := {
	"host": "127.0.0.1",
	"port": "27015",
	"hero": "kestrel",
	"lane": "0.32",
	"zoom": "0",
	"big": "1",
	"catch": "0",
	"catch_dir": "/tmp/fxcatch",
	"catch_max": "30",
}

var client: NetClient = null
var _move_t := 0.0
var _cast_t := 2.0
var _ready_logged := false
var _view_tuned := false
var _catch_n := 0
var _catch_cd := 0.0


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var s := a.trim_prefix("--")
		var kv := s.split("=", true, 1)
		if kv.size() >= 1 and opts.has(kv[0]):
			opts[kv[0]] = kv[1] if kv.size() == 2 else "1"
	call_deferred("_start")


func _start() -> void:
	client = NetClient.ensure(root)
	client.auto_play = true
	client.auto_hero = StringName(opts["hero"])
	client.connect_to(str(opts["host"]), int(opts["port"]))
	print("FXSHOT connecting %s:%s hero=%s" % [opts["host"], opts["port"], opts["hero"]])


func _process(delta: float) -> bool:
	if client == null or client.arena == null or not is_instance_valid(client.arena):
		return false
	var a := client.arena
	var p: Hero = a.player
	if p == null:
		return false
	if not _ready_logged:
		_ready_logged = true
		print("FXSHOT match arena=%s team=%d" % [a.name, p.team])
	if a.view != null and not _view_tuned:
		_view_tuned = true
		var zoom := float(opts["zoom"])
		if zoom > 0.0:
			a.view.distance = zoom
			a.view.pitch = 62.0
	# Screenshot-only: enlarge projectile visuals so bullets read clearly. The simulation
	# still runs unchanged; this only touches the local Node3D presentation.
	var big := float(opts["big"])
	if big > 1.0 and a.view != null:
		for fid in a.view.fx:
			var f = a.view.fx[fid]
			if f is FxVisuals.ProjVis:
				f.scale = Vector3.ONE * big
	# Screenshot-only auto capture: save a frame whenever a projectile is on screen.
	if opts["catch"] == "1" and a.view != null:
		_catch_cd = maxf(0.0, _catch_cd - delta)
		if _catch_cd <= 0.0 and _catch_n < int(opts["catch_max"]):
			var pr := _closest_screen_projectile(a, p)
			if pr != null:
				_catch_cd = 0.35
				_catch_n += 1
				var path := "%s/catch_%03d.png" % [opts["catch_dir"], _catch_n]
				DirAccess.make_dir_recursive_absolute(str(opts["catch_dir"]))
				print("FXSHOT CAPTURE %d dist=%.0f path=%s" % [_catch_n, p.position.distance_to(pr.position), path])
				_save_shot(path)
	_move_t += delta
	_cast_t += delta
	if _move_t >= 2.0:
		_move_t = 0.0
		var chase := _nearest_enemy(a, p, 4000.0)
		var target := a.lane_point(p.team, a.lane_len * float(opts["lane"]))
		if chase != null:
			target = chase.position
		if p.position.distance_to(target) > 120.0:
			p.command_move(target)
	if _cast_t >= 2.5:
		_cast_t = 0.0
		var enemy := _nearest_enemy(a, p)
		if enemy != null:
			p.command_attack(enemy)
			if p.position.distance_to(enemy.position) <= 700.0:
				p.cast(0, {"target": enemy})
				p.cast(1, {"point": enemy.position})
	return false


func _nearest_enemy(a: Arena, p: Hero, max_dist := 900.0) -> Unit:
	var best: Unit = null
	var bd := max_dist
	for u in a.units:
		if not u.alive or u.team == p.team or u.kind == Unit.Kind.STRUCTURE:
			continue
		var d := p.position.distance_to(u.position)
		if d < bd:
			bd = d
			best = u
	return best


## Closest Projectile that is both near the hero and inside the viewport, for the
## screenshot-only auto capture.
func _closest_screen_projectile(a: Arena, p: Hero) -> Projectile:
	var best: Projectile = null
	var bd := 700.0
	var sz := root.get_visible_rect().size
	for n in a.fx_nodes:
		if not (n is Projectile) or not is_instance_valid(n):
			continue
		var d := p.position.distance_to(n.position)
		# Mid-flight only: right next to the hero it hides behind the model.
		if d < 200.0 or d > bd:
			continue
		var sp := a.view.world_to_screen(n.position, 0.6)
		if sp.x < sz.x * 0.1 or sp.y < sz.y * 0.1 or sp.x > sz.x * 0.9 or sp.y > sz.y * 0.9:
			continue
		bd = d
		best = n
	return best


func _save_shot(path: String) -> void:
	await RenderingServer.frame_post_draw
	var img := root.get_texture().get_image()
	img.save_png(path)
