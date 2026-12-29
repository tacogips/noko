package homeassistant

import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"
import "core:slice"
import fp "../../flowplan"

POLICY_LIMIT :: 128 * 1024
CREDENTIAL_REF :: "NOKO_HOME_ASSISTANT_TOKEN"
MAX_GRANT_ENTRIES :: 256

// Strings live in the caller-owned decode arena.
Grant :: struct {
	digest, revision: [32]u8,
	snapshot, origin, host: string,
	generation: u64,
	timeout_seconds: u32,
	allow_config: bool,
	entities, services: [MAX_GRANT_ENTRIES]string,
	entity_count, service_count: int,
}

digest :: proc(bytes: []u8) -> [32]u8 {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, bytes)
	out: [32]u8
	sha2.final(&h, out[:])
	return out
}

@(private)
lower_hex :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0'..='9': return c-'0', true
	case 'a'..='f': return c-'a'+10, true
	}
	return 0, false
}

@(private)
decode_revision :: proc(text: string) -> ([32]u8, bool) {
	out: [32]u8
	if len(text) != len(out)*2 {return {}, false}
	for i in 0..<len(out) {
		hi, a := lower_hex(text[2*i])
		lo, b := lower_hex(text[2*i+1])
		if !a || !b {return {}, false}
		out[i] = hi<<4 | lo
	}
	return out, out != {}
}

@(private)
read_set :: proc(value: json.Value, dst: ^[MAX_GRANT_ENTRIES]string, suffix_width: int) -> (int, bool) {
	list, ok := value.(json.Array)
	if !ok || len(list) > len(dst) {return 0, false}
	for item, i in list {
		text, good := item.(string)
		if !good || !fp.home_pair(text, suffix_width) || slice.contains(dst[:i], text) {
			return 0, false
		}
		dst[i] = text
	}
	return len(list), true
}

decode_grant :: proc(bytes: []u8, allocator: mem.Allocator) -> (Grant, bool) {
	if len(bytes) == 0 || len(bytes) > POLICY_LIMIT {return {}, false}
	value, parsed := parse_json(string(bytes), allocator)
	obj, typed := value.(json.Object)
	if !parsed || !typed || len(obj) != 10 {return {}, false}
	version, v := obj["version"].(json.Integer)
	generation, g := obj["generation"].(json.Integer)
	snapshot, s := obj["snapshot"].(string)
	revision, r := obj["revision"].(string)
	origin, o := obj["origin"].(string)
	handle, h := obj["credentialRef"].(string)
	allow_config, c := obj["allowConfig"].(json.Boolean)
	timeout, t := obj["timeoutSeconds"].(json.Integer)
	if !v || version != 1 || !g || generation <= 0 ||
	   !s || snapshot == "" || !r || !o || !h || handle != CREDENTIAL_REF ||
	   !c || !t || timeout < 1 || timeout > 120 {
		return {}, false
	}
	host, valid := origin_host(origin)
	rev, rev_ok := decode_revision(revision)
	if !valid || !rev_ok {return {}, false}
	grant := Grant{
		digest = digest(bytes), revision = rev, snapshot = snapshot, origin = origin, host = host,
		generation = u64(generation), timeout_seconds = u32(timeout), allow_config = bool(allow_config),
	}
	entities, e := read_set(obj["entities"], &grant.entities, 255)
	services, w := read_set(obj["services"], &grant.services, 64)
	if !e || !w || grant.digest == {} {return {}, false}
	grant.entity_count, grant.service_count = entities, services
	return grant, true
}
