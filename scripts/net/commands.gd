class_name NetCommands
extends RefCounted
## Client -> server commands: ids, payload layout and validation helpers.
##
## Wire format of one command (little endian):
##     u8 type, u8 seq, u32 tick, payload
## See docs/net/NETWORK_PLAN.md section 5. The protocol encoder/decoder lives in
## scripts/net/protocol.gd; this file only knows sizes, ranges and legality.
##
## Coordinates are world pixels / 4, so a 5100 px map fits in an i16.
## MOVE carries a direction scaled by MOVE_SCALE (a unit vector is 1000).
##
## Cast / item aim (CAST and ITEM payloads):
##   AIM_NONE   -> x = y = target = 0
##   AIM_POINT  -> x, y = world position, px / 4
##   AIM_DIR    -> x, y = unit direction x DIR_SCALE (not a world position)
##   AIM_TARGET -> target = target net_id; x, y ignored

const MOVE := 1
const ATTACK := 2
const STOP := 3
const CAST := 4
const ITEM := 5
const RECALL := 6
const HEAL := 7
const BUY := 8
const SKILL_UP := 9

const HEADER_SIZE := 6
## A server accepts at most this many commands from one player per simulation tick.
const MAX_PER_TICK := 4
const MOVE_SCALE := 1000.0
const DIR_SCALE := 1000.0
const POS_SCALE := 4.0
const I16_MIN := -32768
const I16_MAX := 32767
const U16_MAX := 65535
const U8_MAX := 255

const AIM_NONE := 0
const AIM_POINT := 1
const AIM_DIR := 2
const AIM_TARGET := 3

const NAMES := {
	MOVE: "MOVE",
	ATTACK: "ATTACK",
	STOP: "STOP",
	CAST: "CAST",
	ITEM: "ITEM",
	RECALL: "RECALL",
	HEAL: "HEAL",
	BUY: "BUY",
	SKILL_UP: "SKILL_UP",
}

const PAYLOAD_SIZES := {
	MOVE: 4,       # i16 dx, i16 dy
	ATTACK: 2,     # u16 target_net_id (0 = auto)
	STOP: 0,
	CAST: 8,       # u8 slot, u8 aim, i16 x, i16 y, u16 target
	ITEM: 8,       # u8 slot, u8 aim, i16 x, i16 y, u16 target
	RECALL: 0,
	HEAL: 0,
	BUY: 1,        # u8 catalog_index
	SKILL_UP: 1,   # u8 slot
}


static func is_known(type: int) -> bool:
	return PAYLOAD_SIZES.has(type)


static func payload_size(type: int) -> int:
	return int(PAYLOAD_SIZES.get(type, -1))


static func command_size(type: int) -> int:
	return HEADER_SIZE + payload_size(type) if is_known(type) else -1


static func name_of(type: int) -> String:
	return str(NAMES.get(type, "UNKNOWN"))


## A fresh command dictionary with only the header fields filled in.
static func base(type: int, seq: int, tick: int) -> Dictionary:
	return {"type": type, "seq": seq, "tick": tick}


## Full structural + range check. Payload keys not used by the type are ignored.
static func validate(cmd: Dictionary) -> bool:
	if cmd.is_empty():
		return false
	var type := int(cmd.get("type", -1))
	if not is_known(type):
		return false
	var seq := int(cmd.get("seq", -1))
	if seq < 0 or seq > U8_MAX:
		return false
	if int(cmd.get("tick", -1)) < 0:
		return false
	match type:
		MOVE:
			var dx := int(cmd.get("dx", 0))
			var dy := int(cmd.get("dy", 0))
			# Only real directions: each component is a scaled unit vector.
			return absi(dx) <= int(MOVE_SCALE) and absi(dy) <= int(MOVE_SCALE)
		ATTACK:
			return _in_u16(int(cmd.get("target_net_id", 0)))
		STOP, RECALL, HEAL:
			return true
		CAST, ITEM:
			var slot := int(cmd.get("slot", -1))
			var max_slot := 3 if type == CAST else 5
			if slot < 0 or slot > max_slot:
				return false
			var aim := int(cmd.get("aim", -1))
			if aim < AIM_NONE or aim > AIM_TARGET:
				return false
			var x := int(cmd.get("x", 0))
			var y := int(cmd.get("y", 0))
			var target := int(cmd.get("target", 0))
			if not _in_u16(target):
				return false
			match aim:
				AIM_NONE:
					return x == 0 and y == 0 and target == 0
				AIM_DIR:
					# Direction is a unit vector x1000, never a world point.
					return target == 0 and absi(x) <= int(DIR_SCALE) and absi(y) <= int(DIR_SCALE)
				AIM_POINT:
					return target == 0 and _in_i16(x) and _in_i16(y)
				AIM_TARGET:
					return target > 0
		BUY:
			return _in_u8(int(cmd.get("catalog_index", -1)))
		SKILL_UP:
			var slot := int(cmd.get("slot", -1))
			return slot >= 0 and slot <= 3
	return false


## Server-side rate limit helper: `count` commands already accepted this tick.
static func rate_ok(count: int) -> bool:
	return count >= 0 and count < MAX_PER_TICK


## True when `cmd` is older than `window` ticks or issued too far in the future.
## The caller owns the clock domain (Arena's queue is drained every tick, so it does
## not need this; a room that buffers commands can use it).
static func is_expired(cmd: Dictionary, now_tick: int, window := 600) -> bool:
	var tick := int(cmd.get("tick", 0))
	return tick + window < now_tick or tick > now_tick + window


## Scaled direction -> a unit-length vector (zero stays zero).
static func move_vector(dx: int, dy: int) -> Vector2:
	var v := Vector2(float(dx), float(dy)) / MOVE_SCALE
	if v.length_squared() > 1.0:
		v = v.normalized()
	return v


## Unit vector -> the i16 pair stored in a MOVE command.
static func quantize_move(v: Vector2) -> Vector2i:
	var q := v * MOVE_SCALE
	return Vector2i(clampi(roundi(q.x), I16_MIN, I16_MAX), clampi(roundi(q.y), I16_MIN, I16_MAX))


## Unit vector -> the i16 pair stored in an AIM_DIR payload (normalizes `v` first).
static func quantize_dir(v: Vector2) -> Vector2i:
	if v.length_squared() < 0.000001:
		return Vector2i.ZERO
	var q := v.normalized() * DIR_SCALE
	return Vector2i(clampi(roundi(q.x), I16_MIN, I16_MAX), clampi(roundi(q.y), I16_MIN, I16_MAX))


## AIM_DIR payload -> a unit vector (tolerates any length, zero stays zero).
static func dir_vector(x: int, y: int) -> Vector2:
	var v := Vector2(float(x), float(y))
	if v.length_squared() < 0.000001:
		return Vector2.ZERO
	return v.normalized()


## World pixels -> the px/4 coordinate used by every payload.
static func quantize_pos(p: Vector2) -> Vector2i:
	return Vector2i(
		clampi(roundi(p.x / POS_SCALE), I16_MIN, I16_MAX),
		clampi(roundi(p.y / POS_SCALE), I16_MIN, I16_MAX))


static func dequantize_pos(x: int, y: int) -> Vector2:
	return Vector2(float(x), float(y)) * POS_SCALE


static func _in_u8(v: int) -> bool:
	return v >= 0 and v <= U8_MAX


static func _in_u16(v: int) -> bool:
	return v >= 0 and v <= U16_MAX


static func _in_i16(v: int) -> bool:
	return v >= I16_MIN and v <= I16_MAX
