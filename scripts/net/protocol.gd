class_name NetProtocol
extends RefCounted
## Pure command / snapshot (de)serialization for the network MVP.
##
## Everything here is static and independent of Arena, ENet or the scene tree, so the
## wire format can be unit tested headless (tools/test_protocol.gd). All integers are
## little endian. See docs/net/NETWORK_PLAN.md sections 5 and 6.
##
## Command:  u8 type, u8 seq, u32 tick, payload        (payload layout in NetCommands)
## Snapshot: u8 magic (0x53), u8 version (1), u32 tick, u16 count,
##           u8 chunk_index, u8 chunk_count, count x 27 bytes.
## Event:    u8 event_type, u8 version, payload        (see encode_* below)

const SNAPSHOT_MAGIC := 0x53
const SNAPSHOT_VERSION := 1
const SNAPSHOT_HEADER_SIZE := 10
const SNAPSHOT_RECORD_SIZE := 27
const SNAPSHOT_MAX_COUNT := 65535
## 48 x 27 + 10 = 1306 B per datagram, comfortably below the ENet MTU (1392).
const SNAPSHOT_CHUNK_RECORDS := 48

## Event ids / version. MATCH_START / MATCH_OVER / KILL are reliable, the FX stream is
## unreliable (a dropped visual never affects state).
const EVENT_VERSION := 1
const EVENT_MATCH_START := 0x10
const EVENT_MATCH_OVER := 0x11
const EVENT_CAST_FX := 0x12
const EVENT_KILL := 0x13
const EVENT_SHOT := 0x14
const EVENT_IMPACT := 0x15
const EVENT_INVENTORY := 0x16
const EVENT_HEADER_SIZE := 2

## CAST_FX.kind (section 6).
const CAST_KIND_AREA := 0
const CAST_KIND_LINE := 1
const CAST_KIND_RING := 2
const CAST_KIND_BEAM := 3
const CAST_KIND_SLASH := 4
const CAST_KIND_OTHER := 5

## SHOT.style (section 6).
const SHOT_STYLE_BOLT := 0
const SHOT_STYLE_ARROW := 1
const SHOT_STYLE_TOWER := 2
const SHOT_STYLE_SIEGE := 3
const SHOT_STYLE_ORB := 4

## IMPACT.kind (section 6).
const IMPACT_HIT := 0
const IMPACT_BOOM := 1
const IMPACT_DEATH := 2
const IMPACT_HEAL := 3

## Snapshot record flags.
const FLAG_ALIVE := 1
const FLAG_STUNNED := 2
const FLAG_RECALLING := 4
const FLAG_ATTACKING := 8

## Lobby / reconnect opcodes (section 7). RESUME is client -> server, WELCOME and the
## RESUME_* replies are server -> client. WELCOME keeps the first five bytes of the old
## layout and appends the per-connection session token.
const LOBBY_MSG_HELLO := 0x20
const LOBBY_MSG_PICK := 0x21
const LOBBY_MSG_READY := 0x22
const LOBBY_MSG_START := 0x23
const LOBBY_MSG_RESUME := 0x24
## JOIN arrives before HELLO on a directory-matched connection: an opaque match ticket that
## reserves a team half. Older clients never send it.
const LOBBY_MSG_JOIN := 0x25
const LOBBY_MSG_WELCOME := 0x30
const LOBBY_MSG_LOBBY := 0x31
const LOBBY_MSG_REJECT := 0x32
const LOBBY_MSG_RESUME_OK := 0x34
const LOBBY_MSG_RESUME_FAIL := 0x35

## RESUME_FAIL.code
const RESUME_FAIL_UNKNOWN := 1
const RESUME_FAIL_EXPIRED := 2

## REJECT.code for an invalid / expired / tampered JOIN ticket.
const REJECT_BAD_TICKET := 5


# ---------------- lobby + reconnect messages ----------------

## WELCOME: u8 player_id, u8 slot, u8 is_host, u32 token.
static func encode_welcome(player_id: int, slot: int, is_host: bool, token: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(9)
	b.encode_u8(0, LOBBY_MSG_WELCOME)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u8(2, clampi(player_id, 0, 255))
	b.encode_u8(3, clampi(slot, 0, 255))
	b.encode_u8(4, 1 if is_host else 0)
	b.encode_u32(5, token & 0xFFFFFFFF)
	return b


## Returns {player_id, slot, is_host, token} or null. A 5-byte packet is the pre-reconnect
## WELCOME layout and decodes with token 0; 6..8 bytes are a truncated new packet.
static func decode_welcome(bytes: PackedByteArray, offset := 0) -> Variant:
	if not _lobby_header_ok(bytes, offset, LOBBY_MSG_WELCOME):
		return null
	if offset + 9 <= bytes.size():
		return {
			"player_id": bytes.decode_u8(offset + 2),
			"slot": bytes.decode_u8(offset + 3),
			"is_host": bytes.decode_u8(offset + 4) != 0,
			"token": bytes.decode_u32(offset + 5),
		}
	if offset + 5 == bytes.size():
		return {
			"player_id": bytes.decode_u8(offset + 2),
			"slot": bytes.decode_u8(offset + 3),
			"is_host": bytes.decode_u8(offset + 4) != 0,
			"token": 0,
		}
	return null


## JOIN: u16 len, len x UTF-8 ticket bytes. Sent before HELLO (reliable).
static func encode_join(ticket: String) -> PackedByteArray:
	var raw := ticket.to_utf8_buffer()
	var n := mini(raw.size(), 65535)
	var b := PackedByteArray()
	b.resize(4 + n)
	b.encode_u8(0, LOBBY_MSG_JOIN)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u16(2, n)
	for i in n:
		b.encode_u8(4 + i, raw[i])
	return b


## Returns {"ticket": String} or null.
static func decode_join(bytes: PackedByteArray, offset := 0) -> Variant:
	if not _lobby_header_ok(bytes, offset, LOBBY_MSG_JOIN) or offset + 4 > bytes.size():
		return null
	var n := bytes.decode_u16(offset + 2)
	if offset + 4 + n > bytes.size():
		return null
	return {"ticket": bytes.slice(offset + 4, offset + 4 + n).get_string_from_utf8()}


## RESUME: u32 token.
static func encode_resume(token: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(6)
	b.encode_u8(0, LOBBY_MSG_RESUME)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u32(2, token & 0xFFFFFFFF)
	return b


## Returns {"token": int} or null.
static func decode_resume(bytes: PackedByteArray, offset := 0) -> Variant:
	if not _lobby_header_ok(bytes, offset, LOBBY_MSG_RESUME) or offset + 6 > bytes.size():
		return null
	return {"token": bytes.decode_u32(offset + 2)}


## RESUME_OK: u8 slot, u8 team, u32 token.
static func encode_resume_ok(slot: int, team: int, token: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(8)
	b.encode_u8(0, LOBBY_MSG_RESUME_OK)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u8(2, clampi(slot, 0, 255))
	b.encode_u8(3, clampi(team, 0, 255))
	b.encode_u32(4, token & 0xFFFFFFFF)
	return b


## Returns {slot, team, token} or null.
static func decode_resume_ok(bytes: PackedByteArray, offset := 0) -> Variant:
	if not _lobby_header_ok(bytes, offset, LOBBY_MSG_RESUME_OK) or offset + 8 > bytes.size():
		return null
	return {
		"slot": bytes.decode_u8(offset + 2),
		"team": bytes.decode_u8(offset + 3),
		"token": bytes.decode_u32(offset + 4),
	}


## RESUME_FAIL: u8 code (1 unknown, 2 expired).
static func encode_resume_fail(code: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(3)
	b.encode_u8(0, LOBBY_MSG_RESUME_FAIL)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u8(2, clampi(code, 0, 255))
	return b


## Returns {"code": int} or null.
static func decode_resume_fail(bytes: PackedByteArray, offset := 0) -> Variant:
	if not _lobby_header_ok(bytes, offset, LOBBY_MSG_RESUME_FAIL) or offset + 3 > bytes.size():
		return null
	return {"code": bytes.decode_u8(offset + 2)}


static func _lobby_header_ok(bytes: PackedByteArray, offset: int, type: int) -> bool:
	return offset >= 0 and bytes.size() >= offset + 2 \
			and bytes.decode_u8(offset) == type \
			and bytes.decode_u8(offset + 1) == EVENT_VERSION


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
## net_id, kind, team, x, y, hp, max_hp, mana_pct, level, flags, facing, gold, cds,
## data_id, max_mana, move_speed.
## Values outside the wire ranges are clamped (the server owns correctness).
## A single-chunk packet always carries chunk_index=0 / chunk_count=1.
static func encode_snapshot(tick: int, records: Array) -> PackedByteArray:
	return _encode_snapshot_chunk(tick, records, 0, 1)


## Splits a snapshot into datagrams of at most SNAPSHOT_CHUNK_RECORDS records (1306 B).
## An empty snapshot still produces exactly one chunk so every frame keeps the chunk fields.
static func encode_snapshot_chunks(tick: int, records: Array) -> Array[PackedByteArray]:
	var total := records.size()
	var count := maxi(1, ceili(float(total) / float(SNAPSHOT_CHUNK_RECORDS)))
	count = mini(count, 255)
	var out: Array[PackedByteArray] = []
	for i in count:
		var start := i * SNAPSHOT_CHUNK_RECORDS
		var end := mini(start + SNAPSHOT_CHUNK_RECORDS, total)
		out.append(_encode_snapshot_chunk(tick, records.slice(start, end), i, count))
	return out


static func _encode_snapshot_chunk(tick: int, records: Array, chunk_index: int,
		chunk_count: int) -> PackedByteArray:
	var count := mini(records.size(), SNAPSHOT_MAX_COUNT)
	var b := PackedByteArray()
	b.resize(SNAPSHOT_HEADER_SIZE + count * SNAPSHOT_RECORD_SIZE)
	b.encode_u8(0, SNAPSHOT_MAGIC)
	b.encode_u8(1, SNAPSHOT_VERSION)
	b.encode_u32(2, tick & 0xFFFFFFFF)
	b.encode_u16(6, count)
	b.encode_u8(8, clampi(chunk_index, 0, 255))
	b.encode_u8(9, clampi(chunk_count, 0, 255))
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
		b.encode_u8(off + 22, clampi(int(r.get("data_id", 0)), 0, 255))
		b.encode_u16(off + 23, clampi(int(r.get("max_mana", 0)), 0, 65535))
		b.encode_u16(off + 25, clampi(int(r.get("move_speed", 0)), 0, 65535))
		off += SNAPSHOT_RECORD_SIZE
	return b


## Header-only decode for chunk reassembly: {tick, count, chunk_index, chunk_count, offset}
## or {} for a bad / truncated packet. `count` is the number of records in this chunk.
static func decode_snapshot_meta(bytes: PackedByteArray, offset := 0) -> Dictionary:
	if bytes.size() < offset + SNAPSHOT_HEADER_SIZE:
		return {}
	if bytes.decode_u8(offset) != SNAPSHOT_MAGIC \
			or bytes.decode_u8(offset + 1) != SNAPSHOT_VERSION:
		return {}
	var count := bytes.decode_u16(offset + 6)
	var chunk_index := bytes.decode_u8(offset + 8)
	var chunk_count := bytes.decode_u8(offset + 9)
	if chunk_count == 0 or chunk_index >= chunk_count:
		return {}
	if bytes.size() < offset + SNAPSHOT_HEADER_SIZE + count * SNAPSHOT_RECORD_SIZE:
		return {}
	return {
		"tick": bytes.decode_u32(offset + 2),
		"count": count,
		"chunk_index": chunk_index,
		"chunk_count": chunk_count,
		"offset": offset + SNAPSHOT_HEADER_SIZE,
	}


## Returns {"tick": int, "records": Array, "chunk_index": int, "chunk_count": int} or {}.
## This decodes one chunk; use NetSnapshotAssembler to reassemble a multi-chunk frame.
static func decode_snapshot(bytes: PackedByteArray) -> Dictionary:
	var meta := decode_snapshot_meta(bytes)
	if meta.is_empty():
		return {}
	var count := int(meta["count"])
	var records: Array = []
	records.resize(count)
	var off := int(meta["offset"])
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
			"data_id": bytes.decode_u8(off + 22),
			"max_mana": bytes.decode_u16(off + 23),
			"move_speed": bytes.decode_u16(off + 25),
		}
		off += SNAPSHOT_RECORD_SIZE
	return {
		"tick": int(meta["tick"]),
		"records": records,
		"chunk_index": int(meta["chunk_index"]),
		"chunk_count": int(meta["chunk_count"]),
	}


# ---------------- reliable events ----------------

## MATCH_START: u32 tick, u8 dawn_count, u8 dusk_count, each count x u8 roster index.
static func encode_match_start(tick: int, dawn: Array, dusk: Array) -> PackedByteArray:
	var dc := mini(dawn.size(), 255)
	var sc := mini(dusk.size(), 255)
	var b := PackedByteArray()
	b.resize(EVENT_HEADER_SIZE + 4 + 2 + dc + sc)
	b.encode_u8(0, EVENT_MATCH_START)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u32(2, tick & 0xFFFFFFFF)
	b.encode_u8(6, dc)
	b.encode_u8(7, sc)
	var off := 8
	for i in dc:
		b.encode_u8(off, clampi(int(dawn[i]), 0, 255))
		off += 1
	for i in sc:
		b.encode_u8(off, clampi(int(dusk[i]), 0, 255))
		off += 1
	return b


## Returns {"tick": int, "dawn": Array[int], "dusk": Array[int]} or null.
static func decode_match_start(bytes: PackedByteArray) -> Variant:
	if not _event_header_ok(bytes, EVENT_MATCH_START) or bytes.size() < 8:
		return null
	var dc := bytes.decode_u8(6)
	var sc := bytes.decode_u8(7)
	if bytes.size() < 8 + dc + sc:
		return null
	var dawn: Array = []
	var dusk: Array = []
	var off := 8
	for i in dc:
		dawn.append(bytes.decode_u8(off))
		off += 1
	for i in sc:
		dusk.append(bytes.decode_u8(off))
		off += 1
	return {"tick": bytes.decode_u32(2), "dawn": dawn, "dusk": dusk}


## MATCH_OVER: u8 winner, u8 reason_len, reason_len x UTF-8 bytes.
static func encode_match_over(winner: int, reason: String) -> PackedByteArray:
	var raw := reason.to_utf8_buffer()
	var n := mini(raw.size(), 255)
	var b := PackedByteArray()
	b.resize(EVENT_HEADER_SIZE + 2 + n)
	b.encode_u8(0, EVENT_MATCH_OVER)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u8(2, clampi(winner, 0, 255))
	b.encode_u8(3, n)
	for i in n:
		b.encode_u8(4 + i, raw[i])
	return b


## Returns {"winner": int, "reason": String} or null.
static func decode_match_over(bytes: PackedByteArray) -> Variant:
	if not _event_header_ok(bytes, EVENT_MATCH_OVER) or bytes.size() < 4:
		return null
	var n := bytes.decode_u8(3)
	if bytes.size() < 4 + n:
		return null
	var raw := bytes.slice(4, 4 + n)
	return {"winner": bytes.decode_u8(2), "reason": raw.get_string_from_utf8()}


## CAST_FX: u16 net_id, u8 slot, u8 kind, i16 x, i16 y, i16 dx, i16 dy, u16 radius,
##          u16 duration_ms, u16 delay_ms.
## x / y / radius are px / 4, dx / dy are a unit direction x 1000.
static func encode_cast_fx(net_id: int, slot: int, kind: int, x: int, y: int,
		dx: int, dy: int, radius: int, duration_ms: int, delay_ms: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(EVENT_HEADER_SIZE + 18)
	b.encode_u8(0, EVENT_CAST_FX)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u16(2, clampi(net_id, 0, 65535))
	b.encode_u8(4, clampi(slot, 0, 255))
	b.encode_u8(5, clampi(kind, 0, 255))
	_put_i16(b, 6, x)
	_put_i16(b, 8, y)
	_put_i16(b, 10, dx)
	_put_i16(b, 12, dy)
	b.encode_u16(14, clampi(radius, 0, 65535))
	b.encode_u16(16, clampi(duration_ms, 0, 65535))
	b.encode_u16(18, clampi(delay_ms, 0, 65535))
	return b


## Returns {net_id, slot, kind, x, y, dx, dy, radius, duration_ms, delay_ms} or null.
static func decode_cast_fx(bytes: PackedByteArray) -> Variant:
	if not _event_header_ok(bytes, EVENT_CAST_FX) or bytes.size() < EVENT_HEADER_SIZE + 18:
		return null
	return {
		"net_id": bytes.decode_u16(2),
		"slot": bytes.decode_u8(4),
		"kind": bytes.decode_u8(5),
		"x": _get_i16(bytes, 6),
		"y": _get_i16(bytes, 8),
		"dx": _get_i16(bytes, 10),
		"dy": _get_i16(bytes, 12),
		"radius": bytes.decode_u16(14),
		"duration_ms": bytes.decode_u16(16),
		"delay_ms": bytes.decode_u16(18),
	}


## SHOT: u16 src_net_id, u16 target_net_id, u8 style, i16 dx, i16 dy (direction x 1000).
static func encode_shot(src_net_id: int, target_net_id: int, style: int, dx: int, dy: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(EVENT_HEADER_SIZE + 9)
	b.encode_u8(0, EVENT_SHOT)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u16(2, clampi(src_net_id, 0, 65535))
	b.encode_u16(4, clampi(target_net_id, 0, 65535))
	b.encode_u8(6, clampi(style, 0, 255))
	_put_i16(b, 7, dx)
	_put_i16(b, 9, dy)
	return b


## Returns {"src": int, "target": int, "style": int, "dx": int, "dy": int} or null.
static func decode_shot(bytes: PackedByteArray) -> Variant:
	if not _event_header_ok(bytes, EVENT_SHOT) or bytes.size() < EVENT_HEADER_SIZE + 9:
		return null
	return {
		"src": bytes.decode_u16(2),
		"target": bytes.decode_u16(4),
		"style": bytes.decode_u8(6),
		"dx": _get_i16(bytes, 7),
		"dy": _get_i16(bytes, 9),
	}


## IMPACT: u16 src_net_id, i16 x, i16 y (px / 4), u8 kind, u16 radius (px / 4).
static func encode_impact(src_net_id: int, x: int, y: int, kind: int, radius: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(EVENT_HEADER_SIZE + 9)
	b.encode_u8(0, EVENT_IMPACT)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u16(2, clampi(src_net_id, 0, 65535))
	_put_i16(b, 4, x)
	_put_i16(b, 6, y)
	b.encode_u8(8, clampi(kind, 0, 255))
	b.encode_u16(9, clampi(radius, 0, 65535))
	return b


## Returns {"src": int, "x": int, "y": int, "kind": int, "radius": int} or null.
static func decode_impact(bytes: PackedByteArray) -> Variant:
	if not _event_header_ok(bytes, EVENT_IMPACT) or bytes.size() < EVENT_HEADER_SIZE + 9:
		return null
	return {
		"src": bytes.decode_u16(2),
		"x": _get_i16(bytes, 4),
		"y": _get_i16(bytes, 6),
		"kind": bytes.decode_u8(8),
		"radius": bytes.decode_u16(9),
	}


## INVENTORY: u16 net_id, u8 count, count x u8 (catalog index).
static func encode_inventory(net_id: int, indices: Array) -> PackedByteArray:
	var n := mini(indices.size(), 255)
	var b := PackedByteArray()
	b.resize(EVENT_HEADER_SIZE + 3 + n)
	b.encode_u8(0, EVENT_INVENTORY)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u16(2, clampi(net_id, 0, 65535))
	b.encode_u8(4, n)
	for i in n:
		b.encode_u8(5 + i, clampi(int(indices[i]), 0, 255))
	return b


## Returns {"net_id": int, "indices": Array[int]} or null.
static func decode_inventory(bytes: PackedByteArray) -> Variant:
	if not _event_header_ok(bytes, EVENT_INVENTORY) or bytes.size() < EVENT_HEADER_SIZE + 3:
		return null
	var n := bytes.decode_u8(4)
	if bytes.size() < EVENT_HEADER_SIZE + 3 + n:
		return null
	var indices: Array = []
	for i in n:
		indices.append(bytes.decode_u8(5 + i))
	return {"net_id": bytes.decode_u16(2), "indices": indices}


## KILL: u16 killer_net_id, u16 victim_net_id (0 = no credited killer).
static func encode_kill(killer: int, victim: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(EVENT_HEADER_SIZE + 4)
	b.encode_u8(0, EVENT_KILL)
	b.encode_u8(1, EVENT_VERSION)
	b.encode_u16(2, clampi(killer, 0, 65535))
	b.encode_u16(4, clampi(victim, 0, 65535))
	return b


## Returns {"killer": int, "victim": int} or null.
static func decode_kill(bytes: PackedByteArray) -> Variant:
	if not _event_header_ok(bytes, EVENT_KILL) or bytes.size() < EVENT_HEADER_SIZE + 4:
		return null
	return {"killer": bytes.decode_u16(2), "victim": bytes.decode_u16(4)}


## Event id of a packet, or -1 when the header is missing/unknown.
static func event_type(bytes: PackedByteArray) -> int:
	if bytes.size() < EVENT_HEADER_SIZE:
		return -1
	var t := bytes.decode_u8(0)
	if t < EVENT_MATCH_START or t > EVENT_INVENTORY:
		return -1
	return t


static func _event_header_ok(bytes: PackedByteArray, type: int) -> bool:
	return bytes.size() >= EVENT_HEADER_SIZE \
			and bytes.decode_u8(0) == type \
			and bytes.decode_u8(1) == EVENT_VERSION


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
