class_name JoinTicket
extends RefCounted
## Opaque match ticket that lets a room honour the directory's team assignment.
##
## The directory and every room share the same `secret` (see docs/net/ROOMS.md). A ticket is
## base64url(payload + "|" + hex(hmac_sha256(secret, payload))) where
##
##   payload = room_id|client_id|team|exp
##
## `exp` is a unix timestamp in seconds. The room validates the signature, its own room id and
## the expiry before HELLO, then reserves a slot in the requested half. Room-less / direct-IP
## clients never send JOIN, so the old free-slot behaviour is untouched.

const TTL_S := 1800
const TEAM_SIZE := 5


## Returns the opaque ticket string.
static func encode(secret: String, room_id: String, client_id: String, team: int, exp: int) -> String:
	var body := payload(room_id, client_id, team, exp)
	var mac := _hmac_hex(secret, body)
	return b64url_encode((body + "|" + mac).to_utf8_buffer())


static func payload(room_id: String, client_id: String, team: int, exp: int) -> String:
	return "%s|%s|%d|%d" % [room_id, client_id, clampi(team, 0, 1), exp]


## Validates a ticket for `room_id`. Returns:
##   {"ok": true, "client_id": String, "team": int, "exp": int}
##   {"ok": false, "reason": "malformed"|"bad_mac"|"wrong_room"|"expired"|"no_secret"}
static func validate(secret: String, room_id: String, ticket: String, now: int = 0) -> Dictionary:
	if secret == "":
		return {"ok": false, "reason": "no_secret"}
	var raw := b64url_decode(ticket)
	if raw.is_empty():
		return {"ok": false, "reason": "malformed"}
	var text := raw.get_string_from_utf8()
	var split := text.rfind("|")
	if split <= 0 or split >= text.length() - 1:
		return {"ok": false, "reason": "malformed"}
	var body := text.substr(0, split)
	var mac := text.substr(split + 1)
	var parts := body.split("|")
	if parts.size() != 4:
		return {"ok": false, "reason": "malformed"}
	var got_room := parts[0]
	var client_id := parts[1]
	var team_s := parts[2]
	var exp_s := parts[3]
	if not team_s.is_valid_int() or not exp_s.is_valid_int():
		return {"ok": false, "reason": "malformed"}
	var team := int(team_s)
	var exp := int(exp_s)
	if not _mac_equal(mac, _hmac_hex(secret, body)):
		return {"ok": false, "reason": "bad_mac"}
	if got_room != room_id:
		return {"ok": false, "reason": "wrong_room"}
	if team < 0 or team > 1 or client_id == "":
		return {"ok": false, "reason": "malformed"}
	var t := now if now > 0 else int(Time.get_unix_time_from_system())
	if exp <= t:
		return {"ok": false, "reason": "expired"}
	return {"ok": true, "client_id": client_id, "team": team, "exp": exp}


static func b64url_encode(raw: PackedByteArray) -> String:
	var s := Marshalls.raw_to_base64(raw)
	return s.replace("+", "-").replace("/", "_").replace("=", "")


static func b64url_decode(text: String) -> PackedByteArray:
	var s := text.strip_edges().replace("-", "+").replace("_", "/")
	while s.length() % 4 != 0:
		s += "="
	return Marshalls.base64_to_raw(s)


static func _hmac_hex(secret: String, body: String) -> String:
	var crypto := Crypto.new()
	var digest := crypto.hmac_digest(HashingContext.HASH_SHA256,
			secret.to_utf8_buffer(), body.to_utf8_buffer())
	return digest.hex_encode()


static func _mac_equal(a: String, b: String) -> bool:
	if a.length() != b.length():
		return false
	var diff := 0
	for i in a.length():
		diff |= a.unicode_at(i) ^ b.unicode_at(i)
	return diff == 0
