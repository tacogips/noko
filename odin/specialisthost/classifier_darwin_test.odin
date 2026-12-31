#+test
#+build darwin
package specialisthost

import sp "../specialist"
import "core:fmt"
import "core:mem"
import "core:testing"

@(private = "file")
CLASSIFY_SCOPE :: Matrix_Scope{"desk", "!r:x"}
@(private = "file")
TEST_PIN :: "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef"

@(private = "file")
classifier_seed :: proc(store: ^Store, tasks: []Matrix_Event, classify := true, cursor := "n") -> Status {
	last, found, status := get_cursor(store, "classify")
	if status != .Ok {return status}
	ids := make([dynamic]string, context.temp_allocator)
	return matrix_accept(store, CLASSIFY_SCOPE, {"classify", last, found, cursor, tasks}, &ids, classify)
}

@(private = "file")
classifier_work :: proc(t: ^testing.T, store: ^Store, id, body: string) -> (Classifier_Work, bool) {
	work, found, status := classifier_next(store, CLASSIFY_SCOPE, "")
	ok := testing.expect_value(t, status, Status.Ok) && testing.expect(t, found) && testing.expect_value(t, work.task, id)
	work.body = body
	return work, ok
}

@(test)
classifier_claim_fences_selection_and_fixed_routing :: proc(t: ^testing.T) {
	fixture, opened := fixture_open(t)
	if !opened {return}
	defer fixture_close(&fixture)
	store := &fixture.store
	body := "quotes \" and\na literal {{message}}"
	events := []Matrix_Event{
		{id = "$work", task_id = "chosen", actor = "@ann:x", body = body, route = .Work},
		{id = "$status", task_id = "status", actor = "@ann:x", body = "/status", route = .Status},
	}
	testing.expect_value(t, classifier_seed(store, events), Status.Ok)
	testing.expect_value(t, classifier_seed(store, events, cursor = "repeat"), Status.Ok)
	_, other_scope, read := classifier_next(store, {"other", CLASSIFY_SCOPE.room}, "")
	testing.expect(t, read == .Ok && !other_scope)
	work, found := classifier_work(t, store, "chosen", body)
	if !found {return}
	ids, routed := matrix_route_waiting(store, CLASSIFY_SCOPE, `{"workflow":"bypass"}`)
	testing.expect(t, routed == .Ok && len(ids) == 0)
	lease, acquired := acquire_lease(store, "specialist", "first", 15)
	if !testing.expect_value(t, acquired, Status.Ok) {return}
	claim := Lease_Claim{"specialist", "first", lease.generation}
	auth := Classifier_Authority{"policy", "catalog"}
	testing.expect_value(t, classifier_bind(store, CLASSIFY_SCOPE, work, claim), Status.Ok)
	stale := work
	stale.version += 1
	testing.expect_value(t, classifier_reserve(store, CLASSIFY_SCOPE, stale, claim, auth, "default/danger-full-access"), Status.Conflict)
	scratch := context.temp_allocator
	context.temp_allocator = mem.nil_allocator()
	failed := classifier_reserve(store, CLASSIFY_SCOPE, work, claim, auth, "default/danger-full-access")
	context.temp_allocator = scratch
	testing.expect_value(t, failed, Status.Store_Failed)
	testing.expect_value(t, classifier_reserve(store, CLASSIFY_SCOPE, work, claim, auth, "default/danger-full-access"), Status.Ok)
	_, cancelled := cancel(store, work.task)
	testing.expect_value(t, cancelled, Status.Ok)
	testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, work, claim, auth,
		{outcome = .Selected, id = "help", workflow = "support", pin = TEST_PIN}), Status.Conflict)
	count, settled := settle_cancelled(store, 64)
	testing.expect(t, settled == .Ok && count == 1)
}

@(private = "file")
classifier_silent_refusal :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	failure := (^Failing_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			failure.calls += 1
			if failure.calls == failure.fail_at {return nil, nil}
		}
	}
	backing := failure.backing
	return backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
classifier_allocation_refusals_preserve_durable_work :: proc(t: ^testing.T) {
	fixture, opened := fixture_open(t)
	if !opened {return}
	defer fixture_close(&fixture)
	store := &fixture.store
	events := []Matrix_Event{{id = "$memory", task_id = "memory-work", actor = "@ann:x", body = "question", route = .Work}}
	if !testing.expect_value(t, classifier_seed(store, events, classify = false), Status.Ok) {return}
	work, found := classifier_work(t, store, "memory-work", "question")
	if !found {return}
	active, leased := acquire_lease(store, "specialist", "owner", 15)
	if !testing.expect_value(t, leased, Status.Ok) {return}
	lease := Lease_Claim{"specialist", "owner", active.generation}
	auth := Classifier_Authority{"policy", "catalog"}
	result := Classifier_Result{outcome = .Status}

	reader, read := open_store(fixture.root, .Read, open_directory_fixture)
	if !testing.expect_value(t, read, Status.Ok) {return}
	defer close_store(&reader)
	REPLIES :: "SELECT json_extract(payload,'$.message') FROM specialist_outbox WHERE task_id=?1 AND operation='control'"
	phases := [?]string{"", "pending", "reserved", "status"}
	scratch := context.temp_allocator
	for phase, i in phases[:len(phases) - 1] {
		before, read_before := classifier_status(&reader, work.task)
		if !testing.expect(t, read_before == .Ok && before.phase == phase) {return}
		completed := false
		for fail_at in 1 ..= 32 {
			memory := Failing_Allocator{backing = scratch, fail_at = fail_at}
			context.temp_allocator = {classifier_silent_refusal, &memory}
			status: Status
			switch phase {
			case "": status = classifier_bind(store, CLASSIFY_SCOPE, work, lease)
			case "pending": status = classifier_reserve(store, CLASSIFY_SCOPE, work, lease, auth, "stated/read-only")
			case "reserved": status = classifier_finish(store, CLASSIFY_SCOPE, work, lease, auth, result)
			}
			context.temp_allocator = scratch
			if memory.calls < fail_at {
				if !testing.expect_value(t, status, Status.Ok) {return}
				completed = true
				break
			}
			if !testing.expectf(t, status == .Store_Failed, "phase %q, allocation %d returned %v", phase, fail_at, status) {return}
			after, read_after := classifier_status(&reader, work.task)
			if !testing.expect(t, read_after == .Ok && after == before) {return}
			reply, read_reply := query(reader.db, REPLIES, 1, work.task)
			if !testing.expect(t, read_reply && !reply.found) {return}
		}
		if !testing.expect(t, completed, "retry did not reach the end of the allocation boundaries") {return}
		after, read_after := classifier_status(&reader, work.task)
		if !testing.expect(t, read_after == .Ok && after.phase == phases[i + 1]) {return}
	}
	testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, work, lease, auth, result), Status.Conflict)
	replies, listed := query_texts(reader.db, REPLIES, work.task)
	if !testing.expect(t, listed && len(replies) == 1) {return}
	testing.expect_value(t, replies[0], "memory-work: queued (reserved)")
}

@(test)
classifier_principal_encoding_survives_silent_allocation_refusal :: proc(t: ^testing.T) {
	parts := []string{"acc", "@u:x", CLASSIFY_SCOPE.room, ""}
	testing.expect_value(t, deterministic_id(parts, mem.nil_allocator()), "")
	testing.expect_value(t, deterministic_id(parts), "9ebdf85a9461276fcd53cd6944d9984e822b54845c07eb59b46de34df833574b")
}

@(test)
classifier_durable_selection_and_recovery :: proc(t: ^testing.T) {
	fixture, opened := fixture_open(t)
	if !opened {return}
	defer fixture_close(&fixture)
	store := &fixture.store
	body := "first\nrequest"
	events := []Matrix_Event{{id = "$one", task_id = "b", actor = "@ann:x", body = body, route = .Work}}
	testing.expect_value(t, classifier_seed(store, events, classify = false), Status.Ok)
	work, found := classifier_work(t, store, "b", body)
	if !found {return}
	active, leased := acquire_lease(store, "specialist", "first", 15)
	if !testing.expect_value(t, leased, Status.Ok) {return}
	claim := Lease_Claim{"specialist", "first", active.generation}
	auth := Classifier_Authority{"policy", "catalog"}
	mark, mark_status := change_mark(store)
	testing.expect_value(t, mark_status, Status.Ok)
	testing.expect_value(t, classifier_bind(store, CLASSIFY_SCOPE, work, claim), Status.Ok)
	testing.expect_value(t, classifier_reserve(store, CLASSIFY_SCOPE, work, claim, auth, "stated/read-only"), Status.Ok)
	testing.expect_value(t, classifier_reserve(store, CLASSIFY_SCOPE, work, claim, auth, "stated/read-only"), Status.Conflict)
	_, dispatch_before, _ := next_dispatchable(store, "")
	testing.expect(t, !dispatch_before)
	result := Classifier_Result{outcome = .Selected, id = "help", workflow = "support", pin = TEST_PIN}
	testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, work, claim, {"other", "catalog"}, result), Status.Conflict)
	testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, work, claim, auth, result), Status.Ok)
	testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, work, claim, auth, result), Status.Conflict)
	new_mark, read_mark := change_mark(store)
	testing.expect(t, read_mark == .Ok && new_mark == mark)
	queued, visible, _ := next_dispatchable(store, "")
	testing.expect(t, visible && queued.task_id == "b")

	preview, read := dispatch_preview(store, "b")
	if !testing.expect_value(t, read, Status.Ok) {return}
	testing.expect_value(t, preview.payload, `{"body":"first\nrequest","workflow":"support"}`)
	_, explicit := start_dispatch(store, "b")
	_, ordinary := start_dispatch(store, "b", claim)
	testing.expect_value(t, explicit, Status.Conflict)
	testing.expect_value(t, ordinary, Status.Conflict)

	rival, rival_open := open_store(fixture.root, .Write, open_directory_fixture)
	if !testing.expect_value(t, rival_open, Status.Ok) {return}
	defer close_store(&rival)
	lower := []Matrix_Event{{id = "$lower", task_id = "a", actor = "@ann:x", body = "new", route = .Work}}
	testing.expect_value(t, classifier_seed(&rival, lower, cursor = "n2"), Status.Ok)
	changed, _ := change_mark(store)
	testing.expect(t, new_mark != changed)
	_, past, _ := classifier_next(store, CLASSIFY_SCOPE, "b")
	testing.expect(t, !past)
	unsettled, lower_found := classifier_work(t, store, "a", "new")
	if !lower_found {return}
	testing.expect_value(t, classifier_reserve(store, CLASSIFY_SCOPE, unsettled, claim, auth, "default/danger-full-access"), Status.Ok)
	testing.expect_value(t, release_lease(store, claim.name, claim.holder, claim.generation), Status.Ok)
	successor, next := acquire_lease(store, claim.name, "second", 15)
	testing.expect_value(t, next, Status.Ok)
	current := Lease_Claim{claim.name, "second", successor.generation}
	testing.expect_value(t, classifier_recover(store, CLASSIFY_SCOPE, current), Status.Ok)
	testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, unsettled, claim, auth, result), Status.Lease_Held)
	held, held_read := classifier_status(store, "a")
	testing.expect(t, held_read == .Ok && held.phase == "held" && held.reason == "classifier_attempt_indeterminate")
	_, untried, _ := classifier_next(store, CLASSIFY_SCOPE, "")
	testing.expect(t, !untried)
	selection := Classifier_Claim{CLASSIFY_SCOPE, preview.classification, preview.payload}
	_, obsolete := start_dispatch(store, "b", claim, selection)
	testing.expect_value(t, obsolete, Status.Lease_Held)
	started, okay := start_dispatch(store, "b", current, selection)
	testing.expect(t, okay == .Ok && started.running_version == 2)
}

@(test)
classifier_selected_answer_retries_the_same_completion_notice :: proc(t: ^testing.T) {
	fixture, opened := fixture_open(t)
	if !opened {return}
	defer fixture_close(&fixture)
	store := &fixture.store
	events := []Matrix_Event{{id = "$invoice", task_id = "job", actor = "@ann:x", thread = "$thread", body = "invoice?", route = .Work}}
	if !testing.expect_value(t, classifier_seed(store, events), Status.Ok) {return}
	work, found := classifier_work(t, store, "job", "invoice?")
	if !found {return}
	active, leased := acquire_lease(store, "specialist", "current", 15)
	if !testing.expect_value(t, leased, Status.Ok) {return}
	lease := Lease_Claim{"specialist", "current", active.generation}
	auth := Classifier_Authority{"policy", "catalog"}
	if !testing.expect_value(t, classifier_reserve(store, CLASSIFY_SCOPE, work, lease, auth, "stated/read-only"), Status.Ok) {return}
	choice := Classifier_Result{outcome = .Selected, id = "billing", workflow = "invoice", pin = TEST_PIN}
	if !testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, work, lease, auth, choice), Status.Ok) {return}
	preview, read := dispatch_preview(store, "job")
	if !testing.expect_value(t, read, Status.Ok) {return}
	claim := Classifier_Claim{CLASSIFY_SCOPE, preview.classification, preview.payload}
	started, dispatched := start_dispatch(store, "job", lease, claim)
	if !testing.expect_value(t, dispatched, Status.Ok) {return}
	answer :: "invoice-effect\n\nRésumé"
	end, recorded := settle_run(store, {dispatch_id = "job", task_id = "job", running_version = started.running_version,
		succeeded = true, answer = answer})
	if !testing.expect(t, recorded == .Ok && end == .Completed) {return}

	expected := [4]string{
		"task job is queued",
		"task job is owned by specialist-runner and queued",
		"task job is running",
		"task job is completed\n\n" + answer,
	}
	completion: Matrix_Send
	for notice, index in expected {
		send, available, expired, status := matrix_send_begin(store, CLASSIFY_SCOPE)
		if !testing.expect(t, status == .Ok && available && expired == 0) {return}
		testing.expect_value(t, send.text, notice)
		testing.expect_value(t, send.thread, "$thread")
		if index == len(expected) - 1 {
			completion = send
			break
		}
		next, settled := matrix_send_settle(store, send.seq, send.generation, .Sent, "$receipt", 0)
		if !testing.expect(t, settled == .Ok && next == .Delivered) {return}
	}
	next, settled := matrix_send_settle(store, completion.seq, completion.generation, .Unknown, "", 0)
	if !testing.expect(t, settled == .Ok && next == .Retry) {return}
	retry, available, expired, status := matrix_send_begin(store, CLASSIFY_SCOPE)
	if !testing.expect(t, status == .Ok && available && expired == 0) {return}
	testing.expect(t, retry.seq == completion.seq && retry.generation == completion.generation + 1)
	testing.expect_value(t, retry.event_id, completion.event_id)
	testing.expect_value(t, retry.txn, completion.txn)
	testing.expect_value(t, retry.thread, completion.thread)
	testing.expect_value(t, retry.text, expected[3])
	posted, confirmed := matrix_send_settle(store, retry.seq, retry.generation, .Sent, "$invoice-receipt", 0)
	testing.expect(t, confirmed == .Ok && posted == .Delivered)
	waiting, looked := matrix_send_waiting(store, CLASSIFY_SCOPE)
	testing.expect(t, looked == .Ok && !waiting)
}

@(test)
classifier_holds_are_excluded_before_limit :: proc(t: ^testing.T) {
	fixture, opened := fixture_open(t)
	if !opened {return}
	defer fixture_close(&fixture)
	store := &fixture.store
	events: [202]Matrix_Event
	for &event, i in events {
		id := fmt.tprintf("%04d", i)
		event = {id = id, task_id = id, actor = "@ann:x", body = "waiting", route = sp.Matrix_Route.Work}
	}
	testing.expect_value(t, classifier_seed(store, events[:]), Status.Ok)
	_, held := execute(store.db, "UPDATE specialist_classifications SET phase='held' WHERE task_id < '0201'")
	testing.expect(t, held)
	work, found, status := classifier_next(store, CLASSIFY_SCOPE, "")
	testing.expect(t, status == .Ok && found && work.task == "0201")
}

@(test)
classifier_upgrade_and_result_reply_once :: proc(t: ^testing.T) {
	fixture, opened := fixture_open(t)
	if !opened {return}
	defer fixture_close(&fixture)
	store := &fixture.store
	_, removed := execute(store.db, "DROP TABLE specialist_classifications")
	if !testing.expect(t, removed) {return}
	close_store(store)
	reader, read := open_store(fixture.root, .Read, open_directory_fixture)
	if !testing.expect_value(t, read, Status.Ok) {return}
	selection, status := classifier_status(&reader, "previous")
	testing.expect(t, status == .Ok && selection.phase == "")
	close_store(&reader)
	reopened, written := open_store(fixture.root, .Write, open_directory_fixture)
	if !testing.expect_value(t, written, Status.Ok) {return}
	store^ = reopened
	events := []Matrix_Event{{id = "$question", task_id = "help", actor = "@ann:x", body = "question", route = .Work}}
	testing.expect_value(t, classifier_seed(store, events), Status.Ok)
	work, found := classifier_work(t, store, "help", "question")
	if !found {return}
	active, leased := acquire_lease(store, "specialist", "current", 15)
	testing.expect_value(t, leased, Status.Ok)
	claim := Lease_Claim{"specialist", "current", active.generation}
	auth := Classifier_Authority{"policy", "catalog"}
	testing.expect_value(t, classifier_reserve(store, CLASSIFY_SCOPE, work, claim, auth, "stated/workspace-write"), Status.Ok)
	result := Classifier_Result{outcome = .Routing_Clarification}
	testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, work, claim, auth, result), Status.Ok)
	testing.expect_value(t, classifier_finish(store, CLASSIFY_SCOPE, work, claim, auth, result), Status.Conflict)
	rows, listed := query_texts(store.db, "SELECT json_extract(payload,'$.message') FROM specialist_outbox WHERE operation='control' AND actor_id='@ann:x'")
	testing.expect(t, listed && len(rows) == 1)
	if len(rows) == 1 {testing.expect_value(t, rows[0], "Please clarify whether you want task status or new work.")}
	_, found, status = classifier_next(store, CLASSIFY_SCOPE, "")
	testing.expect(t, status == .Ok && !found)
}
