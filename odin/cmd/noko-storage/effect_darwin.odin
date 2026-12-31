#+build darwin
package main

// The five local effects. Each one goes through the pinned Soko objectfs adapter and
// nothing else touches the object files. Soko results are encoded into the reply before
// their matching destroy procedure runs. Only a validated whole result is written, so
// a refused or revoked transfer never leaks partial bytes.

import "base:runtime"
import "core:c"
import objectfs "../../../vendor/soko/odin/objectfs"
import storage "../../storage"

// Everything one worker run needs. Text fields borrow the grant and request frames.
Ctx :: struct {
	gf:       storage.Grant_Frame,
	grant:    storage.Grant,
	frame:    storage.Request_Frame,
	have_req: bool,
	dir:      objectfs.Trusted_Dir,
	dl_grant: Deadline,
	// The reply and slug streams. `worker_run` sets them; tests point them at pipes.
	out_fd:   c.int,
	err_fd:   c.int,
	// Allocator of reply frames. A zero value means the context allocator.
	frames:   runtime.Allocator,
	// Tests count the store mutations that were started. nil in the worker.
	// lifetime: the test owns the counter past the effect.
	mutations: ^int,
}

started_mutation :: proc(c: ^Ctx) {
	if c.mutations != nil {c.mutations^ += 1}
}

frame_allocator :: proc(ctx: ^Ctx) -> runtime.Allocator {
	return ctx.frames.procedure != nil ? ctx.frames : context.allocator
}

// Authority stays open while the grant channel is quiet and the deadline has not passed.
// End of stream or any control byte closes it for good.
authority :: proc(c: ^Ctx) -> storage.Status {
	if deadline_expired(c.dl_grant) {
		return .Timeout
	}
	probe: [1]u8
	for {
		n := objectfs.sys_read(GRANT_FD, &probe[0], 1)
		if n < 0 {
			e := objectfs.last_errno()
			if e == objectfs.EINTR {
				continue
			}
			if e == EAGAIN {
				return .Ok
			}
		}
		return .Cancelled
	}
}

map_error :: proc(e: objectfs.Error) -> storage.Status {
	switch e {
	case .None:
		return .Ok
	case .Invalid_Input:
		return .Invalid_Input
	case .Not_Found:
		return .Not_Found
	case .Aborted:
		return .Limit
	case .Cleanup_Failed:
		return .Cleanup_Failed
	case .Read_Only, .Access_Denied, .Range_Not_Satisfiable, .Alias_Conflict, .Io, .Out_Of_Memory, .Not_Directory:
		return .Storage
	}
	return .Storage
}

tree_status :: proc(e: Tree_Error) -> storage.Status {
	switch e {
	case .None:
		return .Ok
	case .Limit:
		return .Limit
	case .Unsafe, .Io:
		return .Storage
	}
	return .Storage
}

// Binds a reply to the attempt, generation, operation and target of the request.
bound :: proc(c: ^Ctx, rep: storage.Reply) -> storage.Reply {
	r := rep
	r.attempt = c.frame.attempt
	r.generation = c.frame.req.generation
	r.verb = c.frame.req.verb
	r.target = c.frame.req.name
	return r
}

// Reports a stable redacted slug on stderr. A reply frame follows once a request exists.
// Nothing here carries a path, payload or provider text.
fail :: proc(c: ^Ctx, status: storage.Status, cause := storage.Status.Ok) -> int {
	dl := deadline_after(FAIL_WRITE)
	slug := storage.status_slug(status)
	_ = write_all(c.err_fd, transmute([]u8)slug, dl)
	newline := [1]u8{'\n'}
	_ = write_all(c.err_fd, newline[:], dl)
	if !c.have_req {
		return 1
	}
	why := cause
	if status != .Cleanup_Failed && status != .Unknown_Mutation {
		why = .Ok
	} else if why == .Ok {
		why = .Storage
	}
	frames := frame_allocator(c)
	frame := storage.encode_reply(bound(c, storage.Reply{status = status, cause = why}), frames)
	if frame != nil {
		defer delete(frame, frames)
		_ = write_all(c.out_fd, frame, dl)
	}
	return 1
}

mutates :: proc(v: storage.Verb) -> bool {
	return v == .Put || v == .Delete
}

// Writes the successful reply unless authority closed in the meantime. A late result is
// suppressed. A mutation that may have happened is reported as unknown.
finish :: proc(c: ^Ctx, rep: storage.Reply) -> int {
	if st := authority(c); st != .Ok {
		if mutates(c.frame.req.verb) {
			return fail(c, .Unknown_Mutation, st)
		}
		return fail(c, st)
	}
	frames := frame_allocator(c)
	frame := storage.encode_reply(bound(c, rep), frames)
	if frame == nil {
		// The effect already happened, so losing its frame leaves a mutation uncertain.
		if mutates(c.frame.req.verb) {
			return fail(c, .Unknown_Mutation, .Protocol)
		}
		return fail(c, .Protocol)
	}
	defer delete(frame, frames)
	if io := write_all(c.out_fd, frame, c.dl_grant); io != .Ok {
		// Part of the frame may be on the stream, so no second frame follows. A mutation
		// whose success was not delivered is reported as uncertain.
		status := mutates(c.frame.req.verb) ? storage.Status.Unknown_Mutation : io_status(io)
		_ = write_all(c.err_fd, transmute([]u8)storage.status_slug(status), deadline_after(FAIL_WRITE))
		return 1
	}
	return 0
}

// A writable store may create its tree and is reserved for authorized puts. Reads open
// read only and report an absent store as not found without creating it.
open_store :: proc(c: ^Ctx, read_only: bool) -> (store: ^objectfs.Store, err: objectfs.Error) {
	when S3_TEST_OBSERVE {
		if !read_only && c.frame.req.verb == .Put {
			if phase := s3_observe_phase(); phase != .None {
				return s3_observe_open(c, phase)
			}
		}
	}
	return objectfs.store_open(c.dir, STORE_CHILD, c.grant.bucket, read_only)
}

run_effect :: proc(c: ^Ctx) -> int {
	if st := authority(c); st != .Ok {
		return fail(c, st)
	}
	// An absent store scans as an empty tree.
	tree, _, terr := tree_scan(c.dir.fd, c.gf.dir_dev)
	if terr != .None {
		return fail(c, tree_status(terr))
	}
	req := c.frame.req
	if req.verb == .Put && !tree_allows_put(tree, req.length, req.name) {
		return fail(c, .Limit)
	}
	switch req.verb {
	case .Put:
		return effect_put(c)
	case .Get:
		return effect_get(c)
	case .Head:
		return effect_head(c)
	case .List:
		return effect_list(c)
	case .Delete:
		return effect_delete(c)
	}
	return fail(c, .Protocol)
}

effect_put :: proc(c: ^Ctx) -> int {
	store, err := open_store(c, false)
	if err != .None {
		return fail(c, map_error(err))
	}
	defer objectfs.store_close(store)
	sc, serr := objectfs.store_scope(store, c.grant.bucket)
	if serr != .None {
		return fail(c, map_error(serr))
	}
	primary: objectfs.Error
	started_mutation(c)
	res, perr := objectfs.object_put_bytes(
		sc,
		c.frame.req.name,
		c.frame.payload,
		objectfs.DEFAULT_CONTENT_TYPE,
		context.allocator,
		&primary,
	)
	if perr == .Cleanup_Failed {
		return fail(c, .Cleanup_Failed, map_error(primary))
	}
	if perr != .None {
		return fail(c, map_error(perr))
	}
	defer objectfs.put_result_destroy(&res, context.allocator)
	return finish(c, storage.Reply{status = .Ok, size = res.size, etag = res.etag})
}

Get_Sink :: struct {
	c:    ^Ctx,
	buf:  [dynamic]u8,
	room: int,
	over: bool,
	oom:  bool,
	lost: storage.Status,
}

// The sink refuses a chunk that would pass the ceiling or arrives after authority closed.
get_sink :: proc(user: rawptr, chunk: []u8) -> bool {
	g := cast(^Get_Sink)user
	if st := authority(g.c); st != .Ok {
		g.lost = st
		return false
	}
	if len(chunk) > g.room - len(g.buf) {
		g.over = true
		return false
	}
	if _, err := append(&g.buf, ..chunk); err != nil {
		g.oom = true
		return false
	}
	return true
}

effect_get :: proc(c: ^Ctx) -> int {
	store, err := open_store(c, true)
	if err != .None {
		return fail(c, map_error(err))
	}
	defer objectfs.store_close(store)
	sc, serr := objectfs.store_scope(store, c.grant.bucket)
	if serr != .None {
		return fail(c, map_error(serr))
	}
	sink := Get_Sink {
		c    = c,
		room = storage.content_cap(c.grant),
	}
	defer delete(sink.buf)
	meta, gerr := objectfs.object_stream(sc, c.frame.req.name, nil, get_sink, &sink)
	if sink.lost != .Ok {
		return fail(c, sink.lost)
	}
	if sink.over {
		return fail(c, .Limit)
	}
	if sink.oom {
		return fail(c, .Storage)
	}
	if gerr != .None {
		return fail(c, map_error(gerr))
	}
	defer objectfs.object_meta_destroy(&meta, context.allocator)
	if u64(len(sink.buf)) != meta.size {
		return fail(c, .Storage)
	}
	return finish(c, storage.Reply{status = .Ok, data = sink.buf[:]})
}

effect_head :: proc(c: ^Ctx) -> int {
	store, err := open_store(c, true)
	if err != .None {
		return fail(c, map_error(err))
	}
	defer objectfs.store_close(store)
	sc, serr := objectfs.store_scope(store, c.grant.bucket)
	if serr != .None {
		return fail(c, map_error(serr))
	}
	meta, found, herr := objectfs.object_head(sc, c.frame.req.name)
	if herr != .None {
		return fail(c, map_error(herr))
	}
	if !found {
		return fail(c, .Not_Found)
	}
	defer objectfs.object_meta_destroy(&meta, context.allocator)
	return finish(c, storage.Reply{status = .Ok, size = meta.size, etag = meta.etag})
}

effect_list :: proc(c: ^Ctx) -> int {
	req := c.frame.req
	bind := storage.Binding {
		dir_dev     = c.gf.dir_dev,
		dir_ino     = c.gf.dir_ino,
		owner       = c.grant.owner,
		generation  = c.grant.generation,
		bucket      = c.grant.bucket,
		grant_pfx   = c.grant.prefix,
		list_prefix = req.name,
		limit       = req.limit,
	}
	marker := ""
	if len(c.frame.cursor) != 0 {
		m, ok := storage.cursor_open(bind, c.frame.cursor)
		if !ok {
			return fail(c, .Invalid_Input)
		}
		marker = m
	}
	store, err := open_store(c, true)
	if err == .Not_Found {
		return finish(c, storage.Reply{status = .Ok})
	}
	if err != .None {
		return fail(c, map_error(err))
	}
	defer objectfs.store_close(store)
	sc, serr := objectfs.store_scope(store, c.grant.bucket)
	if serr != .None {
		return fail(c, map_error(serr))
	}
	page, lerr := objectfs.object_list(
		sc,
		objectfs.List_Request{prefix = req.name, continuation_token = marker, max_keys = u32(req.limit)},
	)
	if lerr != .None {
		return fail(c, map_error(lerr))
	}
	defer objectfs.list_page_destroy(&page, context.allocator)
	entries, unheld := make([]storage.Entry, len(page.entries))
	if unheld != nil || len(entries) != len(page.entries) {
		return fail(c, .Storage)
	}
	defer delete(entries)
	for e, i in page.entries {
		entries[i] = storage.Entry {
			key  = e.key,
			size = e.meta.size,
			etag = e.meta.etag,
		}
	}
	// A page is truncated exactly when it carries a continuation. The checks below refuse
	// unordered, out of prefix, repeated or inconsistent rows.
	if page.truncated != (len(page.next_token) != 0) {
		return fail(c, .Storage)
	}
	if !storage.page_ok(req.name, marker, req.limit, entries, page.next_token) {
		return fail(c, .Storage)
	}
	token_buf: [storage.CURSOR_MAX]u8
	token := ""
	if page.truncated {
		sealed, ok := storage.cursor_seal(bind, page.next_token, token_buf[:])
		if !ok {
			return fail(c, .Storage)
		}
		token = sealed
	}
	return finish(c, storage.Reply{status = .Ok, entries = entries, next = token})
}

effect_delete :: proc(c: ^Ctx) -> int {
	// An absent store is success and must not be created by a delete.
	probe, perr := open_store(c, true)
	if perr == .Not_Found {
		return finish(c, storage.Reply{status = .Ok})
	}
	if perr != .None {
		return fail(c, map_error(perr))
	}
	objectfs.store_close(probe)
	store, err := open_store(c, false)
	if err != .None {
		return fail(c, map_error(err))
	}
	defer objectfs.store_close(store)
	sc, serr := objectfs.store_scope(store, c.grant.bucket)
	if serr != .None {
		return fail(c, map_error(serr))
	}
	started_mutation(c)
	if derr := objectfs.object_delete(sc, c.frame.req.name); derr != .None {
		return fail(c, map_error(derr))
	}
	return finish(c, storage.Reply{status = .Ok})
}
