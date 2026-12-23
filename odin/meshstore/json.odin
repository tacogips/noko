// Strict decoder for the two stored JSON forms, a tag list and a telemetry
// snapshot. Unknown, duplicate, missing or overflowing fields are refused.
package meshstore

import rules "../meshrules"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

@(private)
Reader :: struct {
	src:       string,
	at:        int,
	allocator: mem.Allocator,
}

@(private)
skip_space :: proc(r: ^Reader) {
	for r.at < len(r.src) {
		switch r.src[r.at] {
		case ' ', '\t', '\n', '\r':
			r.at += 1
		case:
			return
		}
	}
}

@(private)
take :: proc(r: ^Reader, c: u8) -> bool {
	skip_space(r)
	if r.at < len(r.src) && r.src[r.at] == c {
		r.at += 1
		return true
	}
	return false
}

@(private)
at_end :: proc(r: ^Reader) -> bool {
	skip_space(r)
	return r.at == len(r.src)
}

@(private)
hex4 :: proc(r: ^Reader) -> (value: rune, ok: bool) {
	if len(r.src) - r.at < 4 {
		return 0, false
	}
	for _ in 0 ..< 4 {
		c := r.src[r.at]
		r.at += 1
		switch c {
		case '0' ..= '9':
			value = value * 16 + rune(c - '0')
		case 'a' ..= 'f':
			value = value * 16 + rune(c - 'a') + 10
		case 'A' ..= 'F':
			value = value * 16 + rune(c - 'A') + 10
		case:
			return 0, false
		}
	}
	return value, true
}

// The bytes named by one escape after its backslash.
@(private)
escape :: proc(r: ^Reader) -> (out: [4]u8, n: int, ok: bool) {
	if r.at >= len(r.src) {
		return
	}
	c := r.src[r.at]
	r.at += 1
	switch c {
	case '"', '\\', '/':
		out[0] = c
	case 'b':
		out[0] = 0x08
	case 'f':
		out[0] = 0x0c
	case 'n':
		out[0] = '\n'
	case 'r':
		out[0] = '\r'
	case 't':
		out[0] = '\t'
	case 'u':
		code, valid := hex4(r)
		if !valid || (code >= 0xdc00 && code <= 0xdfff) {
			return
		}
		if code >= 0xd800 && code <= 0xdbff {
			if len(r.src) - r.at < 6 || r.src[r.at] != '\\' || r.src[r.at + 1] != 'u' {
				return
			}
			r.at += 2
			low, low_valid := hex4(r)
			if !low_valid || low < 0xdc00 || low > 0xdfff {
				return
			}
			code = 0x10000 + (code - 0xd800) * 0x400 + (low - 0xdc00)
		}
		encoded, size := utf8.encode_rune(code)
		return encoded, size, true
	case:
		return
	}
	return out, 1, true
}

// An owned decoded string. Raw control bytes are refused.
@(private)
read_string :: proc(r: ^Reader) -> (text: string, err: Error) {
	if !take(r, '"') {
		return "", .Corrupt
	}
	buf, aerr := make([dynamic]u8, r.allocator)
	if aerr != nil {
		return "", .Out_Of_Memory
	}
	defer delete(buf)
	for r.at < len(r.src) {
		c := r.src[r.at]
		r.at += 1
		switch {
		case c == '"':
			copied, cerr := strings.clone(string(buf[:]), r.allocator)
			if cerr != nil {
				return "", .Out_Of_Memory
			}
			return copied, .None
		case c == '\\':
			bytes, n, ok := escape(r)
			if !ok {
				return "", .Corrupt
			}
			for i in 0 ..< n {
				if _, e := append(&buf, bytes[i]); e != nil {
					return "", .Out_Of_Memory
				}
			}
		case c < 0x20:
			return "", .Corrupt
		case:
			if _, e := append(&buf, c); e != nil {
				return "", .Out_Of_Memory
			}
		}
	}
	return "", .Corrupt
}

// A JSON array of strings appended into an owned list.
@(private)
read_strings :: proc(r: ^Reader, out: ^[dynamic]string) -> Error {
	list, aerr := make([dynamic]string, r.allocator)
	if aerr != nil {
		return .Out_Of_Memory
	}
	out^ = list
	if !take(r, '[') {
		return .Corrupt
	}
	if take(r, ']') {
		return .None
	}
	for {
		item := read_string(r) or_return
		if _, e := append(out, item); e != nil {
			delete(item, r.allocator)
			return .Out_Of_Memory
		}
		if take(r, ']') {
			return .None
		}
		if !take(r, ',') {
			return .Corrupt
		}
	}
}

@(private)
digits :: proc(r: ^Reader) -> int {
	start := r.at
	for r.at < len(r.src) && r.src[r.at] >= '0' && r.src[r.at] <= '9' {
		r.at += 1
	}
	return r.at - start
}

// The exact text of one finite JSON number, borrowed from the source.
@(private)
read_number :: proc(r: ^Reader) -> (text: string, err: Error) {
	skip_space(r)
	start := r.at
	if r.at < len(r.src) && r.src[r.at] == '-' {
		r.at += 1
	}
	first := r.at
	whole := digits(r)
	if whole == 0 || (whole > 1 && r.src[first] == '0') {
		return "", .Corrupt
	}
	if r.at < len(r.src) && r.src[r.at] == '.' {
		r.at += 1
		if digits(r) == 0 {
			return "", .Corrupt
		}
	}
	if r.at < len(r.src) && (r.src[r.at] == 'e' || r.src[r.at] == 'E') {
		r.at += 1
		if r.at < len(r.src) && (r.src[r.at] == '+' || r.src[r.at] == '-') {
			r.at += 1
		}
		if digits(r) == 0 {
			return "", .Corrupt
		}
	}
	text = r.src[start:r.at]
	value, ok := strconv.parse_f64(text)
	if !ok || value - value != 0 {
		return "", .Corrupt
	}
	return text, .None
}

@(private)
read_unsigned :: proc(r: ^Reader) -> (value: u64, err: Error) {
	skip_space(r)
	start := r.at
	n := digits(r)
	if n == 0 || (n > 1 && r.src[start] == '0') {
		return 0, .Corrupt
	}
	for i in start ..< r.at {
		d := u64(r.src[i] - '0')
		if value > (max(u64) - d) / 10 {
			return 0, .Corrupt
		}
		value = value * 10 + d
	}
	return value, .None
}

@(private)
read_empty_array :: proc(r: ^Reader) -> Error {
	if !take(r, '[') {
		return .Corrupt
	}
	if take(r, ']') {
		return .None
	}
	return .Unsupported_Record
}

// The stored policy form. It must hold 1 to 64 valid tags.
@(private)
decode_tags :: proc(raw: string, allocator: mem.Allocator) -> (tags: [dynamic]string, err: Error) {
	r := Reader{src = raw, allocator = allocator}
	defer if err != .None {
		strings_free(tags, allocator)
		tags = nil
	}
	if !utf8.valid_string(raw) {
		return tags, .Corrupt
	}
	read_strings(&r, &tags) or_return
	if !at_end(&r) || !rules.tags_valid(tags[:]) {
		return tags, .Corrupt
	}
	return tags, .None
}

@(private)
Field :: enum u8 {
	Node_Id,
	Role,
	Cpu_Utilization,
	Memory_Free_Mib,
	Disk_Free_Mib,
	Active_Drones,
	Max_Drones,
	Delegatable_Tags,
	Capability_Tags,
	Toolchains,
	Ai_Quotas,
	Workflow_Catalog_Digest,
	Active_Tasks,
	Epoch,
}

// Canonical field names, listed in the order reports print them.
FIELD_ACTIVE_DRONES :: "active_drones"
FIELD_ACTIVE_TASKS :: "active_tasks"
FIELD_AI_QUOTAS :: "ai_quotas"
FIELD_CAPABILITY_TAGS :: "capability_tags"
FIELD_CPU_UTILIZATION :: "cpu_utilization"
FIELD_DELEGATABLE_TAGS :: "delegatable_tags"
FIELD_DISK_FREE_MIB :: "disk_free_mib"
FIELD_EPOCH :: "epoch"
FIELD_MAX_DRONES :: "max_drones"
FIELD_MEMORY_FREE_MIB :: "memory_free_mib"
FIELD_NODE_ID :: "node_id"
FIELD_ROLE :: "role"
FIELD_TOOLCHAINS :: "toolchains"
FIELD_WORKFLOW_CATALOG_DIGEST :: "workflow_catalog_digest"

@(private)
field_of :: proc(name: string) -> (Field, bool) {
	switch name {
	case FIELD_NODE_ID:
		return .Node_Id, true
	case FIELD_ROLE:
		return .Role, true
	case FIELD_CPU_UTILIZATION:
		return .Cpu_Utilization, true
	case FIELD_MEMORY_FREE_MIB:
		return .Memory_Free_Mib, true
	case FIELD_DISK_FREE_MIB:
		return .Disk_Free_Mib, true
	case FIELD_ACTIVE_DRONES:
		return .Active_Drones, true
	case FIELD_MAX_DRONES:
		return .Max_Drones, true
	case FIELD_DELEGATABLE_TAGS:
		return .Delegatable_Tags, true
	case FIELD_CAPABILITY_TAGS:
		return .Capability_Tags, true
	case FIELD_TOOLCHAINS:
		return .Toolchains, true
	case FIELD_AI_QUOTAS:
		return .Ai_Quotas, true
	case FIELD_WORKFLOW_CATALOG_DIGEST:
		return .Workflow_Catalog_Digest, true
	case FIELD_ACTIVE_TASKS:
		return .Active_Tasks, true
	case FIELD_EPOCH:
		return .Epoch, true
	}
	return .Node_Id, false
}

@(private)
read_field :: proc(r: ^Reader, field: Field, s: ^Snapshot) -> Error {
	switch field {
	case .Node_Id:
		s.node_id = read_string(r) or_return
	case .Role:
		text := read_string(r) or_return
		defer delete(text, r.allocator)
		role, ok := rules.role_parse(text)
		if !ok {
			return .Corrupt
		}
		s.role = role
	case .Cpu_Utilization:
		text := read_number(r) or_return
		copied, cerr := strings.clone(text, r.allocator)
		if cerr != nil {
			return .Out_Of_Memory
		}
		s.cpu_utilization = copied
	case .Memory_Free_Mib:
		s.memory_free_mib = read_unsigned(r) or_return
	case .Disk_Free_Mib:
		s.disk_free_mib = read_unsigned(r) or_return
	case .Active_Drones:
		s.active_drones = read_unsigned(r) or_return
	case .Max_Drones:
		s.max_drones = read_unsigned(r) or_return
	case .Epoch:
		s.epoch = read_unsigned(r) or_return
	case .Workflow_Catalog_Digest:
		s.catalog_digest = read_string(r) or_return
	case .Toolchains:
		return read_strings(r, &s.toolchains)
	case .Delegatable_Tags:
		return read_strings(r, &s.delegatable_tags)
	case .Capability_Tags:
		return read_strings(r, &s.capability_tags)
	case .Ai_Quotas, .Active_Tasks:
		return read_empty_array(r)
	}
	return .None
}

@(private)
tag_list_valid :: proc(tags: []string) -> bool {
	for tag in tags {
		if !rules.tag_valid(tag) {
			return false
		}
	}
	return true
}

@(private)
decode_snapshot :: proc(raw: string, allocator: mem.Allocator) -> (s: Snapshot, err: Error) {
	r := Reader{src = raw, allocator = allocator}
	defer if err != .None {
		snapshot_free(&s, allocator)
	}
	if !utf8.valid_string(raw) || !take(&r, '{') {
		return s, .Corrupt
	}
	seen: bit_set[Field]
	for {
		name := read_string(&r) or_return
		field, known := field_of(name)
		delete(name, allocator)
		// A repeat is refused before it could replace owned memory.
		if !known || field in seen || !take(&r, ':') {
			return s, .Corrupt
		}
		seen += {field}
		read_field(&r, field, &s) or_return
		if take(&r, '}') {
			break
		}
		if !take(&r, ',') {
			return s, .Corrupt
		}
	}
	if card(seen) != len(Field) || !at_end(&r) {
		return s, .Corrupt
	}
	if len(s.delegatable_tags) + len(s.capability_tags) > rules.TAGS_MAX ||
	   !tag_list_valid(s.delegatable_tags[:]) || !tag_list_valid(s.capability_tags[:]) {
		return s, .Corrupt
	}
	return s, .None
}
