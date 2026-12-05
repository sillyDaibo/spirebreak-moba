class_name NetCrypto
extends RefCounted
## Password hashing / challenge-response primitives for the directory accounts.
##
## PBKDF2-HMAC-SHA256 and HMAC-SHA256 are implemented here in GDScript on top of
## HashingContext (the SHA-256 primitive is built into the engine). Keeping the KDF on the
## client means the password itself never goes over the wire, and the directory only sees a
## verifier. This is an MVP: everything is still plain HTTP, see docs/net/ROOMS.md.
##
##   var k := NetCrypto.pbkdf2_sha256(password, "spirebreak:name:" + salt, NetCrypto.ITERATIONS, 32)
##   var proof := NetCrypto.proof_hex(k.hex_encode(), nonce)

const ITERATIONS := 20000
const DK_LEN := 32
const SALT_PREFIX := "spirebreak:"
const BLOCK_SIZE := 64


## k = PBKDF2-HMAC-SHA256(password, salt, iterations, dk_len).
static func pbkdf2_sha256(password: String, salt: String, iterations: int, dk_len: int) -> PackedByteArray:
	var pads := _prf_pads(password.to_utf8_buffer())
	var salt_bytes := salt.to_utf8_buffer()
	var out := PackedByteArray()
	var block := 1
	while out.size() < dk_len:
		var msg := salt_bytes.duplicate()
		msg.append((block >> 24) & 0xFF)
		msg.append((block >> 16) & 0xFF)
		msg.append((block >> 8) & 0xFF)
		msg.append(block & 0xFF)
		var u := _prf(pads, msg)
		var t := u.duplicate()
		for i in maxi(0, iterations - 1):
			u = _prf(pads, u)
			for j in DK_LEN:
				t[j] = t[j] ^ u[j]
		out.append_array(t)
		block += 1
	return out.slice(0, dk_len)


## HMAC-SHA256 over raw bytes. `key` may be any length.
static func hmac_sha256(key: PackedByteArray, message: PackedByteArray) -> PackedByteArray:
	return _prf(_prf_pads(key), message)


static func hmac_hex(key: PackedByteArray, message: PackedByteArray) -> String:
	return hmac_sha256(key, message).hex_encode()


static func sha256_hex(text: String) -> String:
	return _sha256_parts([text.to_utf8_buffer()]).hex_encode()


## Salt returned before register/login. Deriving it from the lowercase name makes it stable
## and identical for unknown names, so the endpoint cannot be used to enumerate accounts.
static func salt_for(name: String) -> String:
	return sha256_hex("spirebreak-salt-v1:" + name.strip_edges().to_lower()).substr(0, 32)


## Client-side password verifier: only this hex string is ever sent to the directory.
static func derive_k_hex(password: String, name: String, salt: String, iterations := ITERATIONS) -> String:
	var material := SALT_PREFIX + name.strip_edges().to_lower() + ":" + salt
	return pbkdf2_sha256(password, material, iterations, DK_LEN).hex_encode()


## proof = HMAC-SHA256(hex_decode(k_hex), nonce ASCII), as a hex string.
static func proof_hex(k_hex: String, nonce: String) -> String:
	var key := k_hex.hex_decode()
	if key.is_empty():
		return ""
	return hmac_hex(key, nonce.to_utf8_buffer())


## Constant-time comparison for two hex strings of equal length.
static func hex_equal(a: String, b: String) -> bool:
	if a.length() != b.length():
		return false
	var diff := 0
	for i in a.length():
		diff |= a.unicode_at(i) ^ b.unicode_at(i)
	return diff == 0


static func _prf_pads(key: PackedByteArray) -> Array:
	var k := key
	if k.size() > BLOCK_SIZE:
		k = _sha256_parts([k])
	var ipad := PackedByteArray()
	var opad := PackedByteArray()
	ipad.resize(BLOCK_SIZE)
	opad.resize(BLOCK_SIZE)
	for i in BLOCK_SIZE:
		var b := k[i] if i < k.size() else 0
		ipad[i] = b ^ 0x36
		opad[i] = b ^ 0x5C
	return [ipad, opad]


static func _prf(pads: Array, message: PackedByteArray) -> PackedByteArray:
	var inner := _sha256_parts([pads[0], message])
	return _sha256_parts([pads[1], inner])


static func _sha256_parts(parts: Array) -> PackedByteArray:
	var ctx := HashingContext.new()
	if ctx.start(HashingContext.HASH_SHA256) != OK:
		return PackedByteArray()
	for p in parts:
		ctx.update(p)
	return ctx.finish()
