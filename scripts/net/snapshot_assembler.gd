extends RefCounted
## Reassembles chunked snapshots (docs/net/NETWORK_PLAN.md section 6).
##
## The server splits one authoritative frame into datagrams of at most
## NetProtocol.SNAPSHOT_CHUNK_RECORDS records. Chunks may arrive out of order, duplicated or
## not at all (unreliable transport). A frame whose chunks do not all arrive within
## TIMEOUT_MS is dropped and counted; the next frame is independent.

const TIMEOUT_MS := 250
## Bound memory if the peer stalls: at 20 Hz this holds at most ~200 ms of frames.
const MAX_PENDING := 8

## Completed frames emitted.
var frames := 0
## Frames abandoned incomplete after TIMEOUT_MS (one lost chunk = one drop).
var drops := 0
## Complete frames ignored because a newer tick was already delivered.
var stale := 0

var _pending: Dictionary = {}
var _last_tick := -1
var _stale_tick := -1
var _order: Array = []


## Clears pending chunks and the delivered-tick watermark (used on reconnect).
func reset() -> void:
	_pending.clear()
	_order.clear()
	_last_tick = -1
	_stale_tick = -1


## Drops every incomplete frame older than TIMEOUT_MS. Call once per client frame.
func expire(now_ms: int) -> void:
	if _order.is_empty():
		return
	var keep: Array = []
	for tick in _order:
		var entry: Dictionary = _pending.get(tick, {})
		if entry.is_empty() or now_ms - int(entry["first_ms"]) >= TIMEOUT_MS:
			if not entry.is_empty():
				drops += 1
			_pending.erase(tick)
		else:
			keep.append(tick)
	_order = keep


## Feeds one received snapshot datagram. Returns a single-chunk snapshot packet (ready for
## Arena.hydrate_snapshot) when this completes a frame, otherwise an empty array.
func push(bytes: PackedByteArray, now_ms: int) -> PackedByteArray:
	var meta := NetProtocol.decode_snapshot_meta(bytes)
	if meta.is_empty():
		return PackedByteArray()
	var tick := int(meta["tick"])
	var count := int(meta["chunk_count"])
	var index := int(meta["chunk_index"])
	if count == 1:
		# Fast path: a single-datagram frame is already a complete consolidated packet.
		if tick <= _last_tick:
			_note_stale(tick)
			return PackedByteArray()
		_last_tick = tick
		_stale_tick = -1
		frames += 1
		return bytes

	if tick <= _last_tick:
		_note_stale(tick)
		return PackedByteArray()
	var entry: Dictionary = _pending.get(tick, {})
	if entry.is_empty():
		entry = {"count": count, "first_ms": now_ms, "parts": {}}
		_pending[tick] = entry
		_order.append(tick)
	elif int(entry["count"]) != count:
		# Inconsistent server frame: restart it from this chunk.
		entry["count"] = count
		entry["parts"] = {}
		entry["first_ms"] = now_ms
	var parts: Dictionary = entry["parts"]
	if not parts.has(index):
		parts[index] = bytes
	if parts.size() < int(entry["count"]):
		while _order.size() > MAX_PENDING:
			var oldest := int(_order.pop_front())
			if _pending.has(oldest):
				_pending.erase(oldest)
				drops += 1
		return PackedByteArray()

	# Complete: concatenate records in chunk order and hand back one consolidated packet.
	var records: Array = []
	for i in int(entry["count"]):
		var part: PackedByteArray = parts.get(i, PackedByteArray())
		if part.is_empty():
			# Cannot happen with parts.size() == count, but keep the path safe.
			_pending.erase(tick)
			_order.erase(tick)
			drops += 1
			return PackedByteArray()
		var decoded := NetProtocol.decode_snapshot(part)
		if decoded.is_empty():
			_pending.erase(tick)
			_order.erase(tick)
			drops += 1
			return PackedByteArray()
		records.append_array(decoded["records"])
	_pending.erase(tick)
	_order.erase(tick)
	_last_tick = tick
	_stale_tick = -1
	frames += 1
	return NetProtocol.encode_snapshot(tick, records)


## Counts each abandoned frame once, even when several chunks of it still arrive.
func _note_stale(tick: int) -> void:
	if tick != _stale_tick:
		_stale_tick = tick
		stale += 1


func pending_frames() -> int:
	return _pending.size()


func last_tick() -> int:
	return _last_tick
