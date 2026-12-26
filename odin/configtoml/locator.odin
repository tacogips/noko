// Pure locator, path syntax and value policy. No environment or filesystem.
package configtoml

import "core:mem"
import "core:strings"

// Absolute, with no NUL, backslash or ".." component.
is_valid_abs_path :: proc(p: string) -> bool {
	if len(p) == 0 || p[0] != '/' {return false}
	start := 0
	for i in 0 ..= len(p) {
		if i < len(p) && (p[i] == 0 || p[i] == '\\') {return false}
		if i == len(p) || p[i] == '/' {
			if p[start:i] == ".." {return false}
			start = i + 1
		}
	}
	return true
}

// False when the joined path cannot be allocated.
join_path :: proc(base, suffix: string, allocator: mem.Allocator) -> (string, bool) {
	sep := strings.has_suffix(base, "/") ? "" : "/"
	out, err := strings.concatenate({base, sep, suffix}, allocator)
	if err != nil || len(out) != len(base) + len(sep) + len(suffix) {return "", false}
	return out, true
}

// An empty string means the variable is unset.
resolve_config_path :: proc(xdg_config_home, home: string, allocator: mem.Allocator) -> (Location, Locate_Error) {
	base, suffix, source := home, CONFIG_SUFFIX_HOME, Path_Source.Home
	if xdg_config_home != "" {
		if !is_valid_abs_path(xdg_config_home) {return {}, .Invalid_Xdg_Config_Home}
		base, suffix, source = xdg_config_home, CONFIG_SUFFIX_XDG, .Xdg
	} else if !is_valid_abs_path(home) {
		return {}, .Missing_Or_Invalid_Home
	}
	path, joined := join_path(base, suffix, allocator)
	if !joined {return {}, .Out_Of_Memory}
	return {path, source}, .None
}

// Defaults anchored to a validated home. False, with nothing, when any of the
// four cannot be allocated.
default_runtime_paths :: proc(home: string, allocator: mem.Allocator) -> (Runtime_Paths, bool) {
	database, ok1 := join_path(home, DATABASE_SUFFIX, allocator)
	artifact_root, ok2 := join_path(home, ARTIFACT_SUFFIX, allocator)
	event_root, ok3 := join_path(home, EVENT_SUFFIX, allocator)
	web_auth_root, ok4 := join_path(home, WEB_AUTH_SUFFIX, allocator)
	if !(ok1 && ok2 && ok3 && ok4) {return {}, false}
	return {database = database, artifact_root = artifact_root, event_root = event_root, web_auth_root = web_auth_root}, true
}

is_digit :: proc(c: u8) -> bool {return c >= '0' && c <= '9'}

is_hex :: proc(c: u8) -> bool {
	return is_digit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

is_alnum :: proc(c: u8) -> bool {
	return is_digit(c) || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// Unicode White_Space and control code points, plus the backslash.
forbidden_url_rune :: proc(r: rune) -> bool {
	switch r {
	case '\\', 0 ..= 32, 127 ..= 160, 0x1680, 0x2000 ..= 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
		return true
	}
	return false
}

// Unicode White_Space.
has_space :: proc(s: string) -> bool {
	for r in s {
		switch r {
		case 9 ..= 13, ' ', 0x85, 0xa0, 0x1680, 0x2000 ..= 0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000:
			return true
		}
	}
	return false
}

valid_ipv4 :: proc(s: string) -> bool {
	parts, value, digits := 0, 0, 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '.' {
			if digits == 0 || value > 255 {return false}
			parts += 1
			value, digits = 0, 0
			continue
		}
		if !is_digit(s[i]) {return false}
		// A leading zero may only be the whole octet.
		if digits == 1 && value == 0 {return false}
		value = value * 10 + int(s[i] - '0')
		digits += 1
		if digits > 3 {return false}
	}
	return parts == 4
}

valid_dns_host :: proc(host: string) -> bool {
	if len(host) == 0 || len(host) > 253 {return false}
	trimmed := host
	for len(trimmed) > 0 && trimmed[len(trimmed) - 1] == '.' {
		trimmed = trimmed[:len(trimmed) - 1]
	}
	start := 0
	for i in 0 ..= len(trimmed) {
		if i == len(trimmed) || trimmed[i] == '.' {
			label := trimmed[start:i]
			if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label) - 1] == '-' {
				return false
			}
			start = i + 1
			continue
		}
		if !is_alnum(trimmed[i]) && trimmed[i] != '-' {return false}
	}
	numeric := true
	for i in 0 ..< len(host) {
		if !is_digit(host[i]) && host[i] != '.' {numeric = false}
	}
	return !numeric || valid_ipv4(host)
}

valid_port :: proc(p: string) -> bool {
	if len(p) == 0 {return false}
	value := 0
	for i in 0 ..< len(p) {
		if !is_digit(p[i]) {return false}
		value = min(value * 10 + int(p[i] - '0'), 65536)
	}
	return value <= 65535
}

Ipv6 :: struct {
	groups: [8]u16,
}

// Parse colon separated groups into out. An IPv4 tail takes two groups and is
// only allowed where the caller says the text ends the address.
ipv6_side :: proc(s: string, out: ^[8]u16, tail_allowed: bool) -> (n: int, ok: bool) {
	if s == "" {return 0, true}
	start := 0
	for i in 0 ..= len(s) {
		if i < len(s) && s[i] != ':' {continue}
		group := s[start:i]
		start = i + 1
		if strings.index_byte(group, '.') >= 0 {
			if !tail_allowed || i != len(s) || n > 6 || !valid_ipv4(group) {return 0, false}
			octets: [4]u16
			k := 0
			for j in 0 ..< len(group) {
				if group[j] == '.' {
					k += 1
				} else {
					octets[k] = octets[k] * 10 + u16(group[j] - '0')
				}
			}
			out[n] = octets[0] << 8 | octets[1]
			out[n + 1] = octets[2] << 8 | octets[3]
			n += 2
			continue
		}
		if len(group) == 0 || len(group) > 4 || n > 7 {return 0, false}
		value: u16
		for j in 0 ..< len(group) {
			c := group[j]
			if !is_hex(c) {return 0, false}
			digit := is_digit(c) ? u16(c - '0') : u16((c | 0x20) - 'a') + 10
			value = value << 4 | digit
		}
		out[n] = value
		n += 1
	}
	return n, true
}

parse_ipv6 :: proc(s: string) -> (a: Ipv6, ok: bool) {
	gap := strings.index(s, "::")
	if gap < 0 {
		n := ipv6_side(s, &a.groups, true) or_return
		return a, n == 8
	}
	rest := s[gap + 2:]
	if strings.index(rest, "::") >= 0 {return a, false}
	left, right: [8]u16
	ln := ipv6_side(s[:gap], &left, false) or_return
	rn := ipv6_side(rest, &right, true) or_return
	if ln + rn >= 8 {return a, false}
	for i in 0 ..< ln {a.groups[i] = left[i]}
	for i in 0 ..< rn {a.groups[8 - rn + i] = right[i]}
	return a, true
}

// Only ::1. IPv4-mapped loopback is not loopback.
ipv6_loopback :: proc(a: Ipv6) -> bool {
	for i in 0 ..< 7 {
		if a.groups[i] != 0 {return false}
	}
	return a.groups[7] == 1
}

valid_catalog_url :: proc(value: string) -> bool {
	for r in value {
		if forbidden_url_rune(r) {return false}
	}
	secure := strings.has_prefix(value, "https://")
	if !secure && !strings.has_prefix(value, "http://") {return false}
	rest := value[secure ? 8 : 7:]
	end := strings.index_any(rest, "/?#")
	authority := end < 0 ? rest : rest[:end]
	if authority == "" || strings.index_byte(authority, '@') >= 0 {return false}
	if authority[0] == '[' {
		bracket := strings.index_byte(authority, ']')
		if bracket < 0 {return false}
		address, ok := parse_ipv6(authority[1:bracket])
		if !ok {return false}
		suffix := authority[bracket + 1:]
		if suffix != "" && (suffix[0] != ':' || !valid_port(suffix[1:])) {return false}
		return secure || ipv6_loopback(address)
	}
	colon := strings.index_byte(authority, ':')
	host := colon < 0 ? authority : authority[:colon]
	if !valid_dns_host(host) {return false}
	if colon >= 0 && !valid_port(authority[colon + 1:]) {return false}
	return secure || host == "127.0.0.1" || strings.equal_fold(host, "localhost")
}

valid_container_runtime :: proc(s: string) -> bool {
	return s == "apple-container" || s == "docker" || s == "podman"
}

find_set_key :: proc(name: string) -> (Set_Key, bool) {
	for k in SET_KEYS {
		if k.name == name {return k, true}
	}
	return {}, false
}

// May this key be removed with an empty value?
key_clearable :: proc(rule: Key_Rule) -> bool {
	return rule != .Required_Path
}
