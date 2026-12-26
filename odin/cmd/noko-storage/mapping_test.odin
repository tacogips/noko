#+test
#+build darwin
package main

import "base:runtime"
import "core:c"
import "core:os"
import "core:sync"
import "core:testing"
import objectfs "../../../vendor/soko/odin/objectfs"
import storage "../../storage"

@(test)
worker_map_error_covers_every_objectfs_error :: proc(t: ^testing.T) {
	want := [objectfs.Error]storage.Status {
		.None                  = .Ok,
		.Invalid_Input         = .Invalid_Input,
		.Not_Found             = .Not_Found,
		.Read_Only             = .Storage,
		.Access_Denied         = .Storage,
		.Range_Not_Satisfiable = .Storage,
		.Alias_Conflict        = .Storage,
		.Io                    = .Storage,
		.Out_Of_Memory         = .Storage,
		.Cleanup_Failed        = .Cleanup_Failed,
		.Aborted               = .Limit,
		.Not_Directory         = .Storage,
	}
	for e in objectfs.Error {
		testing.expect_value(t, map_error(e), want[e])
		// A failure never turns into success.
		testing.expect(t, (e == .None) == (map_error(e) == .Ok))
	}
}

@(test)
worker_map_error_never_leaks_provider_detail_as_distinct_status :: proc(t: ^testing.T) {
	// Only the stable public categories may come out.
	for e in objectfs.Error {
		switch map_error(e) {
		case .Ok, .Invalid_Input, .Not_Found, .Limit, .Storage, .Cleanup_Failed:
		case .Denied, .Cancelled, .Timeout, .Unavailable, .Protocol, .Unknown_Mutation:
			testing.expectf(t, false, "unexpected public status for %v", e)
		}
	}
}

@(test)
worker_tree_status_maps_scan_errors :: proc(t: ^testing.T) {
	testing.expect_value(t, tree_status(.None), storage.Status.Ok)
	testing.expect_value(t, tree_status(.Limit), storage.Status.Limit)
	testing.expect_value(t, tree_status(.Unsafe), storage.Status.Storage)
	testing.expect_value(t, tree_status(.Io), storage.Status.Storage)
	for e in Tree_Error {
		testing.expect(t, (e == .None) == (tree_status(e) == .Ok))
	}
}

@(test)
worker_io_status_maps_transfer_outcomes :: proc(t: ^testing.T) {
	testing.expect_value(t, io_status(.Ok), storage.Status.Ok)
	testing.expect_value(t, io_status(.Eof), storage.Status.Protocol)
	testing.expect_value(t, io_status(.Timeout), storage.Status.Timeout)
	testing.expect_value(t, io_status(.Failed), storage.Status.Unavailable)
}

@(test)
worker_only_put_and_delete_mutate :: proc(t: ^testing.T) {
	lost_success_frames(t)
	testing.expect(t, mutates(.Put))
	testing.expect(t, mutates(.Delete))
	testing.expect(t, !mutates(.Get))
	testing.expect(t, !mutates(.Head))
	testing.expect(t, !mutates(.List))
}

@(test)
worker_reply_is_bound_to_the_request :: proc(t: ^testing.T) {
	c: Ctx
	c.frame = storage.Request_Frame {
		attempt = 42,
		req = storage.Request{verb = .Head, name = "a/x", generation = 7},
	}
	// Fields a lower layer set are replaced by the request identity.
	rep := storage.Reply {
		attempt    = 1,
		generation = 2,
		verb       = .Put,
		target     = "other/key",
		status     = .Ok,
		size       = 5,
		etag       = "tag",
	}
	r := bound(&c, rep)
	testing.expect_value(t, r.attempt, u64(42))
	testing.expect_value(t, r.generation, u64(7))
	testing.expect_value(t, r.verb, storage.Verb.Head)
	testing.expect_value(t, r.target, "a/x")
	testing.expect_value(t, r.size, u64(5))
	testing.expect_value(t, r.etag, "tag")
	testing.expect_value(t, r.status, storage.Status.Ok)

	frame := storage.encode_reply(r)
	testing.expect(t, frame != nil)
	defer delete(frame)
	good := storage.Expect {
		attempt    = 42,
		generation = 7,
		verb       = .Head,
		target     = "a/x",
	}
	got, err := storage.decode_reply(frame, good)
	testing.expect_value(t, err, storage.Wire_Error.None)
	testing.expect_value(t, got.size, u64(5))
	testing.expect_value(t, got.etag, "tag")

	// Each binding field is checked independently by the reader.
	for i in 0 ..< 4 {
		bad := good
		switch i {
		case 0:
			bad.attempt = 43
		case 1:
			bad.generation = 8
		case 2:
			bad.verb = .Get
		case 3:
			bad.target = "a/y"
		}
		_, e := storage.decode_reply(frame, bad)
		testing.expect_value(t, e, storage.Wire_Error.Mismatch)
	}
}

@(test)
worker_error_reply_carries_cause_only_for_cleanup_and_unknown :: proc(t: ^testing.T) {
	c: Ctx
	c.frame = storage.Request_Frame {
		attempt = 3,
		req = storage.Request{verb = .Put, name = "a/x", generation = 1},
	}
	want := storage.Expect {
		attempt    = 3,
		generation = 1,
		verb       = .Put,
		target     = "a/x",
	}
	// What `fail` encodes for each status: the cause survives only where it is allowed.
	for status in storage.Status {
		if status == .Ok {
			continue
		}
		cause := storage.Status.Ok
		if status == .Cleanup_Failed || status == .Unknown_Mutation {
			cause = .Storage
		}
		frame := storage.encode_reply(bound(&c, storage.Reply{status = status, cause = cause}))
		testing.expect(t, frame != nil)
		got, err := storage.decode_reply(frame, want)
		testing.expect_value(t, err, storage.Wire_Error.None)
		testing.expect_value(t, got.status, status)
		testing.expect_value(t, got.cause, cause)
		testing.expect_value(t, len(got.data), 0)
		testing.expect_value(t, len(got.etag), 0)
		delete(frame)
	}
}

@(test)
worker_deadlines_expire_by_budget :: proc(t: ^testing.T) {
	testing.expect(t, deadline_expired(spent_deadline()))
	testing.expect(t, deadline_expired(deadline_after(-1)))
	testing.expect(t, !deadline_expired(live_deadline()))
}

// Refuses every request while one of the first `refuse` reply frames is being built. A
// frame starts with the 256 byte reservation that the encoder makes before it writes.
Refusing_Frames :: struct {
	backing: runtime.Allocator,
	refuse:  int,
	frames:  int,
}

refusing_frames_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	s := cast(^Refusing_Frames)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size == 256 {
			s.frames += 1
		}
		if s.frames > 0 && s.frames <= s.refuse {
			return nil, .Out_Of_Memory
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

LOST_BUCKET :: "fixture-bucket"

Effect_Run :: struct {
	code:   int,
	out:    [512]u8,
	out_n:  int,
	slug:   [128]u8,
	slug_n: int,
	frames: int,
	starts: int,
}

// The grant of this case. Every request below carries the same owner and bucket.
LOST_PREFIX :: "p/"
LOST_OWNER :: 7

lost_grant :: proc(verbs: storage.Verbs, generation: u64) -> storage.Grant {
	return {
		bucket     = LOST_BUCKET,
		prefix     = LOST_PREFIX,
		verbs      = verbs,
		max_bytes  = 64,
		owner      = LOST_OWNER,
		generation = generation,
		live       = true,
	}
}

lost_request :: proc(verb: storage.Verb, name: string, generation: u64, length := 0) -> storage.Request {
	return {
		bucket     = LOST_BUCKET,
		name       = name,
		verb       = verb,
		length     = length,
		owner      = LOST_OWNER,
		generation = generation,
	}
}

// Reads what is left in a closed pipe. The writers are done, so end of stream ends it.
drain :: proc(fd: c.int, into: []u8) -> int {
	n := 0
	for n < len(into) {
		rest := into[n:]
		got := objectfs.sys_read(fd, raw_data(rest), uint(len(rest)))
		if got <= 0 {
			break
		}
		n += int(got)
	}
	return n
}

// One attempt over the directory at `path` as `worker_run` enters it after the start
// frame: the start decision, then the effect. The first `refuse` reply frames are
// refused. `mutations` counts the store mutations started, across every attempt that
// shares it. The caller holds the descriptor lock. The directory is opened only after
// the grant pipe holds its fixed descriptor, so the open cannot take that number.
run_one_effect :: proc(
	t: ^testing.T,
	path: string,
	grant: storage.Grant,
	attempt_id: u64,
	req: storage.Request,
	payload: []u8,
	refuse: int,
	mutations: ^int,
) -> (r: Effect_Run, ran: bool) {
	grant_wr, gok := open_grant_pipe()
	if !testing.expect(t, gok, "descriptor 4 is busy") {
		return {}, false
	}
	defer close_grant_pipe(&grant_wr)
	dir, derr := objectfs.trusted_dir_open(path)
	if !testing.expect_value(t, derr, objectfs.Error.None) {
		return {}, false
	}
	defer objectfs.trusted_dir_close(&dir)
	out_rd, out_wr, ook := test_pipe()
	if !testing.expect(t, ook) {
		return {}, false
	}
	defer shut(&out_rd)
	defer shut(&out_wr)
	err_rd, err_wr, eok := test_pipe()
	if !testing.expect(t, eok) {
		return {}, false
	}
	defer shut(&err_rd)
	defer shut(&err_wr)
	st: objectfs.Stat
	if !testing.expect(t, objectfs.sys_fstat(dir.fd, &st) == 0) {
		return {}, false
	}
	refusing := Refusing_Frames {
		backing = context.allocator,
		refuse  = refuse,
	}
	ctx := Ctx {
		dl_grant = live_deadline(),
		out_fd   = out_wr,
		err_fd   = err_wr,
		frames   = {refusing_frames_proc, &refusing},
		have_req = true,
		mutations = mutations,
	}
	ctx.dir = dir // borrowed for this synchronous effect; closed here
	ctx.gf.dir_dev = dev_of(st)
	ctx.grant = grant
	ctx.frame = storage.Request_Frame{attempt = attempt_id, req = req, payload = payload}
	attempt: storage.Attempt
	r.code = start_effect(&ctx, &attempt)
	r.starts = attempt.starts
	r.frames = refusing.frames
	shut(&out_wr)
	shut(&err_wr)
	r.out_n = drain(out_rd, r.out[:])
	r.slug_n = drain(err_rd, r.slug[:])
	return r, true
}

// The reply must be bound to this attempt and request and carry this status and cause.
expect_failure_frame :: proc(t: ^testing.T, r: ^Effect_Run, attempt_id: u64, req: storage.Request, status, cause: storage.Status) {
	got, err := storage.decode_reply(r.out[:r.out_n], expect_of(attempt_id, req))
	testing.expect_value(t, err, storage.Wire_Error.None)
	testing.expect_value(t, got.status, status)
	testing.expect_value(t, got.cause, cause)
}

expect_of :: proc(attempt_id: u64, req: storage.Request) -> storage.Expect {
	return {attempt = attempt_id, generation = req.generation, verb = req.verb, target = req.name}
}

// The keys of the bucket as a later, separate open sees them.
expect_stored_keys :: proc(t: ^testing.T, path: string, keys: []string) {
	dir, derr := objectfs.trusted_dir_open(path)
	if !testing.expect_value(t, derr, objectfs.Error.None) {
		return
	}
	defer objectfs.trusted_dir_close(&dir)
	store, err := objectfs.store_open(dir, STORE_CHILD, LOST_BUCKET, true)
	if !testing.expect_value(t, err, objectfs.Error.None) {
		return
	}
	defer objectfs.store_close(store)
	sc, serr := objectfs.store_scope(store, LOST_BUCKET)
	if !testing.expect_value(t, serr, objectfs.Error.None) {
		return
	}
	page, lerr := objectfs.object_list(sc, objectfs.List_Request{max_keys = 16})
	if !testing.expect_value(t, lerr, objectfs.Error.None) {
		return
	}
	defer objectfs.list_page_destroy(&page, context.allocator)
	if testing.expect_value(t, len(page.entries), len(keys)) {
		for key, i in keys {
			testing.expect_value(t, page.entries[i].key, key)
		}
	}
}

// The private directory, opened again, read under a new read-only grant. The old
// generation is refused before it starts; the new one is admitted. `body` is the
// content expected under the name, nil when it must be absent.
read_back :: proc(t: ^testing.T, path: string, verb: storage.Verb, name: string, body: []u8, attempt_id: u64) -> bool {
	READ_GENERATION :: 4
	grant := lost_grant({.Get, .Head}, READ_GENERATION)
	mutations := 0

	stale := lost_request(verb, name, READ_GENERATION - 1)
	r, ran := run_one_effect(t, path, grant, attempt_id, stale, nil, 0, &mutations)
	if !ran {
		return false
	}
	testing.expect_value(t, r.starts, 0)
	testing.expect_value(t, r.code, 1)
	testing.expect_value(t, string(r.slug[:r.slug_n]), "denied\n")
	expect_failure_frame(t, &r, attempt_id, stale, .Denied, .Ok)

	req := lost_request(verb, name, READ_GENERATION)
	r, ran = run_one_effect(t, path, grant, attempt_id + 1, req, nil, 0, &mutations)
	if !ran {
		return false
	}
	testing.expect_value(t, r.starts, 1)
	testing.expect_value(t, mutations, 0)
	if body == nil {
		testing.expect_value(t, string(r.slug[:r.slug_n]), "not-found\n")
		expect_failure_frame(t, &r, attempt_id + 1, req, .Not_Found, .Ok)
		return true
	}
	testing.expect_value(t, r.code, 0)
	got, err := storage.decode_reply(r.out[:r.out_n], expect_of(attempt_id + 1, req))
	testing.expect_value(t, err, storage.Wire_Error.None)
	testing.expect_value(t, got.status, storage.Status.Ok)
	testing.expect_value(t, got.size, u64(len(body)))
	if verb == .Get {
		testing.expect_value(t, string(got.data), string(body))
	}
	return true
}

// One put or delete whose first `refuse` reply frames are refused: one of them leaves a
// failure frame that names the uncertainty, two leave nothing but the slug. Either way
// the store was asked to mutate exactly once.
lost_mutation :: proc(t: ^testing.T, path: string, req: storage.Request, payload: []u8, refuse: int, attempt_id: u64) -> bool {
	grant := lost_grant({.Put, .Delete}, req.generation)
	mutations := 0
	r, ran := run_one_effect(t, path, grant, attempt_id, req, payload, refuse, &mutations)
	if !ran {
		return false
	}
	testing.expect_value(t, r.starts, 1)
	testing.expect_value(t, mutations, 1)
	testing.expect_value(t, r.code, 1)
	testing.expect_value(t, r.frames, 2)
	testing.expect_value(t, string(r.slug[:r.slug_n]), "unknown-mutation\n")
	if refuse == 1 {
		expect_failure_frame(t, &r, attempt_id, req, .Unknown_Mutation, .Protocol)
	} else {
		testing.expect_value(t, r.out_n, 0)
	}
	return true
}

// A success frame that cannot be built after a put or delete is an uncertain mutation,
// whether or not the failure frame can be built either. A read stays a protocol failure.
lost_success_frames :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	path, perr := os.make_directory_temp("", "noko-storage-lost-*", context.allocator)
	if !testing.expect(t, perr == nil) {
		return
	}
	defer delete(path)
	defer os.remove_all(path)

	body := [3]u8{'a', 'b', 'c'}
	one := lost_request(.Put, "p/one", 3, len(body))
	two := lost_request(.Put, "p/two", 3, len(body))

	if !lost_mutation(t, path, one, body[:], 1, 10) {return}
	if !read_back(t, path, .Get, "p/one", body[:], 20) {return}
	if !lost_mutation(t, path, two, body[:], 2, 11) {return}
	if !read_back(t, path, .Head, "p/two", body[:], 30) {return}
	expect_stored_keys(t, path, {"p/one", "p/two"})

	read_grant := lost_grant({.Head}, 3)
	mutations := 0
	head := lost_request(.Head, "p/one", 3)
	r, ran := run_one_effect(t, path, read_grant, 40, head, nil, 1, &mutations)
	if !ran {
		return
	}
	testing.expect_value(t, r.code, 1)
	testing.expect_value(t, string(r.slug[:r.slug_n]), "protocol\n")
	expect_failure_frame(t, &r, 40, head, .Protocol, .Ok)

	// An ordinary refusal keeps its own status.
	missing := lost_request(.Head, "p/gone", 3)
	r, ran = run_one_effect(t, path, read_grant, 41, missing, nil, 0, &mutations)
	if !ran {
		return
	}
	testing.expect_value(t, string(r.slug[:r.slug_n]), "not-found\n")
	expect_failure_frame(t, &r, 41, missing, .Not_Found, .Ok)
	testing.expect_value(t, mutations, 0)

	del_one := lost_request(.Delete, "p/one", 3)
	if !lost_mutation(t, path, del_one, nil, 1, 12) {return}
	if !read_back(t, path, .Head, "p/one", nil, 50) {return}
	expect_stored_keys(t, path, {"p/two"})

	del_two := lost_request(.Delete, "p/two", 3)
	if !lost_mutation(t, path, del_two, nil, 2, 13) {return}
	if !read_back(t, path, .Get, "p/two", nil, 60) {return}
	expect_stored_keys(t, path, {})

	// The healthy control delivers its frame.
	grant := lost_grant({.Put}, 3)
	r, ran = run_one_effect(t, path, grant, 14, one, body[:], 0, &mutations)
	if !ran {
		return
	}
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.slug_n, 0)
	testing.expect_value(t, mutations, 1)
	got, err := storage.decode_reply(r.out[:r.out_n], expect_of(14, one))
	testing.expect_value(t, err, storage.Wire_Error.None)
	testing.expect_value(t, got.status, storage.Status.Ok)
	expect_stored_keys(t, path, {"p/one"})
	refused_list_rows(t, path)
}

// Refuses every make of effect_list, which is the page's row list and nothing else.
Refusing_Rows :: struct {
	backing: runtime.Allocator,
	refused: int,
}

refusing_rows_proc :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	s := cast(^Refusing_Rows)data
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && loc.procedure == "effect_list" {
		s.refused += 1
		return nil, .Out_Of_Memory
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// A row list that cannot be held is a bound storage failure, never a short page.
// The caller holds the descriptor lock and `path` stores exactly "p/one".
refused_list_rows :: proc(t: ^testing.T, path: string) {
	grant := lost_grant({.List}, 3)
	mutations := 0
	filled := lost_request(.List, "p/", 3)
	filled.limit = 10
	empty := lost_request(.List, "p/none/", 3)
	empty.limit = 10

	refusing := Refusing_Rows{backing = context.allocator}
	refused, healthy, nothing: Effect_Run
	ran: bool
	{
		context.allocator = {refusing_rows_proc, &refusing}
		refused, ran = run_one_effect(t, path, grant, 70, filled, nil, 0, &mutations)
	}
	if !ran {
		return
	}
	testing.expect_value(t, refused.starts, 1)
	testing.expect_value(t, refusing.refused, 1)
	testing.expect_value(t, refused.code, 1)
	expect_failure_frame(t, &refused, 70, filled, .Storage, .Ok)

	healthy, ran = run_one_effect(t, path, grant, 71, filled, nil, 0, &mutations)
	if !ran {
		return
	}
	got, err := storage.decode_reply(healthy.out[:healthy.out_n], expect_of(71, filled))
	defer delete(got.entries)
	testing.expect_value(t, healthy.starts, 1)
	testing.expect_value(t, healthy.code, 0)
	testing.expect_value(t, err, storage.Wire_Error.None)
	testing.expect_value(t, got.status, storage.Status.Ok)
	if testing.expect_value(t, len(got.entries), 1) {
		testing.expect_value(t, got.entries[0].key, "p/one")
		testing.expect_value(t, got.entries[0].size, 3)
	}

	nothing, ran = run_one_effect(t, path, grant, 72, empty, nil, 0, &mutations)
	if !ran {
		return
	}
	none, none_err := storage.decode_reply(nothing.out[:nothing.out_n], expect_of(72, empty))
	defer delete(none.entries)
	testing.expect_value(t, nothing.starts, 1)
	testing.expect_value(t, nothing.code, 0)
	testing.expect_value(t, none_err, storage.Wire_Error.None)
	testing.expect_value(t, none.status, storage.Status.Ok)
	testing.expect_value(t, len(none.entries), 0)
	testing.expect_value(t, none.next, "")
	testing.expect_value(t, mutations, 0)
}
