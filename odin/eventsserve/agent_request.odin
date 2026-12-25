package eventsserve

// The frame a server gives its child on standard input. It carries the launch
// grant and the event values, which never appear in an argument list.

import "base:runtime"
import "core:strings"

// 270336 value bytes, six bytes each when escaped, plus paths.
MAX_AGENT_REQUEST_BYTES :: 2 << 20

Agent_Request :: struct {
	store, snapshot, claude, workdir, home, model: string,
	run_id, deadline_ms:                           u64,
	max_steps:                                     u32,
	inputs:                                        []Pair,
}

@(private)
AGENT_REQUEST_MEMBERS :: 10

@(private)
put_unsigned :: proc(out: ^[dynamic]u8, value: u64) {
	buf: [24]u8
	i := len(buf)
	x := value
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	put(out, string(buf[i:]))
}

// Canonical decimal from 1 to max(u64).
@(private)
parse_unsigned :: proc "contextless" (text: string) -> (u64, bool) {
	if len(text) == 0 || text[0] == '0' {
		return 0, false
	}
	value: u64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		digit := u64(c - '0')
		if value > (max(u64) - digit) / 10 {
			return 0, false
		}
		value = value * 10 + digit
	}
	return value, true
}

// Members are written in sorted order.
render_agent_request :: proc(out: ^[dynamic]u8, r: Agent_Request) {
	put(out, `{"claude":`)
	put_quoted(out, r.claude)
	put(out, `,"deadline_ms":`)
	put_unsigned(out, r.deadline_ms)
	put(out, `,"home":`)
	put_quoted(out, r.home)
	put(out, `,"inputs":{`)
	for pair, i in r.inputs {
		if i != 0 {
			put(out, ",")
		}
		put_quoted(out, pair.name)
		put(out, ":")
		put_quoted(out, pair.value)
	}
	put(out, `},"max_steps":`)
	put_unsigned(out, u64(r.max_steps))
	put(out, `,"model":`)
	put_quoted(out, r.model)
	put(out, `,"run_id":"`)
	put_unsigned(out, r.run_id)
	put(out, `","snapshot":`)
	put_quoted(out, r.snapshot)
	put(out, `,"store":`)
	put_quoted(out, r.store)
	put(out, `,"workdir":`)
	put_quoted(out, r.workdir)
	put(out, "}")
}

// A nonempty string member without NUL, copied to allocator.
@(private)
request_text :: proc(d: ^Doc, key: string, allocator: runtime.Allocator) -> (string, bool) {
	n, found := member_of_kind(d, 0, key, .String)
	if !found || d.nodes[n].text == "" || strings.index_byte(d.nodes[n].text, 0) >= 0 {
		return "", false
	}
	text, err := strings.clone(d.nodes[n].text, allocator)
	return text, err == nil
}

@(private)
request_number :: proc(d: ^Doc, key: string, high: u64) -> (u64, bool) {
	n, found := member_of_kind(d, 0, key, .Number)
	if !found {
		return 0, false
	}
	value, ok := parse_unsigned(d.nodes[n].text)
	return value, ok && value <= high
}

// Strings and the slice belong to allocator, an arena.
parse_agent_request :: proc(data: []u8, allocator: runtime.Allocator) -> (r: Agent_Request, ok: bool) {
	if len(data) > MAX_AGENT_REQUEST_BYTES {
		return {}, false
	}
	d := parse(data, allocator) or_return
	defer destroy(&d)
	// The parser rejects duplicate members, so the count and the ten lookups
	// together admit exactly these.
	if d.nodes[0].kind != .Object || d.nodes[0].count != AGENT_REQUEST_MEMBERS {
		return {}, false
	}
	out: Agent_Request
	out.claude = request_text(&d, "claude", allocator) or_return
	out.home = request_text(&d, "home", allocator) or_return
	out.model = request_text(&d, "model", allocator) or_return
	out.snapshot = request_text(&d, "snapshot", allocator) or_return
	out.store = request_text(&d, "store", allocator) or_return
	out.workdir = request_text(&d, "workdir", allocator) or_return
	id := request_text(&d, "run_id", allocator) or_return
	out.run_id = parse_unsigned(id) or_return
	out.deadline_ms = request_number(&d, "deadline_ms", MAX_AGENT_DEADLINE_MS) or_return
	steps := request_number(&d, "max_steps", MAX_AGENT_STEPS) or_return
	out.max_steps = u32(steps)
	values := member_of_kind(&d, 0, "inputs", .Object) or_return
	pairs, err := make([]Pair, d.nodes[values].count, allocator)
	if err != nil {
		return {}, false
	}
	at := 0
	for i := d.nodes[values].first; i != 0; i = d.nodes[i].sibling {
		if d.nodes[i].kind != .String || at >= len(pairs) {
			return {}, false
		}
		name, name_err := strings.clone(d.nodes[i].key, allocator)
		value, value_err := strings.clone(d.nodes[i].text, allocator)
		if name_err != nil || value_err != nil {
			return {}, false
		}
		pairs[at] = {name, value}
		at += 1
	}
	out.inputs = pairs[:at]
	return out, true
}
