extends SceneTree
## Headless unit tests for the network wire format (no Arena, no ENet).
##   godot --headless --path . -s tools/test_protocol.gd
## Exits 0 when every check passes, 1 otherwise.

var _checks := 0
var _fail := 0

const NetSnapshotAssembler := preload("res://scripts/net/snapshot_assembler.gd")


func _initialize() -> void:
	_test_commands()
	_test_command_batch()
	_test_snapshot()
	_test_snapshot_chunks()
	_test_events()
	_test_lobby_messages()
	_test_invalid_packets()
	_test_validation_and_helpers()
	if _fail == 0:
		print("PASS: %d checks" % _checks)
		quit(0)
	else:
		push_error("FAIL: %d of %d checks failed" % [_fail, _checks])
		quit(1)


func _check(ok: bool, msg: String) -> void:
	_checks += 1
	if not ok:
		_fail += 1
		push_error("FAIL: " + msg)


func _check_eq(got, want, msg: String) -> void:
	_check(got == want, "%s (got %s, want %s)" % [msg, str(got), str(want)])


func _roundtrip_command(cmd: Dictionary, label: String) -> void:
	var bytes := NetProtocol.encode_command(cmd)
	_check_eq(bytes.size(), NetCommands.command_size(int(cmd["type"])), label + " size")
	var back := NetProtocol.decode_command(bytes)
	_check_eq(back, cmd, label + " roundtrip")


func _test_commands() -> void:
	_roundtrip_command({"type": NetCommands.MOVE, "seq": 0, "tick": 0, "dx": 0, "dy": 0}, "MOVE zero")
	_roundtrip_command({"type": NetCommands.MOVE, "seq": 1, "tick": 123, "dx": 1000, "dy": -1000}, "MOVE unit")
	_roundtrip_command({"type": NetCommands.MOVE, "seq": 255, "tick": 4294967295, "dx": -32768, "dy": 32767}, "MOVE bounds")
	_roundtrip_command({"type": NetCommands.ATTACK, "seq": 2, "tick": 5, "target_net_id": 0}, "ATTACK auto")
	_roundtrip_command({"type": NetCommands.ATTACK, "seq": 3, "tick": 6, "target_net_id": 65535}, "ATTACK bounds")
	_roundtrip_command({"type": NetCommands.STOP, "seq": 4, "tick": 7}, "STOP")
	_roundtrip_command({"type": NetCommands.RECALL, "seq": 5, "tick": 8}, "RECALL")
	_roundtrip_command({"type": NetCommands.HEAL, "seq": 6, "tick": 9}, "HEAL")
	_roundtrip_command({"type": NetCommands.CAST, "seq": 7, "tick": 10, "slot": 3, "aim": NetCommands.AIM_TARGET, "x": -32768, "y": 32767, "target": 65535}, "CAST bounds")
	_roundtrip_command({"type": NetCommands.CAST, "seq": 8, "tick": 11, "slot": 0, "aim": NetCommands.AIM_NONE, "x": 0, "y": 0, "target": 0}, "CAST auto")
	_roundtrip_command({"type": NetCommands.ITEM, "seq": 9, "tick": 12, "slot": 2, "aim": NetCommands.AIM_DIR, "x": -600, "y": 800, "target": 0}, "ITEM dir")
	_roundtrip_command({"type": NetCommands.CAST, "seq": 14, "tick": 17, "slot": 1, "aim": NetCommands.AIM_DIR, "x": -1000, "y": 1000, "target": 0}, "CAST dir")
	_roundtrip_command({"type": NetCommands.BUY, "seq": 10, "tick": 13, "catalog_index": 0}, "BUY min")
	_roundtrip_command({"type": NetCommands.BUY, "seq": 11, "tick": 14, "catalog_index": 255}, "BUY max")
	_roundtrip_command({"type": NetCommands.SKILL_UP, "seq": 12, "tick": 15, "slot": 0}, "SKILL_UP min")
	_roundtrip_command({"type": NetCommands.SKILL_UP, "seq": 13, "tick": 16, "slot": 3}, "SKILL_UP max")


func _test_command_batch() -> void:
	var cmds := [
		{"type": NetCommands.MOVE, "seq": 1, "tick": 100, "dx": 700, "dy": -700},
		{"type": NetCommands.CAST, "seq": 2, "tick": 100, "slot": 1, "aim": NetCommands.AIM_POINT, "x": 400, "y": 500, "target": 0},
		{"type": NetCommands.BUY, "seq": 3, "tick": 100, "catalog_index": 9},
	]
	var bytes := NetProtocol.encode_commands(cmds)
	var back := NetProtocol.decode_commands(bytes)
	_check_eq(back.size(), 3, "batch count")
	for i in cmds.size():
		_check_eq(back[i], cmds[i], "batch item %d" % i)


func _test_snapshot() -> void:
	var empty := NetProtocol.encode_snapshot(0, [])
	_check_eq(empty.size(), NetProtocol.SNAPSHOT_HEADER_SIZE, "empty snapshot size")
	var eback := NetProtocol.decode_snapshot(empty)
	_check_eq(int(eback.get("tick", -1)), 0, "empty snapshot tick")
	_check_eq(eback.get("records", null), [], "empty snapshot records")
	_check_eq(int(eback.get("chunk_count", -1)), 1, "empty snapshot chunk count")

	var records := [
		{
			"net_id": 65535, "kind": 0, "team": 1, "x": -32768, "y": 32767,
			"hp": 0, "max_hp": 65535, "mana_pct": 255, "level": 12, "flags": 15,
			"facing": -128, "gold": 65535, "cds": [0, 255, 12, 7],
			"data_id": 255, "max_mana": 65535, "move_speed": 65535,
		},
		{
			"net_id": 1, "kind": 1, "team": 0, "x": 0, "y": -1,
			"hp": 1, "max_hp": 1, "mana_pct": 0, "level": 1, "flags": 1,
			"facing": 127, "gold": 0, "cds": [255, 0, 0, 0],
			"data_id": 0, "max_mana": 0, "move_speed": 0,
		},
		{
			"net_id": 2, "kind": 2, "team": 1, "x": 1275, "y": -1275,
			"hp": 500, "max_hp": 1000, "mana_pct": 0, "level": 255, "flags": 5,
			"facing": 0, "gold": 0, "cds": [1, 2, 3, 4],
			"data_id": 2, "max_mana": 0, "move_speed": 76,
		},
	]
	_check_eq(NetProtocol.SNAPSHOT_RECORD_SIZE, 27, "record size")
	var bytes := NetProtocol.encode_snapshot(4294967295, records)
	_check_eq(bytes.size(), NetProtocol.SNAPSHOT_HEADER_SIZE + 3 * NetProtocol.SNAPSHOT_RECORD_SIZE, "snapshot size")
	var back := NetProtocol.decode_snapshot(bytes)
	_check_eq(int(back.get("tick", -1)), 4294967295, "snapshot tick")
	var got: Array = back.get("records", [])
	_check_eq(got.size(), records.size(), "snapshot count")
	for i in records.size():
		_check_eq(got[i], records[i], "snapshot record %d" % i)


func _test_snapshot_chunks() -> void:
	var records := _snapshot_records(70)
	var chunks := NetProtocol.encode_snapshot_chunks(7, records)
	_check_eq(chunks.size(), 2, "70 records -> 2 chunks")
	var total := 0
	for i in chunks.size():
		var bytes: PackedByteArray = chunks[i]
		_check(bytes.size() <= 1392, "chunk %d below MTU (%d B)" % [i, bytes.size()])
		_check(bytes.size() <= 1306, "chunk %d below 48-record budget (%d B)" % [i, bytes.size()])
		var meta := NetProtocol.decode_snapshot_meta(bytes)
		_check(not meta.is_empty(), "chunk %d meta decodes" % i)
		if meta.is_empty():
			continue
		_check_eq(int(meta["tick"]), 7, "chunk %d tick" % i)
		_check_eq(int(meta["chunk_index"]), i, "chunk %d index" % i)
		_check_eq(int(meta["chunk_count"]), 2, "chunk %d count" % i)
		_check_eq(bytes.size(), NetProtocol.SNAPSHOT_HEADER_SIZE
				+ int(meta["count"]) * NetProtocol.SNAPSHOT_RECORD_SIZE, "chunk %d size" % i)
		total += int(meta["count"])
	_check_eq(total, 70, "chunk record total")

	var exactly := NetProtocol.encode_snapshot_chunks(1, _snapshot_records(48))
	_check_eq(exactly.size(), 1, "48 records -> 1 chunk")
	var above := NetProtocol.encode_snapshot_chunks(1, _snapshot_records(49))
	_check_eq(above.size(), 2, "49 records -> 2 chunks")

	# Out of order reassembly.
	var asm := NetSnapshotAssembler.new()
	_check_eq(asm.push(chunks[1], 1000), PackedByteArray(), "assembler waits for chunk 0")
	var full: PackedByteArray = asm.push(chunks[0], 1010)
	_check(not full.is_empty(), "assembler completes out of order")
	var decoded := NetProtocol.decode_snapshot(full)
	_check_eq(int(decoded.get("tick", -1)), 7, "assembled tick")
	var recs: Array = decoded.get("records", [])
	_check_eq(recs.size(), 70, "assembled record count")
	_check_eq(int(recs[0].get("net_id", -1)), 0, "assembled first record")
	_check_eq(int(recs[69].get("net_id", -1)), 69, "assembled last record")
	_check_eq(asm.frames, 1, "assembler completed frame counter")

	# Duplicate chunk is harmless.
	var dup := NetSnapshotAssembler.new()
	dup.push(chunks[1], 2000)
	dup.push(chunks[1], 2001)
	_check(dup.push(chunks[0], 2002) != PackedByteArray(), "duplicate chunk tolerated")
	_check_eq(dup.frames, 1, "duplicate chunk completes once")

	# Missing chunk: timeout discards the frame, the next tick still hydrates.
	var lossy := NetSnapshotAssembler.new()
	lossy.push(chunks[0], 3000)
	lossy.expire(3000 + NetSnapshotAssembler.TIMEOUT_MS + 1)
	_check_eq(lossy.drops, 1, "missing chunk counted as a drop")
	_check_eq(lossy.pending_frames(), 0, "missing chunk freed")
	var next := NetProtocol.encode_snapshot_chunks(8, _snapshot_records(70))
	_check_eq(lossy.push(next[0], 3500), PackedByteArray(), "next frame waits for chunk 1")
	var next_full := lossy.push(next[1], 3510)
	_check(not next_full.is_empty(), "next frame completes after the loss")
	var next_decoded := NetProtocol.decode_snapshot(next_full)
	_check_eq(int(next_decoded.get("tick", -1)), 8, "post-loss tick")
	_check_eq(next_decoded.get("records", []).size(), 70, "post-loss records")

	# A complete but older frame is ignored.
	var stale := NetSnapshotAssembler.new()
	var newer := NetProtocol.encode_snapshot_chunks(10, _snapshot_records(70))
	var older := NetProtocol.encode_snapshot_chunks(9, _snapshot_records(70))
	stale.push(newer[0], 4000)
	stale.push(newer[1], 4001)
	var old_full := stale.push(older[0], 4002)
	old_full = stale.push(older[1], 4003)
	_check_eq(old_full, PackedByteArray(), "stale older tick ignored")
	_check_eq(stale.stale, 1, "stale frame counted")

	# Single chunk / empty frame keeps the chunk fields and passes through.
	var one := NetProtocol.encode_snapshot_chunks(11, _snapshot_records(5))
	_check_eq(one.size(), 1, "small frame one chunk")
	var one_meta := NetProtocol.decode_snapshot_meta(one[0])
	_check_eq(int(one_meta.get("chunk_index", -1)), 0, "small frame chunk index")
	_check_eq(int(one_meta.get("chunk_count", -1)), 1, "small frame chunk count")
	var one_out := NetSnapshotAssembler.new().push(one[0], 5000)
	_check_eq(one_out, one[0], "single chunk passes through unchanged")
	var empty_chunks := NetProtocol.encode_snapshot_chunks(12, [])
	_check_eq(empty_chunks.size(), 1, "empty frame one chunk")
	_check_eq(empty_chunks[0].size(), NetProtocol.SNAPSHOT_HEADER_SIZE, "empty chunk header only")
	_check(not NetSnapshotAssembler.new().push(empty_chunks[0], 5100).is_empty(), "empty frame completes")

	# Bad metadata.
	var bad_version := chunks[0].duplicate()
	bad_version[1] = 2
	_check_eq(NetProtocol.decode_snapshot_meta(bad_version), {}, "chunk bad version")
	var bad_count := chunks[0].duplicate()
	bad_count[9] = 0
	_check_eq(NetProtocol.decode_snapshot_meta(bad_count), {}, "chunk zero count")
	var bad_index := chunks[0].duplicate()
	bad_index[8] = 2
	_check_eq(NetProtocol.decode_snapshot_meta(bad_index), {}, "chunk index past count")
	var short_chunk := chunks[0].duplicate()
	short_chunk.resize(short_chunk.size() - 1)
	_check_eq(NetProtocol.decode_snapshot_meta(short_chunk), {}, "chunk truncated")
	_check_eq(NetProtocol.decode_snapshot(short_chunk), {}, "chunk truncated decode")
	var meta_short := chunks[0].duplicate()
	meta_short.resize(9)
	_check_eq(NetProtocol.decode_snapshot_meta(meta_short), {}, "chunk header truncated")


func _snapshot_records(count: int) -> Array:
	var out: Array = []
	for i in count:
		out.append({
			"net_id": i, "kind": 1, "team": i % 2, "x": i, "y": -i,
			"hp": 100, "max_hp": 100, "mana_pct": 0, "level": 1, "flags": 1,
			"facing": 0, "gold": 0, "cds": [0, 0, 0, 0],
			"data_id": 0, "max_mana": 0, "move_speed": 0,
		})
	return out


func _test_events() -> void:
	var ms := NetProtocol.encode_match_start(4294967295, [0, 2, 255], [1, 3])
	_check_eq(NetProtocol.event_type(ms), NetProtocol.EVENT_MATCH_START, "MATCH_START event type")
	_check_eq(NetProtocol.decode_match_start(ms), {"tick": 4294967295, "dawn": [0, 2, 255], "dusk": [1, 3]}, "MATCH_START roundtrip")
	var ms_bad := ms.duplicate()
	ms_bad[1] = 2
	_check_eq(NetProtocol.decode_match_start(ms_bad), null, "MATCH_START bad version")
	var ms_trunc := ms.duplicate()
	ms_trunc.resize(ms_trunc.size() - 1)
	_check_eq(NetProtocol.decode_match_start(ms_trunc), null, "MATCH_START truncated")

	var mo := NetProtocol.encode_match_over(1, "Dusk Heartspire destroyed")
	_check_eq(NetProtocol.event_type(mo), NetProtocol.EVENT_MATCH_OVER, "MATCH_OVER event type")
	_check_eq(NetProtocol.decode_match_over(mo), {"winner": 1, "reason": "Dusk Heartspire destroyed"}, "MATCH_OVER roundtrip")
	var mo_bad := mo.duplicate()
	mo_bad[1] = 2
	_check_eq(NetProtocol.decode_match_over(mo_bad), null, "MATCH_OVER bad version")
	var mo_trunc := mo.duplicate()
	mo_trunc.resize(mo_trunc.size() - 1)
	_check_eq(NetProtocol.decode_match_over(mo_trunc), null, "MATCH_OVER truncated")

	var cf := NetProtocol.encode_cast_fx(65535, 3, NetProtocol.CAST_KIND_AREA, -32768, 32767, -1000, 1000, 65535, 65535, 0)
	_check_eq(cf.size(), NetProtocol.EVENT_HEADER_SIZE + 18, "CAST_FX size")
	_check_eq(NetProtocol.event_type(cf), NetProtocol.EVENT_CAST_FX, "CAST_FX event type")
	_check_eq(NetProtocol.decode_cast_fx(cf), {
		"net_id": 65535, "slot": 3, "kind": NetProtocol.CAST_KIND_AREA,
		"x": -32768, "y": 32767, "dx": -1000, "dy": 1000,
		"radius": 65535, "duration_ms": 65535, "delay_ms": 0,
	}, "CAST_FX roundtrip")
	var cf_zero := NetProtocol.encode_cast_fx(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
	_check_eq(NetProtocol.decode_cast_fx(cf_zero), {
		"net_id": 0, "slot": 0, "kind": 0, "x": 0, "y": 0, "dx": 0, "dy": 0,
		"radius": 0, "duration_ms": 0, "delay_ms": 0,
	}, "CAST_FX zero")
	var cf_bad := cf.duplicate()
	cf_bad[1] = 2
	_check_eq(NetProtocol.decode_cast_fx(cf_bad), null, "CAST_FX bad version")
	var cf_trunc := cf.duplicate()
	cf_trunc.resize(cf_trunc.size() - 1)
	_check_eq(NetProtocol.decode_cast_fx(cf_trunc), null, "CAST_FX truncated")

	var shot := NetProtocol.encode_shot(65535, 0, NetProtocol.SHOT_STYLE_SIEGE, -32768, 32767)
	_check_eq(shot.size(), NetProtocol.EVENT_HEADER_SIZE + 9, "SHOT size")
	_check_eq(NetProtocol.event_type(shot), NetProtocol.EVENT_SHOT, "SHOT event type")
	_check_eq(NetProtocol.decode_shot(shot), {"src": 65535, "target": 0, "style": NetProtocol.SHOT_STYLE_SIEGE, "dx": -32768, "dy": 32767}, "SHOT roundtrip")
	var shot_homing := NetProtocol.encode_shot(1, 2, NetProtocol.SHOT_STYLE_ARROW, 0, 1000)
	_check_eq(NetProtocol.decode_shot(shot_homing), {"src": 1, "target": 2, "style": NetProtocol.SHOT_STYLE_ARROW, "dx": 0, "dy": 1000}, "SHOT homing roundtrip")
	var shot_bad := shot.duplicate()
	shot_bad[1] = 0
	_check_eq(NetProtocol.decode_shot(shot_bad), null, "SHOT bad version")
	var shot_trunc := shot.duplicate()
	shot_trunc.resize(shot_trunc.size() - 1)
	_check_eq(NetProtocol.decode_shot(shot_trunc), null, "SHOT truncated")

	var impact := NetProtocol.encode_impact(65535, -32768, 32767, NetProtocol.IMPACT_DEATH, 65535)
	_check_eq(impact.size(), NetProtocol.EVENT_HEADER_SIZE + 9, "IMPACT size")
	_check_eq(NetProtocol.event_type(impact), NetProtocol.EVENT_IMPACT, "IMPACT event type")
	_check_eq(NetProtocol.decode_impact(impact), {"src": 65535, "x": -32768, "y": 32767, "kind": NetProtocol.IMPACT_DEATH, "radius": 65535}, "IMPACT roundtrip")
	var impact_zero := NetProtocol.encode_impact(0, 0, 0, 0, 0)
	_check_eq(NetProtocol.decode_impact(impact_zero), {"src": 0, "x": 0, "y": 0, "kind": 0, "radius": 0}, "IMPACT zero")
	var impact_bad := impact.duplicate()
	impact_bad[0] = NetProtocol.EVENT_SHOT
	_check_eq(NetProtocol.decode_impact(impact_bad), null, "IMPACT wrong type")
	var impact_trunc := impact.duplicate()
	impact_trunc.resize(impact_trunc.size() - 1)
	_check_eq(NetProtocol.decode_impact(impact_trunc), null, "IMPACT truncated")

	var inv0 := NetProtocol.encode_inventory(0, [])
	_check_eq(inv0.size(), NetProtocol.EVENT_HEADER_SIZE + 3, "INVENTORY empty size")
	_check_eq(NetProtocol.event_type(inv0), NetProtocol.EVENT_INVENTORY, "INVENTORY event type")
	_check_eq(NetProtocol.decode_inventory(inv0), {"net_id": 0, "indices": []}, "INVENTORY empty roundtrip")
	var inv1 := NetProtocol.encode_inventory(65535, [0])
	_check_eq(inv1.size(), NetProtocol.EVENT_HEADER_SIZE + 4, "INVENTORY 1 size")
	_check_eq(NetProtocol.decode_inventory(inv1), {"net_id": 65535, "indices": [0]}, "INVENTORY 1 roundtrip")
	var inv6 := NetProtocol.encode_inventory(42, [0, 7, 16, 255, 128, 1])
	_check_eq(inv6.size(), NetProtocol.EVENT_HEADER_SIZE + 9, "INVENTORY 6 size")
	_check_eq(NetProtocol.decode_inventory(inv6), {"net_id": 42, "indices": [0, 7, 16, 255, 128, 1]}, "INVENTORY 6 roundtrip")
	var inv_bad := inv6.duplicate()
	inv_bad[1] = 2
	_check_eq(NetProtocol.decode_inventory(inv_bad), null, "INVENTORY bad version")
	var inv_wrong := inv6.duplicate()
	inv_wrong[0] = NetProtocol.EVENT_KILL
	_check_eq(NetProtocol.decode_inventory(inv_wrong), null, "INVENTORY wrong type")
	var inv_trunc := inv6.duplicate()
	inv_trunc.resize(inv_trunc.size() - 1)
	_check_eq(NetProtocol.decode_inventory(inv_trunc), null, "INVENTORY truncated")
	var inv_count := inv6.duplicate()
	inv_count[4] = 7
	_check_eq(NetProtocol.decode_inventory(inv_count), null, "INVENTORY count past end")

	var kill := NetProtocol.encode_kill(65535, 0)
	_check_eq(NetProtocol.event_type(kill), NetProtocol.EVENT_KILL, "KILL event type")
	_check_eq(NetProtocol.decode_kill(kill), {"killer": 65535, "victim": 0}, "KILL roundtrip")
	var kill_bad := kill.duplicate()
	kill_bad[1] = 9
	_check_eq(NetProtocol.decode_kill(kill_bad), null, "KILL bad version")
	var kill_trunc := kill.duplicate()
	kill_trunc.resize(kill_trunc.size() - 1)
	_check_eq(NetProtocol.decode_kill(kill_trunc), null, "KILL truncated")

	_check_eq(NetProtocol.decode_kill(NetProtocol.encode_cast_fx(1, 0, 0, 0, 0, 0, 0, 0, 0, 0)), null, "event type mismatch")
	_check_eq(NetProtocol.decode_shot(NetProtocol.encode_impact(1, 0, 0, 0, 0)), null, "SHOT rejects IMPACT")
	_check_eq(NetProtocol.decode_impact(NetProtocol.encode_shot(1, 0, 0, 0, 0)), null, "IMPACT rejects SHOT")
	_check_eq(NetProtocol.event_type(_bytes([0x99, 1])), -1, "unknown event type")


func _test_lobby_messages() -> void:
	var w := NetProtocol.encode_welcome(3, 3, false, 0xDEADBEEF)
	_check_eq(w.size(), 9, "WELCOME size")
	_check_eq(w.decode_u8(0), NetProtocol.LOBBY_MSG_WELCOME, "WELCOME type")
	_check_eq(NetProtocol.decode_welcome(w), {
		"player_id": 3, "slot": 3, "is_host": false, "token": 0xDEADBEEF,
	}, "WELCOME roundtrip")
	var w_host := NetProtocol.encode_welcome(0, 0, true, 0xFFFFFFFF)
	_check_eq(NetProtocol.decode_welcome(w_host), {
		"player_id": 0, "slot": 0, "is_host": true, "token": 0xFFFFFFFF,
	}, "WELCOME host + max token")
	var w_zero := NetProtocol.encode_welcome(255, 255, false, 0)
	_check_eq(NetProtocol.decode_welcome(w_zero), {
		"player_id": 255, "slot": 255, "is_host": false, "token": 0,
	}, "WELCOME bounds")
	var w_bad := w.duplicate()
	w_bad[1] = 2
	_check_eq(NetProtocol.decode_welcome(w_bad), null, "WELCOME bad version")
	var w_legacy := NetProtocol.encode_welcome(4, 4, false, 0)
	w_legacy.resize(5)
	_check_eq(NetProtocol.decode_welcome(w_legacy), {
		"player_id": 4, "slot": 4, "is_host": false, "token": 0,
	}, "WELCOME legacy 5-byte layout")
	for cut in [1, 6, 8]:
		var w_trunc := w.duplicate()
		w_trunc.resize(cut)
		_check_eq(NetProtocol.decode_welcome(w_trunc), null, "WELCOME truncated at %d" % cut)

	var j := NetProtocol.encode_join("abc.def-_123")
	_check_eq(j.size(), 4 + 12, "JOIN size")
	_check_eq(NetProtocol.decode_join(j), {"ticket": "abc.def-_123"}, "JOIN roundtrip")
	var j_bad := j.duplicate()
	j_bad[1] = 9
	_check_eq(NetProtocol.decode_join(j_bad), null, "JOIN bad version")
	var j_trunc := j.duplicate()
	j_trunc.resize(j.size() - 1)
	_check_eq(NetProtocol.decode_join(j_trunc), null, "JOIN truncated payload")
	var j_short := j.duplicate()
	j_short.resize(3)
	_check_eq(NetProtocol.decode_join(j_short), null, "JOIN truncated header")

	var r := NetProtocol.encode_resume(0xDEADBEEF)
	_check_eq(r.size(), 6, "RESUME size")
	_check_eq(NetProtocol.decode_resume(r), {"token": 0xDEADBEEF}, "RESUME roundtrip")
	_check_eq(NetProtocol.decode_resume(NetProtocol.encode_resume(0)), {"token": 0}, "RESUME zero")
	_check_eq(NetProtocol.decode_resume(NetProtocol.encode_resume(0xFFFFFFFF)), {"token": 0xFFFFFFFF}, "RESUME max")
	var r_bad := r.duplicate()
	r_bad[1] = 9
	_check_eq(NetProtocol.decode_resume(r_bad), null, "RESUME bad version")
	for cut in [2, 5]:
		var r_trunc := r.duplicate()
		r_trunc.resize(cut)
		_check_eq(NetProtocol.decode_resume(r_trunc), null, "RESUME truncated at %d" % cut)

	var ok := NetProtocol.encode_resume_ok(7, 1, 0x01020304)
	_check_eq(ok.size(), 8, "RESUME_OK size")
	_check_eq(NetProtocol.decode_resume_ok(ok), {"slot": 7, "team": 1, "token": 0x01020304}, "RESUME_OK roundtrip")
	var ok_bad := ok.duplicate()
	ok_bad[1] = 0
	_check_eq(NetProtocol.decode_resume_ok(ok_bad), null, "RESUME_OK bad version")
	var ok_trunc := ok.duplicate()
	ok_trunc.resize(7)
	_check_eq(NetProtocol.decode_resume_ok(ok_trunc), null, "RESUME_OK truncated")

	for code in [NetProtocol.RESUME_FAIL_UNKNOWN, NetProtocol.RESUME_FAIL_EXPIRED, 255]:
		var f := NetProtocol.encode_resume_fail(code)
		_check_eq(f.size(), 3, "RESUME_FAIL size code=%d" % code)
		_check_eq(NetProtocol.decode_resume_fail(f), {"code": code}, "RESUME_FAIL roundtrip code=%d" % code)
	var f_bad := NetProtocol.encode_resume_fail(1)
	f_bad[1] = 2
	_check_eq(NetProtocol.decode_resume_fail(f_bad), null, "RESUME_FAIL bad version")
	var f_trunc := NetProtocol.encode_resume_fail(1)
	f_trunc.resize(2)
	_check_eq(NetProtocol.decode_resume_fail(f_trunc), null, "RESUME_FAIL truncated")
	_check_eq(NetProtocol.decode_resume_ok(NetProtocol.encode_resume_fail(1)), null, "RESUME_OK rejects FAIL")
	_check_eq(NetProtocol.decode_resume(NetProtocol.encode_resume_ok(0, 0, 0)), null, "RESUME rejects OK")


func _test_invalid_packets() -> void:
	_check_eq(NetProtocol.decode_command(PackedByteArray()), {}, "empty command rejected")
	_check_eq(NetProtocol.decode_command(_bytes([1, 2, 3, 4, 5])), {}, "truncated header rejected")
	_check_eq(NetProtocol.decode_command(_bytes([0, 0, 0, 0, 0, 0])), {}, "unknown type rejected")
	var cast := NetProtocol.encode_command({"type": NetCommands.CAST, "seq": 1, "tick": 1, "slot": 0, "aim": 0, "x": 0, "y": 0, "target": 0})
	cast.resize(cast.size() - 1)
	_check_eq(NetProtocol.decode_command(cast), {}, "truncated payload rejected")

	_check_eq(NetProtocol.decode_snapshot(PackedByteArray()), {}, "empty snapshot rejected")
	var snap := NetProtocol.encode_snapshot(1, [])
	var bad_magic := snap.duplicate()
	bad_magic[0] = 0
	_check_eq(NetProtocol.decode_snapshot(bad_magic), {}, "bad magic rejected")
	var bad_version := snap.duplicate()
	bad_version[1] = 2
	_check_eq(NetProtocol.decode_snapshot(bad_version), {}, "bad version rejected")
	var truncated := NetProtocol.encode_snapshot(1, [{"net_id": 1, "kind": 1, "team": 0, "x": 0, "y": 0, "hp": 1, "max_hp": 1, "mana_pct": 0, "level": 1, "flags": 1, "facing": 0, "gold": 0, "cds": [0, 0, 0, 0]}])
	truncated.resize(truncated.size() - 1)
	_check_eq(NetProtocol.decode_snapshot(truncated), {}, "truncated snapshot rejected")

	var one := NetProtocol.encode_command({"type": NetCommands.STOP, "seq": 1, "tick": 1})
	var with_garbage := one.duplicate()
	with_garbage.append_array(_bytes([9, 9, 9]))
	_check_eq(NetProtocol.decode_commands(with_garbage).size(), 1, "batch stops at garbage")


func _test_validation_and_helpers() -> void:
	_check(NetCommands.validate({"type": NetCommands.MOVE, "seq": 0, "tick": 0, "dx": 1000, "dy": -1000}), "validate move")
	_check(not NetCommands.validate({"type": NetCommands.MOVE, "seq": 0, "tick": 0, "dx": 1001, "dy": 0}), "reject large move")
	_check(not NetCommands.validate({"type": NetCommands.MOVE, "seq": -1, "tick": 0, "dx": 0, "dy": 0}), "reject bad seq")
	_check(not NetCommands.validate({"type": NetCommands.MOVE, "seq": 256, "tick": 0, "dx": 0, "dy": 0}), "reject large seq")
	_check(not NetCommands.validate({"type": NetCommands.MOVE, "seq": 0, "tick": -1, "dx": 0, "dy": 0}), "reject negative tick")
	_check(not NetCommands.validate({"type": 99, "seq": 0, "tick": 0}), "reject unknown type")
	_check(NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 3, "aim": 3, "x": -32768, "y": 32767, "target": 65535}), "validate cast")
	_check(not NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 4, "aim": 0, "x": 0, "y": 0, "target": 0}), "reject cast slot")
	_check(not NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 0, "aim": 4, "x": 0, "y": 0, "target": 0}), "reject cast aim")
	_check(NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 3, "aim": NetCommands.AIM_DIR, "x": -1000, "y": 1000, "target": 0}), "validate dir aim")
	_check(not NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 0, "aim": NetCommands.AIM_DIR, "x": 1001, "y": 0, "target": 0}), "reject large dir aim")
	_check(not NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 0, "aim": NetCommands.AIM_NONE, "x": 1, "y": 0, "target": 0}), "reject nonzero none aim")
	_check(not NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 0, "aim": NetCommands.AIM_DIR, "x": 0, "y": 1000, "target": 7}), "reject dir aim with target")
	_check(not NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 0, "aim": NetCommands.AIM_POINT, "x": 0, "y": 0, "target": 7}), "reject point aim with target")
	_check(not NetCommands.validate({"type": NetCommands.CAST, "seq": 0, "tick": 0, "slot": 0, "aim": NetCommands.AIM_TARGET, "x": 0, "y": 0, "target": 0}), "reject target aim without target")
	_check(NetCommands.validate({"type": NetCommands.ITEM, "seq": 0, "tick": 0, "slot": 5, "aim": NetCommands.AIM_POINT, "x": -32768, "y": 32767, "target": 0}), "validate point aim")
	_check(not NetCommands.validate({"type": NetCommands.BUY, "seq": 0, "tick": 0, "catalog_index": 256}), "reject buy index")
	_check(not NetCommands.validate({"type": NetCommands.SKILL_UP, "seq": 0, "tick": 0, "slot": 4}), "reject skill slot")
	_check(not NetCommands.validate({"type": NetCommands.ATTACK, "seq": 0, "tick": 0, "target_net_id": 65536}), "reject attack target")

	_check_eq(NetCommands.command_size(NetCommands.MOVE), 10, "MOVE size")
	_check_eq(NetCommands.command_size(NetCommands.ATTACK), 8, "ATTACK size")
	_check_eq(NetCommands.command_size(NetCommands.STOP), 6, "STOP size")
	_check_eq(NetCommands.command_size(NetCommands.CAST), 14, "CAST size")
	_check_eq(NetCommands.command_size(NetCommands.ITEM), 14, "ITEM size")
	_check_eq(NetCommands.command_size(NetCommands.BUY), 7, "BUY size")
	_check_eq(NetCommands.command_size(NetCommands.SKILL_UP), 7, "SKILL_UP size")

	_check_eq(NetCommands.quantize_pos(Vector2(100.0, -200.0)), Vector2i(25, -50), "quantize pos")
	_check_eq(NetCommands.dequantize_pos(25, -50), Vector2(100.0, -200.0), "dequantize pos")
	_check_eq(NetCommands.quantize_move(Vector2.RIGHT), Vector2i(1000, 0), "quantize move")
	_check(NetCommands.move_vector(1000, 0).is_equal_approx(Vector2.RIGHT), "move vector unit")
	_check(NetCommands.move_vector(3000, 4000).is_equal_approx(Vector2(0.6, 0.8)), "move vector normalized")
	_check_eq(NetCommands.move_vector(0, 0), Vector2.ZERO, "move vector zero")
	_check_eq(NetCommands.quantize_dir(Vector2(3, 4)), Vector2i(600, 800), "quantize dir normalizes")
	_check_eq(NetCommands.quantize_dir(Vector2.ZERO), Vector2i.ZERO, "quantize dir zero")
	_check(NetCommands.dir_vector(-600, 800).is_equal_approx(Vector2(-0.6, 0.8)), "dir vector negative")
	_check(NetCommands.dir_vector(2500, 0).is_equal_approx(Vector2.RIGHT), "dir vector tolerates length")
	_check_eq(NetCommands.dir_vector(0, 0), Vector2.ZERO, "dir vector zero")

	for i in 5:
		_check_eq(NetCommands.rate_ok(i), i < NetCommands.MAX_PER_TICK, "rate_ok %d" % i)
	_check(NetCommands.is_expired({"tick": 10}, 5000), "expired old")
	_check(not NetCommands.is_expired({"tick": 5000}, 5000), "fresh command")
	_check(NetCommands.is_expired({"tick": 6000}, 5000), "expired future")


func _bytes(values: Array) -> PackedByteArray:
	var b := PackedByteArray()
	for v in values:
		b.append(int(v))
	return b
