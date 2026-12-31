package resend_hook

import "core:crypto"
import "core:crypto/hmac"
import "core:encoding/base64"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "../model"
import "../spec"
import "../../secret"

Headers :: struct {
	id, timestamp, signatures: string,
}

@(private)
Headers_State :: struct {
	headers: Headers,
	prefix: string,
	seen: map[string]bool,
}

@(private)
header :: proc(state: ^Headers_State, name, value: string, allocator: mem.Allocator) -> bool {
	if !spec.visible(name, spec.MAX_HEADERS) || !spec.plain(value, spec.MAX_HEADERS) {return false}
	lower, err := make([]u8, len(name), allocator)
	if err != nil {return false}
	for c, i in transmute([]u8)name {
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
		lower[i] = c + ('a'-'A') if c >= 'A' && c <= 'Z' else c
	}
	label := string(lower)
	_, found, added, insertion := map_entry(&state.seen, label)
	if insertion != nil || !added {return false}
	found^ = true
	prefix, field, more := spec.split_once(label, '-')
	if !more || prefix != "svix" && prefix != "webhook" {return true}
	switch field {
	case "id": state.headers.id = value
	case "timestamp": state.headers.timestamp = value
	case "signature": state.headers.signatures = value
	case: return true
	}
	if state.prefix != "" && state.prefix != prefix {return false}
	state.prefix = prefix
	return true
}

open_headers :: proc(doc: ^model.Document, input: string) -> (Headers, bool) {
	if len(input) == 0 || len(input) > spec.MAX_HEADERS {return {}, false}
	name_storage: []u8
	defer delete(name_storage)
	state: Headers_State
	defer delete(state.seen)
	// JSON preserves exact values. HTTP field lines strip only separator OWS.
	if strings.has_prefix(strings.trim_space(input), "{") {
		value, valid := model.open(doc, input, spec.MAX_HEADERS)
		obj, object := value.(json.Object)
		if !valid || !object {return {}, false}
		a := mem.arena_allocator(&doc.arena)
		for name, element in obj {
			text, typed := element.(json.String)
			if !typed || !header(&state, name, text, a) {return {}, false}
		}
	} else {
		// The header-name copies live only through duplicate detection.
		copy_storage, err := make([]u8, len(input) + 4096)
		if err != nil {return {}, false}
		name_storage = copy_storage
		arena: mem.Arena
		mem.arena_init(&arena, copy_storage)
		a := mem.arena_allocator(&arena)
		rest := input
		for rest != "" {
			line, tail, _ := spec.split_once(rest, '\n')
			rest = tail
			if strings.has_suffix(line, "\r") {line = line[:len(line)-1]}
			if line == "" {
				if rest != "" {return {}, false}
				break
			}
			name, value, split := spec.split_once(line, ':')
			if !split || !header(&state, name, strings.trim(value, " \t"), a) {return {}, false}
		}
	}
	h := state.headers
	return h, spec.visible(h.id, 512) && h.timestamp != "" && h.signatures != ""
}

endpoint_secret_valid :: proc(key: string) -> bool {
	if !strings.has_prefix(key, "whsec_") || len(key) > secret.MAX_BYTES {return false}
	n, err := base64.decoded_len(key[len("whsec_"):], options = {.Strict})
	return err == nil && n > 0
}

in_window :: proc(timestamp: string, now: i64) -> bool {
	seconds, parsed := spec.decimal(timestamp, max(i64))
	return parsed && now > 0 && (seconds-now <= 300 if seconds >= now else now-seconds <= 300)
}

// Only the standard HMAC primitive sees the decoded endpoint key. All
// candidates of the correct decoded length are compared in constant time.
verify_signature :: proc(key: string, headers: Headers, body: []u8, now: i64) -> bool {
	if !endpoint_secret_valid(key) || !spec.visible(headers.id, 512) || !in_window(headers.timestamp, now) ||
				len(body) > spec.MAX_BODY {return false}
	key_buffer: [secret.MAX_BYTES]u8
	defer mem.zero_explicit(&key_buffer, size_of(key_buffer))
	decoded, key_error := base64.decode_into_buf(key_buffer[:], key[len("whsec_"):], options = {.Strict})
	if key_error != nil || len(decoded) == 0 {return false}
	h: hmac.Context
	defer mem.zero_explicit(&h, size_of(h))
	hmac.init(&h, .SHA256, decoded)
	hmac.update(&h, transmute([]u8)headers.id)
	hmac.update(&h, {'.'})
	hmac.update(&h, transmute([]u8)headers.timestamp)
	hmac.update(&h, {'.'})
	hmac.update(&h, body)
	expected: [32]u8
	hmac.final(&h, expected[:])
	defer mem.zero_explicit(&expected, size_of(expected))
	matched: u8
	candidates := headers.signatures
	for candidates != "" {
		item, rest, _ := spec.split_once(candidates, ' ')
		candidates = rest
		if !strings.has_prefix(item, "v1,") {continue}
		candidate: [32]u8
		bytes, err := base64.decode_into_buf(candidate[:], item[3:], options = {.Strict})
		if err == nil && len(bytes) == len(expected) {
			matched |= u8(crypto.compare_constant_time(candidate[:], expected[:]))
		}
		mem.zero_explicit(&candidate, size_of(candidate))
	}
	return matched == 1
}
