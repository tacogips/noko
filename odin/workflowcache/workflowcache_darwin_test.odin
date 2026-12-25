#+build darwin
#+test
package workflowcache

import cache "../cache"
import policy "../cachepolicy"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
USER_TEMP_DIR :: 65537

// A private store root below the canonical user temporary directory.
@(private = "file")
store_dir :: proc(t: ^testing.T) -> (string, bool) {
	base, resolved: [1024]u8
	length := posix.confstr(posix.CS(USER_TEMP_DIR), raw_data(base[:]), len(base))
	if !testing.expect(t, length > 1 && length <= len(base)) {return "", false}
	real := posix.realpath(cstring(raw_data(base[:])), raw_data(resolved[:]))
	if !testing.expect(t, real != nil) {return "", false}
	template := strings.concatenate({string(real), "/workflow-cache.XXXXXXXX\x00"}, context.temp_allocator)
	made := posix.mkdtemp(raw_data(transmute([]u8)template))
	testing.expect(t, made != nil)
	return string(made), made != nil
}

// The caller's allocator. Once armed it refuses.
@(private = "file")
Caller :: struct {armed: bool}

@(private = "file")
caller_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	c := (^Caller)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if c.armed {return nil, .Out_Of_Memory}
	}
	next := context.temp_allocator
	return next.procedure(next.data, mode, size, alignment, old_memory, old_size, loc)
}

// Sits between a latch and its backing storage and refuses only what the
// procedure `target` of the file `file` asks for itself.
@(private = "file")
Filter :: struct {
	file, target: string,
	hits:         int,
}

@(private = "file")
filter_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := (^Filter)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if loc.procedure == f.target && strings.has_suffix(loc.file_path, f.file) {
			f.hits += 1
			return nil, .Out_Of_Memory
		}
	}
	next := context.temp_allocator
	return next.procedure(next.data, mode, size, alignment, old_memory, old_size, loc)
}

// The known caller of the filter's positive control.
@(private = "file")
control_allocation :: proc(a: mem.Allocator) -> mem.Allocator_Error {
	_, err := make([]u8, 8, a)
	return err
}

@(private = "file")
refuse_all :: proc(
	_: rawptr, mode: mem.Allocator_Mode, _, _: int, _: rawptr, _: int, _ := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Free, .Free_All: return nil, nil
	}
	return nil, .Out_Of_Memory
}

// Runs memory out at one stage of a call.
@(private = "file")
Fault :: struct {
	at:     Stage,
	on:     bool,
	hit:    bool,
	caller: ^Caller, // lifetime: the test's local; armed at .Cloning
}

@(private = "file")
fault_probe :: proc(data: rawptr, stage: Stage, latch: ^policy.Latch) {
	f := (^Fault)(data)
	if !f.on || stage != f.at {return}
	f.hit = true
	switch stage {
	case .Encoding: latch.backing = mem.Allocator{refuse_all, nil}
	case .Cloning:  f.caller.armed = true
	}
}

@(private = "file")
call :: proc(dir, builtin, input: string, caller: ^Caller, fault: ^Fault = nil) -> (string, bool, cache.Error) {
	host := Host{store = {root = dir}, workflow_id = "flow", maintenance_ids = {"c"}}
	// One second after the fetchedAt of the fixtures, so the entry is fresh.
	host.now_ms = proc(_: rawptr) -> i64 {return 1_767_225_601_000}
	if fault != nil {host.probe, host.probe_data = fault_probe, fault}
	return execute(host, {builtin = builtin, workflow_id = "flow", input = input}, mem.Allocator{caller_proc, caller})
}

@(private = "file")
PUT :: `{"cacheId":"c","key":"k","fetchedAt":"2026-01-01T00:00:00Z","payload":{"a":1}}`
@(private = "file")
GET :: `{"cacheId":"c","key":"k"}`
@(private = "file")
EXCHANGE :: `{"cacheId":"c","key":"k","fetchedAt":"2026-01-01T00:00:00Z","payload":{"a":1},"expectedRevision":null}`

@(test)
single_key_calls_answer_and_stop_without_memory :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, ok := store_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	caller: Caller
	put, _, put_err := call(dir, "noko/cache-put", PUT, &caller)
	testing.expectf(t, put_err == .None && strings.contains(put, `"status":"stored"`), "%v %s", put_err, put)
	got, _, get_err := call(dir, "noko/cache-get", GET, &caller)
	testing.expectf(t, get_err == .None && strings.contains(got, `"status":"hit"`), "%v %s", get_err, got)
	testing.expect(t, strings.contains(got, `"payload":{"a":1}`))
	// The delete names exactly the stored revision.
	mark := `"revision":"`
	start := strings.index(got, mark)
	if !testing.expect(t, start >= 0) {return}
	revision := got[start + len(mark):]
	revision = revision[:strings.index_byte(revision, '"')]
	request := strings.concatenate({`{"cacheId":"c","key":"k","expectedRevision":"`, revision, `"}`},
		context.temp_allocator)
	_, _, delete_err := call(dir, "noko/cache-delete", request, &caller)
	testing.expect_value(t, delete_err, cache.Error.None)
	got, _, _ = call(dir, "noko/cache-get", GET, &caller)
	testing.expectf(t, strings.contains(got, `"status":"miss"`), "%s", got)
}

// One key is put, read and deleted without an allocation of mutate's own, and a
// call that ran out of memory earlier stores and removes nothing.
@(test)
single_keys_allocate_nothing_and_a_failed_latch_stores_nothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, ok := store_dir(t)
	if !ok {return}
	defer os.remove_all(dir)
	filter := Filter{file = "workflowcache_darwin_test.odin", target = "control_allocation"}
	latch := policy.Latch{backing = mem.Allocator{filter_proc, &filter}}
	context.allocator = policy.latch_allocator(&latch)

	// Positive control: the filter refuses its target and the latch sees it.
	testing.expect_value(t, control_allocation(context.allocator), mem.Allocator_Error.Out_Of_Memory)
	testing.expect(t, filter.hits == 1 && latch.failed)
	latch.failed = false
	filter = {file = "workflowcache/workflowcache.odin", target = "mutate"}

	parse :: proc(t: ^testing.T, source: string) -> (Call, bool) {
		input, ok1 := policy.parse(source)
		config, ok2 := policy.parse("{}")
		return {input, config}, testing.expect(t, ok1 && ok2)
	}
	NOW :: i64(1_767_225_601_000)
	host := Host{store = {root = dir}, workflow_id = "flow"}
	put_call, ok3 := parse(t, PUT)
	get_call, ok4 := parse(t, GET)
	if !ok3 || !ok4 {return}

	out, err := mutate(host, put_call, "noko/cache-put", "c", "flow", NOW, &latch)
	testing.expectf(t, err == .None && strings.contains(out, `"status":"stored"`), "%v %s", err, out)
	got, get_err := mutate(host, get_call, "noko/cache-get", "c", "flow", NOW, &latch)
	testing.expectf(t, get_err == .None && strings.contains(got, `"status":"hit"`), "%v %s", get_err, got)
	testing.expect(t, strings.contains(got, `"payload":{"a":1}`))
	mark := `"revision":"`
	start := strings.index(got, mark)
	if !testing.expect(t, start >= 0) {return}
	revision := got[start + len(mark):]
	end := strings.index_byte(revision, '"')
	if !testing.expect(t, end > 0) {return}
	revision = revision[:end]
	delete_call, ok5 := parse(t, strings.concatenate({`{"cacheId":"c","key":"k","expectedRevision":"`, revision, `"}`},
		context.temp_allocator))
	if !ok5 {return}

	// A failed latch with healthy storage: the matching delete removes nothing.
	latch.failed = true
	out, err = mutate(host, delete_call, "noko/cache-delete", "c", "flow", NOW, &latch)
	testing.expectf(t, err == .Io && out == "", "%v %s", err, out)
	latch.failed = false
	got, _ = mutate(host, get_call, "noko/cache-get", "c", "flow", NOW, &latch)
	testing.expectf(t, strings.contains(got, revision), "%s", got)

	out, err = mutate(host, delete_call, "noko/cache-delete", "c", "flow", NOW, &latch)
	testing.expectf(t, err == .None, "%v %s", err, out)
	got, _ = mutate(host, get_call, "noko/cache-get", "c", "flow", NOW, &latch)
	testing.expectf(t, strings.contains(got, `"status":"miss"`), "%s", got)
	testing.expect_value(t, filter.hits, 0)
	testing.expect(t, !latch.failed)

	// Nor does a put into a fresh store after the latch failed.
	fresh, made := store_dir(t)
	if !made {return}
	defer os.remove_all(fresh)
	empty := Host{store = {root = fresh}, workflow_id = "flow"}
	filter = {file = "workflowcache_darwin_test.odin", target = "control_allocation"}
	testing.expect_value(t, control_allocation(context.allocator), mem.Allocator_Error.Out_Of_Memory)
	testing.expect(t, latch.failed)
	out, err = mutate(empty, put_call, "noko/cache-put", "c", "flow", NOW, &latch)
	testing.expectf(t, err == .Io && out == "", "%v %s", err, out)
	latch.failed = false
	got, get_err = mutate(empty, get_call, "noko/cache-get", "c", "flow", NOW, &latch)
	testing.expectf(t, get_err == .None && strings.contains(got, `"status":"miss"`), "%v %s", get_err, got)
}

@(test)
a_response_without_memory_is_never_a_success :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	Row :: struct {builtin, input: string}
	rows := [3]Row{
		{"noko/cache-put", PUT},
		{"noko/cache-maintain", `{"cacheIds":["c"]}`},
		{"noko/cache-exchange", EXCHANGE},
	}
	for row in rows {
		for stage in Stage {
			dir, ok := store_dir(t)
			if !ok {return}
			defer os.remove_all(dir)
			caller: Caller
			if row.builtin == "noko/cache-maintain" {
				_, _, seeded := call(dir, "noko/cache-put", PUT, &caller)
				testing.expect_value(t, seeded, cache.Error.None)
			}
			fault := Fault{at = stage, on = true, caller = &caller}
			out, handled, err := call(dir, row.builtin, row.input, &caller, &fault)
			testing.expectf(t, fault.hit, "%s %v was not reached", row.builtin, stage)
			testing.expectf(t, handled && err == .Io && out == "", "%s %v: %v %s", row.builtin, stage, err, out)
			caller = {}
			if row.builtin == "noko/cache-maintain" {continue}
			got, _, _ := call(dir, "noko/cache-get", GET, &caller)
			testing.expect(t, strings.contains(got, `"status":"hit"`), "the write committed")
			if row.builtin != "noko/cache-exchange" {continue}
			// Exactly one revision: the same expectation now conflicts.
			_, _, again := call(dir, "noko/cache-exchange", EXCHANGE, &caller)
			testing.expect_value(t, again, cache.Error.Revision_Conflict)
		}
	}
}
