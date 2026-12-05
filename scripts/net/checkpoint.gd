class_name NetCheckpoint
extends RefCounted
## Match-state checkpoint: serializes the authoritative Arena (units, heroes, buildings,
## jungle camps) and the room's slot/token bookkeeping to JSON, and applies it back to a
## freshly built Arena so a killed room process can resume the same match.
##
## The map, lane, lineup and map structures are rebuilt by Arena._ready(); apply() only
## overwrites their dynamic state and recreates creeps / neutrals / projectiles.
##
## Known losses (documented in docs/net/ROOMS.md):
##   - AreaFx (volley / snare / bloom / wall / chorus) is presentation + short buffs only.
##   - Hero.timers hold Callables (Twin Fang / Hundred Petals sub-hits) and cannot be
##     serialized; pending sub-hits are dropped.
##   - Projectile.on_hit / Hero.dash opts callables are closed over and dropped: a restored
##     projectile still flies and deals its flat damage, a restored dash still moves.
##   - Area-of-effect damage that would have landed during the 0-2 s checkpoint gap.

const VERSION := 1

## Fields copied verbatim from the Arena (state) plus units/projectiles.
const ARENA_FIELDS: Array[String] = [
	"time", "net_tick", "net_id_next", "kills", "destroyed", "wave_t", "wave_count",
	"over", "winner", "end_reason", "sudden_death", "fronts", "front_t", "backdoor_t",
	"shrine_cd", "camps", "jungle_kills", "jungle_gold", "fountain_cd", "fountain_hits",
	"fountain_kills", "tower_hero_kills", "tower_ramp_hits", "gold_acc",
	"structure_progress", "dbg",
]
## Deliberately rebuilt / presentation-only / local-input Arena properties.
const ARENA_SKIP: Array[String] = [
	"config", "camera_pitch", "camera_distance", "camera_fov", "sim_substeps", "lineup",
	"cam_focus", "view", "overlay", "map", "units_root", "ground_root", "air_root", "fx",
	"hud", "headless", "mode", "by_net_id", "_local_player_net_id", "predicted_pos",
	"_pred_server_pos", "_pred_speed", "_pred_last_snap_t", "_snapshots", "_miss",
	"_pending_free", "_cmd_queue", "_cmd_seen", "_map_structure_count", "_hero_net_order",
	"_hud_ready", "units", "heroes", "structures", "neutrals", "fx_nodes", "walls",
	"player", "lane_pts", "lane_cum", "lane_len", "creep_path", "shrine_pos", "joy_vector",
	"look_override", "cast_counts", "buy_counts",
]

const UNIT_FIELDS: Array[String] = [
	"team", "kind", "net_id", "display_name", "max_hp", "hp", "armor", "radius", "alive",
	"invulnerable", "damage_taken_mult", "bounty_gold", "bounty_xp", "stun_t", "root_t",
	"slow_t", "slow_amt", "taunt_t", "mark_t", "mark_amp", "shield", "shield_t",
	"untargetable_t", "stealth_t", "hit_flash", "age", "recent_attackers", "taunt_src",
]
const UNIT_SKIP: Array[String] = ["arena"]

const HERO_FIELDS: Array[String] = [
	"data", "is_player", "autopilot", "level", "xp", "gold", "mana", "max_mana",
	"hp_regen", "mana_regen", "attack_damage", "attack_range", "attack_interval",
	"move_speed", "ranks", "cds", "skill_points", "attack_cd", "heal_cd", "kills", "deaths",
	"assists", "last_hits", "streak", "last_streak", "respawn_t", "input_move",
	"attack_target", "attack_command", "attack_held", "has_move_point", "move_point",
	"facing", "empowered", "recall_t", "haste_t", "haste_amt", "frenzy_t", "frenzy_as",
	"lifesteal", "dash", "anim_t", "last_hurt_time", "fountain", "items", "item_cd",
	"cdr", "item_lifesteal", "item_spell_vamp", "basic_hit", "distance_moved",
]
const HERO_SKIP: Array[String] = ["brain", "timers", "aim_preview", "font"]

const STRUCTURE_FIELDS: Array[String] = [
	"team_id", "tier", "target", "attack_cd", "ramp_stacks", "aggro_hero", "aggro_t",
	"attack_range", "pulse_t",
]
const STRUCTURE_SKIP: Array[String] = ["stats"]

const CREEP_FIELDS: Array[String] = [
	"wp", "offset", "target", "forced_t", "attack_cd", "retarget_t", "damage",
	"attack_range", "attack_interval", "move_speed", "aggro_range", "is_siege", "is_ranged",
	"lunge_t", "blocked_t",
]
const CREEP_SKIP: Array[String] = ["stats", "lane"]

const NEUTRAL_FIELDS: Array[String] = [
	"home", "target", "attack_cd", "returning", "leash", "camp_index",
]
const NEUTRAL_SKIP: Array[String] = ["stats"]

const PROJECTILE_FIELDS: Array[String] = [
	"source", "team", "target", "homing", "dir", "speed", "damage", "max_dist",
	"traveled", "width", "pierce", "hits", "style", "done",
]
const PROJECTILE_SKIP: Array[String] = ["arena", "on_hit", "fx_only", "trail"]


# ---------------- file helpers ----------------

static func room_path(dir: String, room_id: String) -> String:
	if dir.strip_edges() == "":
		return ""
	var rid := room_id.strip_edges()
	if rid == "":
		rid = "default"
	rid = rid.replace("/", "_").replace("\\", "_")
	return dir.path_join(rid + ".json")


static func load_file(path: String) -> Dictionary:
	if path == "" or not FileAccess.file_exists(path):
		return {}
	var text := FileAccess.get_file_as_string(path)
	if text.strip_edges() == "":
		return {}
	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return {}
	return parsed


## Atomic write: temp file in the same directory, then rename over the target.
static func save_file(path: String, data: Dictionary) -> bool:
	if path == "":
		return false
	var dir := path.get_base_dir()
	if dir != "" and not DirAccess.dir_exists_absolute(dir):
		if DirAccess.make_dir_recursive_absolute(dir) != OK:
			return false
	var tmp := path + ".tmp"
	var f := FileAccess.open(tmp, FileAccess.WRITE)
	if f == null:
		return false
	f.store_string(JSON.stringify(data))
	f.flush()
	f.close()
	# POSIX rename replaces the target atomically; the remove is only a Windows fallback.
	var err := DirAccess.rename_absolute(tmp, path)
	if err != OK:
		if FileAccess.file_exists(path):
			DirAccess.remove_absolute(path)
		err = DirAccess.rename_absolute(tmp, path)
	if err != OK:
		DirAccess.remove_absolute(tmp)
		return false
	return true


static func remove_file(path: String) -> void:
	if path != "" and FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)


# ---------------- capture ----------------

static func capture_room(server: GameServer) -> Dictionary:
	if server == null or server.room == null or server.room.arena == null:
		return {}
	if server.state != GameServer.State.PLAYING:
		return {}
	var room := server.room
	var slots: Array = []
	for i in GameServer.MAX_SLOTS:
		var s: Dictionary = server.slots[i]
		slots.append({
			"name": str(s["name"]),
			"team": 0 if i < GameServer.TEAM_SIZE else 1,
			"pick": int(s["pick"]),
			"ready": bool(s["ready"]),
			"token": int(s["token"]),
			"key": str(s["key"]),
			"human": int(s["peer"]) != 0,
		})
	var tokens := {}
	for t in server.tokens.keys():
		tokens[str(int(t))] = int(server.tokens[t])
	var dawn_ids: Array = []
	var dusk_ids: Array = []
	var dawn_idx: Array = []
	var dusk_idx: Array = []
	for d in room.dawn_lineup:
		dawn_ids.append(String((d as HeroData).id))
		dawn_idx.append(_roster_index(server, d))
	for d in room.dusk_lineup:
		dusk_ids.append(String((d as HeroData).id))
		dusk_idx.append(_roster_index(server, d))
	return {
		"version": VERSION,
		"room_id": server.room_id,
		"state": "PLAYING",
		"saved_at": int(Time.get_unix_time_from_system()),
		"arena": capture_arena(room.arena),
		"server": {
			"slots": slots,
			"tokens": tokens,
			"matches_played": server.matches_played,
			"match_elapsed_ms": Time.get_ticks_msec() - server._match_start_ms,
			"sim_substeps": server.sim_substeps,
			"dawn_ids": dawn_ids,
			"dusk_ids": dusk_ids,
			"dawn_index": dawn_idx,
			"dusk_index": dusk_idx,
		},
	}


static func capture_arena(a: Arena) -> Dictionary:
	var d := {}
	for f in ARENA_FIELDS:
		d[f] = _plain(a.get(f))
	var records: Array = []
	for u in a.units:
		if u == null or not is_instance_valid(u) or u.net_id <= 0:
			continue
		records.append(capture_unit(a, u))
	d["units"] = records
	var projectiles: Array = []
	for n in a.fx_nodes:
		if n is Projectile and is_instance_valid(n) and not (n as Projectile).done:
			projectiles.append(_capture_projectile(n as Projectile))
	d["projectiles"] = projectiles
	d["player"] = a.player.net_id if a.player != null and is_instance_valid(a.player) else 0
	return d


static func capture_unit(a: Arena, u: Unit) -> Dictionary:
	var d := {}
	for f in UNIT_FIELDS:
		if f == "recent_attackers" or f == "taunt_src":
			continue
		d[f] = _plain(u.get(f))
	var attackers := {}
	for k in u.recent_attackers.keys():
		if k != null and is_instance_valid(k) and k is Hero:
			attackers[str((k as Hero).net_id)] = float(u.recent_attackers[k])
	d["recent_attackers"] = attackers
	d["taunt_src"] = _ref_id(u.taunt_src)
	d["position"] = _v2(u.position)
	if u is Hero:
		d["hero"] = _capture_hero(a, u as Hero)
	elif u is Structure:
		d["structure"] = _capture_structure(u as Structure)
	elif u is NeutralMob:
		d["neutral"] = _capture_neutral(u as NeutralMob)
	elif u is Creep:
		d["creep"] = _capture_creep(u as Creep)
	return d


static func _capture_hero(a: Arena, h: Hero) -> Dictionary:
	var d := {
		"hero_index": a.heroes.find(h),
		"data_id": String(h.data.id) if h.data != null else "",
	}
	for f in HERO_FIELDS:
		if f == "data" or f == "items" or f == "dash" or f == "attack_target":
			continue
		d[f] = _plain(h.get(f))
	var ids: Array = []
	for it in h.items:
		if it != null:
			ids.append(String(it.id))
	d["items"] = ids
	d["attack_target"] = _ref_id(h.attack_target)
	d["dash"] = _capture_dash(h)
	return d


static func _capture_dash(h: Hero) -> Dictionary:
	if h.dash.is_empty():
		return {}
	var hits: Array = []
	for u in (h.dash.get("hits", {}) as Dictionary).keys():
		if u != null and is_instance_valid(u) and u is Unit:
			hits.append(int((u as Unit).net_id))
	return {
		"dir": _v2(h.dash.get("dir", Vector2.RIGHT)),
		"left": float(h.dash.get("left", 0.0)),
		"total": float(h.dash.get("total", 0.0)),
		"speed": float(h.dash.get("speed", 0.0)),
		"hits": hits,
	}


static func _capture_structure(s: Structure) -> Dictionary:
	var d := {}
	for f in STRUCTURE_FIELDS:
		if f == "target" or f == "aggro_hero":
			continue
		d[f] = _plain(s.get(f))
	d["target"] = _ref_id(s.target)
	d["aggro_hero"] = _ref_id(s.aggro_hero)
	return d


static func _capture_creep(c: Creep) -> Dictionary:
	var d := {}
	for f in CREEP_FIELDS:
		if f == "target":
			continue
		d[f] = _plain(c.get(f))
	d["target"] = _ref_id(c.target)
	return d


static func _capture_neutral(m: NeutralMob) -> Dictionary:
	var d := {}
	for f in NEUTRAL_FIELDS:
		if f == "target":
			continue
		d[f] = _plain(m.get(f))
	d["target"] = _ref_id(m.target)
	return d


static func _capture_projectile(p: Projectile) -> Dictionary:
	var hits: Array = []
	for u in p.hits.keys():
		if u != null and is_instance_valid(u) and u is Unit:
			hits.append(int((u as Unit).net_id))
	return {
		"source": _ref_id(p.source),
		"team": p.team,
		"target": _ref_id(p.target),
		"position": _v2(p.position),
		"homing": p.homing,
		"dir": _v2(p.dir),
		"speed": p.speed,
		"damage": p.damage,
		"max_dist": p.max_dist,
		"traveled": p.traveled,
		"width": p.width,
		"pierce": p.pierce,
		"hits": hits,
		"style": p.style,
		"done": p.done,
	}


# ---------------- apply: room ----------------

static func apply_room(server: GameServer, data: Dictionary) -> bool:
	if server == null:
		return false
	if int(data.get("version", 0)) != VERSION:
		return false
	if str(data.get("state", "")) != "PLAYING":
		return false
	var saved_room := str(data.get("room_id", ""))
	if server.room_id != "" and saved_room != "" and saved_room != server.room_id:
		return false
	var sd = data.get("server", {})
	var ad = data.get("arena", {})
	if typeof(sd) != TYPE_DICTIONARY or typeof(ad) != TYPE_DICTIONARY:
		return false
	var dawn := _resolve_lineup(server, sd, "dawn")
	var dusk := _resolve_lineup(server, sd, "dusk")
	if dawn.size() != GameServer.TEAM_SIZE or dusk.size() != GameServer.TEAM_SIZE:
		return false

	# A fresh process has no peers, but reset every transport map so a second apply in the
	# same process (tests) starts clean.
	server.peers.clear()
	server._resume_peers.clear()
	server._resume_wait_at.clear()
	server._kick_at.clear()
	server._pending_welcome.clear()
	server._welcomed.clear()
	server._join_team.clear()
	server._join_key.clear()
	server._join_deadline.clear()
	server._hello_seen.clear()
	server.tokens.clear()
	server.expired_tokens.clear()
	var now := Time.get_ticks_msec()
	var saved_slots: Array = sd.get("slots", [])
	for i in GameServer.MAX_SLOTS:
		var rec: Dictionary = saved_slots[i] if i < saved_slots.size() and typeof(saved_slots[i]) == TYPE_DICTIONARY else {}
		var token := int(rec.get("token", 0))
		server.slots[i] = {
			"peer": 0,
			"name": str(rec.get("name", "")),
			"pick": int(rec.get("pick", 255)),
			"ready": bool(rec.get("ready", false)),
			"token": token,
			"disconnected_at": now if token != 0 else 0,
			"key": str(rec.get("key", "")),
		}
		if token != 0:
			server.tokens[token] = i
	server.state = GameServer.State.PLAYING
	server.matches_played = int(sd.get("matches_played", server.matches_played))
	server._match_start_ms = now - maxi(0, int(sd.get("match_elapsed_ms", 0)))
	server._first_human_ms = 0

	var room := NetRoom.new()
	room.name = "Room"
	room.server = server
	room.config = server.config
	room.sim_substeps = maxi(1, int(sd.get("sim_substeps", server.sim_substeps)))
	room.dawn_lineup = dawn
	room.dusk_lineup = dusk
	room.checkpoint_dir = server.checkpoint_dir
	room.checkpoint_interval = server.checkpoint_interval
	room.finished.connect(server._on_room_finished)
	server.room = room
	server.add_child(room)
	if not room.restore_from_data(ad):
		server.room = null
		room.queue_free()
		server.state = GameServer.State.LOBBY
		return false
	room.release_all_humans()
	server.match_started.emit()
	return true


static func _resolve_lineup(server: GameServer, sd: Dictionary, key: String) -> Array:
	var ids: Array = sd.get(key + "_ids", [])
	var idxs: Array = sd.get(key + "_index", [])
	var out: Array = []
	for i in GameServer.TEAM_SIZE:
		var d: HeroData = null
		if i < ids.size():
			for cand in server.roster:
				var hd := cand as HeroData
				if hd != null and String(hd.id) == str(ids[i]):
					d = hd
					break
		if d == null and i < idxs.size():
			var j := int(idxs[i])
			if j >= 0 and j < server.roster.size():
				d = server.roster[j] as HeroData
		if d == null:
			return []
		out.append(d)
	return out


# ---------------- apply: arena ----------------

static func apply_arena(a: Arena, data: Dictionary) -> bool:
	if a == null or data.is_empty() or not data.has("units"):
		return false
	var records: Array = data["units"]
	if not _validate_units(a, records):
		return false
	_clear_dynamic(a)
	a.by_net_id.clear()
	var restored: Array = []
	for rec in records:
		if typeof(rec) != TYPE_DICTIONARY:
			return false
		var kind := int(rec.get("kind", -1))
		var u: Unit = null
		match kind:
			Unit.Kind.STRUCTURE:
				u = _find_structure(a, rec)
				if u == null:
					return false
				_apply_structure(u as Structure, rec)
				_apply_unit(u, rec)
			Unit.Kind.HERO:
				var idx := int((rec.get("hero", {}) as Dictionary).get("hero_index", -1))
				if idx < 0 or idx >= a.heroes.size():
					return false
				u = a.heroes[idx]
				if not _apply_hero(a, u as Hero, rec):
					return false
				_apply_unit(u, rec)
			Unit.Kind.CREEP:
				u = _make_creep(a, rec)
				if u == null:
					return false
				_apply_creep(u as Creep, rec)
				_apply_unit(u, rec)
			Unit.Kind.NEUTRAL:
				u = _make_neutral(a, rec)
				if u == null:
					return false
				_apply_neutral(u as NeutralMob, rec)
				_apply_unit(u, rec)
			_:
				return false
		u.arena = a
		u.net_id = int(rec.get("net_id", u.net_id))
		if u.net_id <= 0:
			return false
		if a.by_net_id.has(u.net_id):
			return false
		a.by_net_id[u.net_id] = u
		restored.append([u, rec])

	_rebuild_arrays(a, restored)
	for pair in restored:
		_apply_refs(a, pair[0], pair[1])

	var projectiles: Array = data.get("projectiles", [])
	for prec in projectiles:
		if typeof(prec) == TYPE_DICTIONARY:
			_restore_projectile(a, prec)

	a.player = null
	var pu = a.by_net_id.get(int(data.get("player", 0)))
	if pu is Hero:
		a.player = pu
	if a.player == null:
		for h in a.heroes:
			if h.is_player:
				a.player = h
				break

	for f in ARENA_FIELDS:
		if data.has(f):
			_apply_arena_field(a, f, data[f])
	a.over = bool(data.get("over", false))
	return true


static func _validate_units(a: Arena, records: Array) -> bool:
	var heroes := 0
	var structures := 0
	var hero_idx := {}
	var struct_keys := {}
	var ids := {}
	for rec in records:
		if typeof(rec) != TYPE_DICTIONARY:
			return false
		var nid := int(rec.get("net_id", 0))
		if nid <= 0 or ids.has(nid):
			return false
		ids[nid] = true
		match int(rec.get("kind", -1)):
			Unit.Kind.HERO:
				heroes += 1
				var idx := int((rec.get("hero", {}) as Dictionary).get("hero_index", -1))
				if idx < 0 or idx >= a.heroes.size() or hero_idx.has(idx):
					return false
				hero_idx[idx] = true
			Unit.Kind.STRUCTURE:
				structures += 1
				var sr: Dictionary = rec.get("structure", {})
				var key := "%d:%d" % [int(rec.get("team", 0)), int(sr.get("tier", 0))]
				if struct_keys.has(key):
					return false
				struct_keys[key] = true
			Unit.Kind.CREEP, Unit.Kind.NEUTRAL:
				pass
			_:
				return false
	if heroes != a.heroes.size() or structures != a.structures.size():
		return false
	return true


static func _clear_dynamic(a: Arena) -> void:
	for u in a.units.duplicate():
		if u is Creep:
			a.units.erase(u)
			u.queue_free()
		elif u is NeutralMob:
			a.units.erase(u)
			a.neutrals.erase(u)
			u.queue_free()
	a.neutrals.clear()
	for f in a.fx_nodes.duplicate():
		if is_instance_valid(f):
			f.queue_free()
	a.fx_nodes.clear()
	a.walls.clear()


static func _rebuild_arrays(a: Arena, restored: Array) -> void:
	a.units.clear()
	a.neutrals.clear()
	for s in a.structures:
		a.units.append(s)
	for h in a.heroes:
		a.units.append(h)
	for pair in restored:
		var u: Unit = pair[0]
		if u is Creep:
			a.units.append(u)
		elif u is NeutralMob:
			a.units.append(u)
			a.neutrals.append(u)


static func _find_structure(a: Arena, rec: Dictionary) -> Structure:
	var team := int(rec.get("team", 0))
	var sr: Dictionary = rec.get("structure", {})
	var tier := int(sr.get("tier", 0))
	for s in a.structures:
		if s.team == team and s.tier == tier:
			return s
	return null


static func _make_creep(a: Arena, rec: Dictionary) -> Creep:
	var siege := bool(rec.get("is_siege", false))
	var ranged := bool(rec.get("is_ranged", false))
	var stats: UnitStats = a.config.creep_melee
	if siege:
		stats = a.config.creep_siege
	elif ranged:
		stats = a.config.creep_ranged
	if stats == null:
		return null
	var c := Creep.new()
	c.setup(stats, int(rec.get("team", 0)), a, a.creep_path[int(rec.get("team", 0))], 1.0, siege)
	c.name = "NetCreep_%d" % int(rec.get("net_id", 0))
	a.units_root.add_child(c)
	return c


static func _make_neutral(a: Arena, rec: Dictionary) -> NeutralMob:
	var camp := int(rec.get("camp_index", -1))
	var big := false
	if camp >= 0 and camp < a.camps.size():
		big = bool(a.camps[camp].get("big", false))
	var stats: UnitStats = a.config.camp_monster_big if (big and a.config.camp_monster_big != null) else a.config.camp_monster
	if stats == null:
		return null
	var m := NeutralMob.new()
	m.setup(stats, a, _to_v2(rec.get("home", [0.0, 0.0])))
	m.name = "NetNeutral_%d" % int(rec.get("net_id", 0))
	a.units_root.add_child(m)
	return m


static func _apply_arena_field(a: Arena, field: String, value: Variant) -> void:
	if field == "camps":
		var out: Array = []
		for e in (value as Array):
			var c := _copy_value(e) as Dictionary
			c["pos"] = _to_v2(c.get("pos", [0.0, 0.0]))
			out.append(c)
		a.camps = out
		return
	a.set(field, _copy_value(value))


static func _apply_unit(u: Unit, rec: Dictionary) -> void:
	u.team = int(rec.get("team", u.team))
	u.display_name = str(rec.get("display_name", u.display_name))
	u.max_hp = float(rec.get("max_hp", u.max_hp))
	u.hp = float(rec.get("hp", u.hp))
	u.armor = float(rec.get("armor", u.armor))
	u.radius = float(rec.get("radius", u.radius))
	u.alive = bool(rec.get("alive", u.alive))
	u.invulnerable = bool(rec.get("invulnerable", u.invulnerable))
	u.damage_taken_mult = float(rec.get("damage_taken_mult", 1.0))
	u.bounty_gold = int(rec.get("bounty_gold", u.bounty_gold))
	u.bounty_xp = int(rec.get("bounty_xp", u.bounty_xp))
	u.stun_t = float(rec.get("stun_t", 0.0))
	u.root_t = float(rec.get("root_t", 0.0))
	u.slow_t = float(rec.get("slow_t", 0.0))
	u.slow_amt = float(rec.get("slow_amt", 0.0))
	u.taunt_t = float(rec.get("taunt_t", 0.0))
	u.mark_t = float(rec.get("mark_t", 0.0))
	u.mark_amp = float(rec.get("mark_amp", 0.0))
	u.shield = float(rec.get("shield", 0.0))
	u.shield_t = float(rec.get("shield_t", 0.0))
	u.untargetable_t = float(rec.get("untargetable_t", 0.0))
	u.stealth_t = float(rec.get("stealth_t", 0.0))
	u.hit_flash = float(rec.get("hit_flash", 0.0))
	u.age = float(rec.get("age", 0.0))
	u.position = _to_v2(rec.get("position", [0.0, 0.0]))


static func _apply_hero(a: Arena, h: Hero, rec: Dictionary) -> bool:
	var hr = rec.get("hero", {})
	if typeof(hr) != TYPE_DICTIONARY:
		return false
	if h.data == null or String(h.data.id) != str(hr.get("data_id", "")):
		return false
	h.items.clear()
	var catalog: Array = []
	if a.config.item_catalog != null:
		catalog = a.config.item_catalog.all_items()
	for id in (hr.get("items", []) as Array):
		var found: ItemData = null
		for it in catalog:
			if it != null and String(it.id) == str(id):
				found = it
				break
		if found == null:
			return false
		h.items.append(found)
	h.level = int(hr.get("level", 1))
	h._recalc_stats()
	h.xp = float(hr.get("xp", 0.0))
	h.gold = int(hr.get("gold", 0))
	h.mana = float(hr.get("mana", 0.0))
	h.max_mana = float(hr.get("max_mana", h.max_mana))
	h.hp_regen = float(hr.get("hp_regen", h.hp_regen))
	h.mana_regen = float(hr.get("mana_regen", h.mana_regen))
	h.attack_damage = float(hr.get("attack_damage", h.attack_damage))
	h.attack_range = float(hr.get("attack_range", h.attack_range))
	h.attack_interval = float(hr.get("attack_interval", h.attack_interval))
	h.move_speed = float(hr.get("move_speed", h.move_speed))
	h.skill_points = int(hr.get("skill_points", 0))
	h.attack_cd = float(hr.get("attack_cd", 0.0))
	h.heal_cd = float(hr.get("heal_cd", 0.0))
	h.kills = int(hr.get("kills", 0))
	h.deaths = int(hr.get("deaths", 0))
	h.assists = int(hr.get("assists", 0))
	h.last_hits = int(hr.get("last_hits", 0))
	h.streak = int(hr.get("streak", 0))
	h.last_streak = int(hr.get("last_streak", 0))
	h.respawn_t = float(hr.get("respawn_t", 0.0))
	h.input_move = _to_v2(hr.get("input_move", [0.0, 0.0]))
	h.attack_command = bool(hr.get("attack_command", false))
	h.attack_held = bool(hr.get("attack_held", false))
	h.has_move_point = bool(hr.get("has_move_point", false))
	h.move_point = _to_v2(hr.get("move_point", [0.0, 0.0]))
	h.facing = _to_v2(hr.get("facing", [0.0, 1.0]))
	h.empowered = float(hr.get("empowered", 0.0))
	h.recall_t = float(hr.get("recall_t", 0.0))
	h.haste_t = float(hr.get("haste_t", 0.0))
	h.haste_amt = float(hr.get("haste_amt", 0.0))
	h.frenzy_t = float(hr.get("frenzy_t", 0.0))
	h.frenzy_as = float(hr.get("frenzy_as", 0.0))
	h.lifesteal = float(hr.get("lifesteal", 0.0))
	h.anim_t = float(hr.get("anim_t", 0.0))
	h.last_hurt_time = float(hr.get("last_hurt_time", -99.0))
	h.fountain = _to_v2(hr.get("fountain", [0.0, 0.0]))
	h.item_cd = float(hr.get("item_cd", 0.0))
	h.cdr = float(hr.get("cdr", 0.0))
	h.item_lifesteal = float(hr.get("item_lifesteal", 0.0))
	h.item_spell_vamp = float(hr.get("item_spell_vamp", 0.0))
	h.basic_hit = bool(hr.get("basic_hit", false))
	h.distance_moved = float(hr.get("distance_moved", 0.0))
	h.is_player = bool(hr.get("is_player", false))
	h.autopilot = bool(hr.get("autopilot", false))
	var ranks: Array = hr.get("ranks", [])
	for i in mini(4, ranks.size()):
		h.ranks[i] = int(ranks[i])
	var cds: Array = hr.get("cds", [])
	for i in mini(4, cds.size()):
		h.cds[i] = float(cds[i])
	return true


static func _apply_structure(s: Structure, rec: Dictionary) -> void:
	var sr = rec.get("structure", {})
	if typeof(sr) != TYPE_DICTIONARY:
		return
	s.attack_cd = float(sr.get("attack_cd", s.attack_cd))
	s.ramp_stacks = int(sr.get("ramp_stacks", s.ramp_stacks))
	s.aggro_t = float(sr.get("aggro_t", s.aggro_t))
	s.attack_range = float(sr.get("attack_range", s.attack_range))
	s.pulse_t = float(sr.get("pulse_t", s.pulse_t))


static func _apply_creep(c: Creep, rec: Dictionary) -> void:
	var cr = rec.get("creep", {})
	if typeof(cr) != TYPE_DICTIONARY:
		return
	c.wp = int(cr.get("wp", c.wp))
	c.offset = _to_v2(cr.get("offset", [0.0, 0.0]))
	c.forced_t = float(cr.get("forced_t", 0.0))
	c.attack_cd = float(cr.get("attack_cd", 0.0))
	c.retarget_t = float(cr.get("retarget_t", 0.0))
	c.damage = float(cr.get("damage", c.damage))
	c.attack_range = float(cr.get("attack_range", c.attack_range))
	c.attack_interval = float(cr.get("attack_interval", c.attack_interval))
	c.move_speed = float(cr.get("move_speed", c.move_speed))
	c.aggro_range = float(cr.get("aggro_range", c.aggro_range))
	c.lunge_t = float(cr.get("lunge_t", 0.0))
	c.blocked_t = float(cr.get("blocked_t", 0.0))


static func _apply_neutral(m: NeutralMob, rec: Dictionary) -> void:
	var nr = rec.get("neutral", {})
	if typeof(nr) != TYPE_DICTIONARY:
		return
	m.home = _to_v2(nr.get("home", [0.0, 0.0]))
	m.attack_cd = float(nr.get("attack_cd", 0.0))
	m.returning = bool(nr.get("returning", false))
	m.leash = float(nr.get("leash", m.leash))
	m.camp_index = int(nr.get("camp_index", m.camp_index))


static func _apply_refs(a: Arena, u: Unit, rec: Dictionary) -> void:
	u.taunt_src = _unit_ref(a, int(rec.get("taunt_src", 0)))
	var attackers := {}
	var ar = rec.get("recent_attackers", {})
	if typeof(ar) == TYPE_DICTIONARY:
		for key in ar.keys():
			var h = a.by_net_id.get(int(str(key)))
			if h is Hero:
				attackers[h] = float(ar[key])
	u.recent_attackers = attackers
	if u is Hero:
		var hr = rec.get("hero", {})
		if typeof(hr) == TYPE_DICTIONARY:
			(u as Hero).attack_target = _unit_ref(a, int(hr.get("attack_target", 0)))
			(u as Hero).dash = _restore_dash(a, hr.get("dash", {}))
	elif u is Structure:
		var sr = rec.get("structure", {})
		if typeof(sr) == TYPE_DICTIONARY:
			(u as Structure).target = _unit_ref(a, int(sr.get("target", 0)))
			(u as Structure).aggro_hero = _unit_ref(a, int(sr.get("aggro_hero", 0)))
	elif u is Creep:
		var cr = rec.get("creep", {})
		if typeof(cr) == TYPE_DICTIONARY:
			(u as Creep).target = _unit_ref(a, int(cr.get("target", 0)))
	elif u is NeutralMob:
		var nr = rec.get("neutral", {})
		if typeof(nr) == TYPE_DICTIONARY:
			(u as NeutralMob).target = _unit_ref(a, int(nr.get("target", 0)))


static func _restore_dash(a: Arena, value: Variant) -> Dictionary:
	if typeof(value) != TYPE_DICTIONARY or (value as Dictionary).is_empty():
		return {}
	var d: Dictionary = value
	var hits := {}
	for nid in (d.get("hits", []) as Array):
		var u = a.by_net_id.get(int(nid))
		if u is Unit:
			hits[u] = true
	return {
		"dir": _to_v2(d.get("dir", [1.0, 0.0])),
		"left": float(d.get("left", 0.0)),
		"total": float(d.get("total", 0.0)),
		"speed": float(d.get("speed", 300.0)),
		"hits": hits,
		"opts": {},
	}


static func _restore_projectile(a: Arena, rec: Dictionary) -> void:
	if bool(rec.get("done", false)):
		return
	var p := Projectile.new()
	p.arena = a
	p.source = _unit_ref(a, int(rec.get("source", 0)))
	p.team = int(rec.get("team", 0))
	p.target = _unit_ref(a, int(rec.get("target", 0)))
	p.homing = bool(rec.get("homing", true))
	p.position = _to_v2(rec.get("position", [0.0, 0.0]))
	p.dir = _to_v2(rec.get("dir", [1.0, 0.0]))
	p.speed = float(rec.get("speed", 900.0))
	p.damage = float(rec.get("damage", 0.0))
	p.max_dist = float(rec.get("max_dist", 600.0))
	p.traveled = float(rec.get("traveled", 0.0))
	p.width = float(rec.get("width", 24.0))
	p.pierce = bool(rec.get("pierce", false))
	p.style = str(rec.get("style", "creep"))
	for nid in (rec.get("hits", []) as Array):
		var u = a.by_net_id.get(int(nid))
		if u is Unit:
			p.hits[u] = true
	a._add_fx(p, a.air_root)


# ---------------- value helpers ----------------

static func _plain(v: Variant) -> Variant:
	match typeof(v):
		TYPE_VECTOR2:
			return _v2(v)
		TYPE_ARRAY:
			var out: Array = []
			for e in v:
				out.append(_plain(e))
			return out
		TYPE_DICTIONARY:
			var src := v as Dictionary
			var d := {}
			for k in src.keys():
				d[str(k)] = _plain(src[k])
			return d
	return v


## Deep copy of JSON-like containers so an applied Arena never mutates the snapshot dict.
static func _copy_value(v: Variant) -> Variant:
	match typeof(v):
		TYPE_ARRAY:
			var out: Array = []
			for e in v:
				out.append(_copy_value(e))
			return out
		TYPE_DICTIONARY:
			var src := v as Dictionary
			var d := {}
			for k in src.keys():
				d[k] = _copy_value(src[k])
			return d
	return v


static func _v2(p) -> Array:
	if p is Vector2:
		return [p.x, p.y]
	return [0.0, 0.0]


static func _to_v2(v: Variant) -> Vector2:
	if v is Array and (v as Array).size() >= 2:
		return Vector2(float(v[0]), float(v[1]))
	if v is Vector2:
		return v
	return Vector2.ZERO


static func _ref_id(u) -> int:
	if u != null and is_instance_valid(u) and u is Unit:
		return int((u as Unit).net_id)
	return 0


static func _unit_ref(a: Arena, id: int) -> Unit:
	if id <= 0:
		return null
	var u = a.by_net_id.get(id)
	return u if u is Unit else null


static func _roster_index(server: GameServer, d: HeroData) -> int:
	if d == null:
		return 255
	for i in server.roster.size():
		var rd := server.roster[i] as HeroData
		if rd != null and String(rd.id) == String(d.id):
			return i
	return 255
