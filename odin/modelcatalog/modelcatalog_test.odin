#+test
package modelcatalog

import "core:mem"
import "core:strings"
import "core:testing"
import pv "../providers"

@(private = "file")
cand :: proc(backend: pv.Driver, id, label: string, layer: Source, effort := "") -> Candidate {
	c: Candidate
	c.backend, c.id, c.label, c.layer = backend, id, label, layer
	if effort != "" {
		c.efforts[0] = effort
		c.effort_count = 1
	}
	return c
}

@(private = "file")
rendered :: proc(entries: []Entry) -> string {
	b := strings.builder_make(context.temp_allocator)
	list_json(&b, entries)
	return strings.to_string(b)
}

@(private = "file")
add :: proc(t: ^testing.T, snap: ^pv.Snapshot, id: string, driver: pv.Driver, models: []string) {
	cmd := pv.Command{op = .Add, grant = {.Add}, expected = snap.revision, driver = driver, has_custom = true}
	cmd.id, _ = pv.text_make(id)
	for m in models {testing.expect(t, pv.models_add(&cmd.custom, m))}
	next := new(pv.Snapshot)
	defer free(next)
	testing.expect_value(t, pv.decide(snap, &cmd, next), pv.Reason.None)
	snap^ = next^
}

// "backend/id" of every row, in order.
@(private = "file")
keys :: proc(rows: []Entry) -> string {
	b := strings.builder_make(context.temp_allocator)
	for e, i in rows {
		if i > 0 {strings.write_byte(&b, ' ')}
		strings.write_string(&b, pv.driver_id(e.backend))
		strings.write_byte(&b, '/')
		strings.write_string(&b, e.id)
	}
	return strings.to_string(b)
}

@(private = "file")
default_of :: proc(d: pv.Driver) -> string {
	#partial switch d {
	case .Claude_Code: return "fake-claude-default"
	case .Codex: return "fake-codex-default"
	case .Antigravity: return "fake-agy-default"
	}
	return ""
}

// An empty snapshot with the host's configured defaults.
@(private = "file")
configured :: proc() -> ^pv.Snapshot {
	snap := new(pv.Snapshot)
	for d in pv.Driver {snap.defaults[d], _ = pv.text_make(default_of(d))}
	return snap
}

@(test)
anonymous_catalog_is_exactly_the_declared_defaults :: proc(t: ^testing.T) {
	snap := configured()
	defer free(snap)
	storage, rows, r := catalog(snap, {})
	defer delete(storage)
	testing.expect_value(t, r, Reason.None)
	a, c, x := default_of(.Antigravity), default_of(.Claude_Code), default_of(.Codex)
	want := strings.concatenate({
		`{"models":[{"backend":"antigravity","id":"`, a, `","label":"`, a, `","options":{},"reasoning_efforts":[],"sources":["Default"]},`,
		`{"backend":"claude-code","id":"`, c, `","label":"`, c, `","options":{},"reasoning_efforts":[],"sources":["Default"]},`,
		`{"backend":"codex","id":"`, x, `","label":"`, x, `","options":{},"reasoning_efforts":["medium"],"sources":["Default"]}]}`,
		"\n",
	}, context.temp_allocator)
	testing.expect_value(t, rendered(rows), want)

	// Without configured defaults there are no rows.
	bare := new(pv.Snapshot)
	defer free(bare)
	none_storage, none, nr := catalog(bare, {})
	defer delete(none_storage)
	testing.expect(t, nr == .None && len(none) == 0)

	// The host's fetched lists are the Reported layer, whatever layer they carry.
	fetched := [2]Candidate{cand(.Codex, x, x, .Default), cand(.OpenAI, "fake-listed", "fake-listed", .Custom)}
	listed_storage, listed, lr := catalog(snap, {}, reported = fetched[:])
	defer delete(listed_storage)
	testing.expect_value(t, lr, Reason.None)
	testing.expect_value(t, keys(listed), strings.concatenate({"antigravity/", a, " claude-code/", c, " codex/", x, " openai/fake-listed"}, context.temp_allocator))
	testing.expect_value(t, listed[2].sources, Sources{.Default, .Reported})
	testing.expect_value(t, listed[3].sources, Sources{.Reported})
}

@(test)
four_layers_follow_the_historical_precedence_in_every_order :: proc(t: ^testing.T) {
	layers := [4]Candidate{
		cand(.Codex, "m", "default", .Default, "medium"),
		cand(.Codex, "m", "manifest", .Manifest, "high"),
		cand(.Codex, "m", "reported", .Reported, "low"),
		cand(.Codex, "m", "custom", .Custom),
	}
	option := [1]Option{{"k", "v"}}
	layers[2].options = option[:]
	want := `{"models":[{"backend":"codex","id":"m","label":"reported","options":{"k":"v"},"reasoning_efforts":[],"sources":["Default","Manifest","Reported","Custom"]}]}` + "\n"
	for i in 0 ..< 4 {
		for j in 0 ..< 4 {
			for k in 0 ..< 4 {
				for l in 0 ..< 4 {
					if i == j || i == k || i == l || j == k || j == l || k == l {continue}
					input := [4]Candidate{layers[i], layers[j], layers[k], layers[l]}
					out, r := merge(input[:])
					defer delete(out)
					testing.expect_value(t, r, Reason.None)
					testing.expect_value(t, rendered(out), want)
				}
			}
		}
	}
	// Without a custom row the reported row wins and keeps its own efforts.
	out, _ := merge(layers[:3])
	defer delete(out)
	testing.expect_value(t, out[0].effort_count, 1)
	testing.expect_value(t, out[0].efforts[0], "low")
}

@(test)
one_layer_keeps_the_greatest_serialized_bytes :: proc(t: ^testing.T) {
	pairs := [3][2]string{{"a", "ab"}, {"z", "é"}, {"A", "a"}}
	for entry in pairs {
		pair := entry
		for swap in 0 ..< 2 {
			input := [2]Candidate{cand(.OpenAI, "m", pair[swap], .Custom), cand(.OpenAI, "m", pair[1 - swap], .Custom)}
			out, _ := merge(input[:])
			defer delete(out)
			testing.expect_value(t, len(out), 1)
			testing.expect_value(t, out[0].label, pair[1])
			// The greatest reported input overrides a custom winner too.
			reported := [3]Candidate{cand(.OpenAI, "m", pair[swap], .Reported), cand(.OpenAI, "m", "kept", .Custom), cand(.OpenAI, "m", pair[1 - swap], .Reported)}
			over, _ := merge(reported[:])
			defer delete(over)
			testing.expect_value(t, over[0].label, pair[1])
		}
	}
}

@(test)
efforts_survive_for_three_backends_only :: proc(t: ^testing.T) {
	for d in pv.Driver {
		if d == .None {continue}
		input := [1]Candidate{cand(d, "m", "m", .Manifest, "medium")}
		out, _ := merge(input[:])
		defer delete(out)
		kept := d == .Codex || d == .OpenAI || d == .Antigravity
		testing.expect_value(t, out[0].effort_count, kept ? 1 : 0)
	}
}

@(test)
order_is_canonical_before_wire_renaming :: proc(t: ^testing.T) {
	input := [5]Candidate{
		cand(.TypeSafe, "a", "a", .Custom),
		cand(.OpenRouter, "a", "a", .Custom),
		cand(.OpenCode_Acp, "é", "é", .Custom),
		cand(.OpenCode_Acp, "z", "z", .Custom),
		cand(.OpenAI, "a", "a", .Custom),
	}
	out, _ := merge(input[:])
	defer delete(out)
	testing.expect_value(t, keys(out), "openai/a opencode-acp/z opencode-acp/é openrouter/a typesafe/a")
	testing.expect_value(t, wire_backend(out[0].backend), "open-ai")
	testing.expect_value(t, wire_backend(out[1].backend), "opencode-acp")
	testing.expect_value(t, wire_backend(out[3].backend), "open-router")
	testing.expect_value(t, wire_backend(out[4].backend), "type-safe")
}

@(test)
filter_selects_one_driver_and_show_takes_the_first_row :: proc(t: ^testing.T) {
	snap := configured()
	defer free(snap)
	codex := default_of(.Codex)
	add(t, snap, "fixture", .Codex, {"z", "a", "z", codex})
	add(t, snap, "sibling", .Codex, {"b"})
	add(t, snap, "other", .Antigravity, {"a"})
	all_storage, all, ar := catalog(snap, {})
	defer delete(all_storage)
	testing.expect_value(t, ar, Reason.None)
	for name in ([]string{"codex", "fixture", "sibling"}) {
		storage, rows, r := catalog(snap, {true, name})
		defer delete(storage)
		testing.expect_value(t, r, Reason.None)
		testing.expect_value(t, len(rows), 4)
		for e in rows {testing.expect_value(t, e.backend, pv.Driver.Codex)}
		i := show_index(rows, codex)
		testing.expect(t, i >= 0 && rows[i].sources == Sources{.Default, .Custom} && rows[i].effort_count == 0)
	}
	i := show_index(all, "a")
	testing.expect(t, i >= 0 && all[i].backend == .Antigravity)
	testing.expect_value(t, show_index(all, "absent"), -1)
	known, rows, kr := catalog(snap, {true, "kiro-acp"})
	defer delete(known)
	testing.expect(t, kr == .None && len(rows) == 0)
}

@(test)
filter_refusals_are_distinct :: proc(t: ^testing.T) {
	snap := configured()
	defer free(snap)
	cases := [7]struct {
		value: string,
		want:  Reason,
	}{{"", .Provider_Invalid}, {"Bad", .Provider_Invalid}, {"-x", .Provider_Invalid}, {"absent", .Provider_Unknown}, {"cursor", .Provider_Unknown}, {"cursor-api", .Provider_Unknown}, {"open-ai", .Provider_Unknown}}
	for c in cases {
		storage, rows, r := catalog(snap, {true, c.value})
		testing.expect_value(t, r, c.want)
		testing.expect(t, storage == nil && rows == nil)
	}
	testing.expect_value(t, reason_exit(.Provider_Invalid), 2)
	testing.expect_value(t, reason_exit(.Provider_Unknown), 1)
	testing.expect_value(t, reason_exit(.Model_Unknown), 1)
}

@(test)
rendering_has_fixed_bytes_for_show_text_and_empty_lists :: proc(t: ^testing.T) {
	input := [1]Candidate{cand(.OpenAI, "q\"\\é", "l", .Custom, "high")}
	out, _ := merge(input[:])
	defer delete(out)
	b := strings.builder_make(context.temp_allocator)
	show_json(&b, &out[0])
	testing.expect_value(t, strings.to_string(b), `{"id":"q\"\\é","label":"l","backend":"open-ai","reasoning_efforts":["high"],"options":{},"sources":["Custom"]}` + "\n")
	strings.builder_reset(&b)
	list_text(&b, out)
	testing.expect_value(t, strings.to_string(b), "backend: open-ai\nid: q\"\\é\nlabel: l\noptions:\nreasoning_efforts:\n  high\nsources:\n  Custom\n\n")
	strings.builder_reset(&b)
	list_text(&b, out[:0])
	testing.expect_value(t, strings.to_string(b), "")
	list_json(&b, out[:0])
	testing.expect_value(t, strings.to_string(b), `{"models":[]}` + "\n")
}

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
every_allocation_failure_is_reported_and_leaks_nothing :: proc(t: ^testing.T) {
	snap := configured()
	defer free(snap)
	add(t, snap, "fixture", .Codex, {"z"})
	succeeded := false
	for budget in 0 ..< 16 {
		f := Failing{context.allocator, budget}
		a := mem.Allocator{failing_proc, &f}
		storage, rows, r := catalog(snap, {}, a)
		if r == .None {
			testing.expect_value(t, len(rows), 4)
			delete(storage, a)
			succeeded = true
			break
		}
		testing.expect_value(t, r, Reason.Memory)
		testing.expect(t, storage == nil && rows == nil)
	}
	testing.expect(t, succeeded)
}

@(test)
candidate_and_effort_bounds_are_checked_first :: proc(t: ^testing.T) {
	many := make([]Candidate, MAX_CANDIDATES + 1)
	defer delete(many)
	out, r := merge(many)
	testing.expect(t, out == nil && r == .Too_Many)
	one := [1]Candidate{cand(.Codex, "m", "m", .Custom)}
	one[0].effort_count = MAX_EFFORTS + 1
	out, r = merge(one[:])
	testing.expect(t, out == nil && r == .Too_Many)
}
