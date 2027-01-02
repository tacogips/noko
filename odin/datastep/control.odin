package datastep

import "core:strings"

@(private)
control_get :: proc(v: ^Value, key: string) -> ^Value {
	if v == nil {return nil}
	item, _ := member(v, key)
	return item
}

@(private)
control_open :: proc(v: ^Value, partial: bool) -> bool {
	return partial && v != nil && v.kind == .String && has_template(v)
}

@(private)
control_keys :: proc(v: ^Value, required, optional: []string, partial: bool) -> Reason {
	if control_open(v, partial) {return .None}
	if v == nil || v.kind != .Object {return .Shape}
	for key in required {
		if control_get(v, key) == nil {return .Config}
	}
	for m in v.members {
		found := false
		for key in required {if key == m.key {found = true; break}}
		if !found {
			for key in optional {if key == m.key {found = true; break}}
		}
		if !found {return .Config}
	}
	return .None
}

@(private)
control_array :: proc(v: ^Value, lo, hi: int) -> ([]^Value, Reason) {
	if v == nil || v.kind != .Array {return nil, .Shape}
	if len(v.items) > hi {return nil, .Limit}
	if len(v.items) < lo {return nil, .Config}
	return v.items, .None
}

@(private)
control_uint :: proc(v: ^Value, lo, hi, fallback: int, partial: bool) -> (int, Reason) {
	if v == nil || control_open(v, partial) {return fallback, .None}
	if v.kind != .Number || len(v.text) > 19 {return 0, .Config}
	n, ok := plain_uint(v)
	if !ok || n < lo || n > hi {return 0, .Config}
	return n, .None
}

@(private)
control_bool :: proc(v: ^Value, fallback, partial: bool) -> (bool, Reason) {
	if v == nil || control_open(v, partial) {return fallback, .None}
	if v.kind != .True && v.kind != .False {return false, .Config}
	return v.kind == .True, .None
}

@(private)
control_string :: proc(v: ^Value, lo, hi: int) -> (string, Reason) {
	if v == nil || v.kind != .String {return "", .Shape}
	if len(v.text) > hi {return "", .Limit}
	if len(v.text) < lo {return "", .Config}
	return v.text, .None
}

@(private)
control_null :: proc(v: ^Value) -> bool {
	return v == nil || v.kind == .Null
}

@(private)
control_join_text :: proc(w: ^Work, parts: []string) -> (string, Reason) {
	total := 0
	for part in parts {
		if len(part) > w.limits.value_bytes-total {return "", .Limit}
		total += len(part)
	}
	if r := tick_bytes(w, total); r != .None {return "", r}
	s, err := strings.concatenate(parts, w.a)
	if err != nil {return "", .Out_Of_Memory}
	return s, .None
}

@(private)
control_envelope :: proc(w: ^Work, payload: ^Value, conditions: []Member = nil) -> (out: ^Value, r: Reason) {
	m, err := make([]Member, len(conditions)+1, w.a)
	if err != nil {return nil, .Out_Of_Memory}
	m[0] = {"always", mk_bool(w, true) or_return}
	copy(m[1:], conditions)
	conditions_value := object_of(w, m) or_return
	return object_of(w, {{"when", conditions_value}, {"payload", payload}})
}

@(private)
control_values :: proc(w: ^Work, values: []^Value) -> (out: ^Value, r: Reason) {
	copied, err := make([]^Value, len(values), w.a)
	if err != nil {return nil, .Out_Of_Memory}
	copy(copied, values)
	return mk_array(w, copied)
}

@(private)
control_find_text :: proc(w: ^Work, values: []^Value, name: string) -> (index: int, r: Reason) {
	for v, i in values {
		if v == nil {continue}
		tick_bytes(w, min(len(v.text), len(name))) or_return
		if v.text == name {return i, .None}
	}
	return -1, .None
}
