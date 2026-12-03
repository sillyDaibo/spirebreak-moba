extends SceneTree
## Headless ENet load generator for the Spirebreak dedicated server.
##
##   godot --headless --path . -s tools/load_test.gd -- clients=10 host=127.0.0.1 port=27015
##
## Every simulated client owns its own MultiplayerAPI + ENetMultiplayerPeer, so one
## process can hold many independent connections. Reports connection success rate,
## connect time, ENet RTT and byte/packet counters.
##
## transport=api (default) uses MultiplayerAPI.send_bytes()/peer_packet, the same raw
## packet path a Godot client uses. transport=raw polls the ENet peer directly for
## servers that call multiplayer_peer.put_packet() and read get_packet() themselves.
##
## TODO(net): the command payload is a MOVE stub from docs/net/NETWORK_PLAN.md §5.
## TODO(net): snapshots are only header-checked (magic/version/tick/count); the full
##            22-byte record decoder lands with workstream A's protocol.gd.
## TODO(net): no lobby/hero-select handshake yet; connect + steady packets only.

const SNAPSHOT_MAGIC := 0x53
const CMD_MOVE := 1

var opts := {
	"clients": "10",
	"host": "127.0.0.1",
	"port": "27015",
	"duration": "30",
	"rate": "20",
	"timeout": "10",
	"min-success": "1.0",
	"transport": "api",
}

var clients: Array[Dictionary] = []
var rtt_samples: Array[float] = []
var started_ms := 0
var last_report_ms := 0
var last_rtt_ms := 0
var finished := false
var connect_attempts := 0
var connected_ever := 0
var connect_failures := 0
var disconnects := 0


func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		var kv := a.split("=", true, 1)
		if kv.size() == 2 and opts.has(kv[0]):
			opts[kv[0]] = kv[1]

	var count := maxi(0, int(opts["clients"]))
	var host: String = str(opts["host"])
	var port := int(opts["port"])
	var transport: String = str(opts["transport"])
	if count == 0:
		push_error("load_test: clients must be >= 1")
		quit(2)
		return
	if transport != "api" and transport != "raw":
		push_error("load_test: transport must be 'api' or 'raw'")
		quit(2)
		return

	started_ms = Time.get_ticks_msec()
	last_report_ms = started_ms
	last_rtt_ms = started_ms
	print("LOADTEST start clients=%d target=%s:%d duration=%ss rate=%sHz timeout=%ss transport=%s" %
			[count, host, port, opts["duration"], opts["rate"], opts["timeout"], transport])

	for i in count:
		_spawn_client(i, host, port)


func _spawn_client(index: int, host: String, port: int) -> void:
	var api := MultiplayerAPI.create_default_interface() as SceneMultiplayer
	var peer := ENetMultiplayerPeer.new()
	var err := peer.create_client(host, port)
	if err != OK:
		connect_attempts += 1
		connect_failures += 1
		push_error("load_test: client %d create_client failed (%s)" % [index, error_string(err)])
		return

	api.multiplayer_peer = peer
	var c := {
		"id": index,
		"api": api,
		"peer": peer,
		"status": "connecting", # connecting | connected | failed | disconnected | closed
		"connect_start_ms": Time.get_ticks_msec(),
		"connect_ms": -1,
		"seq": 0,
		"tick": 0,
		"last_send_ms": 0,
		"tx_bytes": 0,
		"rx_bytes": 0,
		"tx_packets": 0,
		"rx_packets": 0,
		"rx_snapshots": 0,
		"send_errors": 0,
		"last_server_tick": 0,
		"last_snapshot_entities": 0,
	}

	if opts["transport"] == "api":
		# SceneMultiplayer needs a root node before it will decode incoming packets.
		api.set_root_path(^"/root")
		api.connected_to_server.connect(_on_connected.bind(c))
		api.connection_failed.connect(_on_connection_failed.bind(c))
		api.server_disconnected.connect(_on_server_disconnected.bind(c))
		api.peer_packet.connect(_on_peer_packet.bind(c))

	clients.append(c)
	connect_attempts += 1


func _process(_delta: float) -> bool:
	if finished:
		return true

	var now := Time.get_ticks_msec()
	var duration_ms := int(float(opts["duration"]) * 1000.0)
	var send_interval_ms := int(1000.0 / maxf(1.0, float(opts["rate"])))
	var timeout_ms := int(float(opts["timeout"]) * 1000.0)

	for c in clients:
		if c["status"] == "closed" or c["status"] == "failed" or c["status"] == "disconnected":
			continue
		var api: SceneMultiplayer = c["api"]
		var peer: ENetMultiplayerPeer = c["peer"]
		if opts["transport"] == "api":
			api.poll()
		else:
			peer.poll()
			_read_packets(c, peer)

		var status := peer.get_connection_status()
		if status == MultiplayerPeer.CONNECTION_CONNECTED:
			if c["status"] == "connecting":
				c["status"] = "connected"
				c["connect_ms"] = now - int(c["connect_start_ms"])
				connected_ever += 1
			if c["status"] == "connected" and now - int(c["last_send_ms"]) >= send_interval_ms:
				_send_command(c, now)
		elif status == MultiplayerPeer.CONNECTION_DISCONNECTED:
			if c["status"] == "connecting":
				_fail_client(c, "connection_failed")
			elif c["status"] == "connected":
				c["status"] = "disconnected"
				disconnects += 1

		if c["status"] == "connecting" and now - int(c["connect_start_ms"]) > timeout_ms:
			_fail_client(c, "timeout")

	if now - last_rtt_ms >= 250:
		last_rtt_ms = now
		_sample_rtt(now)

	if now - last_report_ms >= 1000:
		last_report_ms = now
		_print_progress(now)

	if now - started_ms >= duration_ms:
		_finish(now)
		return true
	return false


func _send_command(c: Dictionary, now: int) -> void:
	var seq := int(c["seq"])
	var tick := int(c["tick"])
	var packet := _build_move_command(seq, tick)
	var err := ERR_UNCONFIGURED
	if opts["transport"] == "api":
		var api: SceneMultiplayer = c["api"]
		err = api.send_bytes(packet, 1, MultiplayerPeer.TRANSFER_MODE_UNRELIABLE)
	else:
		var peer: ENetMultiplayerPeer = c["peer"]
		peer.set_target_peer(1)
		peer.set_transfer_channel(0)
		peer.set_transfer_mode(MultiplayerPeer.TRANSFER_MODE_UNRELIABLE)
		err = peer.put_packet(packet)
	if err == OK:
		c["tx_bytes"] = int(c["tx_bytes"]) + packet.size()
		c["tx_packets"] = int(c["tx_packets"]) + 1
	else:
		c["send_errors"] = int(c["send_errors"]) + 1
	c["seq"] = (seq + 1) & 0xFF
	c["tick"] = tick + 1
	c["last_send_ms"] = now


## docs/net/NETWORK_PLAN.md §5: u8 type, u8 seq, u32 tick, i16 dx, i16 dy.
## The direction walks a slow circle so the server sees changing input.
func _build_move_command(seq: int, tick: int) -> PackedByteArray:
	var p := PackedByteArray()
	p.resize(10)
	var angle := float(tick) * 0.05
	p.encode_u8(0, CMD_MOVE)
	p.encode_u8(1, seq & 0xFF)
	p.encode_u32(2, tick)
	p.encode_s16(6, int(cos(angle) * 1000.0))
	p.encode_s16(8, int(sin(angle) * 1000.0))
	return p


func _on_connected(c: Dictionary) -> void:
	if c["status"] != "connecting":
		return
	c["status"] = "connected"
	c["connect_ms"] = Time.get_ticks_msec() - int(c["connect_start_ms"])
	connected_ever += 1


func _on_connection_failed(c: Dictionary) -> void:
	if c["status"] == "connecting":
		_fail_client(c, "connection_failed")


func _on_server_disconnected(c: Dictionary) -> void:
	if c["status"] == "connected":
		c["status"] = "disconnected"
		disconnects += 1


func _on_peer_packet(_peer_id: int, packet: PackedByteArray, c: Dictionary) -> void:
	_count_payload(c, packet, 0)


func _read_packets(c: Dictionary, peer: ENetMultiplayerPeer) -> void:
	while peer.get_available_packet_count() > 0:
		var packet := peer.get_packet()
		var off := 0
		# Tolerate SceneMultiplayer's 1-byte NETWORK_COMMAND_RAW prefix (0x03) if the
		# server uses MultiplayerAPI.send_bytes() instead of a direct peer put_packet().
		if packet.size() >= 2 and packet[0] == 0x03 and packet[1] == SNAPSHOT_MAGIC:
			off = 1
		_count_payload(c, packet, off)


func _count_payload(c: Dictionary, packet: PackedByteArray, off: int) -> void:
	c["rx_bytes"] = int(c["rx_bytes"]) + packet.size()
	c["rx_packets"] = int(c["rx_packets"]) + 1
	if packet.size() >= off + 8 and packet[off] == SNAPSHOT_MAGIC:
		c["rx_snapshots"] = int(c["rx_snapshots"]) + 1
		c["last_server_tick"] = packet.decode_u32(off + 2)
		c["last_snapshot_entities"] = packet.decode_u16(off + 6)


func _fail_client(c: Dictionary, reason: String) -> void:
	if c["status"] == "failed":
		return
	c["status"] = "failed"
	c["reason"] = reason
	connect_failures += 1
	var peer: ENetMultiplayerPeer = c["peer"]
	peer.close()


func _sample_rtt(now: int) -> void:
	for c in clients:
		if c["status"] != "connected":
			continue
		var peer: ENetMultiplayerPeer = c["peer"]
		var ep: ENetPacketPeer = peer.get_peer(1)
		if ep == null:
			continue
		if ep.get_state() == ENetPacketPeer.STATE_CONNECTED:
			ep.ping()
			var rtt := ep.get_statistic(ENetPacketPeer.PEER_ROUND_TRIP_TIME)
			if rtt > 0.0:
				rtt_samples.append(rtt)


func _print_progress(now: int) -> void:
	var counts := {"connected": 0, "connecting": 0, "failed": 0, "disconnected": 0, "closed": 0}
	var tx := 0
	var rx := 0
	for c in clients:
		counts[c["status"]] = int(counts.get(c["status"], 0)) + 1
		tx += int(c["tx_bytes"])
		rx += int(c["rx_bytes"])
	print("LOADTEST t=%5.1fs connected=%d connecting=%d failed=%d disconnected=%d tx=%dB rx=%dB rtt_avg=%s" % [
		(now - started_ms) / 1000.0, counts["connected"], counts["connecting"], counts["failed"],
		counts["disconnected"], tx, rx, _rtt_text()])


func _finish(now: int) -> void:
	if finished:
		return
	finished = true
	var tx := 0
	var rx := 0
	var txp := 0
	var rxp := 0
	var snapshots := 0
	var send_errors := 0
	var connect_times: Array[float] = []
	for c in clients:
		tx += int(c["tx_bytes"])
		rx += int(c["rx_bytes"])
		txp += int(c["tx_packets"])
		rxp += int(c["rx_packets"])
		snapshots += int(c["rx_snapshots"])
		send_errors += int(c["send_errors"])
		if int(c["connect_ms"]) >= 0:
			connect_times.append(float(c["connect_ms"]))
		var peer: ENetMultiplayerPeer = c["peer"]
		peer.close()
		c["status"] = "closed"

	var success_rate := float(connected_ever) / float(maxi(1, connect_attempts))
	var elapsed := (now - started_ms) / 1000.0
	var ct := _float_stats(connect_times)
	var rtt := _float_stats(rtt_samples)
	print("LOADTEST summary clients=%d attempts=%d connected=%d failed=%d disconnected=%d success=%.1f%%" % [
		clients.size(), connect_attempts, connected_ever, connect_failures, disconnects, success_rate * 100.0])
	print("LOADTEST connect_ms min=%.1f avg=%.1f p95=%.1f max=%.1f" %
			[ct["min"], ct["avg"], ct["p95"], ct["max"]])
	print("LOADTEST rtt_ms samples=%d min=%.1f avg=%.1f p95=%.1f max=%.1f" %
			[rtt_samples.size(), rtt["min"], rtt["avg"], rtt["p95"], rtt["max"]])
	print("LOADTEST traffic tx=%dB (%d pkt) rx=%dB (%d pkt) snapshots=%d send_errors=%d duration=%.1fs" % [
		tx, txp, rx, rxp, snapshots, send_errors, elapsed])
	print("LOADTEST RESULT success_rate=%.3f connected=%d/%d elapsed=%.1fs" %
			[success_rate, connected_ever, connect_attempts, elapsed])

	var min_success := float(opts["min-success"])
	quit(0 if success_rate + 0.0001 >= min_success else 1)


func _float_stats(values: Array[float]) -> Dictionary:
	if values.is_empty():
		return {"min": 0.0, "avg": 0.0, "p95": 0.0, "max": 0.0}
	var sorted := values.duplicate()
	sorted.sort()
	var total := 0.0
	for v in sorted:
		total += v
	var idx := clampi(int(ceil(float(sorted.size()) * 0.95)) - 1, 0, sorted.size() - 1)
	return {"min": sorted[0], "avg": total / float(sorted.size()), "p95": sorted[idx], "max": sorted[sorted.size() - 1]}


func _rtt_text() -> String:
	var s := _float_stats(rtt_samples)
	return "%.1f/%.1f/%.1f" % [s["avg"], s["p95"], s["max"]]
