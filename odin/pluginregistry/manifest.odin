// The data-only manifest subset. Anything that would need executable or
// platform admission is refused as unsupported.
package pluginregistry

import "core:crypto/sha2"
import "core:strings"
import "core:unicode/utf8"

// Inert action declarations one manifest may carry.
MAX_ACTIONS :: 1024

@(private)
ACTION_TABLE :: "[[actions]]"

digest_hex :: proc(bytes: []u8, out: ^[64]u8) -> string {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, bytes)
	sum: [32]u8
	sha2.final(&ctx, sum[:])
	digits := "0123456789abcdef"
	for b, i in sum {
		out[2 * i], out[2 * i + 1] = digits[b >> 4], digits[b & 15]
	}
	return string(out[:])
}

@(private)
digest_matches :: proc(bytes: []u8, hex: string) -> bool {
	buf: [64]u8
	return digest_hex(bytes, &buf) == hex
}

// Admission of a source that is not registered yet. The ID views the bytes.
inspect_manifest :: proc(bytes: []u8) -> (id: string, status: Status) {
	if len(bytes) > MAX_MANIFEST_BYTES {return "", .Unsupported}
	found, _, ok := parse_manifest(string(bytes))
	if !ok {return "", .Unsupported}
	return found, .Ok
}

@(private)
numeric_part :: proc(s: string) -> bool {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {return false}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return false}
	}
	return true
}

@(private)
identifiers :: proc(s: string, strict_numbers: bool) -> bool {
	rest := s
	for {
		dot := strings.index_byte(rest, '.')
		part := dot < 0 ? rest : rest[:dot]
		if len(part) == 0 {return false}
		digits_only := true
		for i in 0 ..< len(part) {
			switch part[i] {
			case '0' ..= '9':
			case 'a' ..= 'z', 'A' ..= 'Z', '-':
				digits_only = false
			case:
				return false
			}
		}
		if strict_numbers && digits_only && !numeric_part(part) {return false}
		if dot < 0 {return true}
		rest = rest[dot + 1:]
	}
}

valid_semver :: proc(version: string) -> bool {
	core := version
	if len(core) > 256 {return false}
	if plus := strings.index_byte(core, '+'); plus >= 0 {
		if !identifiers(core[plus + 1:], false) {return false}
		core = core[:plus]
	}
	if dash := strings.index_byte(core, '-'); dash >= 0 {
		if !identifiers(core[dash + 1:], true) {return false}
		core = core[:dash]
	}
	for i in 0 ..< 3 {
		dot := strings.index_byte(core, '.')
		if (i < 2) != (dot >= 0) {return false}
		part := dot < 0 ? core : core[:dot]
		if !numeric_part(part) {return false}
		if dot >= 0 {core = core[dot + 1:]}
	}
	return true
}

// One `key = "value"` or `key = 'value'` line with an optional comment.
@(private)
assignment :: proc(line: string) -> (key, value: string, ok: bool) {
	eq := strings.index_byte(line, '=')
	if eq < 0 {return}
	key = strings.trim(line[:eq], " \t")
	rest := strings.trim(line[eq + 1:], " \t")
	if len(rest) < 2 || (rest[0] != '"' && rest[0] != '\'') {return}
	quote := rest[0]
	end := strings.index_byte(rest[1:], quote)
	if end < 0 {return}
	value = rest[1:1 + end]
	tail := strings.trim(rest[2 + end:], " \t")
	if tail != "" && tail[0] != '#' {return}
	for i in 0 ..< len(value) {
		if (value[i] < 0x20 && value[i] != '\t') || value[i] == 0x7f {return}
		if quote == '"' && value[i] == '\\' {return}
	}
	return key, value, true
}

@(private)
parse_manifest :: proc(text: string, declared_actions: ^[MAX_ACTIONS]string = nil, action_count: ^int = nil) -> (id, version: string, ok: bool) {
	if !utf8.valid_string(text) {return}
	name := ""
	seen_id, seen_name, seen_version := false, false, false
	rest := text
	actions: [MAX_ACTIONS]string
	declared := 0
	// The open action table still lacks its name.
	unnamed := false
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line := nl < 0 ? rest : rest[:nl]
		rest = nl < 0 ? "" : rest[nl + 1:]
		line = strings.trim(strings.trim_suffix(line, "\r"), " \t")
		if line == "" || line[0] == '#' {continue}
		if line == ACTION_TABLE {
			if unnamed || declared == MAX_ACTIONS {return}
			declared += 1
			unnamed = true
			continue
		}
		key, value, valid := assignment(line)
		if !valid {return}
		if declared > 0 {
			// Every key after a table header belongs to that table.
			if !unnamed || key != "name" || !valid_id(value) {return}
			for other in actions[:declared - 1] {
				if other == value {return}
			}
			actions[declared - 1] = value
			unnamed = false
			continue
		}
		switch key {
		case "id":
			if seen_id {return}
			id, seen_id = value, true
		case "name":
			if seen_name {return}
			name, seen_name = value, true
		case "version":
			if seen_version {return}
			version, seen_version = value, true
		case:
			return
		}
	}
	ok = !unnamed && seen_id && seen_name && seen_version && name != "" && valid_id(id) && valid_semver(version)
	if ok && declared_actions != nil && action_count != nil {
		declared_actions^, action_count^ = actions, declared
	}
	return
}

// The returned version views the manifest bytes.
admit_manifest :: proc(r: ^Record, bytes: []u8, actions: ^[MAX_ACTIONS]string = nil, action_count: ^int = nil) -> (version: string, status: Status) {
	if r.binaries > 0 || len(bytes) > MAX_MANIFEST_BYTES {return "", .Unsupported}
	when MUTANT != "ignore_mismatch" {
		if !digest_matches(bytes, r.digest) {return "", .Mismatch}
	}
	id, found, ok := parse_manifest(string(bytes), actions, action_count)
	if !ok {return "", .Unsupported}
	when MUTANT != "ignore_mismatch" {
		if id != r.id {return "", .Mismatch}
	}
	return found, .Ok
}
