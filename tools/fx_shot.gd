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
}

var client: NetClient = null
var _move_t := 0.0
var _cast_t := 2.0
var _ready_logged := false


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
	_move_t += delta
	_cast_t += delta
	if _move_t >= 2.0:
		_move_t = 0.0
		var target := a.lane_point(p.team, a.lane_len * float(opts["lane"]))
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


func _nearest_enemy(a: Arena, p: Hero) -> Unit:
	var best: Unit = null
	var bd := 900.0
	for u in a.units:
		if not u.alive or u.team == p.team or u.kind == Unit.Kind.STRUCTURE:
			continue
		var d := p.position.distance_to(u.position)
		if d < bd:
			bd = d
			best = u
	return best
