#+build darwin
package knowledgecli

import store "../knowledge/store"
import "core:mem"
import "core:sys/posix"

when ODIN_TEST || SOURCE_REPLAY {
	Source_Replay_Boundary :: Source_Boundary
	Source_Replay_Hook :: Source_Hook

	run_with_source_hook :: proc(argv: []string, streams: Streams, a: mem.Allocator, hook: ^Source_Replay_Hook) -> int {
		return run_impl(argv, streams, a, hook)
	}
}

@(private)
Source_Read :: struct {
	s: ^Source_Store,
	hook: ^Source_Hook,
	pin: Source_Row,
}

@(private)
source_fail :: proc(c: ^Ctx, e: Source_Error) -> int {
	return emit_outcome(c, source_outcome(e))
}

@(private)
source_row_view :: proc(v: ^View, row: Source_Row) {
	add(v, "name", row.name)
	add(v, "generation", row.generation)
	add(v, "state", row.revoked ? "revoked" : "live")
}

@(private)
source_metadata_view :: proc(v: ^View, image: ^Source_Image, cmd: ^Source_Command) -> Source_Error {
	if cmd.action == .List {
		v.rows_key = "sources"
		for row in image.cat.rows[:image.cat.count] {
			item: Row
			row_add(&item, "name", row.name)
			row_add(&item, "generation", row.generation)
			row_add(&item, "state", row.revoked ? "revoked" : "live")
			add_row(v, item)
		}
		return .None
	}
	i, found := source_index(&image.cat, cmd.name)
	if !found {return .Missing}
	row := image.cat.rows[i]
	source_row_view(v, row)
	if !row.revoked {
		add(v, "library", row.scope.library)
		add(v, "notebook", row.scope.notebook)
		if t, present := row.scope.topic.?; present {
			add(v, "topic", t)
		} else {
			add(v, "topicless", true)
		}
	}
	return .None
}

@(private, rodata)
SOURCE_LABELS := [Source_Action]string{
	.Invalid = "", .Create = "source create", .List = "source list", .Inspect = "source inspect",
	.Test = "source test", .Rotate = "source rotate", .Revoke = "source revoke",
}

@(private)
source_owner_locked :: proc(c: ^Ctx, s: ^Source_Store, cmd: ^Source_Command, hook: ^Source_Hook) -> int {
	if e := source_root_matches(s); e != .None {return source_fail(c, e)}
	if _, e := version_of(c); e != .None {return fail_store(c, e)}
	image: Source_Image
	defer source_release(&image, c.a)
	if e := source_load(s, &image); e != .None {return source_fail(c, e)}
	v := view_make(.List, c.a)
	defer view_free(&v)
	o := out_make(c.a)
	defer out_free(&o)
	label := SOURCE_LABELS[cmd.action]
	if source_write(cmd.action) {
		row, index, insert, why := source_transition(&image.cat, cmd)
		if why != .None {return source_fail(c, why)}
		cat := image.cat
		if insert {
			for i := cat.count; i > index; i -= 1 {cat.rows[i] = cat.rows[i - 1]}
			cat.count += 1
		}
		cat.rows[index] = row
		candidate, err := source_encode(&cat, s.binding, c.a)
		if err != .None {return source_fail(c, err)}
		defer delete(candidate, c.a)
		source_row_view(&v, row)
		render_operation(&o, &v, c.req.output, label)
		if v.failed || o.failed {return source_fail(c, .Memory)}
		if e := source_publish(s, &image, candidate, hook); e != .None {return source_fail(c, e)}
	} else {
		if e := source_metadata_view(&v, &image, cmd); e != .None {return source_fail(c, e)}
		render_operation(&o, &v, c.req.output, label)
		if v.failed || o.failed {return source_fail(c, .Memory)}
		if e := source_root_matches(s); e != .None {return source_fail(c, e)}
	}
	if !write_all(c.streams.out_fd, o.buf[:]) {
		if source_write(cmd.action) {
			return emit_outcome(c, Outcome{"output-failed", "reopen with source inspect before repeating a write", EXIT_FAIL})
		}
		return output_failed(c)
	}
	return EXIT_OK
}

@(private)
source_owner :: proc(c: ^Ctx, s: ^Source_Store, cmd: ^Source_Command, hook: ^Source_Hook) -> int {
	if e := source_lock(s, source_write(cmd.action)); e != .None {return source_fail(c, e)}
	code := source_owner_locked(c, s, cmd, hook)
	if !source_unlock(s) {
		return source_fail(c, source_write(cmd.action) ? .Indeterminate : .IO)
	}
	return code
}

@(private)
source_pin :: proc(s: ^Source_Store, image: ^Source_Image) -> Source_Error {
	if e := source_lock(s, false); e != .None {return e}
	e := source_root_matches(s)
	if e == .None {e = source_load(s, image)}
	if !source_unlock(s) {return .IO}
	return e
}

@(private)
source_reader :: proc(c: ^Ctx, s: ^Source_Store, name: string, probe: bool, hook: ^Source_Hook) -> int {
	image: Source_Image
	defer source_release(&image, c.a)
	if e := source_pin(s, &image); e != .None {return source_fail(c, e)}
	row, why := source_select(&image.cat, name, c.req.generation)
	if why != .None {return source_fail(c, why)}
	read := Source_Read{s, hook, row}
	c.source_read = &read
	defer c.source_read = nil
	original := c.req
	request := original^
	c.req = &request
	defer c.req = original
	c.req.library, c.req.notebook, c.req.topic = row.scope.library, row.scope.notebook, row.scope.topic
	when MUTANT == "source_topic_skip" {
		if (c.req.topic.? or_else "") == "east" {c.req.topic = nil}
	}
	if probe {c.req.verb = .List}
	if e := gather(c); e != .None {return fail_store(c, e)}
	d := admit(c.req^, c.facts)
	if !d.ok {return fail_why(c, d.why)}
	if probe {
		scanned: Scan
		defer scan_free(&scanned, c.a)
		if e := scan(c, &scanned, 1, ""); e != .None {return fail_store(c, e)}
		v := view_make(.List, c.a)
		defer view_free(&v)
		add(&v, "name", row.name)
		add(&v, "generation", row.generation)
		return emit_labeled_view(c, &v, SOURCE_LABELS[.Test])
	}
	if c.req.verb == .List {return do_list(c)}
	return do_find(c)
}

@(private)
source_disclose_locked :: proc(c: ^Ctx, data: []u8, miss: bool) -> int {
	read := c.source_read
	if e := source_root_matches(read.s); e != .None {return source_fail(c, e)}
	image: Source_Image
	defer source_release(&image, c.a)
	if e := source_load(read.s, &image); e != .None {return source_fail(c, e)}
	row, err := source_select(&image.cat, read.pin.name, read.pin.generation)
	if err != .None {return source_fail(c, err)}
	if row != read.pin {return source_fail(c, .Stale)}
	if e := steady(c, c.facts.version); e != .None {return fail_store(c, e)}
	if !source_continue(read.hook, .Before_Delivery) {return source_fail(c, .IO)}
	if e := source_root_matches(read.s); e != .None {return source_fail(c, e)}
	if miss {return fail_why(c, .Not_Found)}
	if !write_all(c.streams.out_fd, data) {return output_failed(c)}
	return EXIT_OK
}

@(private)
source_disclose :: proc(c: ^Ctx, data: []u8, miss := false) -> int {
	read := c.source_read
	if !source_continue(read.hook, .After_Scan) {return source_fail(c, .IO)}
	if e := source_lock(read.s, false); e != .None {return source_fail(c, e)}
	code := source_disclose_locked(c, data, miss)
	if !source_unlock(read.s) {return source_fail(c, .IO)}
	return code
}

@(private)
execute_source :: proc(req: ^Request, cmd: ^Source_Command, streams: Streams, a: mem.Allocator, hook: ^Source_Hook) -> int {
	c := Ctx{req = req, a = a, streams = streams}
	if cmd != nil && source_write(cmd.action) && !cmd.consent {return source_fail(&c, .Consent)}
	fd, reason := open_store_dir(req.store)
	if reason != .None {return source_fail(&c, .Unsafe)}
	code := source_opened(&c, fd, cmd, hook)
	if posix.close(posix.FD(fd)) != .OK {
		return source_fail(&c, cmd != nil && source_write(cmd.action) ? .Indeterminate : .IO)
	}
	return code
}

@(private)
source_opened :: proc(c: ^Ctx, fd: i32, cmd: ^Source_Command, hook: ^Source_Hook) -> int {
	binding, err := source_binding(fd)
	if err != .None {return source_fail(c, err)}
	s := Source_Store{fd, c.req.store, binding, c.a}
	st, why := store.open(fd, c.a)
	if why != .None {return fail_store(c, why)}
	c.st = st
	defer release_ctx(c)
	code: int
	if cmd == nil {
		code = source_reader(c, &s, c.req.source, false, hook)
	} else if cmd.action == .Test {
		code = source_reader(c, &s, cmd.name, true, hook)
	} else {
		code = source_owner(c, &s, cmd, hook)
	}
	if !store.close_checked(st) {
		return source_fail(c, cmd != nil && source_write(cmd.action) ? .Indeterminate : .IO)
	}
	return code
}
