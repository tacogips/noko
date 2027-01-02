#+build darwin
#+test
package statestephost

import statestep ".."
import routine "../../routine"
import testdir "../../testdir"
import "base:intrinsics"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// A private state directory, in the temporary allocator. A failure to make it
// fails the test.
@(private = "file")
state_dir :: proc(t: ^testing.T) -> (string, bool) {
	dir, made := testdir.make_private("state-host", context.temp_allocator)
	testing.expectf(t, made == .Ok, "state directory: %v", made)
	return dir, made == .Ok
}

@(private = "file")
Run :: struct {
	n: int,
	o: Outcome,
	text: string,
}

@(private = "file")
step :: proc(dir: string, op: statestep.Op, config: string, input := "", allow: []statestep.Allowance = nil, limit := 65_536, stop := Stop{}, a := context.allocator, now: ^i64 = nil, link := Route_Link{}, attempt := 0) -> Run {
	r := Request {
		op = op, config = config, input = input, dir = dir, workflow = "flow", node = "n", step = "s",
		allow = allow, limit = limit, stop = stop, link = link,
	}
	if now != nil {r.now_ms, r.now_data = read_clock, now}
	digits := "0123456789abcdef"
	// One request id per step of a run: a receipt answers a repeated one.
	for &c, i in r.request_id {c = digits[(i + attempt) % 16]}
	out := make([]u8, max(limit, MIN_OUT), context.temp_allocator)
	n, o := execute(r, out, a)
	return {n, o, string(out[:n])}
}

@(private = "file")
read_clock :: proc(data: rawptr) -> i64 {return (^i64)(data)^}

@(private = "file")
refused :: proc(op, reason: string) -> string {
	return strings.concatenate({`{"status":"failed","op":"`, op, `","reason":"`, reason, `"}`}, context.temp_allocator)
}

@(test)
key_value_round_trip_and_scope :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	testing.expect_value(t, step(dir, .Kv_Set, `{"key":"k","value":"stored-value"}`).o, Outcome.Done)
	got := step(dir, .Kv_Get, `{"key":"k"}`)
	testing.expect_value(t, got.o, Outcome.Done)
	testing.expect(t, strings.contains(got.text, `"value":"stored-value"`))
	// Another scope needs an allowance, and a refusal stores nothing.
	other := step(dir, .Kv_Set, `{"scope":"other","key":"k","value":1}`)
	testing.expect_value(t, other.o, Outcome.Failed)
	testing.expect_value(t, other.text, refused("noko/kv-set", "denied"))
	allow := []statestep.Allowance{{.Kv, "other"}}
	missing := step(dir, .Kv_Get, `{"scope":"other","key":"k"}`, allow = allow)
	testing.expect(t, strings.contains(missing.text, `"found":false`))
	testing.expect_value(t, step(dir, .Kv_Set, `{"scope":"other","key":"k","value":1}`, allow = allow).o, Outcome.Done)
	// The name checked is the one the template renders to.
	rendered := step(dir, .Kv_Get, `{"scope":"other","key":"k"}`, `{"scope":"third"}`)
	testing.expect_value(t, rendered.text, refused("noko/kv-get", "denied"))
	reserved := step(dir, .Kv_Get, `{"key":"k"}`, `{"owner":"x"}`)
	testing.expect_value(t, reserved.text, refused("noko/kv-get", "denied"))
}

@(test)
a_result_over_the_step_limit :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	value := strings.repeat("v", 500, context.temp_allocator)
	config := strings.concatenate({`{"key":"k","value":"`, value, `"}`}, context.temp_allocator)
	// A write whose result does not fit still succeeds, and the value is stored.
	wrote := step(dir, .Kv_Set, config, limit = 100)
	testing.expect_value(t, wrote.o, Outcome.Done)
	testing.expect_value(t, wrote.text, `{"status":"ok","op":"noko/kv-set","resultOmitted":true}`)
	full := step(dir, .Kv_Get, `{"key":"k"}`)
	testing.expect(t, strings.contains(full.text, value))
	exact := step(dir, .Kv_Get, `{"key":"k"}`, limit = full.n)
	testing.expect_value(t, exact.o, Outcome.Done)
	testing.expect_value(t, exact.text, full.text)
	short := step(dir, .Kv_Get, `{"key":"k"}`, limit = full.n - 1)
	testing.expect_value(t, short.o, Outcome.Failed)
	testing.expect_value(t, short.text, refused("noko/kv-get", "limit"))
}

@(private = "file")
always :: proc(_: rawptr) -> bool {return true}

@(test)
a_stop_before_the_store_call_has_no_effect :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	got := step(dir, .Kv_Set, `{"key":"k","value":1}`, stop = {check = always})
	testing.expect_value(t, got.o, Outcome.Stopped)
	testing.expect_value(t, got.n, 0)
	testing.expect(t, !os.exists(strings.concatenate({dir, "/records"}, context.temp_allocator)))
}

@(test)
page_state_is_compare_and_set_and_not_rendered_twice :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	update := `{"action":"update","pageId":"p","expectedRevision":0,"state":"{{s}}"}`
	input := `{"s":{"t":"{{x}}"}}`
	first := step(dir, .Page_State, update, input)
	testing.expect_value(t, first.o, Outcome.Done)
	testing.expect(t, strings.has_prefix(first.text, `{"when":{"always":true},`))
	again := step(dir, .Page_State, update, input)
	testing.expect_value(t, again.text, refused("noko/page-state", "conflict"))
	loaded := step(dir, .Page_State, `{"action":"load","pageId":"p"}`)
	testing.expect_value(t, loaded.o, Outcome.Done)
	testing.expect(t, strings.contains(loaded.text, `{{x}}`))
}

@(test)
checkpoint_records_are_stored_by_revision :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	record := `{"action":"record","key":"k","expectedRevision":0,"items":[{"id":"1","version":"a"}],"cursor":null}`
	saved := step(dir, .Checkpoint, record)
	want := `{"when":{"always":true,"acquire":false,"process":true},"payload":{"format":1,"revision":1,"cursor":null,"acquisitionComplete":true,"pending":[{"id":"1","version":"a"}],"acknowledged":[],"pendingCount":1,"processingComplete":false}}`
	testing.expect_value(t, saved.text, want)
	testing.expect_value(t, step(dir, .Checkpoint, record).text, refused("noko/collection-checkpoint", "conflict"))
	testing.expect_value(t, step(dir, .Checkpoint, `{"action":"load","key":"k"}`).text, want)
}

@(test)
a_new_directory_answers_reads_without_a_hit :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	listed := step(dir, .Routine_List, `{}`)
	testing.expect_value(t, listed.o, Outcome.Done)
	testing.expect(t, strings.contains(listed.text, `"count":0`))
	testing.expect_value(t, step(dir, .Routine_Get, `{"routineId":"r"}`).text, refused("noko/routine-get", "config"))
	testing.expect_value(t, step(dir, .Routine_Get, `{"routineId":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}`).text, refused("noko/routine-get", "missing"))
	testing.expect(t, !os.exists(strings.concatenate({dir, "/routines/routines.db"}, context.temp_allocator)))
	testing.expect_value(t, step(dir, .Memory_Load, `{}`).o, Outcome.Done)
	testing.expect_value(t, step(dir, .Cache_Get, `{"cacheId":"c","key":"k"}`).o, Outcome.Done)
}

@(test)
cache_and_memory_writes_and_reads :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	put_config := `{"cacheId":"c","key":"k","fetchedAt":"2026-01-01T00:00:00Z","payload":{"a":1}}`
	// fetchedAt is 1_767_225_600 s, and the default time to live is 86_400 s.
	now := i64(1_767_225_600_000 + 86_399_000)
	testing.expect_value(t, step(dir, .Cache_Put, put_config, now = &now).o, Outcome.Done)
	hit := step(dir, .Cache_Get, `{"cacheId":"c","key":"k"}`, now = &now)
	testing.expect_value(t, hit.o, Outcome.Done)
	testing.expectf(t, strings.contains(hit.text, `"status":"hit"`), "just inside the time to live: %s", hit.text)
	// At the cutoff the same put is expired and refused.
	now += 1_000
	late := step(dir, .Cache_Put, put_config, now = &now)
	testing.expect_value(t, late.o, Outcome.Failed)
	testing.expect_value(t, late.text, refused("noko/cache-put", "config"))
	testing.expect_value(t, step(dir, .Cache_Maintain, `{"cacheIds":["c"]}`).text, refused("noko/cache-maintain", "denied"))
	saved := step(dir, .Memory_Save, `{"payload":{"text":"remember-this"}}`)
	testing.expect_value(t, saved.o, Outcome.Done)
	testing.expect(t, strings.has_prefix(saved.text, `{"status":"ok","operation":"save","memoryId":"chat-memory",`))
	loaded := step(dir, .Memory_Load, `{}`)
	testing.expect(t, strings.contains(loaded.text, `"recordsText":"#`))
	testing.expect(t, strings.contains(loaded.text, "remember-this"))
	// An empty list in the input does not hide the authored pattern.
	none := step(dir, .Memory_Search, `{"match":"nothing-here"}`, `{"matchPatterns":[]}`)
	testing.expect(t, strings.contains(none.text, `"records":[]`))
	fraction := step(dir, .Memory_Save, `{"payload":{"n":1.5}}`)
	testing.expect_value(t, fraction.text, refused("noko/memory-save", "value"))
	named := step(dir, .Memory_Load, `{"memoryId":"{{m}}"}`, `{"m":"else"}`)
	testing.expect_value(t, named.text, refused("noko/memory-load", "denied"))
}

// Refuses every allocation after the first `left`. Safe for the record server
// thread.
@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int, // atomic
	refused: int, // atomic
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if intrinsics.atomic_sub(&f.left, 1) <= 0 {
			intrinsics.atomic_add(&f.refused, 1)
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The lowest free descriptor, to see that none is left open.
@(private = "file")
next_descriptor :: proc() -> posix.FD {
	fd := posix.dup(0)
	posix.close(fd)
	return fd
}

// Every allocation of one read and one write fails in turn. The test runner's
// tracking allocator reports a leak, and the last run must still get the lock.
@(test)
a_failing_allocator_leaves_nothing_behind :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	testing.expect_value(t, step(dir, .Kv_Set, `{"key":"k","value":1}`).o, Outcome.Done)
	free_before := next_descriptor()
	for op in ([]statestep.Op{.Kv_Get, .Kv_Set}) {
		config := `{"key":"k"}` if op == .Kv_Get else `{"key":"k","value":2}`
		finished := false
		for allowed in 0 ..< 2000 {
			f := Failing{backing = context.allocator, left = allowed}
			got := step(dir, op, config, a = mem.Allocator{failing_proc, &f})
			if intrinsics.atomic_load(&f.refused) == 0 {
				testing.expect_value(t, got.o, Outcome.Done)
				finished = true
				break
			}
			// A read never reports a doubtful write.
			if op == .Kv_Get {testing.expect(t, got.o != .Lost)}
		}
		testing.expect(t, finished)
	}
	testing.expect_value(t, next_descriptor(), free_before)
	testing.expect_value(t, step(dir, .Kv_Get, `{"key":"k"}`).o, Outcome.Done)
}

// The largest set the channel can read back succeeds; one byte more is refused
// and nothing is stored.
@(test)
a_set_at_the_row_bound_is_stored_or_refused_whole :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	filler := strings.repeat("x", 999_958, context.temp_allocator)
	exact := strings.concatenate({`{"key":"k","value":"`, filler[1:], `"}`}, context.temp_allocator)
	wrote := step(dir, .Kv_Set, `{}`, exact)
	testing.expect_value(t, wrote.text, `{"status":"ok","op":"noko/kv-set","resultOmitted":true}`)
	over := strings.concatenate({`{"key":"j","value":"`, filler, `"}`}, context.temp_allocator)
	testing.expect_value(t, step(dir, .Kv_Set, `{}`, over).text, refused("noko/kv-set", "limit"))
	testing.expect_value(t, step(dir, .Kv_Get, `{"key":"k"}`).text, refused("noko/kv-get", "limit"))
	testing.expect(t, strings.contains(step(dir, .Kv_Get, `{"key":"j"}`).text, `"found":false`))
}

// An unclear status after a write is never reported as a clean failure.
@(test)
an_unclear_write_status_is_lost :: proc(t: ^testing.T) {
	w := Work{effect = .Write}
	testing.expect_value(t, records_refusal(&w, .Unknown_Outcome).o, Outcome.Lost)
	testing.expect_value(t, records_refusal(&w, .Broken).o, Outcome.Lost)
	testing.expect_value(t, records_refusal(&w, .Io).o, Outcome.Lost)
	testing.expect_value(t, records_refusal(&w, .Conflict).o, Outcome.Failed)
	w.effect = .Read
	testing.expect_value(t, records_refusal(&w, .Io).o, Outcome.Failed)
}

// The granted name is the rendered one, for every family with names.
@(test)
a_rendered_name_is_the_name_checked :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	allow := []statestep.Allowance{{.Kv, "team"}, {.Cache, "team"}, {.Memory, "notes"}}
	input := `{"s":"team","m":"notes"}`
	other := `{"s":"else","m":"else"}`
	Case :: struct {op: statestep.Op, config, id: string}
	for c in ([]Case{
		{.Page_State, `{"action":"load","pageId":"p","scope":"{{s}}"}`, "noko/page-state"},
		{.Cache_Get, `{"cacheId":"c","key":"k","scope":"{{s}}"}`, "noko/cache-get"},
		{.Memory_Load, `{"memoryId":"{{m}}"}`, "noko/memory-load"},
	}) {
		testing.expectf(t, step(dir, c.op, c.config, input, allow).o == .Done, "%s granted", c.id)
		testing.expectf(t, step(dir, c.op, c.config, other, allow).text == refused(c.id, "denied"), "%s other", c.id)
	}
	// A blank cache scope is the plan id and needs no allowance.
	testing.expect_value(t, step(dir, .Cache_Get, `{"cacheId":"c","key":"k","scope":" "}`).o, Outcome.Done)
}

// A catalog route that records what each nested read was asked for, apart from
// the product table. It admits exactly what it is asked.
@(private = "file")
Catalog :: struct {
	reads:                                   int,
	authority:                               [16]u8,
	sequence:                                i64,
	workflow, criteria, instruction:         [32]u8,
	workflow_n, criteria_n, instruction_n:   int,
}

@(private = "file")
catalog_with :: proc(ctx: rawptr, authority: [16]u8, workflow: string, sequence: i64, criteria, instruction: string,
	data: rawptr, body: proc(data: rawptr, link: ^routine.Link)) {
	// lifetime: ctx is the Catalog of the calling test, on this thread.
	c := (^Catalog)(ctx)
	c.reads += 1
	c.authority, c.sequence = authority, sequence
	c.workflow_n = copy(c.workflow[:], workflow)
	c.criteria_n = copy(c.criteria[:], criteria)
	c.instruction_n = copy(c.instruction[:], instruction)
	link := routine.Link{authority = authority, sequence = sequence, revision = {0 = 1}, instance = {0 = 2}}
	body(data, &link)
}

// The created routine supplies one token and texts. Its reactivation is given
// others and must ask for the stored ones.
@(test)
only_create_and_reactivation_read_the_catalog :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	catalog: Catalog
	route := Route_Link{ctx = &catalog, with = catalog_with}
	attempt := 0
	run :: proc(dir: string, op: statestep.Op, config: string, route: Route_Link, attempt: ^int, input := "") -> Run {
		attempt^ += 1
		return step(dir, op, config, input, link = route, attempt = attempt^)
	}
	CREATE :: `{"name":"r","workflowName":"flow","task":"do","every":"30m","catalogToken":"07000000000000000000000000000000/flow/3","completionCriteria":"stored","instruction":"kept"}`
	stored: [16]u8
	stored[0] = 7

	// Without a route nothing is read and nothing is admitted.
	denied := run(dir, .Routine_Create, CREATE, {}, &attempt)
	testing.expect_value(t, denied.text, refused("noko/routine-create", "unapproved"))
	testing.expect_value(t, catalog.reads, 0)

	created := run(dir, .Routine_Create, CREATE, route, &attempt)
	if !testing.expectf(t, created.o == .Done, "create: %s", created.text) {return}
	testing.expect_value(t, catalog.reads, 1)
	testing.expect(t, catalog.authority == stored && catalog.sequence == 3)
	testing.expect(t, string(catalog.workflow[:catalog.workflow_n]) == "flow" &&
		string(catalog.criteria[:catalog.criteria_n]) == "stored" && string(catalog.instruction[:catalog.instruction_n]) == "kept")
	at := strings.index(created.text, `"routineId":"`)
	if !testing.expect(t, at >= 0) {return}
	id := created.text[at + len(`"routineId":"`):][:routine.ID_BYTES]
	named :: proc(id: string, rest: string) -> string {
		return strings.concatenate({`{"routineId":"`, id, `"`, rest, `}`}, context.temp_allocator)
	}

	// Every other routine operation, a disabling update and a missing row.
	OTHER :: `{"catalogToken":"09000000000000000000000000000000/else/9","workflowName":"else","completionCriteria":"supplied","instruction":"other"}`
	Row :: struct {op: statestep.Op, config: string}
	for row in ([]Row{
		{.Routine_Get, named(id, "")},
		{.Routine_List, `{}`},
		{.Routine_Update_Status, named(id, `,"status":"disabled"`)},
		{.Routine_Update_Status, named("0123456789abcdef0123456789abcdef", `,"status":"active"`)},
	}) {
		catalog.reads = 0
		run(dir, row.op, row.config, route, &attempt)
		testing.expectf(t, catalog.reads == 0, "%v: %d reads", row, catalog.reads)
	}

	// Reactivation asks for the saved link and texts, whatever it is given.
	catalog = {}
	enabled := run(dir, .Routine_Update_Status, named(id, `,"status":"active"`), route, &attempt, OTHER)
	testing.expectf(t, enabled.o == .Done, "reactivation: %s", enabled.text)
	testing.expect_value(t, catalog.reads, 1)
	testing.expect(t, catalog.authority == stored && catalog.sequence == 3)
	testing.expect(t, string(catalog.workflow[:catalog.workflow_n]) == "flow" &&
		string(catalog.criteria[:catalog.criteria_n]) == "stored" && string(catalog.instruction[:catalog.instruction_n]) == "kept")

	for row in ([]Row{{.Routine_Complete, named(id, "")}, {.Routine_Delete, named(id, "")}}) {
		catalog.reads = 0
		run(dir, row.op, row.config, route, &attempt)
		testing.expectf(t, catalog.reads == 0, "%v: %d reads", row, catalog.reads)
	}
}

@(test)
transaction_replays_the_same_delivery_and_refuses_changed_arguments :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	allow := []statestep.Allowance{{.Intent, "outbox:write"}}
	stage := `{"action":"stage","storage":{"storeId":"outbox","scope":"write"},"key":"k","serializedJSON":"{{raw}}","selectedReference":null}`
	first := step(dir, .Write_Intent_Store, stage, `{"raw":"null"}`, allow)
	if !testing.expectf(t, first.o == .Done, "%s", first.text) {return}
	clear := `{"action":"clear","storage":{"storeId":"outbox","scope":"write"},"released":true}`
	cleared := step(dir, .Write_Intent_Store, clear, allow = allow, attempt = 1)
	testing.expect_value(t, cleared.text, `{"cleared":true}`)
	second := step(dir, .Write_Intent_Store, stage, `{"raw":" [] "}`, allow, attempt = 2)
	testing.expect_value(t, second.o, Outcome.Done)
	testing.expect(t, second.text != first.text)
	testing.expect_value(t, step(dir, .Write_Intent_Store, clear, allow = allow, attempt = 1).text, cleared.text)
	testing.expect_value(t, step(dir, .Write_Intent_Store, stage, `{"raw":"null"}`, allow).text, first.text)
	testing.expect_value(t, step(dir, .Write_Intent_Store, stage, `{"raw":" null "}`, allow).text,
	                     refused("noko/write-intent-store", "conflict"))
	load := `{"action":"load","storage":{"storeId":"outbox","scope":"write"},"reference":"{{reference}}"}`
	testing.expect_value(t, step(dir, .Write_Intent_Store, load, second.text, allow).text,
	                     `{"found":true,"serializedJSON":" [] "}`)
}

@(test)
snapshot_expiry_boundary_and_reuse :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	allow := []statestep.Allowance{{.Snapshot, "notes"}}
	value := strings.repeat("L", 1024, context.temp_allocator)
	input := strings.concatenate({`{"value":"`, value, `"}`}, context.temp_allocator)
	commit := `{"action":"commit","storage":{"memoryId":"notes"},"value":"{{value}}","expectedHead":null}`
	advance := `{"action":"commit","storage":{"memoryId":"notes"},"value":1,"expectedHead":"{{payload.head}}"}`
	retain := `{"action":"retain","storage":{"memoryId":"notes"},"label":"pin","expectedHead":"{{payload.head}}","expiresInSeconds":60}`
	load := `{"action":"load-retained","storage":{"memoryId":"notes"},"label":"pin"}`
	base := step(dir, .Snapshot_Store, commit, input, allow)
	if !testing.expectf(t, base.o == .Done, "%s", base.text) {return}
	now: i64 = 1_000_000
	pin := step(dir, .Snapshot_Store, retain, base.text, allow, attempt = 1, now = &now)
	testing.expect_value(t, pin.o, Outcome.Done)
	next := step(dir, .Snapshot_Store, advance, base.text, allow, attempt = 2)
	testing.expect_value(t, next.o, Outcome.Done)
	now += 59_999
	testing.expect(t, strings.contains(step(dir, .Snapshot_Store, load, allow = allow, now = &now).text, value))
	now += 1
	testing.expect(t, strings.contains(step(dir, .Snapshot_Store, load, allow = allow, now = &now).text, `"found":false`))
	reuse := `{"action":"retain","storage":{"memoryId":"notes"},"label":"pin","expectedHead":"{{payload.head}}","maxPayloadBytes":8}`
	testing.expect_value(t, step(dir, .Snapshot_Store, reuse, next.text, allow, attempt = 3, now = &now).o, Outcome.Done)
	testing.expect(t, strings.contains(step(dir, .Snapshot_Store, load, allow = allow, now = &now).text, `"value":1`))
}

@(test)
transaction_result_limits_and_allocation_failures :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	allow := []statestep.Allowance{{.Queue, "q"}, {.Intent, "outbox:write"}}
	enqueue := `{"action":"enqueue","storage":{"memoryId":"q"},"requestId":"enqueue","value":"{{data}}"}`
	consume := `{"action":"consume","storage":{"memoryId":"q"},"requestId":"{{claim}}"}`
	data := strings.repeat("q", 512, context.temp_allocator)
	input := strings.concatenate({`{"data":"`, data, `"}`}, context.temp_allocator)
	before := next_descriptor()
	finished := false
	for allowed in 0 ..< 2000 {
		f := Failing{backing = context.allocator, left = allowed}
		got := step(dir, .Durable_Queue, enqueue, input, allow, a = mem.Allocator{failing_proc, &f})
		if intrinsics.atomic_load(&f.refused) == 0 {
			testing.expect(t, got.o == .Done && strings.contains(got.text, "enqueued"))
			finished = true
			break
		}
		testing.expect(t, got.o == .No_Memory || got.o == .Lost || got.o == .Done ||
		               (got.o == .Failed && strings.contains(got.text, "storage")))
	}
	testing.expect(t, finished)
	too_small := step(dir, .Durable_Queue, consume, `{"claim":"small"}`, allow, limit = 192, attempt = 1)
	testing.expect_value(t, too_small.text, refused("noko/durable-queue", "limit"))
	full := step(dir, .Durable_Queue, consume, `{"claim":"fit"}`, allow, attempt = 2)
	testing.expect(t, full.o == .Done && strings.contains(full.text, data))
	stage := `{"action":"stage","storage":{"storeId":"outbox","scope":"write"},"key":"{{key}}","serializedJSON":"null","selectedReference":null}`
	key_input := strings.concatenate({`{"key":"`, data, `"}`}, context.temp_allocator)
	testing.expect_value(t, step(dir, .Write_Intent_Store, stage, key_input, allow, limit = 192).text,
	                     refused("noko/write-intent-store", "limit"))
	testing.expect_value(t, step(dir, .Write_Intent_Store, stage, key_input, allow).o, Outcome.Done)
	testing.expect_value(t, next_descriptor(), before)
}

@(test)
transaction_queue_value_uses_exact_byte_bound :: proc(t: ^testing.T) {
	dir, ok := state_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	allow := []statestep.Allowance{{.Queue, "q"}}
	enqueue := `{"action":"enqueue","storage":{"memoryId":"q"},"requestId":"{{id}}","value":"{{data}}"}`
	text := strings.repeat("q", 256*1024 - 2, context.temp_allocator)
	input := strings.concatenate({`{"id":"same","data":"`, text, `"}`}, context.temp_allocator)
	accepted := step(dir, .Durable_Queue, enqueue, input, allow)
	testing.expectf(t, accepted.o == .Done && strings.contains(accepted.text, "enqueued"), "%s", accepted.text)
	over := strings.concatenate({`{"id":"larger","data":"`, text, `q"}`}, context.temp_allocator)
	testing.expect_value(t, step(dir, .Durable_Queue, enqueue, over, allow, attempt = 1).text, refused("noko/durable-queue", "limit"))
}
