package eventsserve

// Rule input templates, mock scenario shape and runtime environment frames.

import "base:runtime"
import "core:strings"
import "core:mem"

MAX_ENV_FRAME_BYTES :: 65536
MAX_ENV_VALUES :: 256

Pair :: struct {
	name, value: string,
}

@(private)
reference_value :: proc(events: ^Doc, e: Envelope, key: string, out: ^Writer) -> bool {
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

// What the host accepts of one template. bytes covers the names and the values
// together.
Template_Limits :: struct {
	bindings, bytes: int,
}

// Each top level entry of the template object is a string. Every reference must
// resolve, and every name, literal and referenced value is charged against
// limits before the value grows, so a refusal costs no more than the limit. The
// pairs borrow names from the template and own values through allocator, which
// is expected to be an arena. A failure returns no pair.
render_template :: proc(
	config: ^Doc,
	node: int,
	events: ^Doc,
	e: Envelope,
	limits: Template_Limits,
	allocator: runtime.Allocator,
) -> (
	pairs: [dynamic]Pair,
	ok: bool,
) {
	if config.nodes[node].kind != .Object || config.nodes[node].count > limits.bindings {
		return nil, false
	}
	list, err := make([dynamic]Pair, 0, config.nodes[node].count, allocator)
	if err != nil {
		return nil, false
	}
	left := limits.bytes
	for i := config.nodes[node].first; i != 0; i = config.nodes[i].sibling {
		if config.nodes[i].kind != .String || len(config.nodes[i].key) > left {
			return nil, false
		}
		left -= len(config.nodes[i].key)
		value := writer(allocator, left)
		rest := config.nodes[i].text
		for !value.failed {
			start := strings.index(rest, "{{")
			if start < 0 {
				put(&value, rest)
				break
			}
			put(&value, rest[:start])
			rest = rest[start + 2:]
			end := strings.index(rest, "}}")
			if end < 0 {
				return nil, false
			}
			reference_value(events, e, strings.trim_space(rest[:end]), &value) or_return
			rest = rest[end + 2:]
		}
		if value.failed {
			return nil, false
		}
		left -= len(value.bytes)
		// The capacity is the entry count.
		append(&list, Pair{config.nodes[i].key, string(value.bytes[:])})
	}
	return list, true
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
apply_environment_frame :: proc(line: []u8, generation: ^u64, allocator: runtime.Allocator,
	visit: proc(rawptr, string) = nil, user: rawptr = nil) -> bool {
	return environment_frame(line, generation, allocator, visit, user, nil)
}

// The visitor sees a complete, validated generation. It must consume it
// transactionally. The values and decoded strings expire on return.
Environment_Visitor :: #type proc(rawptr, u64, []Environment_Value) -> bool

Environment_Value :: struct {
	name, value: string,
	is_null: bool,
}

apply_environment_values :: proc(line: []u8, generation: ^u64, allocator: runtime.Allocator,
	visit: Environment_Visitor, user: rawptr) -> bool {
	if visit == nil do return false
	backing := allocator
	return environment_frame(line, generation, {environment_wipe_alloc, &backing}, nil, user, visit)
}

@(private)
environment_wipe_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	a := (^mem.Allocator)(data)^
	#partial switch mode {
	case .Free:
		if old != nil do mem.zero_explicit(old, old_size)
	case .Resize, .Resize_Non_Zeroed:
		if old != nil {
			fresh, err := a.procedure(a.data, .Alloc, size, alignment, nil, 0, loc)
			if err != nil do return nil, err
			copy(fresh, ([^]byte)(old)[:min(old_size, size)])
			mem.zero_explicit(old, old_size)
			_, _ = a.procedure(a.data, .Free, 0, alignment, old, old_size, loc)
			return fresh, nil
		}
	case:
	}
	return a.procedure(a.data, mode, size, alignment, old, old_size, loc)
}

@(private)
environment_frame :: proc(line: []u8, generation: ^u64, allocator: runtime.Allocator,
	visit: proc(rawptr, string), user: rawptr, checked: Environment_Visitor) -> bool {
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
	if checked != nil {
		entries: [MAX_ENV_VALUES]Environment_Value
		count := 0
		for i := d.nodes[values].first; i != 0; i = d.nodes[i].sibling {
			node := d.nodes[i]
			entries[count] = {node.key, node.text, node.kind == .Null}
			count += 1
		}
		if !checked(user, u64(given), entries[:count]) do return false
	}
	if visit != nil {
		for i := d.nodes[values].first; i != 0; i = d.nodes[i].sibling {
			visit(user, d.nodes[i].key)
		}
	}
	generation^ = u64(given)
	return true
}
