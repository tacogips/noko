#+test
package flowapi

// Package tests: no socket, no file, no process, no environment. The real
// transport and CLI are exercised by tests/check.py (coordinator, loopback).
// Fixtures are disposable JSON built here. Every allocation goes through
// context.allocator or an injection wrapper so the test runner's leak and bad
// free detection applies.

import "core:mem"
import "core:strings"
import "core:testing"
import gql "../../vendor/odin-graphql/graphql"
import "../../vendor/odin-graphql/graphql/transport"
import fg "../flowgraph"

TOKEN :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

// A2: nodes A,B,C; steps x->B, y->A, z->B; entry y; edges y->x twice, x->x, z->z.
A2 :: `{"id":"w","nodes":[{"id":"A"},{"id":"B"},{"id":"C"}],` +
	`"steps":[{"id":"x","nodeId":"B"},{"id":"y","nodeId":"A"},{"id":"z","nodeId":"B"}],"entryStepId":"y",` +
	`"transitions":[` +
	`{"fromStepId":"y","target":{"kind":"local","toStepId":"x"}},` +
	`{"fromStepId":"y","target":{"kind":"local","toStepId":"x"}},` +
	`{"fromStepId":"x","target":{"kind":"local","toStepId":"x"}},` +
	`{"fromStepId":"z","target":{"kind":"local","toStepId":"z"}}]}`

@(private)
bearer_headers :: proc(token: string, allocator := context.temp_allocator) -> []transport.Header {
	hs := make([]transport.Header, 1, allocator)
	hs[0] = transport.Header{"Authorization", strings.concatenate({"Bearer ", token}, allocator)}
	return hs
}

@(private)
make_service :: proc(t: ^testing.T, json: string) -> (s: Service, ok: bool) {
	h, err, code := service_create(transmute([]u8)json, transmute([]u8)string(TOKEN), context.allocator)
	testing.expect_value(t, err, Create_Error.None)
	testing.expect_value(t, code, fg.Code.None)
	return h, err == .None
}

@(private = "file")
query :: proc(t: ^testing.T, s: Service, body: string) -> (text: string, st: Exec_Status) {
	resp, status := service_execute(s, bearer_headers(TOKEN), transmute([]u8)body, context.allocator)
	if status != .Ok { return "", status }
	text = strings.clone(string(resp.body), context.temp_allocator)
	gql.destroy_response(&resp, context.allocator)
	return text, .Ok
}

// ---------------------------------------------------------------------------
// P, B, R: native decisions against an independent wide-integer reference
// ---------------------------------------------------------------------------

@(test)
decisions_page_matches_reference :: proc(t: ^testing.T) {
	bounds := [?]u64{0, 1, 2, 31, 32, 33, 1023, 1024, 1025, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF,
		0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF}
	checked := 0
	for n in bounds {
		for off in bounds {
			for lim in bounds {
				// Reference over 128-bit signed integers: no wrap is possible.
				wn, wo, wl := i128(n), i128(off), i128(lim)
				want := wn <= 1024 && wo <= wn && wl >= 1 && wl <= 32
				testing.expect_value(t, page_accepted(n, off, lim), want)
				start, count := u64(0), u64(0)
				if want {
					start = off
					count = u64(min(wl, wn - wo))
				}
				testing.expect_value(t, page_start(n, off, lim), start)
				testing.expect_value(t, page_count(n, off, lim), count)
				if want {
					testing.expect(t, start + count <= n && count <= 32)
				}
				checked += 1
			}
		}
	}
	// Every legal length, offset and limit.
	for n in u64(0) ..= 1024 {
		for off in ([]u64{0, 1, n / 2, n - min(n, 1), n, n + 1}) {
			for lim in u64(0) ..= 34 {
				ok := off <= n && lim >= 1 && lim <= 32
				testing.expect_value(t, page_accepted(n, off, lim), ok)
				if ok {
					testing.expect_value(t, page_count(n, off, lim), min(lim, n - off))
				} else {
					testing.expect_value(t, page_count(n, off, lim), u64(0))
				}
			}
		}
	}
	testing.expect(t, checked == len(bounds) * len(bounds) * len(bounds))
}

@(test)
decisions_slot_matches_reference :: proc(t: ^testing.T) {
	special := [?]u64{0, 1, 63, 64, 65, 0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF}
	for slots in u64(0) ..= 70 {
		for used in u64(0) ..= 70 {
			want := slots >= 1 && slots <= 64 && used < slots
			testing.expect_value(t, slot_can_reserve(slots, used), want)
			testing.expect_value(t, slot_next_used(slots, used), used + 1 if want else used)
		}
	}
	for slots in special {
		for used in special {
			want := slots >= 1 && slots <= 64 && used < slots
			testing.expect_value(t, slot_can_reserve(slots, used), want)
			next := slot_next_used(slots, used)
			testing.expect_value(t, next, used + 1 if want else used)
		}
	}
	// Permanent exhaustion for a fixed capacity, with no wrap.
	for slots in u64(1) ..= 64 {
		used := u64(0)
		granted := 0
		for _ in 0 ..< 200 {
			if slot_can_reserve(slots, used) { granted += 1 }
			used = slot_next_used(slots, used)
		}
		testing.expect_value(t, granted, int(slots))
		testing.expect_value(t, used, slots)
	}
}

@(test)
decisions_release_all_combinations :: proc(t: ^testing.T) {
	for bits in 0 ..< 8 {
		owned, borrow, stop := bits & 1 != 0, bits & 2 != 0, bits & 4 != 0
		permit := owned && stop && !borrow
		testing.expect_value(t, release_permit(owned, borrow, stop), permit)
		next := release_next_owned(owned, borrow, stop)
		testing.expect_value(t, next, false if permit else owned)
		// Idempotent: a second decision cannot release again.
		testing.expect(t, !release_permit(next, borrow, stop))
		testing.expect_value(t, release_next_owned(next, borrow, stop), next)
	}
}

// ---------------------------------------------------------------------------
// Session: the Quint model's traces on the production transitions
// ---------------------------------------------------------------------------

@(test)
session_exhaustion_at_cap_one :: proc(t: ^testing.T) {
	s: Session
	session_init(&s, 1)
	testing.expect(t, !session_begin(&s)) // not Ready
	testing.expect(t, session_prepare(&s, true))
	testing.expect(t, session_bind(&s, true))
	testing.expect(t, session_begin(&s))
	testing.expect_value(t, s.used, u64(1))
	testing.expect(t, !session_begin(&s)) // busy
	testing.expect(t, session_identify(&s, true))
	testing.expect(t, session_check(&s, true))
	testing.expect(t, session_dispatch(&s))
	testing.expect(t, session_finish(&s, true))
	testing.expect_value(t, s.phase, Phase.Draining) // no capacity left
	testing.expect(t, !session_begin(&s))
	testing.expect(t, session_stop(&s))
	testing.expect(t, !session_stop(&s))
	testing.expect(t, session_release(&s)) // listener
	testing.expect(t, session_release(&s)) // service
	testing.expect(t, session_release(&s)) // Closed
	testing.expect(t, !session_release(&s))
	testing.expect_value(t, s.phase, Phase.Closed)
	testing.expect_value(t, s.release_events, 2)
	testing.expect(t, !s.listener_owned && !s.service_owned)
}

@(test)
session_stop_while_busy_and_denials :: proc(t: ^testing.T) {
	s: Session
	session_init(&s, 2)
	testing.expect(t, session_prepare(&s, true) && session_bind(&s, true) && session_begin(&s))
	testing.expect(t, !session_dispatch(&s)) // no identity, no admission
	testing.expect(t, !session_identify(&s, false))
	testing.expect(t, !session_check(&s, true)) // identity first
	testing.expect(t, session_identify(&s, true))
	testing.expect(t, !session_check(&s, false)) // denied, nothing admitted
	testing.expect(t, !session_dispatch(&s))
	testing.expect(t, session_check(&s, true)) // denied then allowed
	testing.expect(t, session_stop(&s)) // latches during Busy
	testing.expect_value(t, s.phase, Phase.Busy)
	testing.expect(t, !session_release(&s)) // borrow held
	testing.expect(t, session_dispatch(&s))
	testing.expect(t, session_finish(&s, true))
	testing.expect_value(t, s.phase, Phase.Draining) // pending stop forbids resuming
	testing.expect(t, !session_begin(&s))
}

@(test)
session_failed_bind_and_hard_exit :: proc(t: ^testing.T) {
	s: Session
	session_init(&s, 2)
	testing.expect(t, session_prepare(&s, true))
	testing.expect(t, session_bind(&s, false)) // failed bind keeps only the service
	testing.expect(t, s.service_owned && !s.listener_owned && s.stop)
	testing.expect(t, session_release(&s))
	testing.expect(t, !s.service_owned)
	testing.expect(t, session_release(&s))
	testing.expect_value(t, s.phase, Phase.Closed)
	testing.expect_value(t, s.release_events, 1)

	h: Session
	session_init(&h, 2)
	testing.expect(t, session_prepare(&h, true) && session_bind(&h, true) && session_begin(&h))
	testing.expect(t, session_hard_exit(&h))
	testing.expect_value(t, h.phase, Phase.Dead)
	testing.expect_value(t, h.release_events, 0) // not an orderly release
	testing.expect(t, !h.service_owned && !h.listener_owned && !h.borrow)
	testing.expect(t, !session_begin(&h) && !session_stop(&h) && !session_release(&h) && !session_hard_exit(&h))
}

@(test)
session_failed_prepare :: proc(t: ^testing.T) {
	s: Session
	session_init(&s, 1)
	testing.expect(t, session_prepare(&s, false))
	testing.expect_value(t, s.phase, Phase.Draining)
	testing.expect(t, !s.service_owned)
	testing.expect(t, session_release(&s))
	testing.expect_value(t, s.phase, Phase.Closed)
	testing.expect_value(t, s.release_events, 0)
}

// ---------------------------------------------------------------------------
// Routing
// ---------------------------------------------------------------------------

@(test)
route_grammar :: proc(t: ^testing.T) {
	r, p := route({"--help"})
	testing.expect_value(t, r, Route.Help)
	r, p = route({"fx.json"})
	testing.expect(t, r == .Serve && p == "fx.json")
	r, p = route({"--once", "fx.json"})
	testing.expect(t, r == .Serve_Once && p == "fx.json")
	bad := [][]string {
		{}, {"--once"}, {"-h"}, {"--help", "x"}, {"--token", "x"}, {"--token=abc", "f"}, {"a", "b"},
		{"--once", "--once", "f"}, {"--once", "a", "b"}, {""}, {"--once", ""}, {"--port=1", "f"},
		{"--"}, {"--once", "-x"}, {"a\x00b"},
	}
	for tail in bad {
		r, _ = route(tail)
		testing.expectf(t, r == .Usage, "tail %v", tail)
	}
}

// ---------------------------------------------------------------------------
// Snapshot (A2)
// ---------------------------------------------------------------------------

@(test)
snapshot_a2 :: proc(t: ^testing.T) {
	snap: Snapshot
	err, code := build_snapshot(transmute([]u8)string(A2), &snap, context.allocator)
	testing.expect_value(t, err, Build_Error.None)
	testing.expect_value(t, code, fg.Code.None)
	testing.expect_value(t, snap.node_count, 3)
	testing.expect_value(t, snap.step_count, 3)
	testing.expect_value(t, snap.edge_count, 4)
	testing.expect_value(t, snap.entry, 1)
	testing.expect_value(t, snap.node_steps[0], 1)
	testing.expect_value(t, snap.node_steps[1], 2)
	testing.expect_value(t, snap.node_steps[2], 0)
	testing.expect_value(t, snap.step_node[0], 1)
	testing.expect_value(t, snap.step_node[1], 0)
	testing.expect_value(t, snap.step_node[2], 1)
	from := [4]int{1, 1, 0, 2}
	to := [4]int{0, 0, 0, 2}
	for i in 0 ..< 4 {
		testing.expect_value(t, snap.edge_from[i], from[i])
		testing.expect_value(t, snap.edge_to[i], to[i])
	}
	testing.expect_value(t, snap.diag_count, 3)
	testing.expect_value(t, snap.diag_code[0], Diag_Code.Unreachable)
	testing.expect_value(t, snap.diag_step[0], 2)
	testing.expect_value(t, snap.diag_code[1], Diag_Code.Cyclic)
	testing.expect_value(t, snap.diag_step[1], 0)
	testing.expect_value(t, snap.diag_code[2], Diag_Code.Cyclic)
	testing.expect_value(t, snap.diag_step[2], 2)
}

@(test)
snapshot_escapes_decoys_implicit_and_forward :: proc(t: ^testing.T) {
	// Decoys under opaque members and steps declared before the nodes they
	// reference (the escaped forms follow below).
	esc := `{"id":"w","extra":{"nodes":[{"id":"ZZZ"}],"transitions":[1]},` +
		`"steps":[{"id":"s1","nodeId":"A"},{"id":"s2","nodeId":"B"}],` +
		`"nodes":[{"id":"A","meta":{"id":"Q","nodes":[]}},{"id":"B"}],` +
		`"transitions":[{"fromStepId":"s1","label":"x","target":{"kind":"local","condition":"c","toStepId":"s2"}}]}`
	snap: Snapshot
	err, _ := build_snapshot(transmute([]u8)string(esc), &snap, context.allocator)
	testing.expect_value(t, err, Build_Error.None)
	testing.expect_value(t, snap.node_count, 2)
	testing.expect_value(t, snap.step_count, 2)
	testing.expect_value(t, snap.edge_count, 1)
	testing.expect_value(t, snap.step_node[0], 0)
	testing.expect_value(t, snap.step_node[1], 1)
	testing.expect_value(t, snap.edge_from[0], 0)
	testing.expect_value(t, snap.edge_to[0], 1)
	testing.expect_value(t, snap.entry, 0)

	// Real JSON escapes in structural keys, ids and references. Every name
	// below decodes to the same text as the plain form.
	// ESC_U is a backslash followed by u, so the JSON text handed to the
	// production decoder contains real six-byte unicode escapes.
	ESC_U :: "\x5cu"
	escaped :=
		`{"` + ESC_U + `0069d":"` + ESC_U + `0077","n` + ESC_U + `006fdes":[{"id":"` + ESC_U + `0041"},{"i` + ESC_U + `0064":"B"}],` +
		`"st` + ESC_U + `0065ps":[{"id":"s` + ESC_U + `0031","node` + ESC_U + `0049d":"` + ESC_U + `0042"},{"id":"s2","nodeId":"` + ESC_U + `0041"}],` +
		`"entry` + ESC_U + `0053tepId":"s` + ESC_U + `0032","x":"\"\\\n` + ESC_U + `00e9",` +
		`"transitions":[{"fromStepId":"s` + ESC_U + `0031","target":{"kind":"local","toStepId":"` + ESC_U + `0073` + ESC_U + `0032"}}]}`
	snap_e: Snapshot
	eerr, ecode := build_snapshot(transmute([]u8)string(escaped), &snap_e, context.allocator)
	testing.expect_value(t, eerr, Build_Error.None)
	testing.expect_value(t, ecode, fg.Code.None)
	testing.expect_value(t, snap_e.node_count, 2)
	testing.expect_value(t, snap_e.step_count, 2)
	testing.expect_value(t, snap_e.edge_count, 1)
	testing.expect_value(t, snap_e.step_node[0], 1) // s1 -> B
	testing.expect_value(t, snap_e.step_node[1], 0) // s2 -> A
	testing.expect_value(t, snap_e.edge_from[0], 0)
	testing.expect_value(t, snap_e.edge_to[0], 1)
	testing.expect_value(t, snap_e.entry, 1) // entryStepId "s2"

	implicit := `{"id":"w","nodes":[{"id":"P"},{"id":"Q"},{"id":"R"}],` +
		`"transitions":[{"fromStepId":"P","target":{"kind":"local","toStepId":"Q"}},` +
		`{"fromStepId":"Q","target":{"kind":"local","toStepId":"P"}}]}`
	err, _ = build_snapshot(transmute([]u8)string(implicit), &snap, context.allocator)
	testing.expect_value(t, err, Build_Error.None)
	testing.expect_value(t, snap.step_count, 3)
	testing.expect_value(t, snap.step_node[2], 2)
	testing.expect_value(t, snap.entry, 0)
	testing.expect_value(t, snap.diag_count, 3) // R unreachable; P and Q cyclic
}

@(test)
snapshot_rejections_leave_nothing :: proc(t: ^testing.T) {
	cases := [?]struct {
		name: string,
		json: string,
		want: fg.Code,
	} {
		{"extends", `{"id":"w","extends":"x","nodes":[{"id":"A"}]}`, .Unsupported},
		{"duplicate key", `{"id":"w","nodes":[{"id":"A"}],"nodes":[{"id":"A"}]}`, .Duplicate_Key},
		{"missing node", `{"id":"w","nodes":[{"id":"A"}],"steps":[{"id":"s","nodeId":"Z"}]}`, .Missing_Node},
		{"remote", `{"id":"w","nodes":[{"id":"A"}],"transitions":[{"fromStepId":"A","target":{"kind":"remote","toStepId":"A"}}]}`, .Unsupported},
		{"missing target", `{"id":"w","nodes":[{"id":"A"}],"transitions":[{"fromStepId":"A","target":{"kind":"local","toStepId":"B"}}]}`, .Missing_Target},
		{"bad entry", `{"id":"w","entryStepId":"nope","nodes":[{"id":"A"}]}`, .Invalid_Entry},
		{"not json", `{"id":`, .Invalid_Json},
	}
	for c in cases {
		snap: Snapshot
		snap.node_count = 99 // must be cleared on failure
		err, code := build_snapshot(transmute([]u8)c.json, &snap, context.allocator)
		testing.expectf(t, err == .Rejected && code == c.want, "%s: %v %v", c.name, err, code)
		testing.expectf(t, snap.node_count == 0, "%s: snapshot not cleared", c.name)
	}
}

@(test)
snapshot_limits :: proc(t: ^testing.T) {
	for count in ([]int{fg.MAX_NODES, fg.MAX_NODES + 1}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"id":"w","nodes":[`)
		for i in 0 ..< count {
			if i > 0 { strings.write_string(&sb, ",") }
			strings.write_string(&sb, `{"id":"n`)
			strings.write_int(&sb, i)
			strings.write_string(&sb, `"}`)
		}
		strings.write_string(&sb, `]}`)
		snap: Snapshot
		err, code := build_snapshot(transmute([]u8)strings.to_string(sb), &snap, context.allocator)
		if count == fg.MAX_NODES {
			testing.expect_value(t, err, Build_Error.None)
			testing.expect_value(t, snap.node_count, fg.MAX_NODES)
			testing.expect_value(t, snap.diag_count, fg.MAX_NODES - 1) // all but the entry are unreachable
		} else {
			testing.expect_value(t, err, Build_Error.Rejected)
			testing.expect_value(t, code, fg.Code.Limit)
		}
	}
	// Transitions: 1024 accepted, 1025 refused; parallel edges are kept.
	for count in ([]int{fg.MAX_TRANSITIONS, fg.MAX_TRANSITIONS + 1}) {
		sb: strings.Builder
		strings.builder_init(&sb, context.temp_allocator)
		strings.write_string(&sb, `{"id":"w","nodes":[{"id":"A"}],"transitions":[`)
		for i in 0 ..< count {
			if i > 0 { strings.write_string(&sb, ",") }
			strings.write_string(&sb, `{"fromStepId":"A","target":{"kind":"local","toStepId":"A"}}`)
		}
		strings.write_string(&sb, `]}`)
		snap: Snapshot
		err, code := build_snapshot(transmute([]u8)strings.to_string(sb), &snap, context.allocator)
		if count == fg.MAX_TRANSITIONS {
			testing.expect_value(t, err, Build_Error.None)
			testing.expect_value(t, snap.edge_count, fg.MAX_TRANSITIONS)
		} else {
			testing.expect_value(t, err, Build_Error.Rejected)
			testing.expect_value(t, code, fg.Code.Limit)
		}
	}
}

// ---------------------------------------------------------------------------
// Projection through the mounted engine (A3)
// ---------------------------------------------------------------------------

EXAMPLE :: `{"query":"query Page($o:Int!,$l:Int!){m:metadata{dependencyCount} links:dependencies(offset:$o,limit:$l){src:fromStep toStep}}","operationName":"Page","variables":{"o":0,"l":2}}`

@(test)
service_example_query :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	text, st := query(t, s, EXAMPLE)
	testing.expect_value(t, st, Exec_Status.Ok)
	testing.expect_value(t, text, `{"data":{"m":{"dependencyCount":4},"links":[{"src":1,"toStep":0},{"src":1,"toStep":0}]}}`)
	testing.expect_value(t, service_resolver_calls(s), 2)
	// Repeated requests give the same bytes and the file is never reopened.
	again, _ := query(t, s, EXAMPLE)
	testing.expect_value(t, again, text)
}

@(test)
service_roots_and_pagination :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	all := `{"query":"{ metadata { nodeCount stepCount dependencyCount diagnosticCount entryStep } ` +
		`nodes(offset:0,limit:32){index stepCount} steps(offset:1,limit:1){index nodeIndex} ` +
		`diagnostics(offset:0,limit:3){code stepIndex} }"}`
	text, st := query(t, s, all)
	testing.expect_value(t, st, Exec_Status.Ok)
	testing.expect_value(
		t,
		text,
		`{"data":{"metadata":{"nodeCount":3,"stepCount":3,"dependencyCount":4,"diagnosticCount":3,"entryStep":1},` +
		`"nodes":[{"index":0,"stepCount":1},{"index":1,"stepCount":2},{"index":2,"stepCount":0}],` +
		`"steps":[{"index":1,"nodeIndex":0}],` +
		`"diagnostics":[{"code":"UNREACHABLE","stepIndex":2},{"code":"CYCLIC","stepIndex":0},{"code":"CYCLIC","stepIndex":2}]}}`,
	)
	// Pages of three over four dependencies, then the empty end page.
	p0, _ := query(t, s, `{"query":"{ d: dependencies(offset:0,limit:3){fromStep toStep} }"}`)
	testing.expect_value(t, p0, `{"data":{"d":[{"fromStep":1,"toStep":0},{"fromStep":1,"toStep":0},{"fromStep":0,"toStep":0}]}}`)
	p1, _ := query(t, s, `{"query":"{ d: dependencies(offset:3,limit:3){fromStep toStep} }"}`)
	testing.expect_value(t, p1, `{"data":{"d":[{"fromStep":2,"toStep":2}]}}`)
	p2, _ := query(t, s, `{"query":"{ d: dependencies(offset:4,limit:3){fromStep toStep} }"}`)
	testing.expect_value(t, p2, `{"data":{"d":[]}}`)
	// Fragments, repeated roots and skipped fields.
	frag, _ := query(
		t,
		s,
		`{"query":"query Q { a: metadata { ...F } b: metadata { ...F } c: metadata { entryStep @skip(if: true) nodeCount } } fragment F on Metadata { stepCount }"}`,
	)
	testing.expect_value(t, frag, `{"data":{"a":{"stepCount":3},"b":{"stepCount":3},"c":{"nodeCount":3}}}`)
}

@(test)
service_rejections_do_not_dispatch :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	bodies := [?]string {
		`{"query":"{ nodes(offset:-1,limit:1){index} }"}`,
		`{"query":"{ nodes(offset:0,limit:0){index} }"}`,
		`{"query":"{ nodes(offset:0,limit:33){index} }"}`,
		`{"query":"{ nodes(offset:4,limit:1){index} }"}`,
		`{"query":"{ nodes(offset:2147483647,limit:2147483647){index} }"}`,
		`{"query":"{ nodes(offset:3000000000,limit:1){index} }"}`,
		`{"query":"{ metadata{nodeCount} nodes(offset:0,limit:0){index} }"}`,
		`{"query":"{ ok: metadata{nodeCount} gone: nodes(offset:99,limit:1) @skip(if:true) {index} }"}`,
		`{"query":"{ nodes(offset:0){index} }"}`,
		`{"query":"{ nodes(offset:\"0\",limit:1){index} }"}`,
		`{"query":"query($o:Int!){ nodes(offset:$o,limit:1){index} }"}`,
		`{"query":"query($o:Int!){ nodes(offset:$o,limit:1){index} }","variables":{"o":"x"}}`,
		`{"query":"{ nope }"}`,
		`{"query":"{ metadata { nope } }"}`,
		`{"query":"{ file(path:\"/etc/passwd\") }"}`,
		`{"query":"mutation { run }"}`,
		`{"query":"subscription { x }"}`,
		`{"query":"{ x: metadata{nodeCount} x: nodes(offset:0,limit:1){index} }"}`,
		`{"query":"{ metadata{nodeCount }"}`,
		`{"query":"query A { metadata{nodeCount} } query B { metadata{nodeCount} }"}`,
		`{"query":"query A { metadata{nodeCount} } query B { metadata{nodeCount} }","operationName":"C"}`,
		`not json`,
		`{}`,
	}
	for b in bodies {
		text, st := query(t, s, b)
		testing.expectf(t, st == .Ok, "%s: status %v", b, st)
		testing.expectf(t, strings.contains(text, `"errors"`), "%s: no error in %s", b, text)
		testing.expectf(t, service_resolver_calls(s) == 0, "%s: resolver ran", b)
	}
	// An invalid sibling after valid selections still dispatches nothing.
	text, _ := query(t, s, `{"query":"{ metadata{nodeCount} steps(offset:0,limit:1){index} nodes(offset:-5,limit:1){index} }"}`)
	testing.expect(t, strings.contains(text, `"errors"`))
	testing.expect_value(t, service_resolver_calls(s), 0)
	// A valid request after the denials still works.
	ok_text, _ := query(t, s, `{"query":"{ metadata{nodeCount} }"}`)
	testing.expect_value(t, ok_text, `{"data":{"metadata":{"nodeCount":3}}}`)
	testing.expect_value(t, service_resolver_calls(s), 1)
}

// ---------------------------------------------------------------------------
// Authority (A4)
// ---------------------------------------------------------------------------

@(test)
service_credentials :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	body := transmute([]u8)string(`{"query":"{ metadata{nodeCount} }"}`)
	good :: "Bearer " + TOKEN
	other :: "Bearer fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
	cases := [?]struct {
		name:    string,
		headers: []transport.Header,
		allow:   bool,
	} {
		{"valid", {{"Authorization", good}}, true},
		{"mixed-case name", {{"aUtHoRiZaTiOn", good}}, true},
		{"padded value", {{"Authorization", " \t" + good + "\t "}}, true},
		{"missing", {{"X-Other", good}}, false},
		{"none", {}, false},
		{"wrong", {{"Authorization", other}}, false},
		{"one byte off", {{"Authorization", "Bearer 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdee"}}, false},
		{"lowercase scheme", {{"Authorization", "bearer " + TOKEN}}, false},
		{"basic", {{"Authorization", "Basic " + TOKEN}}, false},
		{"no scheme", {{"Authorization", TOKEN}}, false},
		{"short", {{"Authorization", "Bearer 0123"}}, false},
		{"long", {{"Authorization", good + "0"}}, false},
		{"combined", {{"Authorization", good + ", " + other}}, false},
		{"duplicate", {{"Authorization", good}, {"authorization", good}}, false},
		{"duplicate mixed", {{"Authorization", good}, {"AUTHORIZATION", other}}, false},
		{"wrong then valid", {{"Authorization", other}, {"authorization", good}}, false},
		{"empty", {{"Authorization", ""}}, false},
	}
	for c in cases {
		resp, st := service_execute(s, c.headers, body, context.allocator)
		if c.allow {
			testing.expectf(t, st == .Ok, "%s: %v", c.name, st)
			gql.destroy_response(&resp, context.allocator)
		} else {
			testing.expectf(t, st == .Unauthenticated, "%s: %v", c.name, st)
		}
	}
	testing.expect_value(t, service_resolver_calls(s), 3) // only the three allowed rows ran
}

@(test)
service_policy_denies_foreign_principals :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	im := impl_of(s)
	args := gql.v_obj(nil)
	testing.expect_value(t, authorize(rawptr(im), rawptr(&im.principal), .Query, "metadata", args), gql.Decision.Allow)
	testing.expect_value(t, authorize(rawptr(im), nil, .Query, "metadata", args), gql.Decision.Deny)
	other_principal := Principal{}
	testing.expect_value(t, authorize(rawptr(im), rawptr(&other_principal), .Query, "metadata", args), gql.Decision.Deny)
	testing.expect_value(t, authorize(nil, rawptr(&im.principal), .Query, "metadata", args), gql.Decision.Deny)
	testing.expect_value(t, authorize(rawptr(im), rawptr(&im.principal), .Mutation, "metadata", args), gql.Decision.Deny)
	testing.expect_value(t, authorize(rawptr(im), rawptr(&im.principal), .Query, "run", args), gql.Decision.Deny)
	// The resolver rechecks and fails closed for a foreign principal.
	_, rerr := resolve(rawptr(im), rawptr(&other_principal), .Query, "metadata", args, context.temp_allocator)
	testing.expect_value(t, rerr, gql.Resolver_Error.Failed)
	// Signed extremes pass as raw bits and are refused before narrowing.
	for off in ([]i64{-1, -2147483648, 4, 5, 1 << 40}) {
		page := gql.v_obj([]gql.Field_Value{{"offset", gql.v_int(off)}, {"limit", gql.v_int(1)}})
		testing.expectf(
			t,
			authorize(rawptr(im), rawptr(&im.principal), .Query, "nodes", page) == .Deny,
			"offset %d",
			off,
		)
	}
	last := gql.v_obj([]gql.Field_Value{{"offset", gql.v_int(3)}, {"limit", gql.v_int(32)}})
	testing.expect_value(t, authorize(rawptr(im), rawptr(&im.principal), .Query, "nodes", last), gql.Decision.Allow)
}

@(test)
service_tokens :: proc(t: ^testing.T) {
	in_bytes := transmute([]u8)string(A2)
	bad := [?]string{"", "0123", TOKEN + "0", "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef",
		"0123456789abcdeg0123456789abcdef0123456789abcdef0123456789abcdef", "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde\n"}
	for tok in bad {
		s, err, _ := service_create(in_bytes, transmute([]u8)tok, context.allocator)
		testing.expect_value(t, err, Create_Error.Bad_Token)
		testing.expect(t, s == nil)
	}
}

// Only private content changes: the public view must not (A4).
@(test)
service_public_view_ignores_private_content :: proc(t: ^testing.T) {
	variant :: proc(id, prompt, cond, label, path: string) -> string {
		return strings.concatenate(
			{
				`{"id":"w","prompt":"`, prompt, `","variables":{"secret":"`, prompt, `"},"path":"`, path,
				`","nodes":[{"id":"`, id, `A","prompt":"`, prompt, `"},{"id":"`, id, `B"}],`,
				`"steps":[{"id":"`, id, `1","nodeId":"`, id, `A"},{"id":"`, id, `2","nodeId":"`, id, `B"}],`,
				`"transitions":[{"fromStepId":"`, id, `1","target":{"kind":"local","toStepId":"`, id,
				`2","condition":"`, cond, `","label":"`, label, `"}}]}`,
			},
			context.temp_allocator,
		)
	}
	canaries := [?]string{"CANARY-ID-ALPHA", "CANARY-PROMPT-BETA", "CANARY-COND-GAMMA", "CANARY-LABEL-DELTA", "/Users/canary/secret.json"}
	all := `{"query":"{ metadata{nodeCount stepCount dependencyCount diagnosticCount entryStep} nodes(offset:0,limit:32){index stepCount} ` +
		`steps(offset:0,limit:32){index nodeIndex} dependencies(offset:0,limit:32){fromStep toStep} diagnostics(offset:0,limit:32){code stepIndex} }"}`
	first, second: string
	for pass in 0 ..< 2 {
		json := variant("p", "plain", "c", "l", "x") if pass == 0 else variant(canaries[0], canaries[1], canaries[2], canaries[3], canaries[4])
		s, ok := make_service(t, json)
		if !ok { return }
		text, st := query(t, s, all)
		testing.expect_value(t, st, Exec_Status.Ok)
		if pass == 0 { first = strings.clone(text, context.temp_allocator) } else { second = text }
		for c in canaries {
			testing.expectf(t, !strings.contains(text, c), "canary %s leaked", c)
		}
		// Error envelopes carry no source text either.
		bad, _ := query(t, s, `{"query":"{ nodes(offset:-1,limit:1){index} }"}`)
		for c in canaries {
			testing.expect(t, !strings.contains(bad, c))
		}
		service_destroy(&s)
	}
	testing.expect_value(t, first, second)
}

// ---------------------------------------------------------------------------
// Lifetime (A6): the handle outlives the constructor's inputs
// ---------------------------------------------------------------------------

@(test)
service_survives_input_and_stack_churn :: proc(t: ^testing.T) {
	input := make([]u8, len(A2), context.allocator)
	defer delete(input, context.allocator)
	copy(input, A2)
	token := make([]u8, TOKEN_BYTES, context.allocator)
	defer delete(token, context.allocator)
	copy(token, TOKEN)
	s, err, _ := service_create(input, token, context.allocator)
	testing.expect_value(t, err, Create_Error.None)
	if err != .None { return }
	defer service_destroy(&s)
	for i in 0 ..< len(input) { input[i] = 'Z' }
	for i in 0 ..< len(token) { token[i] = 'Z' }
	churn: [4096]u64
	for i in 0 ..< len(churn) { churn[i] = u64(i) * 0x9E3779B97F4A7C15 }
	junk := make([]u8, 1 << 16, context.allocator)
	defer delete(junk, context.allocator)
	for rep in 0 ..< 5 {
		text, st := query(t, s, EXAMPLE)
		testing.expect_value(t, st, Exec_Status.Ok)
		testing.expect(t, strings.has_prefix(text, `{"data":{"m":{"dependencyCount":4}`))
		_ = rep
	}
	testing.expect(t, churn[7] != 0)
}

@(test)
service_destroy_is_single_and_clears_slot :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	service_destroy(&s)
	testing.expect(t, s == nil)
	service_destroy(&s) // a second call on the cleared slot frees nothing
	service_destroy(nil)
	// A response outlives its service.
	s2, ok2 := make_service(t, A2)
	if !ok2 { return }
	resp, st := service_execute(s2, bearer_headers(TOKEN), transmute([]u8)string(EXAMPLE), context.allocator)
	testing.expect_value(t, st, Exec_Status.Ok)
	service_destroy(&s2)
	testing.expect(t, strings.has_prefix(string(resp.body), `{"data":`))
	gql.destroy_response(&resp, context.allocator)
}

// A counting allocator that fails every request from the Nth on.
@(private = "file")
Inject :: struct {
	backing: mem.Allocator,
	fail_at: int, // 0 never fails
	count:   int,
	live:    int,
}

@(private = "file")
inject_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	s := cast(^Inject)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		s.count += 1
		if s.fail_at > 0 && s.count >= s.fail_at { return nil, .Out_Of_Memory }
	case .Resize, .Resize_Non_Zeroed:
		s.count += 1
		if s.fail_at > 0 && s.count >= s.fail_at { return nil, .Out_Of_Memory }
	}
	b, err := s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err == nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed: s.live += 1
		case .Free: s.live -= 1
		}
	}
	return b, err
}

@(private = "file")
injector :: proc(s: ^Inject) -> mem.Allocator {
	return mem.Allocator{procedure = inject_proc, data = s}
}

@(test)
service_create_unwinds_on_allocation_failure :: proc(t: ^testing.T) {
	succeeded := false
	for at in 1 ..= 200 {
		inj := Inject{backing = context.allocator, fail_at = at}
		s, err, _ := service_create(transmute([]u8)string(A2), transmute([]u8)string(TOKEN), injector(&inj))
		if err == .None {
			testing.expect(t, s != nil)
			service_destroy(&s)
			testing.expectf(t, inj.live == 0, "fail_at %d leaked %d after destroy", at, inj.live)
			succeeded = true
			break
		}
		testing.expectf(t, err == .Out_Of_Memory, "fail_at %d: %v", at, err)
		testing.expectf(t, s == nil, "fail_at %d published a partial handle", at)
		testing.expectf(t, inj.live == 0, "fail_at %d leaked %d", at, inj.live)
	}
	testing.expect(t, succeeded)
}

@(test)
service_execute_unwinds_on_allocation_failure :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	succeeded := false
	saw_oom := false
	for at in 1 ..= 300 {
		inj := Inject{backing = context.allocator, fail_at = at}
		resp, st := service_execute(s, bearer_headers(TOKEN), transmute([]u8)string(EXAMPLE), injector(&inj))
		if st == .Ok {
			succeeded = true
			gql.destroy_response(&resp, injector(&inj))
		} else {
			testing.expectf(t, st == .Out_Of_Memory, "fail_at %d: unexpected status %v", at, st)
			saw_oom = true
		}
		testing.expectf(t, inj.live == 0, "fail_at %d leaked %d (status %v)", at, inj.live, st)
	}
	testing.expect(t, succeeded)
	testing.expect(t, saw_oom)
}

// ---------------------------------------------------------------------------
// Planhost integration: strict creation, digests, detail propagation
// ---------------------------------------------------------------------------

VERSIONED_FANOUT :: `{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

@(test)
strict_service_metadata_and_pages :: proc(t: ^testing.T) {
	detail: fg.Detail
	s, err, code := service_create_ex(transmute([]u8)string(VERSIONED_FANOUT), transmute([]u8)string(TOKEN), Create_Options{strict = true}, &detail, context.allocator)
	testing.expect_value(t, err, Create_Error.None)
	testing.expect_value(t, code, fg.Code.None)
	defer service_destroy(&s)
	text, st := query(t, s, `{"query":"{ metadata { nodeCount stepCount dependencyCount diagnosticCount entryStep revision instance maxIssues } }"}`)
	testing.expect_value(t, st, Exec_Status.Ok)
	testing.expect_value(t, text,
		`{"data":{"metadata":{"nodeCount":2,"stepCount":3,"dependencyCount":2,"diagnosticCount":0,"entryStep":0,"revision":"92adcf60b69a683b5297e90afec2a1f282a84e9e194e731266ea1086b939ef45","instance":"0500ce6108b734086e9afc10c29f0fee91d881beb0781371c84644bbdab0608b","maxIssues":256}}}`)
	deps, st2 := query(t, s, `{"query":"{ dependencies(offset:0,limit:32){fromStep toStep} }"}`)
	testing.expect_value(t, st2, Exec_Status.Ok)
	testing.expect_value(t, deps, `{"data":{"dependencies":[{"fromStep":0,"toStep":1},{"fromStep":1,"toStep":2}]}}`)
	nodes, st3 := query(t, s, `{"query":"{ nodes(offset:0,limit:32){index stepCount} }"}`)
	testing.expect_value(t, st3, Exec_Status.Ok)
	testing.expect_value(t, nodes, `{"data":{"nodes":[{"index":0,"stepCount":1},{"index":1,"stepCount":2}]}}`)
	steps, st4 := query(t, s, `{"query":"{ steps(offset:0,limit:32){index nodeIndex} }"}`)
	testing.expect_value(t, st4, Exec_Status.Ok)
	testing.expect_value(t, steps, `{"data":{"steps":[{"index":0,"nodeIndex":0},{"index":1,"nodeIndex":1},{"index":2,"nodeIndex":1}]}}`)
	// Pagination slices are exact pages of the same frozen rows, and
	// the step-node association above (step 2 -> node 1) is the row
	// the node_count copy loop used to truncate to node 0.
	page, st5 := query(t, s, `{"query":"{ steps(offset:2,limit:1){index nodeIndex} nodes(offset:1,limit:1){index stepCount} }"}`)
	testing.expect_value(t, st5, Exec_Status.Ok)
	testing.expect_value(t, page, `{"data":{"steps":[{"index":2,"nodeIndex":1}],"nodes":[{"index":1,"stepCount":2}]}}`)
	diags, st6 := query(t, s, `{"query":"{ diagnostics(offset:0,limit:32){code stepIndex} }"}`)
	testing.expect_value(t, st6, Exec_Status.Ok)
	testing.expect_value(t, diags, `{"data":{"diagnostics":[]}}`)
	// A conflicting duplicate response name (same alias for two
	// different root fields) is refused with errors and no data,
	// while identical-field aliases merge (alias expansion above
	// in the CLI differential).
	conflict, st7 := query(t, s, `{"query":"{ x: metadata{nodeCount} x: nodes{index} }"}`)
	testing.expect_value(t, st7, Exec_Status.Ok)
	testing.expect_value(t, conflict, `{"errors":[{"message":"Value coercion failed","extensions":{"code":"COERCION"}}]}`)
}

@(test)
strict_service_rejection_carries_detail :: proc(t: ^testing.T) {
	bad, _ := strings.replace_all(VERSIONED_FANOUT, "\"concurrency\":2", "\"concurrency\":3", context.temp_allocator)
	detail: fg.Detail
	s, err, code := service_create_ex(transmute([]u8)bad, transmute([]u8)string(TOKEN), Create_Options{strict = true}, &detail, context.allocator)
	testing.expect(t, s == nil)
	testing.expect_value(t, err, Create_Error.Rejected)
	testing.expect_value(t, code, fg.Code.Invalid_Plan)
	testing.expect_value(t, string(detail.buf[:detail.n]),
		"Schema Invalid_Value None $.transitions[0].target.fanoutDecl.concurrency@398")
}

@(test)
plain_service_preview_metadata_empty_digests :: proc(t: ^testing.T) {
	s, ok := make_service(t, A2)
	if !ok { return }
	defer service_destroy(&s)
	text, st := query(t, s, `{"query":"{ metadata { revision instance maxIssues } }"}`)
	testing.expect_value(t, st, Exec_Status.Ok)
	testing.expect_value(t, text, `{"data":{"metadata":{"revision":"","instance":"","maxIssues":0}}}`)
}
