#+test
#+build darwin

package webhost

import "core:testing"
import lw "../localweb"

@(private = "file")
Account_Wire_Text :: struct {
	value: string,
	size, offset: int,
}

@(private = "file")
Account_Wire_Header :: struct {
	name, value: Account_Wire_Text,
}

@(private = "file")
Account_Wire_Call :: enum {frame, parse, line, authority, fetch, inputs, skip}

@(private = "file")
Account_Wire_Calls :: [Account_Wire_Call]int

@(private = "file")
Account_Wire_Probe :: struct {
	id, request, extra, terminator, tail: string,
	repeat_x: int,
	end, count: int,
	parse_error: Head_Error,
	target, version: Account_Wire_Text,
	headers, extra_headers: []Account_Wire_Header,
	has_length, chunked: bool,
	length: u64,
	port: u16,
	peer: bool,
	line: lw.Account_Line,
	authority: lw.Account_Authority_Fields,
	fetch: lw.Account_Fields,
	forbidden: bool,
	inputs: lw.Account_Head_Inputs,
	calls: Account_Wire_Calls,
}

@(private = "file")
Account_Wire_Difference :: struct {
	field: string,
	header: int,
}

@(private = "file")
account_wire_note :: proc(first: ^Account_Wire_Difference, matches: bool, field: string, header := -1) {
	if !matches && first.field == "" {
		first^ = {field, header}
	}
}

// Check size and address before reading a parser-supplied string.
@(private = "file")
account_wire_borrow :: proc(got: string, want: Account_Wire_Text, wire: []u8) -> bool {
	if len(got) != want.size {return false}
	if want.size != 0 {
		if want.offset < 0 || want.offset >= len(wire) || want.size > len(wire) - want.offset {
			return false
		}
		if raw_data(got) != raw_data(wire[want.offset:]) {return false}
	}
	return got == want.value
}

@(private = "file")
account_wire_native :: proc(head: ^Head, probe: Account_Wire_Probe, wire: []u8,
                            first: ^Account_Wire_Difference) -> bool {
	method := account_wire_borrow(head.method, {"GET", 3, 0}, wire)
	target := account_wire_borrow(head.target, probe.target, wire)
	version := account_wire_borrow(head.version, probe.version, wire)
	account_wire_note(first, method, "method")
	account_wire_note(first, target, "target")
	account_wire_note(first, version, "version")
	account_wire_note(first, head.status == 0, "status")

	count := head.count == probe.count && head.count >= 0 &&
	         head.count <= 100 && head.count <= len(head.headers) &&
	         head.count == len(probe.headers) + len(probe.extra_headers)
	account_wire_note(first, count, "count")
	borrows := method && target && version && count
	if count {
		for i in 0 ..< head.count {
			want: Account_Wire_Header
			if i < len(probe.headers) {
				want = probe.headers[i]
			} else {
				want = probe.extra_headers[i - len(probe.headers)]
			}
			name := account_wire_borrow(head.headers[i].name, want.name, wire)
			value := account_wire_borrow(head.headers[i].value, want.value, wire)
			account_wire_note(first, name, "header.name", i)
			account_wire_note(first, value, "header.value", i)
			borrows = borrows && name && value
		}
	}
	account_wire_note(first, head.has_length == probe.has_length, "has_length")
	account_wire_note(first, head.chunked == probe.chunked, "chunked")
	account_wire_note(first, head.length == probe.length, "length")
	return borrows
}

@(private = "file")
account_wire_same_descriptor :: proc(a, b: string) -> bool {
	return len(a) == len(b) && raw_data(a) == raw_data(b)
}

// Once the parser's borrows are validated, unchanged descriptors and an
// unchanged byte snapshot also establish unchanged contents, including for
// the request line. This comparison never reads through a changed descriptor.
@(private = "file")
account_wire_intact :: proc(head, saved: ^Head, storage, snapshot: ^[1024]u8,
                            first: ^Account_Wire_Difference) -> bool {
	bytes := storage^ == snapshot^
	account_wire_note(first, bytes, "source")
	method := account_wire_same_descriptor(head.method, saved.method)
	target := account_wire_same_descriptor(head.target, saved.target)
	version := account_wire_same_descriptor(head.version, saved.version)
	status := head.status == saved.status
	count := head.count == saved.count
	account_wire_note(first, method, "method")
	account_wire_note(first, target, "target")
	account_wire_note(first, version, "version")
	account_wire_note(first, status, "status")
	account_wire_note(first, count, "count")

	intact := bytes && method && target && version && status && count
	for got, i in head.headers {
		name := account_wire_same_descriptor(got.name, saved.headers[i].name)
		value := account_wire_same_descriptor(got.value, saved.headers[i].value)
		account_wire_note(first, name, "header.name", i)
		account_wire_note(first, value, "header.value", i)
		intact = intact && name && value
	}

	has_length := head.has_length == saved.has_length
	chunked := head.chunked == saved.chunked
	length := head.length == saved.length
	account_wire_note(first, has_length, "has_length")
	account_wire_note(first, chunked, "chunked")
	account_wire_note(first, length, "length")
	return intact && has_length && chunked && length
}

@(private = "file")
account_wire_compare_line :: proc(first: ^Account_Wire_Difference, got, want: lw.Account_Line) {
	account_wire_note(first, got.method == want.method, "method")
	account_wire_note(first, got.path == want.path, "path")
}

@(private = "file")
account_wire_compare_authority :: proc(first: ^Account_Wire_Difference, got, want: lw.Account_Authority_Fields) {
	account_wire_note(first, got.host == want.host, "host")
	account_wire_note(first, got.origin == want.origin, "origin")
}

@(private = "file")
account_wire_compare_fetch :: proc(first: ^Account_Wire_Difference, got, want: lw.Account_Fields, forbidden: bool) {
	account_wire_note(first, got.site == want.site, "site")
	account_wire_note(first, got.mode == want.mode, "mode")
	account_wire_note(first, got.dest == want.dest, "dest")
	account_wire_note(first, got.authorization == want.authorization, "authorization")
	account_wire_note(first, got.riela == want.riela, "riela")
	account_wire_note(first, (got.authorization || got.riela) == forbidden, "forbiddenFieldsPresent")
}

@(private = "file")
account_wire_compare_inputs :: proc(first: ^Account_Wire_Difference, got, want: lw.Account_Head_Inputs) {
	account_wire_note(first, got.peer_loopback == want.peer_loopback, "peer_loopback")
	account_wire_note(first, got.announced == want.announced, "announced")
	account_wire_note(first, got.cookie_field_present == want.cookie_field_present, "cookie_field_present")
}

@(private = "file")
account_wire_copy :: proc(storage: ^[1024]u8, used: ^int, fragment: string,
                          first: ^Account_Wire_Difference) -> bool {
	if used^ < 0 || used^ > len(storage^) || len(fragment) > len(storage^) - used^ {
		account_wire_note(first, false, "copy_space")
		return false
	}
	copied := copy(storage[used^:], fragment)
	account_wire_note(first, copied == len(fragment), "copy_count")
	if copied != len(fragment) {return false}
	used^ += copied
	return true
}

@(private = "file")
account_wire_probe :: proc(probe: Account_Wire_Probe, calls: ^Account_Wire_Calls, first: ^Account_Wire_Difference) {
	FIELDS :: "Host: localhost:17879\r\n" +
	          "Sec-Fetch-Site: same-origin\r\n" +
	          "Sec-Fetch-Mode: same-origin\r\n" +
	          "Sec-Fetch-Dest: empty\r\n"

	storage: [1024]u8
	for &byte in storage {byte = 0xa5}
	used := 0
	if !account_wire_copy(&storage, &used, probe.request, first) {return}
	if !account_wire_copy(&storage, &used, FIELDS, first) {return}
	for _ in 0 ..< probe.repeat_x {
		if !account_wire_copy(&storage, &used, "X:\r\n", first) {return}
	}
	if !account_wire_copy(&storage, &used, probe.extra, first) {return}
	if !account_wire_copy(&storage, &used, probe.terminator, first) {return}
	if !account_wire_copy(&storage, &used, probe.tail, first) {return}
	snapshot := storage

	calls[.frame] += 1
	end := head_end(storage[:used])
	end_ok := end == probe.end && (end == -1 || (end >= 4 && end <= used))
	account_wire_note(first, end_ok, "end")
	bytes := storage == snapshot
	account_wire_note(first, bytes, "source")
	if !end_ok || !bytes {return}
	if end == -1 {
		account_wire_note(first, used == 138, "used")
		if used == 138 {calls[.skip] += 1}
		return
	}

	used_ok := used == end + len(probe.tail)
	tail_ok := len(storage[end:used]) == len(probe.tail) && string(storage[end:used]) == probe.tail
	account_wire_note(first, used_ok, "used")
	account_wire_note(first, tail_ok, "tail")
	if !used_ok || !tail_ok {return}

	head: Head
	calls[.parse] += 1
	err := parse_head(string(storage[:end]), false, &head)
	account_wire_note(first, err == probe.parse_error, "parse_error")
	bytes = storage == snapshot
	account_wire_note(first, bytes, "source")
	if !bytes || err != probe.parse_error {return}
	if err != .None {
		calls[.skip] += 1
		return
	}

	// head's strings borrow storage until the last observer returns.
	if !account_wire_native(&head, probe, storage[:end], first) {return}
	saved := head
	hs := head.headers[:head.count]

	calls[.line] += 1
	line := lw.account_request_line(head.method, head.target)
	account_wire_compare_line(first, line, probe.line)
	intact := account_wire_intact(&head, &saved, &storage, &snapshot, first)

	authority: lw.Account_Authority_Fields
	fetch: lw.Account_Fields
	inputs: lw.Account_Head_Inputs
	if intact {
		calls[.authority] += 1
		authority = lw.account_authority_fields(hs, probe.port)
		account_wire_compare_authority(first, authority, probe.authority)
		intact = account_wire_intact(&head, &saved, &storage, &snapshot, first)
	}
	if intact {
		calls[.fetch] += 1
		fetch = lw.account_fetch_fields(hs)
		account_wire_compare_fetch(first, fetch, probe.fetch, probe.forbidden)
		intact = account_wire_intact(&head, &saved, &storage, &snapshot, first)
	}
	if intact {
		calls[.inputs] += 1
		inputs = lw.account_head_inputs(hs, probe.peer, head.length)
		account_wire_compare_inputs(first, inputs, probe.inputs)
		_ = account_wire_intact(&head, &saved, &storage, &snapshot, first)
	}

	hs = nil
	saved = {}
	head = {}
	for &byte in storage {byte = '!'}
	account_wire_compare_line(first, line, probe.line)
	if calls[.authority] == 1 {account_wire_compare_authority(first, authority, probe.authority)}
	if calls[.fetch] == 1 {account_wire_compare_fetch(first, fetch, probe.fetch, probe.forbidden)}
	if calls[.inputs] == 1 {account_wire_compare_inputs(first, inputs, probe.inputs)}
}

@(test)
account_head_wire :: proc(t: ^testing.T) {
	REQUEST :: "GET /api/v1/auth/status HTTP/1.1\r\n"
	MIXED_REQUEST :: "GET /api/v1/auth/status? HTTP/1.1\r\n"
	FIXED :: "Content-Length: 0\r\n"
	SHORT :: "Content-Length: 2\r\n"
	CHUNK :: "Transfer-Encoding: chunked\r\n"
	MIXED :: "hOsT: x\r\nOrigin: http://localhost:17879\r\nAuthorization:\r\nX-Riela-X:\r\ncOoKiE:\r\n"

	target := Account_Wire_Text{"/api/v1/auth/status", 19, 4}
	version := Account_Wire_Text{"HTTP/1.1", 8, 24}
	headers := [?]Account_Wire_Header{
		{{"Host", 4, 34}, {"localhost:17879", 15, 40}},
		{{"Sec-Fetch-Site", 14, 57}, {"same-origin", 11, 73}},
		{{"Sec-Fetch-Mode", 14, 86}, {"same-origin", 11, 102}},
		{{"Sec-Fetch-Dest", 14, 115}, {"empty", 5, 131}},
	}
	fixed_headers := [?]Account_Wire_Header{{{"Content-Length", 14, 138}, {"0", 1, 154}}}
	short_headers := [?]Account_Wire_Header{{{"Content-Length", 14, 138}, {"2", 1, 154}}}
	chunk_headers := [?]Account_Wire_Header{{{"Transfer-Encoding", 17, 138}, {"chunked", 7, 157}}}
	mixed_headers := [?]Account_Wire_Header{
		{{"Host", 4, 35}, {"localhost:17879", 15, 41}},
		{{"Sec-Fetch-Site", 14, 58}, {"same-origin", 11, 74}},
		{{"Sec-Fetch-Mode", 14, 87}, {"same-origin", 11, 103}},
		{{"Sec-Fetch-Dest", 14, 116}, {"empty", 5, 132}},
		{{"hOsT", 4, 139}, {"x", 1, 145}},
		{{"Origin", 6, 148}, {"http://localhost:17879", 22, 156}},
		{{"Authorization", 13, 180}, {"", 0, 194}},
		{{"X-Riela-X", 9, 196}, {"", 0, 206}},
		{{"cOoKiE", 6, 208}, {"", 0, 215}},
	}

	line := lw.Account_Line{method = .get, path = .status}
	authority := lw.Account_Authority_Fields{host = .exact, origin = .absent}
	fetch := lw.Account_Fields{site = .exact, mode = .exact, dest = .exact, authorization = false, riela = false}
	inputs := lw.Account_Head_Inputs{peer_loopback = true, announced = 0, cookie_field_present = false}
	observe := Account_Wire_Calls{.frame = 1, .parse = 1, .line = 1, .authority = 1, .fetch = 1, .inputs = 1, .skip = 0}
	no_head := Account_Wire_Calls{.frame = 1, .parse = 0, .line = 0, .authority = 0, .fetch = 0, .inputs = 0, .skip = 1}
	refused := Account_Wire_Calls{.frame = 1, .parse = 1, .line = 0, .authority = 0, .fetch = 0, .inputs = 0, .skip = 1}

	probes := [?]Account_Wire_Probe{
		// Head row 2326/input 17. Base alone compares forward to ceremony
		// 1222/input 1047 and joins.json cut 2. GET, the literal target,
		// localhost at P, absent Origin, and the three Fetch literals
		// correspond to Known Ids. No Cookie field supplies the field-free
		// operand only. The OR is Known false and announced is Known Wide
		// "0". Peer comes from the head row. Framing is checked separately.
		{id = "Base", request = REQUEST, terminator = "\r\n", end = 140, count = 4, parse_error = .None,
		 target = target, version = version, headers = headers[:], has_length = false, chunked = false, length = 0,
		 port = 17879, peer = true, line = line, authority = authority, fetch = fetch, forbidden = false,
		 inputs = inputs, calls = observe},
		// Head row/input 23/23.
		{id = "Peer", request = REQUEST, terminator = "\r\n", end = 140, count = 4, parse_error = .None,
		 target = target, version = version, headers = headers[:], has_length = false, chunked = false, length = 0,
		 port = 17879, peer = false, line = line, authority = authority, fetch = fetch, forbidden = false,
		 inputs = {peer_loopback = false, announced = 0, cookie_field_present = false}, calls = observe},
		{id = "Port", request = REQUEST, terminator = "\r\n", end = 140, count = 4, parse_error = .None,
		 target = target, version = version, headers = headers[:], has_length = false, chunked = false, length = 0,
		 port = 17880, peer = true, line = line, authority = {host = .wrong, origin = .absent},
		 fetch = fetch, forbidden = false, inputs = inputs, calls = observe},
		// Head row/input 2508/1842.
		{id = "Fixed", request = REQUEST, extra = FIXED, terminator = "\r\n", end = 159, count = 5,
		 parse_error = .None, target = target, version = version, headers = headers[:], extra_headers = fixed_headers[:],
		 has_length = true, chunked = false, length = 0, port = 17879, peer = true, line = line,
		 authority = authority, fetch = fetch, forbidden = false, inputs = inputs, calls = observe},
		// Head row/input 2516/1850.
		{id = "Extra", request = REQUEST, extra = FIXED, terminator = "\r\n", tail = "x", end = 159, count = 5,
		 parse_error = .None, target = target, version = version, headers = headers[:], extra_headers = fixed_headers[:],
		 has_length = true, chunked = false, length = 0, port = 17879, peer = true, line = line,
		 authority = authority, fetch = fetch, forbidden = false, inputs = inputs, calls = observe},
		// Head row/input 2509/1843.
		{id = "Chunk", request = REQUEST, extra = CHUNK, terminator = "\r\n", tail = "0\r\n\r\n",
		 end = 168, count = 5, parse_error = .None, target = target, version = version, headers = headers[:],
		 extra_headers = chunk_headers[:], has_length = false, chunked = true, length = 0, port = 17879, peer = true,
		 line = line, authority = authority, fetch = fetch, forbidden = false, inputs = inputs, calls = observe},
		// Head row/input 2512/1846.
		{id = "Short", request = REQUEST, extra = SHORT, terminator = "\r\n", tail = "{", end = 159, count = 5,
		 parse_error = .None, target = target, version = version, headers = headers[:], extra_headers = short_headers[:],
		 has_length = true, chunked = false, length = 2, port = 17879, peer = true, line = line,
		 authority = authority, fetch = fetch, forbidden = false,
		 inputs = {peer_loopback = true, announced = 2, cookie_field_present = false}, calls = observe},
		{id = "Mixed", request = MIXED_REQUEST, extra = MIXED, terminator = "\r\n", end = 219, count = 9,
		 parse_error = .None, target = {"/api/v1/auth/status?", 20, 4}, version = {"HTTP/1.1", 8, 25},
		 headers = mixed_headers[:], has_length = false, chunked = false, length = 0, port = 17879, peer = true,
		 line = {method = .get, path = .other}, authority = {host = .duplicate, origin = .exact},
		 fetch = {site = .exact, mode = .exact, dest = .exact, authorization = true, riela = true}, forbidden = true,
		 inputs = {peer_loopback = true, announced = 0, cookie_field_present = true}, calls = observe},
		{id = "Incomplete", request = REQUEST, end = -1, calls = no_head},
		// Head row/input 2514/1848.
		{id = "Conflict", request = REQUEST, extra = SHORT + CHUNK, terminator = "\r\n", end = 187,
		 parse_error = .Invalid, calls = refused},
		{id = "Limit", request = REQUEST, repeat_x = 96, extra = "Cookie:\r\n", terminator = "\r\n", end = 533,
		 parse_error = .Too_Many, calls = refused},
	}

	totals: Account_Wire_Calls
	first_probe: string
	first: Account_Wire_Difference
	for probe in probes {
		calls: Account_Wire_Calls
		difference: Account_Wire_Difference
		account_wire_probe(probe, &calls, &difference)
		account_wire_note(&difference, calls == probe.calls, "call_counts")
		for count, kind in calls {totals[kind] += count}
		if first_probe == "" && difference.field != "" {
			first_probe = probe.id
			first = difference
		}
	}

	if first_probe == "" {
		first_probe = "Totals"
		account_wire_note(&first, len(probes) == 11, "probes")
		want := Account_Wire_Calls{.frame = 11, .parse = 10, .line = 8, .authority = 8, .fetch = 8, .inputs = 8, .skip = 3}
		account_wire_note(&first, totals == want, "call_counts")
	}
	if first.field != "" && first.header >= 0 {
		testing.expectf(t, false, "%s %s[%d]", first_probe, first.field, first.header)
	} else {
		testing.expectf(t, first.field == "", "%s %s", first_probe, first.field)
	}
}
