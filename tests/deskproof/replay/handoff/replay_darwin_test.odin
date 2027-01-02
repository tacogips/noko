#+build darwin
package handoff

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import app "../../../../odin/appmodel"
import x "../../../../odin/instanceexecution"
import host "../../../../odin/instancehost"
import store "../../../../odin/instances"
import wh "../../../../odin/workerhost"

@(private)
ENQUEUE_TRACE :: #load("testdata/enqueue.itf.json", string)

@(private)
FULL_TRACE :: #load("testdata/full.itf.json", string)

@(private)
SERIAL_BOUNDARY_TRACE :: #load("testdata/serial-ceiling.itf.json", string)

@(test)
handoff_public_enqueue_and_capacity :: proc(t: ^testing.T) {
	s := Site{"handoff_public_enqueue_and_capacity", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(home), nil)

	leaf: [posix.PATH_MAX]byte
	if !testing.expect(t, len(home) + len("/trace.itf.json") < len(leaf)) {return}
	trace := fmt.bprintf(leaf[:], "%s/trace.itf.json", home)
	if !testing.expect_value(t, os.write_entire_file(trace, ENQUEUE_TRACE), nil) {return}
	testing.expect(t, check_trace(trace, context.allocator))
	if !testing.expect_value(t, os.write_entire_file(trace, FULL_TRACE), nil) {return}
	testing.expect(t, check_trace(trace, context.allocator))
}

@(test)
handoff_rejects_changed_projection_and_serial_divergence :: proc(t: ^testing.T) {
	s := Site{"handoff_rejects_changed_projection_and_serial_divergence", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(home), nil)

	leaf: [posix.PATH_MAX]byte
	if !testing.expect(t, len(home) + len("/trace.itf.json") < len(leaf)) {return}
	trace := fmt.bprintf(leaf[:], "%s/trace.itf.json", home)
	copy_data, copied := make([]byte, len(ENQUEUE_TRACE), context.allocator)
	if !testing.expect_value(t, copied, mem.Allocator_Error(nil)) {return}
	defer delete(copy_data)
	copy(copy_data, ENQUEUE_TRACE)
	field :: `"issued":{"#bigint":"0"}`
	offset := strings.last_index(string(copy_data), field)
	if !testing.expect(t, offset >= 0) {return}
	copy_data[offset + len(field) - 3] = '1'
	if !testing.expect_value(t, os.write_entire_file(trace, copy_data), nil) {return}
	// The valid edit would claim one execution as early as enqueue.
	testing.expect(t, !check_trace(trace, context.allocator))
	if !testing.expect_value(t, os.write_entire_file(trace, SERIAL_BOUNDARY_TRACE), nil) {return}
	// A fresh real registry assigns 1. The model can request SERIAL_MAX.
	testing.expect(t, !check_trace(trace, context.allocator))
}

@(test)
handoff_itf_rejects_invalid_final_row :: proc(t: ^testing.T) {
	s := Site{"handoff_itf_rejects_invalid_final_row", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(home), nil)
	leaf: [posix.PATH_MAX]byte
	if !testing.expect(t, len(home) + len("/trace.itf.json") < len(leaf)) {return}
	trace := fmt.bprintf(leaf[:], "%s/trace.itf.json", home)

	// Keep the initial rows valid and make the final row index incorrect.
	copy_data, copied := make([]byte, len(ENQUEUE_TRACE), context.allocator)
	if !testing.expect_value(t, copied, mem.Allocator_Error(nil)) {return}
	defer delete(copy_data)
	copy(copy_data, ENQUEUE_TRACE)
	field :: `"index":4`
	offset := strings.last_index(string(copy_data), field)
	if !testing.expect(t, offset >= 0) {return}
	copy_data[offset + len(field) - 1] = '3'
	if !testing.expect_value(t, os.write_entire_file(trace, copy_data), nil) {return}
	testing.expect(t, !check_trace(trace, context.allocator))
}

@(private)
EXTENDED_SLOT :: `"physical":false,"takenSerial":{"#bigint":"0"},"takenKey":{"#bigint":"0"},"offerKey":{"#bigint":"0"},` +
	`"hubCounter":{"#bigint":"0"},"keyHeld":false,"sendCut":"None","fileSynced":false,"childFailure":"None","childResult":"None",` +
	`"pid":{"#bigint":"0"},"birth":{"#bigint":"0"},"waited":"None","elapsed":{"#bigint":"0"},"termSent":false,"killSent":false,`

@(private)
INITIAL_HISTORY :: `"history":{"prevFailure":"None","prevResult":"None","exchange":"None","expected":"None"},`

@(private)
extended_trace :: proc(t: ^testing.T, allocator: mem.Allocator, historical := false) -> (string, bool) {
	names := `["last","s","dispatched"]` if historical else `["last","s","dispatched","history"]`
	data, changed := strings.replace_all(ENQUEUE_TRACE, `["last","s"]`, names, allocator)
	if !testing.expect(t, changed) {return "", false}
	prefix := `"dispatched":true,` + INITIAL_HISTORY + `"s":{` + EXTENDED_SLOT
	if historical {prefix = `"dispatched":true,"s":{` + EXTENDED_SLOT}
	data, changed = strings.replace_all(data, `"s":{`, prefix, allocator)
	return data, testing.expect(t, changed)
}

@(test)
handoff_current_and_historical_schemas_are_distinct :: proc(t: ^testing.T) {
	s := Site{"handoff_current_and_historical_schemas_are_distinct", 0}
	arena: virtual.Arena
	if !testing.expect_value(t, virtual.arena_init_growing(&arena), nil) {return}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	context.temp_allocator = a
	buf: [posix.PATH_MAX]byte
	home, made := make_home(s, &buf)
	if !testing.expect(t, made) {return}
	defer testing.expect_value(t, os.remove_all(home), nil)
	leaf: [posix.PATH_MAX]byte
	if !testing.expect(t, len(home) + len("/current.itf.json") < len(leaf)) {return}
	path := fmt.bprintf(leaf[:], "%s/current.itf.json", home)
	current, encoded := extended_trace(t, a)
	if !encoded || !testing.expect_value(t, os.write_entire_file(path, current), nil) {return}
	testing.expect(t, check_trace(path, context.allocator))

	// The independent ticket preimage is tied to its directed identity.
	// An identical initial body with an ambiguous name must not seed the hub.
	first := strings.index(current, `},{"#meta":{"index":1}`)
	wire: [8192]byte
	if !testing.expect(t, first >= 0 && first + 3 < len(wire)) {return}
	init_only := fmt.bprintf(wire[:], "%s]}", current[:first+1])
	physical_arg, changed_arg := strings.replace_all(init_only, `"arg":""`, `"arg":"physical"`, a)
	physical_slot, changed_slot := strings.replace_all(physical_arg, `"physical":false`, `"physical":true`, a)
	physical, changed_hub := strings.replace_all(physical_slot, `"hubCounter":{"#bigint":"0"}`, `"hubCounter":{"#bigint":"6"}`, a)
	if !testing.expect(t, changed_arg && changed_slot && changed_hub) {return}
	start: Start
	rows, decoded := decode_trace({path = "physical_independent_ticket_run.itf.json"}, transmute([]byte)physical, a, start_out = &start)
	if !testing.expect(t, decoded) {return}
	delete(rows, a)
	testing.expect_value(t, start, Start{physical = true, hub_before = 6})
	rows, decoded = decode_trace(s, transmute([]byte)physical, a)
	if decoded {delete(rows, a)}
	testing.expect(t, !decoded)

	frozen, frozen_encoded := extended_trace(t, a, true)
	if !frozen_encoded {return}
	historical_source :: "frozen/handoff.qnt"
	with_source, source_changed := strings.replace_all(frozen, MODEL, historical_source, a)
	historical, status_changed := strings.replace_all(with_source, `"status":"ok"`, `"status":"violation"`, a)
	if !testing.expect(t, source_changed && status_changed) {return}
	testing.expect(t, validate_frozen_trace(path, transmute([]byte)historical, a, historical_source, "violation"))
	testing.expect(t, !validate_frozen_trace(path, transmute([]byte)historical, a, historical_source, "ok"))
	if !testing.expect_value(t, os.write_entire_file(path, historical), nil) {return}
	testing.expect(t, !check_trace(path, context.allocator))

	mutations := [?][2]string{
		{`"physical":false`, `"physical":true`},
		{`"takenSerial":{"#bigint":"0"}`, `"takenSerial":{"#bigint":"1"}`},
		{`"takenKey":{"#bigint":"0"}`, `"takenKey":{"#bigint":"1"}`},
		{`"offerKey":{"#bigint":"0"}`, `"offerKey":{"#bigint":"1"}`},
		{`"hubCounter":{"#bigint":"0"}`, `"hubCounter":{"#bigint":"1"}`},
		{`"keyHeld":false`, `"keyHeld":true`},
		{`"sendCut":"None"`, `"sendCut":"Prepared_Ack"`},
		{`"fileSynced":false`, `"fileSynced":true`},
		{`"childFailure":"None"`, `"childFailure":"Indeterminate"`},
		{`"childResult":"None"`, `"childResult":"AdmissionInterrupted"`},
		{`"pid":{"#bigint":"0"}`, `"pid":{"#bigint":"1"}`},
		{`"birth":{"#bigint":"0"}`, `"birth":{"#bigint":"1"}`},
		{`"waited":"None"`, `"waited":"Running"`},
		{`"elapsed":{"#bigint":"0"}`, `"elapsed":{"#bigint":"999"}`},
		{`"termSent":false`, `"termSent":true`},
		{`"killSent":false`, `"killSent":true`},
		{`"dispatched":true`, `"dispatched":false`},
		{`"dispatched":true`, `"dispatched":"true"`},
		{`"prevFailure":"None"`, `"prevFailure":"Indeterminate"`},
		{`"prevResult":"None"`, `"prevResult":"Indeterminate"`},
		{`"exchange":"None"`, `"exchange":"Reserved"`},
		{`"expected":"None"`, `"expected":0`},
		{`"dispatched","history"`, `"dispatched","dispatched"`},
		{`"dispatched":true,`, `"dispatched":true,"dispatched":true,`},
		{`"takenSerial":{"#bigint":"0"}`, `"takenSerial":{"#bigint":"00"}`},
		{`"takenSerial":{"#bigint":"0"}`, `"takenSerial":{"#bigint":"72057594037927936"}`},
		{INITIAL_HISTORY, ""},
	}
	for edit in mutations {
		bad, changed := strings.replace_all(current, edit[0], edit[1], a)
		if !testing.expect(t, changed) || !testing.expect_value(t, os.write_entire_file(path, bad), nil) {return}
		testing.expectf(t, !check_trace(path, context.allocator), "accepted change %s", edit)
	}
}

@(test)
handoff_physical_offer_keys_and_hub_tickets :: proc(t: ^testing.T) {
	s := Site{"physical_independent_ticket_run.itf.json", 0}
	arena: virtual.Arena
	if !testing.expect_value(t, virtual.arena_init_growing(&arena), nil) {return}
	defer virtual.arena_destroy(&arena)
	start, known := trace_start(s, {op = .init, arg = "physical"}, .Current)
	if !testing.expect(t, known && start == (Start{physical = true, hub_before = 6})) {return}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, virtual.arena_allocator(&arena), start)) {return}

	steps := [?]Event{
		{.offerSuccessor, "", 2, PLAN_A, .Published},
		{.offerInvalidateExact, "", 1, PLAN_A, .Stale},
		{.offerTakeExact, "", 1, PLAN_A, .Refused},
		{.offerTakeExact, "", 1, Binding{session = 1, plan = 1, instance = 11, grant = 21,
			stamp = 2, access = 1, bytes = 1, route = 1, level = 1, consent = true}, .Taken},
		{.allocateTicket, "", 2, PLAN_A, .Allocated},
		{.review, "Concurrent", 7, PLAN_B, .Affirmative},
		{.peer, "Full", 2, PLAN_B, .Full},
		{.launch, "Concurrent", 7, PLAN_B, .Busy},
		{.launch, "Concurrent", 7, PLAN_B, .Refused},
	}
	last: Event
	for event, i in steps {
		s.step = i + 1
		if !testing.expect(t, dispatch(s, &f, true, stimulus(event), &last) &&
		   compare_event(s, "observed", event, last)) {return}
	}
	got, observed := observe(s, &f)
	testing.expect(t, observed && got.ticket == 7 && got.lastTicket == 7 && got.hubCounter == 7)
	testing.expect(t, got.takenSerial == 1 && got.takenKey == 2 && got.offer == 0 && got.serial == 1 && got.offerKey == 0)
	testing.expect(t, got.peer == .Full && got.phase == .Idle && got.disk == .Idle && got.nextSession == 1)
}

@(test)
handoff_dispatch_repeats_and_requires_legal_stutter :: proc(t: ^testing.T) {
	s := Site{"handoff_dispatch_repeats_and_requires_legal_stutter", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, context.allocator, {physical = true})) {return}
	last: Event
	input := Stimulus{op = .offerSuccessor, key = 1}
	for serial in 1 ..= 2 {
		if !testing.expect(t, dispatch(s, &f, true, input, &last) && last.result == .Published) {return}
		testing.expect_value(t, f.table.offer_serial, u64(serial))
	}

	// Admission validates terminal stutter separately from its dispatch.
	terminal := Row{after = {phase = .Rejected, physical = true}, dispatched = true, event = last}
	stutter := terminal
	stutter.dispatched = false
	prefix := []Row{terminal, stutter}
	testing.expect(t, validate_edge(s, prefix, .Current, {physical = true}))
	prefix[0].after.phase, prefix[1].after.phase = .Active, .Active
	testing.expect(t, !validate_edge(s, prefix, .Current, {physical = true}))
	prefix[0], prefix[1] = terminal, stutter
	prefix[1].event.key = 2
	testing.expect(t, !validate_edge(s, prefix, .Current, {physical = true}))
	prefix[1] = stutter
	prefix[1].after.pid = 1
	testing.expect(t, !validate_edge(s, prefix, .Current, {physical = true}))
	kept := last
	testing.expect(t, dispatch(s, &f, false, input, &last))
	testing.expect(t, f.table.offer_serial == 2 && last == kept)
	testing.expect(t, dispatch(s, &f, true, {op = .offerInvalidateExact, key = 2, offer_key = 1}, &last))
	testing.expect_value(t, last.result, Result.Invalidated)
	got, observed := observe(s, &f)
	testing.expect(t, observed && got.offer == 0 && got.serial == 2 && f.offer_starts == 0)
}

@(test)
handoff_public_reviews_pin_catalog_and_preserve_reload_target :: proc(t: ^testing.T) {
	s := Site{"handoff_public_reviews_pin_catalog_and_preserve_reload_target", 0}
	for mode in ([2]Mode{.Reload, .Catalog}) {
		path: [posix.PATH_MAX]byte
		home, made := make_home(s, &path)
		if !testing.expect(t, made) {return}
		f: Fixture
		defer testing.expect(t, close_fixture(s, &f, home))
		if !testing.expect(t, open_fixture(s, &f, home, context.allocator)) {return}
		target := f.target.binding
		input := PLAN_A if mode == .Catalog else PLAN_B
		result, reviewed := review(s, &f, input, mode)
		if !testing.expect(t, reviewed && result == .Affirmative) {return}
		testing.expect(t, f.target.binding == target && f.review.choice.next_session == 0)
		if mode == .Catalog {
			c := f.review.choice.catalog
			config, configured := wh.desktop_dir_pin(f.catalog_root.config_fd)
			data, pinned := wh.desktop_dir_pin(f.catalog_root.store_fd)
			testing.expect(t, configured && pinned && config != data)
			testing.expect(t, c.config == (app.Desktop_Pin{config.device, config.inode}) &&
				c.root == (app.Desktop_Pin{data.device, data.inode}) &&
				f.review.choice.grant != {} && f.review.choice.preview != {})
		} else {
			testing.expect(t, f.review.selected == f.plans[1] &&
				f.review.choice.instance.digests == (app.Desktop_Digests{f.plans[0].revision, f.plans[0].instance}))
		}
		got, observed := observe(s, &f)
		testing.expect(t, observed && got.nextSession == 1 && got.disk == .Idle && got.issued == 0)
	}
}

@(test)
handoff_prepare_refusal_preserves_public_store :: proc(t: ^testing.T) {
	s := Site{"handoff_prepare_refusal_preserves_public_store", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, context.allocator)) {return}

	b := f.target.binding
	pin := store.Root_Pin{b.root.device, b.root.inode}
	selected := x.Digests{b.digests.revision, b.digests.instance}
	probe: Reservation_Probe
	guard := host.Desktop_Run{
		binding = {root = pin, birth = {b.birth.revision, b.birth.instance}, row = b.revision,
			selection = {b.selected, b.selection_revision, selected}},
		next = 1, user = &probe,
		alive = proc(_: rawptr) -> bool {return true},
		prepare = proc(user: rawptr, r: x.Record) -> bool {
			p := (^Reservation_Probe)(user)
			p.prepare += 1
			p.planned = r
			return false
		},
		reserved = interrupt_after_reserve,
	}
	for i in 1 ..= 2 {
		s.step = i
		result := host.run_desktop(store_target(&f), IDENTITY, &guard, nil, nil, nil,
			{ctx = &probe, before = notice_stage})
		testing.expect(t, same(s, "prepare.refused", host.Result{failure = "AdmissionInterrupted"}, result))
		testing.expect(t, same(s, "prepare.calls", Reservation_Probe{
			prepare = i, planned = {session = 1, revision = b.revision, selected = selected, phase = .Starting},
		}, probe))
		readback: Store_Observation
		err := store.execution_transact(store_target(&f), IDENTITY, false, &pin, &readback, read_reservation)
		testing.expect(t, same(s, "store.readback", store.Error.None, err))
		testing.expect(t, same(s, "store.unchanged", Store_Observation{next = 1}, readback))
	}
}

@(test)
handoff_physical_ceiling_uses_a_legal_initial_counter :: proc(t: ^testing.T) {
	s := Site{"physical_serial_ceiling_run.itf.json", 0}
	start, known := trace_start(s, {op = .init, arg = "physical", key = SERIAL_MAX - 1}, .Current)
	if !testing.expect(t, known && start == (Start{physical = true, serial_before = SERIAL_MAX - 1})) {return}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, context.allocator, start)) {return}
	initial, observed := observe(s, &f)
	if !testing.expect(t, observed && initial.serial == SERIAL_MAX - 1 && initial.hubCounter == 0) {return}
	steps := [?]Event{
		{.offerSuccessor, "", 1, PLAN_A, .Published},
		{.offerSuccessor, "", 2, PLAN_A, .Refused},
		{.offerTakeExact, "", SERIAL_MAX, PLAN_A, .Taken},
		{.allocateTicket, "", 1, PLAN_A, .Allocated},
	}
	last: Event
	for event, i in steps {
		s.step = i + 1
		if !testing.expect(t, dispatch(s, &f, true, stimulus(event), &last) &&
		   compare_event(s, "observed", event, last)) {return}
	}
	got, read := observe(s, &f)
	testing.expect(t, read && got.takenSerial == SERIAL_MAX && got.ticket == 1 && got.hubCounter == 1)
	testing.expect(t, got.takenKey == 1 && got.offer == 0 && got.serial == SERIAL_MAX)
}

@(test)
handoff_history_fold_rejects_reclassification_after_observation :: proc(t: ^testing.T) {
	s := Site{"handoff_history_fold_rejects_reclassification_after_observation", 0}
	base := Projection{physical = true, phase = .Active}
	rows := [?]Row{
		{after = base, dispatched = true},
		{event = {.frame, "Prepare", 1, PLAN_A, .Prepared}, after = base,
			dispatched = true, history = {exchange = .Prepare}},
		{event = {.loss, "expiry", 1, PLAN_A, .Interrupted}, after = base,
			dispatched = true, history = {exchange = .Prepare, expected = .AdmissionInterrupted}},
		{event = {.childFailure, "", 1, PLAN_A, .AdmissionInterrupted}, after = base, dispatched = true,
			history = {prevFailure = .AdmissionInterrupted, exchange = .Prepare, expected = .AdmissionInterrupted}},
		{event = {.persist, "broken", 1, PLAN_A, .Requested}, after = base, dispatched = true,
			history = {.AdmissionInterrupted, .AdmissionInterrupted, .Prepare, .AdmissionInterrupted}},
	}
	rows[2].after.childFailure = .AdmissionInterrupted
	for &row in rows[3:] {row.after.childFailure, row.after.childResult = .AdmissionInterrupted, .AdmissionInterrupted}
	for i in 1 ..< len(rows) {
		s.step = i
		testing.expect(t, validate_edge(s, rows[:i+1], .Current, {physical = true}))
	}
	rows[4].after.childFailure = .Indeterminate
	testing.expect(t, !validate_edge(s, rows[:], .Current, {physical = true}))
	rows[4].after.childResult = .Indeterminate
	testing.expect(t, !validate_edge(s, rows[:], .Current, {physical = true}))
	rows[4].after.childFailure, rows[4].after.childResult = .AdmissionInterrupted, .AdmissionInterrupted
	rows[4].history.prevResult = .Indeterminate
	testing.expect(t, !validate_edge(s, rows[:], .Current, {physical = true}))

	// An exact successful receipt closes the tracked exchange. A refused
	// receipt retains it and must not masquerade as a successful one.
	receipt := Row{event = {.receive, "PreparedFlushed", 1, PLAN_A, .Received}, after = base, dispatched = true}
	prefix := []Row{rows[1], receipt}
	testing.expect(t, validate_edge(s, prefix, .Current, {physical = true}))
	prefix[1].event.result = .Refused
	testing.expect(t, !validate_edge(s, prefix, .Current, {physical = true}))
}

@(test)
handoff_wrong_predecessor_keeps_intent_and_emits_no_sync :: proc(t: ^testing.T) {
	s := Site{"handoff_wrong_predecessor_keeps_intent_and_emits_no_sync", 0}
	path: [posix.PATH_MAX]byte
	home, made := make_home(s, &path)
	if !testing.expect(t, made) {return}
	f: Fixture
	defer testing.expect(t, close_fixture(s, &f, home))
	if !testing.expect(t, open_fixture(s, &f, home, context.allocator)) {return}

	idle := f.idle_records[0]
	// A record-only witness uses this process as the pinned pid/birth.
	// The gated child and its ack are separate integration obligations.
	record := wh.Desktop_Record{
		slot = 0, ticket = 1, generation = 1, child = wh.desktop_pid(),
		child_birth = wh.desktop_birth(wh.desktop_pid()),
		binding = {app = {f.stamp.root.device, f.stamp.root.inode}, lifetime = idle.lifetime,
			mode = u8(app.Desktop_Mode.Instance_Run), store = {f.target.binding.root.device, f.target.binding.root.inode},
			number = 1, operation = {0 = 1}},
	}
	intent, saved := wh.desktop_slot_write(f.dir, idle, wh.desktop_slot_record(record, .Intent))
	if !testing.expect(t, saved) {return}
	next := wh.desktop_slot_record(record, .Prepared)
	probe := Sync_Readback{site = s, t = t, dir = f.dir, slotted = intent}
	_, stale := wh.desktop_slot_write(f.dir, idle, next, observe_rename, &probe)
	testing.expect(t, !stale && probe.seen == 0)
	got, status := wh.desktop_slot_read(f.dir, 0)
	testing.expect(t, status == .Valid && got == intent)
	prepared, written := wh.desktop_slot_write(f.dir, intent, next, observe_rename, &probe)
	testing.expect(t, written && probe.seen == 4)
	got, status = wh.desktop_slot_read(f.dir, 0, true)
	testing.expect(t, status == .Valid && got == prepared && got.phase == .Prepared)
}
