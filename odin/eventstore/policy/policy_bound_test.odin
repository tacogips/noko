#+test
package eventstore_policy

// Pure tests of the version 2 decisions: binding grammar, the queue and
// quarantine receive rule, the shared deliver and ack gate, the retry proof and
// the version 2 frame. Nothing here touches a file, SQLite or the process.

import "core:testing"

@(private = "file")
BOUND_LIMIT :: max(i64)

@(test)
bound_receive_checks_duplicates_and_conflicts_before_every_other_rule :: proc(t: ^testing.T) {
	// A stored key is judged first, even with a head, a waiter and a quarantine.
	crowded := Bound_Receive_Facts{cursor = 4, key_found = true, key_same = true, head = true, waiter = true, quarantined = true}
	testing.expect_value(t, bound_receive_decide(5, crowded), Bound_Receive_Verdict.Duplicate)
	crowded.key_same = false
	testing.expect_value(t, bound_receive_decide(5, crowded), Bound_Receive_Verdict.Conflict)
	testing.expect_value(t, bound_receive_decide(9, {cursor = 4, position_held = true, quarantined = true}), Bound_Receive_Verdict.Conflict)
	testing.expect_value(t, bound_receive_decide(0, {cursor = 0}), Bound_Receive_Verdict.Invalid)
	testing.expect_value(t, bound_receive_decide(1, {cursor = -1}), Bound_Receive_Verdict.Invalid)
	testing.expect_value(t, bound_receive_decide(-7, {cursor = 0, key_found = true, key_same = true}), Bound_Receive_Verdict.Invalid)
}

@(test)
bound_receive_quarantine_blocks_a_source_before_head_and_gap_rules :: proc(t: ^testing.T) {
	testing.expect_value(t, bound_receive_decide(1, {cursor = 0, quarantined = true}), Bound_Receive_Verdict.Quarantined)
	testing.expect_value(t, bound_receive_decide(99, {cursor = 0, quarantined = true}), Bound_Receive_Verdict.Quarantined)
	testing.expect_value(t, bound_receive_decide(2, {cursor = 0, quarantined = true, head = true, mode = .Queue}), Bound_Receive_Verdict.Quarantined)
}

@(test)
bound_receive_skip_refuses_every_overlap_and_queue_admits_one_waiter :: proc(t: ^testing.T) {
	for position in ([?]i64{1, 2, 3, 4, 50}) {
		testing.expect_value(t, bound_receive_decide(position, {cursor = 0, mode = .Skip, head = true}), Bound_Receive_Verdict.Overlap)
	}
	// Exactly head plus one, which is cursor plus two. Anything else is a gap.
	testing.expect_value(t, bound_receive_decide(2, {cursor = 0, mode = .Queue, head = true}), Bound_Receive_Verdict.Accept_Waiting)
	testing.expect_value(t, bound_receive_decide(1, {cursor = 0, mode = .Queue, head = true}), Bound_Receive_Verdict.Gap)
	testing.expect_value(t, bound_receive_decide(3, {cursor = 0, mode = .Queue, head = true}), Bound_Receive_Verdict.Gap)
	testing.expect_value(t, bound_receive_decide(8, {cursor = 6, mode = .Queue, head = true}), Bound_Receive_Verdict.Accept_Waiting)
	// A second successor is further overlap, never a longer queue.
	for position in ([?]i64{2, 3, 4}) {
		testing.expect_value(t, bound_receive_decide(position, {cursor = 0, mode = .Queue, head = true, waiter = true}), Bound_Receive_Verdict.Overlap)
	}
	// With nothing unsettled only the next position is accepted.
	testing.expect_value(t, bound_receive_decide(1, {cursor = 0}), Bound_Receive_Verdict.Accept)
	testing.expect_value(t, bound_receive_decide(2, {cursor = 0}), Bound_Receive_Verdict.Gap)
	testing.expect_value(t, bound_receive_decide(6, {cursor = 5, mode = .Queue}), Bound_Receive_Verdict.Accept)
}

@(test)
bound_receive_signed_bounds_are_checked_before_every_increment :: proc(t: ^testing.T) {
	testing.expect_value(t, bound_receive_decide(BOUND_LIMIT, {cursor = BOUND_LIMIT - 1}), Bound_Receive_Verdict.Accept)
	testing.expect_value(t, bound_receive_decide(BOUND_LIMIT, {cursor = BOUND_LIMIT}), Bound_Receive_Verdict.Exhausted)
	// cursor plus two would overflow once the cursor passes max minus two.
	testing.expect_value(t, bound_receive_decide(BOUND_LIMIT, {cursor = BOUND_LIMIT - 2, mode = .Queue, head = true}), Bound_Receive_Verdict.Accept_Waiting)
	testing.expect_value(t, bound_receive_decide(BOUND_LIMIT, {cursor = BOUND_LIMIT - 1, mode = .Queue, head = true}), Bound_Receive_Verdict.Exhausted)
	testing.expect_value(t, bound_receive_decide(BOUND_LIMIT, {cursor = BOUND_LIMIT, mode = .Queue, head = true}), Bound_Receive_Verdict.Exhausted)
	testing.expect_value(t, bound_receive_decide(BOUND_LIMIT, {cursor = 0}), Bound_Receive_Verdict.Gap)
}

@(test)
bound_gate_orders_its_checks_and_passes_only_a_clean_head :: proc(t: ^testing.T) {
	clean := Gate_Facts{authorized = true, revision_ok = true, sink_ok = true}
	testing.expect_value(t, bound_gate(clean), Gate_Verdict.Pass)
	// Every combination of failures resolves to the first failing check.
	for mask in 0 ..< 32 {
		f := Gate_Facts {
			authorized  = mask & 1 == 0,
			revision_ok = mask & 2 == 0,
			sink_ok     = mask & 4 == 0,
			quarantined = mask & 8 != 0,
			waiting     = mask & 16 != 0,
		}
		want := Gate_Verdict.Pass
		switch {
		case !f.authorized:
			want = .Refuse
		case !f.revision_ok:
			want = .Stale
		case !f.sink_ok:
			want = .Wrong_Sink
		case f.quarantined:
			want = .Quarantined
		case f.waiting:
			want = .Not_Head
		}
		testing.expect_value(t, bound_gate(f), want)
	}
}

@(test)
bound_binding_grammar_accepts_one_exact_shape :: proc(t: ^testing.T) {
	good, ok := parse_binding("feed=local-sink-1,skip")
	testing.expect(t, ok && good.source == "feed" && good.sink == .Local_Sink_1 && good.mode == .Skip)
	other, ok2 := parse_binding("Feed.v_2-x=local-sink-2,queue")
	testing.expect(t, ok2 && other.source == "Feed.v_2-x" && other.sink == .Local_Sink_2 && other.mode == .Queue)
	refused := [?]string {
		"",
		"=",
		"feed",
		"feed=",
		"feed=local-sink-1",
		"feed=local-sink-1,",
		"feed=,skip",
		"=local-sink-1,skip",
		"feed=local-sink-3,skip",
		"feed=LOCAL-SINK-1,skip",
		"feed=local-sink-1,Skip",
		"feed=local-sink-1,drop",
		"feed=local-sink-1,skip,queue",
		"feed=local-sink-1 ,skip",
		" feed=local-sink-1,skip",
		"fe ed=local-sink-1,skip",
		"-feed=local-sink-1,skip",
		"a,b=local-sink-1,skip",
		"feed=local-sink-1,skip\n",
		"fe/ed=local-sink-1,skip",
		"../feed=local-sink-1,skip",
	}
	for text in refused {
		_, accepted := parse_binding(text)
		testing.expectf(t, !accepted, "binding %q must be refused", text)
	}
}

@(test)
bound_binding_lists_are_bounded_and_distinct :: proc(t: ^testing.T) {
	names := [BINDINGS_MAX + 1]string{"s01", "s02", "s03", "s04", "s05", "s06", "s07", "s08", "s09", "s10", "s11", "s12", "s13", "s14", "s15", "s16", "s17"}
	list: [BINDINGS_MAX + 1]Binding
	for name, i in names {
		list[i] = Binding {
			source = name,
			sink   = .Local_Sink_1,
			mode   = .Queue,
		}
	}
	testing.expect(t, !bindings_valid(list[:0]))
	testing.expect(t, bindings_valid(list[:1]))
	testing.expect(t, bindings_valid(list[:BINDINGS_MAX]))
	testing.expect(t, !bindings_valid(list[:BINDINGS_MAX + 1]))
	// Two sources may share a sink. One source may not appear twice.
	pair := [2]Binding{{source = "a", sink = .Local_Sink_1, mode = .Skip}, {source = "b", sink = .Local_Sink_1, mode = .Skip}}
	testing.expect(t, bindings_valid(pair[:]))
	pair[1].source = "a"
	pair[1].sink = .Local_Sink_2
	testing.expect(t, !bindings_valid(pair[:]))
	pair[1].source = "bad id"
	testing.expect(t, !bindings_valid(pair[:]))
	pair[1].source = ""
	testing.expect(t, !bindings_valid(pair[:]))
}

@(test)
bound_sinks_are_a_closed_set_with_fixed_distinct_private_directories :: proc(t: ^testing.T) {
	testing.expect_value(t, sink_name(.Local_Sink_1), "local-sink-1")
	testing.expect_value(t, sink_name(.Local_Sink_2), "local-sink-2")
	testing.expect_value(t, sink_dir(.Local_Sink_1), "sink-1")
	testing.expect_value(t, sink_dir(.Local_Sink_2), "sink-2")
	for tag in SINKS {
		back, ok := parse_sink(sink_name(tag))
		testing.expect(t, ok && back == tag)
		dir := sink_dir(tag)
		testing.expect(t, valid_id(dir) && dir != sink_name(tag))
		for i in 0 ..< len(dir) {
			testing.expect(t, dir[i] != '/' && dir[i] != '.')
		}
	}
	testing.expect(t, sink_dir(.Local_Sink_1) != sink_dir(.Local_Sink_2))
	for text in ([?]string{"", "local-sink-0", "local-sink-3", "local-sink-1 ", "Local-Sink-1", "sink-1", "local-sink-1\x00"}) {
		_, ok := parse_sink(text)
		testing.expectf(t, !ok, "sink %q must be refused", text)
	}
	for text in ([?]string{"", "Skip", "QUEUE", "queue ", "overwrite"}) {
		_, ok := parse_source_policy(text)
		testing.expectf(t, !ok, "policy %q must be refused", text)
	}
}

@(test)
bound_zero_effects_needs_every_proof_at_once :: proc(t: ^testing.T) {
	proven := History_Facts {
		attempts   = 3,
		consistent = true,
		custody    = true,
	}
	testing.expect(t, zero_effects(proven))
	// Each fact flipped alone removes the proof.
	flipped := proven
	flipped.attempts = 0
	testing.expect(t, !zero_effects(flipped))
	flipped = proven
	flipped.armed = 1
	testing.expect(t, !zero_effects(flipped))
	flipped = proven
	flipped.published = 1
	testing.expect(t, !zero_effects(flipped))
	flipped = proven
	flipped.open = 1
	testing.expect(t, !zero_effects(flipped))
	flipped = proven
	flipped.receipt = true
	testing.expect(t, !zero_effects(flipped))
	flipped = proven
	flipped.stage = true
	testing.expect(t, !zero_effects(flipped))
	flipped = proven
	flipped.consistent = false
	testing.expect(t, !zero_effects(flipped))
	flipped = proven
	flipped.custody = false
	testing.expect(t, !zero_effects(flipped))
}

@(test)
bound_reconcile_grants_are_sound_over_every_fact_combination :: proc(t: ^testing.T) {
	grants, seals := 0, 0
	for format in ([?]Format{.Legacy_V1, .Bound_V2}) {
		for phase in Phase {
			for evidence in Evidence {
				for bits in 0 ..< 128 {
					f := Reconcile_Facts {
						format       = format,
						phase        = phase,
						evidence     = evidence,
						authorized   = bits & 1 != 0,
						revision_ok  = bits & 2 != 0,
						sink_ok      = bits & 4 != 0,
						known        = bits & 8 != 0,
						zero_effects = bits & 16 != 0,
						quarantined  = bits & 32 != 0,
						cancelled    = bits & 64 != 0,
					}
					common := f.authorized && f.format == .Bound_V2 && f.revision_ok && f.sink_ok && f.phase == .Uncertain && !f.quarantined && !f.cancelled && f.known
					retry := reconcile_decide(.Retry, f)
					seal := reconcile_decide(.Quarantine, f)
					// A retry grant is exactly verified absence with proven zero effects.
					testing.expect_value(t, retry == .Grant_Retry, common && f.evidence == .Missing && f.zero_effects)
					testing.expect_value(t, seal == .Seal_Quarantine, common && (f.evidence == .Mismatch || (f.evidence == .Missing && !f.zero_effects)))
					// Verified evidence never reconciles. Only ack can confirm it.
					if f.evidence == .Verified {
						testing.expect(t, retry != .Grant_Retry && seal != .Seal_Quarantine)
					}
					// Nothing grants without authority, current state and an unsealed head.
					if retry == .Grant_Retry || seal == .Seal_Quarantine {
						testing.expect(t, common)
					}
					// Retry and seal are never both granted by one fact set.
					testing.expect(t, !(retry == .Grant_Retry && seal == .Seal_Quarantine))
					if retry == .Grant_Retry {
						grants += 1
					}
					if seal == .Seal_Quarantine {
						seals += 1
					}
				}
			}
		}
	}
	// The sweep reaches both decisions, so the implications above are not vacuous.
	testing.expect(t, grants > 0 && seals > 0)
}

@(private = "file")
STORE_ID :: "0123456789abcdef0123456789abcdef"
@(private = "file")
TOKEN_ID :: "fedcba9876543210fedcba9876543210"

@(private = "file")
sample_frame :: proc() -> Frame_Fields_V2 {
	return Frame_Fields_V2 {
		store = STORE_ID,
		sink = "local-sink-1",
		generation = 3,
		base = Frame_Fields{token = TOKEN_ID, instance = "inst", source = "feed", event = "e1", position = 7, payload = transmute([]u8)string("ab")},
	}
}

@(private = "file")
frame_differs :: proc(t: ^testing.T, changed: Frame_Fields_V2, what: string) {
	first, second: [512]u8
	na, oka := frame_write_v2(first[:], sample_frame())
	nb, okb := frame_write_v2(second[:], changed)
	testing.expect(t, oka && okb, what)
	testing.expectf(t, string(first[:na]) != string(second[:nb]), "frame must bind %s", what)
}

@(test)
bound_frame_v2_has_one_exact_layout :: proc(t: ^testing.T) {
	out: [512]u8
	n, ok := frame_write_v2(out[:], sample_frame())
	testing.expect(t, ok)
	want := "noko-delivery 2\nstore " + STORE_ID + "\ntoken " + TOKEN_ID + "\ninstance inst\nsource feed\nevent e1\ncursor 7\nsink local-sink-1\ngeneration 3\nlength 2\nab"
	testing.expect_value(t, string(out[:n]), want)
	// It is never a version 1 frame and never parses as one.
	legacy: [512]u8
	ln, lok := frame_write(legacy[:], sample_frame().base)
	testing.expect(t, lok)
	testing.expect(t, string(legacy[:ln]) != string(out[:n]))
	testing.expect(t, string(out[:15]) == "noko-delivery 2" && string(legacy[:15]) == "noko-delivery 1")
}

@(test)
bound_frame_v2_binds_store_instance_source_event_position_sink_token_generation_and_payload :: proc(t: ^testing.T) {
	changed := sample_frame()
	changed.store = "0123456789abcdef0123456789abcdee"
	frame_differs(t, changed, "store")
	changed = sample_frame()
	changed.token = "fedcba9876543210fedcba9876543211"
	frame_differs(t, changed, "token")
	changed = sample_frame()
	changed.instance = "insu"
	frame_differs(t, changed, "instance")
	changed = sample_frame()
	changed.source = "feeds"
	frame_differs(t, changed, "source")
	changed = sample_frame()
	changed.event = "e2"
	frame_differs(t, changed, "event")
	changed = sample_frame()
	changed.position = 8
	frame_differs(t, changed, "position")
	changed = sample_frame()
	changed.sink = "local-sink-2"
	frame_differs(t, changed, "sink")
	changed = sample_frame()
	changed.generation = 4
	frame_differs(t, changed, "generation")
	changed = sample_frame()
	changed.payload = transmute([]u8)string("ac")
	frame_differs(t, changed, "payload")
	changed = sample_frame()
	changed.payload = transmute([]u8)string("a")
	frame_differs(t, changed, "payload length")
}

@(test)
bound_frame_v2_refuses_malformed_fields_and_short_buffers :: proc(t: ^testing.T) {
	out: [512]u8
	bad := sample_frame()
	bad.store = "short"
	_, ok := frame_write_v2(out[:], bad)
	testing.expect(t, !ok)
	bad = sample_frame()
	bad.store = "0123456789ABCDEF0123456789abcdef"
	_, ok = frame_write_v2(out[:], bad)
	testing.expect(t, !ok)
	bad = sample_frame()
	bad.token = ""
	_, ok = frame_write_v2(out[:], bad)
	testing.expect(t, !ok)
	bad = sample_frame()
	bad.generation = 0
	_, ok = frame_write_v2(out[:], bad)
	testing.expect(t, !ok)
	bad.generation = -1
	_, ok = frame_write_v2(out[:], bad)
	testing.expect(t, !ok)
	bad = sample_frame()
	bad.sink = "bad sink"
	_, ok = frame_write_v2(out[:], bad)
	testing.expect(t, !ok)
	bad = sample_frame()
	bad.position = 0
	_, ok = frame_write_v2(out[:], bad)
	testing.expect(t, !ok)
	bad = sample_frame()
	bad.source = "bad/source"
	_, ok = frame_write_v2(out[:], bad)
	testing.expect(t, !ok)
	// Every shorter buffer fails closed and never reports a partial length.
	full, fok := frame_write_v2(out[:], sample_frame())
	testing.expect(t, fok)
	for size in 0 ..< full {
		small := make([]u8, size, context.temp_allocator)
		n, fits := frame_write_v2(small, sample_frame())
		testing.expect(t, !fits && n == 0)
	}
	exact := make([]u8, full, context.temp_allocator)
	_, fits := frame_write_v2(exact, sample_frame())
	testing.expect(t, fits)
}

@(test)
bound_frame_v2_carries_the_largest_position_and_generation :: proc(t: ^testing.T) {
	out: [512]u8
	edge := sample_frame()
	edge.position = BOUND_LIMIT
	edge.generation = BOUND_LIMIT
	n, ok := frame_write_v2(out[:], edge)
	testing.expect(t, ok)
	text := string(out[:n])
	testing.expect(t, len(text) > 0 && text[len(text) - 2:] == "ab")
	// Decimal text of the signed maximum appears for both fields.
	count := 0
	for i in 0 ..< len(text) - 18 {
		if text[i:i + 19] == "9223372036854775807" {
			count += 1
		}
	}
	testing.expect_value(t, count, 2)
	// A payload of exactly the limit fits and one byte more is refused.
	big := make([]u8, PAYLOAD_MAX + 1, context.temp_allocator)
	space := make([]u8, FRAME_MAX, context.temp_allocator)
	edge.payload = big[:PAYLOAD_MAX]
	_, fits := frame_write_v2(space, edge)
	testing.expect(t, fits)
	edge.payload = big
	_, over := frame_write_v2(space, edge)
	testing.expect(t, !over)
}
