package x

import "core:crypto"
import "core:c"
import "core:encoding/base64"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import secret "../secret"
import soc "../soceffects"

foreign import system_crypto "system:System"
@(default_calling_convention = "c")
foreign system_crypto {
	@(private, link_name = "CCHmac")
	x_oauth_hmac :: proc(algorithm: c.uint, key: rawptr, key_length: c.size_t, data: rawptr,
	                     length: c.size_t, mac: rawptr) ---
}

@(private)
Pair :: struct {name, value: string}

@(private)
nibble :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0'..='9': return c - '0', true
	case 'a'..='f': return c - 'a' + 10, true
	case 'A'..='F': return c - 'A' + 10, true
	}
	return 0, false
}

@(private)
url_decode :: proc(out: ^Buffer, encoded: string) -> bool {
	for i := 0; i < len(encoded); i += 1 {
		value := encoded[i]
		switch value {
		case '+': value = ' '
		case '%':
			if i + 2 >= len(encoded) {return false}
			a, good_a := nibble(encoded[i+1])
			b, good_b := nibble(encoded[i+2])
			if !good_a || !good_b {return false}
			value = a << 4 | b
			i += 2
		}
		byte(out, value)
	}
	return !out.failed
}

@(private)
wipe_buffer :: proc(buffer: ^Buffer) {
	bytes := transmute([]u8)strings.to_string(buffer.builder)
	if len(bytes) != 0 {mem.zero_explicit(raw_data(bytes), len(bytes))}
	strings.builder_destroy(&buffer.builder)
}

@(private)
fixed_scratch :: proc(capacity: int, a: mem.Allocator) -> Buffer {
	b := Buffer{limit = capacity}
	_, err := strings.builder_init(&b.builder, 0, capacity, a)
	b.failed = err != nil
	return b
}

// OAuth1 access bundles borrow the protected lease until scratch signing ends.
@(private)
oauth1_parts :: proc(bundle: secret.Secret) -> ([4]string, bool) {
	material := secret.expose(bundle)
	if len(material) > 8192 || !secret.visible(material) {return {}, false}
	parts: [4]string
	remaining := material
	for _, i in parts {
		part, sep, next := strings.partition(remaining, ":")
		if part == "" || len(part) > 1024 || (sep == "") != (i == len(parts)-1) {return {}, false}
		parts[i], remaining = part, next
	}
	return parts, true
}

// Sign decoded query/form pairs, preserving duplicates and the actual escaped
// path. The returned secret owns its storage. Multipart and JSON are excluded.
sign_oauth1 :: proc(wire: ^soc.Wire, bundle: secret.Secret, now: i64,
                    allocator: mem.Allocator) -> (secret.Secret, bool) {
	if wire == nil || now <= 0 || wire.sealed_target != nil ||
	   (wire.x_upload == .Invalid && !soc.host_allowed(.X, wire.authority)) ||
	   (wire.x_upload != .Invalid && !soc.x_legacy_upload_shape(wire)) {return nil, false}
	random: [16]u8
	crypto.rand_bytes(random[:])
	if random == {} {return nil, false}
	nonce: [32]u8
	for value, i in random {
		nonce[2*i], nonce[2*i+1] = HEX[value >> 4], HEX[value & 15]
	}
	return oauth1_signed_header(wire, bundle, now, string(nonce[:]), allocator)
}

@(private)
oauth1_signed_header :: proc(wire: ^soc.Wire, bundle: secret.Secret, now: i64, nonce: string,
                             allocator: mem.Allocator) -> (secret.Secret, bool) {
	scratch_key, valid_bundle := oauth1_parts(bundle)
	if !valid_bundle {return nil, false}
	path, _, query := strings.partition(wire.target, "?")
	if len(query) > soc.MAX_TARGET || len(path) < 1 {return nil, false}
	form: string
	for field in wire.headers {
		if strings.equal_fold(field.name, "content-type") && field.value == "application/x-www-form-urlencoded" {
			form = string(wire.body)
		}
	}
	if len(form) > soc.MAX_TARGET {return nil, false}
	time_buf: [20]u8
	stamp, valid_time := strconv.write_int(time_buf[:], now, 10)
	if !valid_time {return nil, false}
	oauth := [?]Pair{
		{"oauth_consumer_key", scratch_key[0]}, {"oauth_nonce", nonce},
		{"oauth_signature_method", "HMAC-SHA1"}, {"oauth_timestamp", stamp},
		{"oauth_token", scratch_key[2]}, {"oauth_version", "1.0"},
	}
	decoded := fixed_scratch(len(query) + len(form), allocator)
	defer wipe_buffer(&decoded)
	pairs: [256]Pair
	n := copy(pairs[:], oauth[:])
	for raw in ([?]string{query, form}) {
		for rest := raw; rest != ""; {
			element, _, tail := strings.partition(rest, "&")
			rest = tail
			if element == "" {continue}
			if n == len(pairs) {return nil, false}
			name, _, value := strings.partition(element, "=")
			at := strings.builder_len(decoded.builder)
			if !url_decode(&decoded, name) {return nil, false}
			pairs[n].name = strings.to_string(decoded.builder)[at:]
			if strings.has_prefix(pairs[n].name, "oauth_") {return nil, false}
			at = strings.builder_len(decoded.builder)
			if !url_decode(&decoded, value) {return nil, false}
			pairs[n].value = strings.to_string(decoded.builder)[at:]
			n += 1
		}
	}
	escaped_pairs := fixed_scratch(3*(len(form)+len(query)+2300), allocator)
	defer wipe_buffer(&escaped_pairs)
	for &pair in pairs[:n] {
		at := strings.builder_len(escaped_pairs.builder)
		escaped(&escaped_pairs, pair.name)
		pair.name = strings.to_string(escaped_pairs.builder)[at:]
		at = strings.builder_len(escaped_pairs.builder)
		escaped(&escaped_pairs, pair.value)
		pair.value = strings.to_string(escaped_pairs.builder)[at:]
	}
	if escaped_pairs.failed {return nil, false}
	slice.sort_by(pairs[:n], proc(a, b: Pair) -> bool {
		return a.name < b.name || (a.name == b.name && a.value < b.value)
	})
	signing_key := fixed_scratch(6145, allocator)
	defer wipe_buffer(&signing_key)
	escaped(&signing_key, scratch_key[1])
	put(&signing_key, "&")
	escaped(&signing_key, scratch_key[3])
	base_uri := buffer_start(soc.MAX_TARGET + 260, allocator)
	defer wipe_buffer(&base_uri)
	put(&base_uri, "https://")
	put(&base_uri, wire.authority)
	put(&base_uri, path)
	base := fixed_scratch(3*(strings.builder_len(escaped_pairs.builder) + strings.builder_len(base_uri.builder) + 2*n + 8), allocator)
	defer wipe_buffer(&base)
	switch wire.method {
	case .GET: put(&base, "GET")
	case .POST: put(&base, "POST")
	case .PUT: put(&base, "PUT")
	case .DELETE: put(&base, "DELETE")
	case .HEAD: put(&base, "HEAD")
	case .PATCH: put(&base, "PATCH")
	case: return nil, false
	}
	put(&base, "&")
	escaped(&base, buffer_text(&base_uri))
	put(&base, "&")
	for pair, i in pairs[:n] {
		if i != 0 {put(&base, "%26")}
		escaped(&base, pair.name)
		put(&base, "%3D")
		escaped(&base, pair.value)
	}
	if base_uri.failed || base.failed || signing_key.failed {return nil, false}
	mac: [20]u8
	defer mem.zero_explicit(&mac, size_of(mac))
	payload, key := buffer_text(&base), buffer_text(&signing_key)
	// CommonCrypto kCCHmacAlgSHA1 is the legacy OAuth1 protocol algorithm.
	x_oauth_hmac(0, raw_data(key), c.size_t(len(key)), raw_data(payload), c.size_t(len(payload)), &mac)
	encoded: [28]u8
	defer mem.zero_explicit(&encoded, size_of(encoded))
	signature, encode_error := base64.encode_into_buf(encoded[:], mac[:])
	if encode_error != nil {return nil, false}
	header := fixed_scratch(8192, allocator)
	defer wipe_buffer(&header)
	for pair, i in oauth {
		if i != 0 {put(&header, ", ")}
		put(&header, pair.name)
		put(&header, "=\"")
		escaped(&header, pair.value)
		put(&header, "\"")
	}
	put(&header, ", oauth_signature=\"")
	escaped(&header, string(signature))
	put(&header, "\"")
	if header.failed {return nil, false}
	return secret.make_secret(buffer_text(&header), allocator)
}
