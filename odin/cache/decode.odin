// Typed decoding of the entry documents shared by the CLI and workflow
// adapters. Unknown members are ignored and repeated known members refused.
// Results borrow from the parsed value and the current allocator.
package cache

import policy "../cachepolicy"

@(private)
once :: proc(object: policy.Value, name: string) -> (value: policy.Value, count: int) {
	for m in object.members {
		if m.key == name {
			value = m.value
			count += 1
		}
	}
	return
}

@(private)
text_member :: proc(object: policy.Value, name: string) -> (string, bool) {
	value, count := once(object, name)
	return value.text, count == 1 && value.kind == .String
}

@(private)
flag_member :: proc(object: policy.Value, name: string, required: bool) -> (bool, bool) {
	value, count := once(object, name)
	if count == 0 {
		return false, !required
	}
	return value.boolean, count == 1 && value.kind == .Bool
}

decode_keys :: proc(value: policy.Value) -> (names: []string, ok: bool) {
	if value.kind != .Array {
		return
	}
	out, err := make([]string, len(value.items))
	if err != nil || len(out) != len(value.items) {
		return nil, false
	}
	names = out
	for item, i in value.items {
		if item.kind != .String {
			return nil, false
		}
		names[i] = item.text
	}
	return names, true
}

decode_puts :: proc(value: policy.Value) -> (entries: []Put, ok: bool) {
	if value.kind != .Array {
		return
	}
	out, err := make([]Put, len(value.items))
	if err != nil || len(out) != len(value.items) {
		return nil, false
	}
	entries = out
	for item, i in value.items {
		if item.kind != .Object {
			return nil, false
		}
		key := text_member(item, "key") or_return
		fetched := text_member(item, "fetchedAt") or_return
		payload, count := once(item, "payload")
		if count != 1 {
			return nil, false
		}
		guarded := flag_member(item, "protectFromEviction", false) or_return
		entries[i] = Put{key = key, fetched_at = fetched, payload = policy.canonical(payload), protect = guarded}
	}
	return entries, true
}

decode_references :: proc(value: policy.Value) -> (entries: []Reference, ok: bool) {
	if value.kind != .Array {
		return
	}
	out, err := make([]Reference, len(value.items))
	if err != nil || len(out) != len(value.items) {
		return nil, false
	}
	entries = out
	for item, i in value.items {
		if item.kind != .Object {
			return nil, false
		}
		key := text_member(item, "key") or_return
		revision := text_member(item, "revision") or_return
		entries[i] = Reference{key, revision}
	}
	return entries, true
}

decode_protections :: proc(value: policy.Value) -> (entries: []Protection, ok: bool) {
	if value.kind != .Array {
		return
	}
	out, err := make([]Protection, len(value.items))
	if err != nil || len(out) != len(value.items) {
		return nil, false
	}
	entries = out
	for item, i in value.items {
		if item.kind != .Object {
			return nil, false
		}
		key := text_member(item, "key") or_return
		revision := text_member(item, "revision") or_return
		guarded := flag_member(item, "protectFromEviction", true) or_return
		entries[i] = Protection{key, revision, guarded}
	}
	return entries, true
}
