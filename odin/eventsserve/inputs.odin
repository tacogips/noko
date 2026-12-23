package eventsserve

// Rule input templates, mock scenario shape and runtime environment frames.

import "base:runtime"
import "core:strings"

MAX_ENV_FRAME_BYTES :: 65536
MAX_ENV_VALUES :: 256

Pair :: struct {
	name, value: string,
}

@(private)
reference_value :: proc(events: ^Doc, e: Envelope, key: string, out: ^[dynamic]u8) -> bool {
	switch key {
	case "event.id":
		put(out, e.event_id)
	case "event.source_id":
		put(out, e.source_id)
	case "event.occurred_at":
		put_integer(out, e.occurred_at)
	case "event.payload":
		render(events, e.payload, out)
	case:
		field := strings.trim_prefix(key, "event.payload.")
		if field == key {
			return false
		}
		n := member(events, e.payload, field) or_return
		if events.nodes[n].kind == .String {
			put(out, events.nodes[n].text)
		} else {
			render(events, n, out)
		}
	}
	return true
}

// Each top level entry of the template object is a string. Every reference must
// resolve. The pairs borrow names from the template and own values through
// allocator, which is expected to be an arena.
render_template :: proc(
	config: ^Doc,
	node: int,
	events: ^Doc,
	e: Envelope,
	allocator: runtime.Allocator,
) -> (
	pairs: [dynamic]Pair,
	ok: bool,
) {
	pairs = make([dynamic]Pair, allocator)
	if config.nodes[node].kind != .Object {
		return pairs, false
	}
	for i := config.nodes[node].first; i != 0; i = config.nodes[i].sibling {
		if config.nodes[i].kind != .String {
			return pairs, false
		}
		value := make([dynamic]u8, allocator)
		rest := config.nodes[i].text
		for {
			start := strings.index(rest, "{{")
			if start < 0 {
				put(&value, rest)
				break
			}
			put(&value, rest[:start])
			rest = rest[start + 2:]
			end := strings.index(rest, "}}")
			if end < 0 {
				return pairs, false
			}
			reference_value(events, e, strings.trim_space(rest[:end]), &value) or_return
			rest = rest[end + 2:]
		}
		append(&pairs, Pair{config.nodes[i].key, string(value[:])})
	}
	return pairs, true
}

// {"mode":"strict"|"lenient","nodes":{id:[{"output":...}]}}
scenario_valid :: proc(d: ^Doc) -> bool {
	mode := member_of_kind(d, 0, "mode", .String) or_return
	if d.nodes[mode].text != "strict" && d.nodes[mode].text != "lenient" {
		return false
	}
	nodes := member_of_kind(d, 0, "nodes", .Object) or_return
	for i := d.nodes[nodes].first; i != 0; i = d.nodes[i].sibling {
		if d.nodes[i].key == "" || d.nodes[i].kind != .Array {
			return false
		}
		for item := d.nodes[i].first; item != 0; item = d.nodes[item].sibling {
			_ = member(d, item, "output") or_return
		}
	}
	return true
}

@(private)
env_key_valid :: proc(key: string) -> bool {
	if key == "" {
		return false
	}
	for i in 0 ..< len(key) {
		if key[i] < 0x21 || key[i] > 0x7e {
			return false
		}
	}
	return true
}

// Accepts a whole frame or nothing. generation moves only on success.
apply_environment_frame :: proc(line: []u8, generation: ^u64, allocator: runtime.Allocator) -> bool {
	if len(line) > MAX_ENV_FRAME_BYTES {
		return false
	}
	d := parse(line, allocator) or_return
	defer destroy(&d)
	if d.nodes[0].kind != .Object || d.nodes[0].count != 2 {
		return false
	}
	number := member_of_kind(&d, 0, "generation", .Number) or_return
	values := member_of_kind(&d, 0, "values", .Object) or_return
	given := parse_integer(d.nodes[number].text) or_return
	if given <= 0 || u64(given) <= generation^ || d.nodes[values].count > MAX_ENV_VALUES {
		return false
	}
	for i := d.nodes[values].first; i != 0; i = d.nodes[i].sibling {
		kind := d.nodes[i].kind
		if !env_key_valid(d.nodes[i].key) || (kind != .String && kind != .Null) {
			return false
		}
	}
	generation^ = u64(given)
	return true
}
