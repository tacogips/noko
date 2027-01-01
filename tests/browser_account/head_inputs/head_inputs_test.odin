#+test

package head_inputs

import "core:testing"
import lw "noko:localweb"

Head_Input_Probe :: struct {
	id:            string,
	headers:       []lw.Header,
	peer_loopback: bool,
	announced:     u64,
	expected:      lw.Account_Head_Inputs,
	omit_last:     bool,
}

Header_Bytes :: struct {
	name:  [16]u8,
	value: [1]u8,
}

head_input_difference :: proc(actual, expected: lw.Account_Head_Inputs) -> string {
	switch {
	case actual.peer_loopback != expected.peer_loopback: return "peer_loopback"
	case actual.announced != expected.announced: return "announced"
	case actual.cookie_field_present != expected.cookie_field_present: return "cookie_field_present"
	}
	return ""
}

header_difference :: proc(entries, literals: []lw.Header, storage: []Header_Bytes) -> string {
	for literal, i in literals {
		name := string(storage[i].name[:len(literal.name)])
		value := string(storage[i].value[:len(literal.value)])
		if name != literal.name || entries[i].name != literal.name ||
		   raw_data(entries[i].name) != raw_data(name) {return "input.name"}
		if value != literal.value || entries[i].value != literal.value ||
		   raw_data(entries[i].value) != raw_data(value) {return "input.value"}
	}
	return ""
}

observe_head_input_probe :: proc(probe: Head_Input_Probe) -> string {
	storage: [100]Header_Bytes
	backing: [100]lw.Header
	entries: []lw.Header
	if probe.headers != nil {
		entries = backing[:len(probe.headers)]
	}
	for literal, i in probe.headers {
		name := storage[i].name[:len(literal.name)]
		value := storage[i].value[:len(literal.value)]
		copy(name, literal.name)
		copy(value, literal.value)
		entries[i] = {string(name), string(value)}
	}

	offered := entries
	if probe.omit_last {
		offered = entries[:99]
	}
	before := header_difference(entries, probe.headers, storage[:])
	actual := lw.account_head_inputs(offered, probe.peer_loopback, probe.announced)
	observed := head_input_difference(actual, probe.expected)
	after := header_difference(entries, probe.headers, storage[:])
	for &entry, i in entries {
		for &byte in storage[i].name {byte = '!'}
		for &byte in storage[i].value {byte = '!'}
		entry = {}
	}
	saved := head_input_difference(actual, probe.expected)

	if before != "" {return before}
	if observed != "" {return observed}
	if after != "" {return after}
	return saved
}

@(test)
account_head_input_observations :: proc(t: ^testing.T) {
	empty_cookie := lw.Header{"Cookie", ""}
	unrelated := lw.Header{"X-Unrelated", "?"}
	last_cookie: [100]lw.Header
	for &header in last_cookie[:99] {
		header = unrelated
	}
	last_cookie[99] = empty_cookie

	probes := [?]Head_Input_Probe{
		// Row 2326 / input 17 supplies the candidate operands for the partial
		// ceremony 1222/2 comparison. An absent length supplies initialized zero.
		{"2326", nil, true, 0, {true, 0, false}, false},
		{"23", nil, false, 0, {false, 0, false}, false},
		{"2508", nil, true, 0, {true, 0, false}, false}, // fixed zero
		{"2509", nil, true, 0, {true, 0, false}, false}, // chunked with absent length
		{"2510", nil, true, 2, {true, 2, false}, false}, // fixed two
		{"2512", nil, true, 2, {true, 2, false}, false}, // fixed two, one decoded
		{"2516", nil, true, 0, {true, 0, false}, false}, // fixed zero with surplus
		{"2327", {empty_cookie}, true, 0, {true, 0, true}, false}, // otherPairs
		{"2331", {empty_cookie, empty_cookie}, true, 0, {true, 0, true}, false}, // repeatedFields
		{"2332", {empty_cookie}, true, 0, {true, 0, true}, false}, // repeatedEqual
		{"2334", {empty_cookie}, true, 0, {true, 0, true}, false}, // malformed pair form

		{"nil", nil, false, 1, {false, 1, false}, false},
		{"unrelated names", {{"Set-Cookie", ""}, {"Cookie2", ""}, {"Cookie-X", ""}}, true, 65535, {true, 65535, false}, false},
		{"cOoKiE alone", {{"cOoKiE", ""}}, false, 65536, {false, 65536, true}, false},
		{"Cookie between unrelated names", {unrelated, empty_cookie, {"Cookie-X", ""}}, true, 65537, {true, 65537, true}, false},
		{"repeated empty Cookie", {empty_cookie, {"cOoKiE", ""}, unrelated}, false, 18446744073709551615, {false, 18446744073709551615, true}, false},
		{"repeated inert Cookie", {{"Cookie", "?"}, {"cOoKiE", "?"}, unrelated}, false, 18446744073709551615, {false, 18446744073709551615, true}, false},
		{"Cookie at field 100", last_cookie[:], true, 0, {true, 0, true}, false},
		{"Cookie outside 99 fields", last_cookie[:], true, 0, {true, 0, false}, true},
	}

	first_probe, first_field := "", ""
	for probe in probes {
		field := observe_head_input_probe(probe)
		if first_field == "" && field != "" {
			first_probe, first_field = probe.id, field
		}
	}
	testing.expectf(t, first_field == "", "%s: %s", first_probe, first_field)
}
