#+test
package workflowcall

import "core:testing"

// The expected names are SHA-256 results computed in Python from the rule of
// docs/migration/noko-workflow-calls.md section 7.1.
@(test)
call_names_match_the_reference :: proc(t: ^testing.T) {
	first := Call_Name{0x9f, 0x45, 0x04, 0x63, 0xa0, 0x6c, 0x50, 0x09, 0x64, 0xf4, 0x22, 0x68, 0x61, 0xa9, 0x34, 0x25}
	Row :: struct {parent: Call_Name, serial: u32, try: u8, name: Call_Name, run_id: u64}
	rows := [?]Row{
		{{}, 2, 0, first, 4214984038338952030},
		{{}, 2, 1, {0x64, 0xfc, 0x02, 0xc3, 0x40, 0x2e, 0xf6, 0x26, 0xd3, 0x06, 0x78, 0x06, 0x9e, 0x33, 0x8d, 0xfe}, 12873551595653398329},
		{{}, 3, 0, {0x3c, 0x3d, 0xbf, 0x20, 0x62, 0xfa, 0x2c, 0xe5, 0x58, 0xef, 0xa4, 0x1d, 0x10, 0x16, 0x9b, 0x83}, 1646685680381919317},
		{first, 2, 0, {0xbe, 0xbc, 0x2a, 0xd1, 0x01, 0x78, 0x2e, 0xcb, 0x0d, 0xcb, 0xf8, 0xad, 0x70, 0x21, 0xb6, 0x83}, 10680060217408534978},
	}
	for row in rows {
		name, run_id := call_name(row.parent, row.serial, row.try)
		testing.expect_value(t, name, row.name)
		testing.expect_value(t, run_id, row.run_id)
	}
	leaf: [34]u8
	text := entry_name('c', first, &leaf)
	testing.expect_value(t, text, "c-9f450463a06c500964f4226861a93425")
	prefix, back, ok := entry_parse(text)
	testing.expect(t, ok && prefix == 'c' && back == first)
	for bad in ([?]string{"", "c-9f450463a06c500964f4226861a9342", "x-9f450463a06c500964f4226861a93425",
		"c_9f450463a06c500964f4226861a93425", "c-9F450463a06c500964f4226861a93425"}) {
		_, _, accepted := entry_parse(bad)
		testing.expectf(t, !accepted, "accepted %q", bad)
	}
}

// A graph of `calls` edges in a line from node 0.
@(private = "file")
line :: proc(calls: int, fanout: bool, width: u8) -> (g: Graph) {
	g.n = calls + 1
	for i in 0 ..< calls {graph_add(&g, i, i + 1, fanout, width)}
	return
}

@(private = "file")
verdict :: proc(g: Graph) -> Graph_Refusal {
	g := g
	why, _ := graph_check(&g)
	return why
}

@(test)
graph_limits_are_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, verdict(line(8, false, 1)), Graph_Refusal.None)
	testing.expect_value(t, verdict(line(9, false, 1)), Graph_Refusal.Depth)
	testing.expect_value(t, verdict(line(4, true, 1)), Graph_Refusal.None)
	testing.expect_value(t, verdict(line(5, true, 1)), Graph_Refusal.Fanout)
	// Live runs below the root: 2, 6, 14, 30.
	testing.expect_value(t, verdict(line(3, true, 2)), Graph_Refusal.None)
	testing.expect_value(t, verdict(line(4, true, 2)), Graph_Refusal.Width)
	// A chain of 7 below node 1 holds 7 live runs: 2 * (1 + 7) = 16.
	wide: Graph
	wide.n = 9
	graph_add(&wide, 0, 1, true, 2)
	for i in 1 ..< 8 {graph_add(&wide, i, i + 1, false, 1)}
	testing.expect_value(t, verdict(wide), Graph_Refusal.None)

	// Two calls between one pair keep the larger demand.
	merged := line(4, true, 1)
	graph_add(&merged, 0, 1, false, 2)
	graph_add(&merged, 0, 1, false, 1)
	testing.expect_value(t, merged.edges[0][1], Edge{present = true, fanout = true, width = 2})

	bad := line(1, false, 3)
	testing.expect_value(t, verdict(bad), Graph_Refusal.Invalid)
	testing.expect_value(t, verdict(line(1, false, 0)), Graph_Refusal.Invalid)
	back: Graph
	back.n = 2
	graph_add(&back, 1, 0, false, 1)
	testing.expect_value(t, verdict(back), Graph_Refusal.Invalid)
	testing.expect_value(t, verdict(Graph{}), Graph_Refusal.Invalid)
	g := line(1, false, 1)
	testing.expect(t, !graph_add(&g, 0, 2, false, 1) && !graph_add(&g, -1, 1, false, 1) && !graph_add(nil, 0, 1, false, 1))
}

@(test)
every_cycle_is_refused :: proc(t: ^testing.T) {
	Pair :: struct {from, to: int}
	check :: proc(t: ^testing.T, n: int, edges: []Pair, node: int) {
		g: Graph
		g.n = n
		for e in edges {graph_add(&g, e.from, e.to, false, 1)}
		why, at := graph_check(&g)
		testing.expectf(t, why == .Cycle && at == node, "%v: %v at %d", edges, why, at)
	}
	check(t, 2, {{0, 1}, {1, 1}}, 0)
	check(t, 3, {{0, 1}, {1, 2}, {2, 1}}, 0)
	check(t, 5, {{0, 1}, {1, 2}, {2, 3}, {3, 4}, {4, 3}}, 0)
	// A cycle the root does not reach is named by its lowest node.
	check(t, 4, {{0, 3}, {1, 2}, {2, 1}}, 1)
}

@(test)
a_shared_callee_is_no_cycle :: proc(t: ^testing.T) {
	g: Graph
	g.n = 4
	graph_add(&g, 0, 1, false, 1)
	graph_add(&g, 0, 2, false, 1)
	graph_add(&g, 1, 3, false, 1)
	graph_add(&g, 2, 3, false, 1)
	why, _ := graph_check(&g)
	testing.expect_value(t, why, Graph_Refusal.None)
}

// The rule written as a table over the first try that is not debris.
@(test)
tries_are_taken_in_order :: proc(t: ^testing.T) {
	actions := [Try_State]Action{.Absent = .Create, .Published = .Reopen, .Debris = .Refuse, .Uncertain = .Uncertain}
	for code in 0 ..< 256 {
		tries: [MAX_TRIES]Try_State
		for i in 0 ..< MAX_TRIES {tries[i] = Try_State(code >> uint(2 * i) & 3)}
		first := -1
		for i := MAX_TRIES - 1; i >= 0; i -= 1 {
			if tries[i] != .Debris {first = i}
		}
		want, want_try := Action.Refuse, 0
		if first >= 0 {want, want_try = actions[tries[first]], first}
		action, try := decide(tries)
		testing.expectf(t, action == want && try == want_try, "%v: %v %d", tries, action, try)
	}
}

// Every one of the 256 inputs, against an independent statement of the rule: a
// Create needs nothing but absence behind it.
@(test)
nothing_is_created_before_later_evidence :: proc(t: ^testing.T) {
	for n in 0 ..< 256 {
		tries: [MAX_TRIES]Try_State
		for i in 0 ..< MAX_TRIES {tries[i] = Try_State((n >> uint(2 * i)) & 3)}
		action, try := decide_call(tries)
		ordered, ordered_try := decide(tries)
		gap := false
		if ordered == .Create {
			for i in ordered_try + 1 ..< MAX_TRIES {gap ||= tries[i] != .Absent}
		}
		testing.expectf(t, try == ordered_try, "%v: try %d", tries, try)
		testing.expectf(t, action == (.Uncertain if gap else ordered), "%v: %v", tries, action)
	}
	// A nonadjacent journal and unreadable evidence behind the first try.
	for tries in ([?][MAX_TRIES]Try_State{
		{.Absent, .Absent, .Absent, .Published},
		{.Debris, .Absent, .Uncertain, .Absent},
		{.Absent, .Debris, .Absent, .Absent},
	}) {
		action, _ := decide_call(tries)
		testing.expectf(t, action == .Uncertain, "%v: %v", tries, action)
	}
	action, try := decide_call({.Debris, .Debris, .Absent, .Absent})
	testing.expect(t, action == .Create && try == 2)
}

@(test)
a_journal_is_weighed_against_the_record :: proc(t: ^testing.T) {
	// Rows are record states, columns are journal absent, present, unreadable.
	want := [Record_State][Journal_State]Try_State {
		.Missing    = {.Absent = .Absent, .Present = .Uncertain, .Unreadable = .Uncertain},
		.Valid      = {.Absent = .Debris, .Present = .Published, .Unreadable = .Uncertain},
		.Damaged    = {.Absent = .Debris, .Present = .Uncertain, .Unreadable = .Uncertain},
		.Foreign    = {.Absent = .Uncertain, .Present = .Uncertain, .Unreadable = .Uncertain},
		.Unreadable = {.Absent = .Uncertain, .Present = .Uncertain, .Unreadable = .Uncertain},
	}
	for record in Record_State {
		for journal in Journal_State {
			testing.expectf(t, try_state(record, journal) == want[record][journal], "%v %v", record, journal)
		}
	}
}

@(test)
only_an_acknowledged_end_is_consumed :: proc(t: ^testing.T) {
	for end in Child_End {
		testing.expect_value(t, consumed_end(end, true), end)
		testing.expect_value(t, consumed_end(end, false), Child_End.Uncertain)
	}
}

@(test)
records_and_callees_refuse_every_changed_byte :: proc(t: ^testing.T) {
	name := Call_Name{0 = 1, 15 = 2}
	record := Record{parent = {3 = 4}, run_id = 9, serial = 2, item = 5, depth = 8, callee = 15, step_n = 4}
	copy(record.step[:], "step")
	bytes := record_encode(name, record)
	back, ok := record_decode(name, bytes[:])
	testing.expect(t, ok && back == record)
	for i in 0 ..< len(bytes) {
		changed := bytes
		changed[i] ~= 1
		_, accepted := record_decode(name, changed[:])
		testing.expectf(t, !accepted, "byte %d", i)
	}
	_, short := record_decode(name, bytes[:RECORD_BYTES - 1])
	_, moved := record_decode({}, bytes[:])
	testing.expect(t, !short && !moved)

	one, two := "{\"id\":\"a\"}", "{\"id\":\"b\"} "
	// Kind bytes 3 (agent), 4 (command) and 11 (git).
	agent, command, git := u16(1) << 3, u16(1) << 4, u16(1) << 11
	callees := Callees{grant = {0 = 7}, max_steps = 256, needs = agent | command | git, n = 2}
	callees.rows[0] = {id = "a", source = transmute([]u8)one, needs = command}
	callees.rows[1] = {id = "b", source = transmute([]u8)two, needs = agent | git}
	file: [256]u8
	n, made := callees_encode(&callees, file[:])
	// 47 header bytes, then 1 + 2 + 4 + id + source for each row.
	testing.expect(t, made && n == 47 + 8 + len(one) + 8 + len(two))
	read, good := callees_decode(file[:n])
	testing.expect(t, good && read.n == 2 && read.grant == callees.grant && read.max_steps == 256 &&
		read.needs == callees.needs && read.rows[0].needs == command && read.rows[1].needs == agent | git &&
		read.rows[0].id == "a" && string(read.rows[1].source) == two)
	// Only the seal bytes change.
	testing.expect(t, callees_seal(file[:n], {0 = 9}))
	sealed, resealed := callees_decode(file[:n])
	testing.expect(t, resealed && sealed.grant == ([32]u8{0 = 9}) && sealed.needs == callees.needs)
	testing.expect(t, !callees_seal(file[:46], {}))
	// A row that needs more than the header, a push without git and an unknown bit.
	wide := callees
	wide.rows[0].needs = u16(1) << 8
	_, too_wide := callees_size(&wide)
	lonely := callees
	lonely.needs, lonely.rows[0].needs, lonely.rows[1].needs = u16(1) << 15, 0, 0
	_, no_git := callees_size(&lonely)
	unknown := callees
	unknown.needs = agent | command | git | 1
	_, no_bit := callees_size(&unknown)
	testing.expect(t, !too_wide && !no_git && !no_bit)
	for length in 0 ..< n {
		_, accepted := callees_decode(file[:length])
		testing.expectf(t, !accepted, "truncated to %d", length)
	}
	_, extra := callees_decode(file[:n + 1])
	testing.expect(t, !extra)
	callees.rows[1].id = "a"
	_, duplicate := callees_size(&callees)
	testing.expect(t, !duplicate)
}

@(test)
an_uncertain_child_is_never_definite :: proc(t: ^testing.T) {
	LIMIT :: 8
	reasons := [Child_End]Reason{
		.Succeeded = .Result_Size, .Failed = .Child_Failed, .Step_Limit = .Child_Step_Limit,
		.Timeout = .Child_Timeout, .Cancelled = .Child_Cancelled, .Exhausted = .Child_Exhausted,
		.Internal = .Child_Internal, .Uncertain = .None,
	}
	for end in Child_End {
		for stopped in ([?]bool{false, true}) {
			for size in ([?]int{0, 1, LIMIT, LIMIT + 1}) {
				want, why := Outcome.Failed, reasons[end]
				switch {
				case end == .Uncertain: want, why = .Lost, .None
				case end == .Succeeded && size >= 1 && size <= LIMIT: want, why = .Done, .None
				case end != .Succeeded && stopped: want, why = .Stopped, .None
				}
				outcome, reason := settle(end, stopped, size, LIMIT)
				testing.expectf(t, outcome == want && reason == why, "%v %v %d: %v %v", end, stopped, size, outcome, reason)
			}
		}
	}
	text: [EVIDENCE_BYTES]u8
	n := render_failure(&text, .Child_Failed, {0 = 0xab})
	testing.expect_value(t, string(text[:n]),
		`{"status":"failed","op":"workflow","reason":"child_failed","call":"c-ab000000000000000000000000000000"}`)
	n = render_failure(&text, .Call_Limit, {})
	testing.expect_value(t, string(text[:n]), `{"status":"failed","op":"workflow","reason":"call_limit"}`)
	testing.expect_value(t, render_failure(&text, .None, {}), 0)
}

// Root 0 calls 1 (ordinary) and 2 (fan-out); 2 calls 3.
@(test)
needs_flow_up_and_a_fanout_is_followed_down :: proc(t: ^testing.T) {
	g := Graph{n = 4}
	testing.expect(t, graph_add(&g, 0, 1, false, 1) && graph_add(&g, 0, 2, true, 2) && graph_add(&g, 2, 3, false, 1))
	why, _ := graph_check(&g)
	testing.expect_value(t, why, Graph_Refusal.None)
	own: [MAX_CALLEES + 1]u16
	own[0], own[1], own[2], own[3] = 1 << 3, 1 << 11, 1 << 7, 1 << 8
	below := graph_needs(&g, &own)
	testing.expect_value(t, below[0], u16(1 << 3 | 1 << 11 | 1 << 7 | 1 << 8))
	testing.expect_value(t, below[1], u16(1 << 11))
	testing.expect_value(t, below[2], u16(1 << 7 | 1 << 8))
	testing.expect_value(t, below[3], u16(1 << 8))
	// Node 1 is reached by no fan-out; 3 is, one level below it.
	testing.expect_value(t, graph_fanout_reach(&g, &own, 1 << 11), 0)
	testing.expect_value(t, graph_fanout_reach(&g, &own, 1 << 8), 3)
	testing.expect_value(t, graph_fanout_reach(&g, &own, 1 << 7), 2)
}
