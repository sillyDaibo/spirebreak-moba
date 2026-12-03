class_name NetProtocol
extends RefCounted
## Pure command / snapshot (de)serialization for the network MVP.
##
## Everything here is static and independent of Arena, ENet or the scene tree, so the
## wire format can be unit tested headless (tools/test_protocol.gd). All integers are
## little endian. See docs/net/NETWORK_PLAN.md sections 5 and 6.
##
## Command:  u8 type, u8 seq, u32 tick, payload        (payload layout in NetCommands)
## Snapshot: u8 magic (0x53), u8 version (1), u32 tick, u16 count, count x 22 bytes.

const SNAPSHOT_MAGIC := 0x53
const SNAPSHOT_VERSION := 1
const SNAPSHOT_HEADER_SIZE := 8
const SNAPSHOT_RECORD_SIZE := 22
const SNAPSHOT_MAX_COUNT := 65535

## Snapshot record flags.
const FLAG_ALIVE := 1
const FLAG_STUNNED := 2
const FLAG_RECALLING := 4
const FLAG_ATTACKING := 8


# ---------------- commands ----------------

static func encode_command(cmd: Dictionary) -> PackedByteArray:
	var type := int(cmd.get("type", -1))
	var total := NetCommands.command_size(type)
	if total < 0:
		return PackedByteArray()
	var b := PackedByteArray()
	b.resize(total)
	b.encode_u8(0, type)
	b.encode_u8(1, clampi(int(cmd.get("seq", 0)), 0, 255))
	b.encode_u32(2, int(cmd.get("tick", 0)) & 0xFFFFFFFF)
	match type:
		NetCommands.MOVE:
			_put_i16(b, 6, int(cmd.get("dx", 0)))
			_put_i16(b, 8, int(cmd.get("dy", 0)))
		NetCommands.ATTACK:
			b.encode_u16(6, clampi(int(cmd.get("target_net_id", 0)), 0, 65535))
		NetCommands.STOP, NetCommands.RECALL, NetCommands.HEAL:
			pass
		NetCommands.CAST, NetCommands.ITEM:
			b.encode_u8(6, clampi(int(cmd.get("slot", 0)), 0, 255))
			b.encode_u8(7, clampi(int(cmd.get("aim", 0)), 0, 255))
			_put_i16(b, 8, int(cmd.get("x", 0)))
			_put_i16(b, 10, int(cmd.get("y", 0)))
			b.encode_u16(12, clampi(int(cmd.get("target", 0)), 0, 65535))
		NetCommands.BUY:
			b.encode_u8(6, clampi(int(cmd.get("catalog_index", 0)), 0, 255))
		NetCommands.SKILL_UP:
			b.encode_u8(6, clampi(int(cmd.get("slot", 0)), 0, 255))
	return b


## Decodes one command at `offset`. Returns {} when truncated or the type is unknown.
static func decode_command(bytes: PackedByteArray, offset := 0) -> Dictionary:
	if offset < 0 or offset + NetCommands.HEADER_SIZE > bytes.size():
		return {}
	var type := bytes.decode_u8(offset)
	var total := NetCommands.command_size(type)
	if total < 0 or offset + total > bytes.size():
		return {}
	var cmd := {
		"type": type,
		"seq": bytes.decode_u8(offset + 1),
		"tick": bytes.decode_u32(offset + 2),
	}
	var p := offset + NetCommands.HEADER_SIZE
	match type:
		NetCommands.MOVE:
			cmd["dx"] = _get_i16(bytes, p)
			cmd["dy"] = _get_i16(bytes, p + 2)
		NetCommands.ATTACK:
			cmd["target_net_id"] = bytes.decode_u16(p)
		NetCommands.STOP, NetCommands.RECALL, NetCommands.HEAL:
			pass
		NetCommands.CAST, NetCommands.ITEM:
			cmd["slot"] = bytes.decode_u8(p)
			cmd["aim"] = bytes.decode_u8(p + 1)
			cmd["x"] = _get_i16(bytes, p + 2)
			cmd["y"] = _get_i16(bytes, p + 4)
			cmd["target"] = bytes.decode_u16(p + 6)
		NetCommands.BUY:
			cmd["catalog_index"] = bytes.decode_u8(p)
		NetCommands.SKILL_UP:
			cmd["slot"] = bytes.decode_u8(p)
	return cmd


## Encodes a batch of commands back to back (a client may bundle a tick's input).
static func encode_commands(cmds: Array) -> PackedByteArray:
	var b := PackedByteArray()
	for cmd in cmds:
		b.append_array(encode_command(cmd))
	return b


## Decodes as many commands as the buffer contains. Stops at the first bad command.
static func decode_commands(bytes: PackedByteArray) -> Array:
	var out: Array = []
	var offset := 0
	while offset < bytes.size():
		var cmd := decode_command(bytes, offset)
		if cmd.is_empty():
			break
		out.append(cmd)
		offset += NetCommands.command_size(int(cmd["type"]))
	return out


# ---------------- snapshots ----------------

## `records` is an Array of dictionaries with the keys:
## net_id, kind, team, x, y, hp, max_hp, mana_pct, level, flags, facing, gold, cds.
## Values outside the wire ranges are clamped (the server owns correctness).
static func encode_snapshot(tick: int, records: Array) -> PackedByteArray:
	var count := mini(records.size(), SNAPSHOT_MAX_COUNT)
	var b := PackedByteArray()
	b.resize(SNAPSHOT_HEADER_SIZE + count * SNAPSHOT_RECORD_SIZE)
	b.encode_u8(0, SNAPSHOT_MAGIC)
	b.encode_u8(1, SNAPSHOT_VERSION)
	b.encode_u32(2, tick & 0xFFFFFFFF)
	b.encode_u16(6, count)
	var off := SNAPSHOT_HEADER_SIZE
	for i in count:
		var r: Dictionary = records[i]
		b.encode_u16(off, clampi(int(r.get("net_id", 0)), 0, 65535))
		b.encode_u8(off + 2, clampi(int(r.get("kind", 0)), 0, 255))
		b.encode_u8(off + 3, clampi(int(r.get("team", 0)), 0, 255))
		_put_i16(b, off + 4, int(r.get("x", 0)))
		_put_i16(b, off + 6, int(r.get("y", 0)))
		b.encode_u16(off + 8, clampi(int(r.get("hp", 0)), 0, 65535))
		b.encode_u16(off + 10, clampi(int(r.get("max_hp", 0)), 0, 65535))
		b.encode_u8(off + 12, clampi(int(r.get("mana_pct", 0)), 0, 255))
		b.encode_u8(off + 13, clampi(int(r.get("level", 0)), 0, 255))
		b.encode_u8(off + 14, clampi(int(r.get("flags", 0)), 0, 255))
		b.encode_u8(off + 15, int(r.get("facing", 0)) & 0xFF)
		b.encode_u16(off + 16, clampi(int(r.get("gold", 0)), 0, 65535))
		var cds: Array = r.get("cds", [])
		for k in 4:
			var cd := int(cds[k]) if k < cds.size() else 0
			b.encode_u8(off + 18 + k, clampi(cd, 0, 255))
		off += SNAPSHOT_RECORD_SIZE
	return b


## Returns {"tick": int, "records": Array} or {} for a bad / truncated packet.
static func decode_snapshot(bytes: PackedByteArray) -> Dictionary:
	if bytes.size() < SNAPSHOT_HEADER_SIZE:
		return {}
	if bytes.decode_u8(0) != SNAPSHOT_MAGIC or bytes.decode_u8(1) != SNAPSHOT_VERSION:
		return {}
	var tick := bytes.decode_u32(2)
	var count := bytes.decode_u16(6)
	if bytes.size() < SNAPSHOT_HEADER_SIZE + count * SNAPSHOT_RECORD_SIZE:
		return {}
	var records: Array = []
	records.resize(count)
	var off := SNAPSHOT_HEADER_SIZE
	for i in count:
		records[i] = {
			"net_id": bytes.decode_u16(off),
			"kind": bytes.decode_u8(off + 2),
			"team": bytes.decode_u8(off + 3),
			"x": _get_i16(bytes, off + 4),
			"y": _get_i16(bytes, off + 6),
			"hp": bytes.decode_u16(off + 8),
			"max_hp": bytes.decode_u16(off + 10),
			"mana_pct": bytes.decode_u8(off + 12),
			"level": bytes.decode_u8(off + 13),
			"flags": bytes.decode_u8(off + 14),
			"facing": _get_i8(bytes, off + 15),
			"gold": bytes.decode_u16(off + 16),
			"cds": [
				bytes.decode_u8(off + 18),
				bytes.decode_u8(off + 19),
				bytes.decode_u8(off + 20),
				bytes.decode_u8(off + 21),
			],
		}
		off += SNAPSHOT_RECORD_SIZE
	return {"tick": tick, "records": records}


# ---------------- little-endian helpers ----------------

static func _put_i16(b: PackedByteArray, off: int, value: int) -> void:
	var u := value & 0xFFFF
	b.encode_u8(off, u & 0xFF)
	b.encode_u8(off + 1, (u >> 8) & 0xFF)


static func _get_i16(b: PackedByteArray, off: int) -> int:
	var u := b.decode_u8(off) | (b.decode_u8(off + 1) << 8)
	return u - 65536 if u >= 32768 else u


static func _get_i8(b: PackedByteArray, off: int) -> int:
	var u := b.decode_u8(off)
	return u - 256 if u >= 128 else u
