package google_service_reader

import "../spec"
import "../wire"

MAX_CURSOR_BYTES :: wire.MAX_CURSOR_BYTES

Pages :: struct {
	count, items: int,
	cursors: [spec.MAX_PAGES][MAX_CURSOR_BYTES]u8,
	lengths: [spec.MAX_PAGES]int,
	finished: bool,
}

Page_Decision :: enum u8 {Invalid, Complete, More}

// page records a complete validated response page and returns only the next
// query value. Provider cursor bytes never become part of public results.
page :: proc(state: ^Pages, item_count: int, cursor: string, query: []u8, base_query := "") -> (Page_Decision, string) {
	if state == nil || state.finished || state.count < 0 || state.count >= spec.MAX_PAGES ||
	   state.items < 0 || state.items > spec.MAX_ITEMS || item_count < 0 ||
	   item_count > spec.MAX_ITEMS - state.items || len(cursor) > MAX_CURSOR_BYTES {
		return .Invalid, ""
	}
	if cursor == "" {
		state.count += 1
		state.items += item_count
		state.finished = true
		return .Complete, ""
	}
	if state.count + 1 >= spec.MAX_PAGES || state.items + item_count >= spec.MAX_ITEMS {
		return .Invalid, ""
	}
	for index in 0..<state.count {
		length := state.lengths[index]
		if length <= 0 || length > MAX_CURSOR_BYTES ||
		   cursor == string(state.cursors[index][:length]) {return .Invalid, ""}
	}
	out := wire.Buffer{data = query}
	if base_query != "" {wire.write(&out, base_query, "&")}
	wire.write(&out, "pageToken=")
	hex := "0123456789ABCDEF"
	for index in 0..<len(cursor) {
		c := cursor[index]
		switch c {
		case 'a'..='z', 'A'..='Z', '0'..='9', '-', '_', '.', '~':
			wire.write(&out, cursor[index:index + 1])
		case '+', '/', '=':
			encoded := [3]u8{'%', hex[c >> 4], hex[c & 15]}
			wire.write(&out, string(encoded[:]))
		case:
			return .Invalid, ""
		}
	}
	if out.failed || out.used > wire.MAX_QUERY_BYTES {return .Invalid, ""}
	copy(state.cursors[state.count][:], cursor)
	state.lengths[state.count] = len(cursor)
	state.count += 1
	state.items += item_count
	return .More, string(query[:out.used])
}
