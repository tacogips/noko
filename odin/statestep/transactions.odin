package statestep

import policy "../cachepolicy"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

is_transaction :: proc(op: Op) -> bool {
	f := family_of(op)
	return f == .Queue || f == .Snapshot || f == .Intent
}

transaction_text :: proc(s: string, limit: int) -> bool {
	return transaction_key(s, limit) && strings.trim_space(s) != ""
}

transaction_key :: proc(s: string, limit: int) -> bool {
	if len(s) == 0 || len(s) > limit || !utf8.valid_string(s) {return false}
	for c in s {
		if c < 0x20 || (c >= 0x7f && c <= 0x9f) {return false}
	}
	return true
}

transaction_label :: proc(s: string) -> bool {
	return len(s) <= 512 && strings.trim_space(s) != "" && strings.index_byte(s, 0) < 0
}

lower_hex :: proc(s: string, length: int) -> bool {
	if len(s) != length {return false}
	for c in transmute([]u8)s {
		if !('0' <= c && c <= '9') && !('a' <= c && c <= 'f') {return false}
	}
	return true
}

// Reject ambiguity before canonicalization. Sorting a separate member view
// keeps the authored object intact and bounds work on arbitrary payload keys.
unique_json :: proc(v: policy.Value, a: mem.Allocator) -> bool {
	#partial switch v.kind {
	case .Object:
		keys, err := make([]string, len(v.members), a)
		if err != nil {return false}
		for m, i in v.members {keys[i] = m.key}
		slice.sort(keys)
		for i in 1 ..< len(keys) {
			if keys[i-1] == keys[i] {return false}
		}
		for m in v.members {
			if !unique_json(m.value, a) {return false}
		}
	case .Array:
		for item in v.items {
			if !unique_json(item, a) {return false}
		}
	}
	return true
}

@(private)
literal :: proc(s: string) -> bool {
	return !strings.contains(s, "{{") && !strings.contains(s, "}}")
}

@(private)
valid_transaction_templates :: proc(v: policy.Value) -> bool {
	#partial switch v.kind {
	case .String:
		if !template_ok(v.text) {return false}
		rest := v.text
		for {
			at := strings.index(rest, "{{")
			if at < 0 {return true}
			rest = rest[at+2:]
			end := strings.index(rest, "}}")
			path := strings.trim_space(rest[:end])
			if strings.has_suffix(path, ".") {return false}
			for part in strings.split_iterator(&path, ".") {
				if part == "" {return false}
				for c in transmute([]u8)part {
					switch c {
					case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
					case: return false
					}
				}
			}
			rest = rest[end+2:]
		}
	case .Object:
		for m in v.members {
			if !valid_transaction_templates(m.value) {return false}
		}
	case .Array:
		for item in v.items {
			if !valid_transaction_templates(item) {return false}
		}
	}
	return true
}

@(private)
shape :: proc(v: policy.Value, required, optional: string) -> bool {
	if v.kind != .Object {return false}
	names := required
	if names != "" {
		for name in strings.split_iterator(&names, " ") {
			if _, has := policy.member(v, name); !has {return false}
		}
	}
	for m in v.members {
		if !listed(required, m.key) && !listed(optional, m.key) {return false}
	}
	return true
}

@(private)
number_between :: proc(v: policy.Value, low, high: i64) -> bool {
	n, ok := policy.integer(v)
	return ok && n >= low && n <= high
}

@(private)
member_value :: proc(v: policy.Value, name: string) -> policy.Value {
	item, _ := policy.member(v, name)
	return item
}

@(private)
typed_text :: proc(v: policy.Value, limit: int) -> bool {
	return v.kind == .String && transaction_text(v.text, limit)
}

@(private)
intent_key :: proc(v: policy.Value) -> bool {
	return v.kind == .String && transaction_key(v.text, 1024)
}

@(private)
check_head :: proc(v: policy.Value, rendered: bool) -> bool {
	if !rendered && v.kind == .String {return !literal(v.text)}
	if !shape(v, "recordId version scope", "") {return false}
	if !rendered {return true}
	scope := member_value(v, "scope")
	return scope.kind == .String && lower_hex(scope.text, 64) &&
	       number_between(member_value(v, "recordId"), 1, max(i64)) &&
	       number_between(member_value(v, "version"), 1, max(i64))
}

@(private)
check_reference :: proc(v: policy.Value, rendered: bool) -> bool {
	if !rendered && v.kind == .String {return !literal(v.text)}
	if !shape(v, "version ownerSHA256 slot key sha256", "") {return false}
	if !rendered {return true}
	owner := member_value(v, "ownerSHA256")
	digest := member_value(v, "sha256")
	return owner.kind == .String && lower_hex(owner.text, 64) &&
	       digest.kind == .String && lower_hex(digest.text, 64) &&
	       intent_key(member_value(v, "key")) &&
	       number_between(member_value(v, "slot"), 0, 1) &&
	       number_between(member_value(v, "version"), 1, 1)
}

SNAPSHOT_PAYLOAD_LIMIT :: 67_104_768
SNAPSHOT_DEFAULT_BYTES :: 7_990_000

// Shared by lowering and execution. Storage and action are literal at both
// boundaries. Only data fields can obtain values from the input.
transaction_shape :: proc(op: Op, v: policy.Value, rendered: bool, a: mem.Allocator) -> Reason {
	if v.kind != .Object || !unique_json(v, a) {return .Config}
	storage := member_value(v, "storage")
	if op == .Write_Intent_Store {
		if !shape(storage, "storeId scope", "") {return .Config}
		for m in storage.members {
			if m.value.kind != .String || !memory_name(m.value.text) {return .Config}
		}
	} else {
		if !shape(storage, "memoryId", "workflowId nodeId tag") {return .Config}
		memory_id := member_value(storage, "memoryId")
		if memory_id.kind != .String || !memory_name(memory_id.text) {return .Config}
		for m in storage.members {
			if m.key == "nodeId" && m.value.kind == .Null {continue}
			if !typed_text(m.value, 512) || !literal(m.value.text) {return .Config}
		}
	}
	action_value := member_value(v, "action")
	action := action_value.text if action_value.kind == .String else ""
	#partial switch op {
	case .Durable_Queue:
		switch action {
		case "enqueue": if !shape(v, "storage action requestId value", "") {return .Config}
		case "consume", "ack": if !shape(v, "storage action requestId", "") {return .Config}
		case: return .Config
		}
	case .Snapshot_Store:
		options := "context maxPayloadBytes"
		switch action {
		case "load": if !shape(v, "storage action", options) {return .Config}
		case "load-retained": if !shape(v, "storage action label", options) {return .Config}
		case "commit": if !shape(v, "storage action value expectedHead", options) {return .Config}
		case "retain":
			if !shape(v, "storage action label expectedHead", "context maxPayloadBytes expiresInSeconds retainedLabels") {return .Config}
		case "release": if !shape(v, "storage action label expectedHead", options) {return .Config}
		case: return .Config
		}
	case .Snapshot_Scan:
		if !shape(v, "storage", "maxPayloadBytes pageSize maxPages") {return .Config}
	case .Snapshot_Rotate:
		if !shape(v, "storage keep", "") {return .Config}
	case .Write_Intent_Store:
		switch action {
		case "stage": if !shape(v, "storage action key serializedJSON selectedReference", "") {return .Config}
		case "load": if !shape(v, "storage action reference", "") {return .Config}
		case "clear": if !shape(v, "storage action released", "") {return .Config}
		case: return .Config
		}
	case: return .Config
	}
	if !rendered && !valid_transaction_templates(v) {return .Template}
	for m in v.members {
		item := m.value
		if !rendered && item.kind == .String && !literal(item.text) {continue}
		switch m.key {
		case "expectedHead":
			if !(action == "commit" && item.kind == .Null) && !check_head(item, rendered) {return .Config}
		case "reference", "selectedReference":
			if !(m.key == "selectedReference" && item.kind == .Null) && !check_reference(item, rendered) {return .Config}
		case "requestId":
			if !typed_text(item, 128) {return .Key}
		case "key":
			if !intent_key(item) {return .Key}
		case "serializedJSON":
			if item.kind != .String {return .Value}
		case "released":
			if item.kind != .Bool || !item.boolean {return .Config}
		case "label":
			if item.kind != .String || !transaction_label(item.text) {return .Config}
		case "retainedLabels":
			if item.kind != .Array || len(item.items) > 256 {return .Config}
			for x, i in item.items {
				if !rendered && x.kind == .String && !literal(x.text) {continue}
				if x.kind != .String || !transaction_label(x.text) {return .Config}
				for y in item.items[:i] {
					if x.text == y.text {return .Config}
				}
			}
		case "expiresInSeconds": if !number_between(item, 60, 604800) {return .Config}
		case "maxPayloadBytes": if !number_between(item, 1, SNAPSHOT_PAYLOAD_LIMIT) {return .Config}
		case "pageSize": if !number_between(item, 1, 100) {return .Config}
		case "maxPages": if !number_between(item, 1, 10) {return .Config}
		case "keep": if !number_between(item, 0, 256) {return .Config}
		}
	}
	return .None
}

check_transaction :: proc(op: Op, source: string, a: mem.Allocator) -> Reason {
	if len(source) > MAX_CONFIG_BYTES {return .Limit}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	latch := policy.Latch{backing = mem.dynamic_arena_allocator(&arena)}
	work := policy.latch_allocator(&latch)
	v, ok := policy.parse(source, work)
	reason := transaction_shape(op, v, false, work) if ok else .Config
	return .Out_Of_Memory if latch.failed else reason
}
