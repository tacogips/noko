package main

// The Matrix side of `noko specialist serve`: configuration, routing and the two
// lanes of odin/specialistmatrix. See docs/migration/noko-matrix.md.

import mx "../../connectors/matrix"
import secret "../../connectors/secret"
import transport "../../connectors/transport"
import flowrun "../../flowrun"
import cli "../../specialistcli"
import matrix_lanes "../../specialistmatrix"
import "core:c"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

@(private = "file")
TOKEN_UNAVAILABLE :: "Matrix access token is unavailable from accessTokenEnvironment"
@(private = "file")
ROUTING_REQUIRED :: "serve routing requires --workflow and --specialist-config"
@(private = "file")
CURSOR_LIMIT :: 4096

// Stays in the frame of specialist_serve: the lanes must not move.
@(private)
Spec_Matrix :: struct {
	active:  bool, // the lanes are open
	config:  mx.Config,
	routing: string, // context.allocator, "" without --workflow
	lanes:   matrix_lanes.Lanes,
}

// Attempts, a millisecond apart, to wait for another lane's line.
@(private = "file")
NOTE_LOCK_TRIES :: 10

// How often one interrupted flag call is made before it counts as failed.
@(private)
NOTE_CONTROL_TRIES :: 4

// <sys/fcntl.h>: a write to a closed pipe returns EPIPE and raises no signal.
@(private)
NOTE_SET_NOSIGPIPE :: posix.FCNTL_Cmd(73)
@(private)
NOTE_GET_NOSIGPIPE :: posix.FCNTL_Cmd(74)

// The calls on the borrowed stream, so that a test can refuse each one. The zero
// value of a member is the real call.
// lifetime: ctx is the caller's and outlives the one call.
@(private)
Note_Ops :: struct {
	ctx:   rawptr,
	ctl:   proc(ctx: rawptr, fd: posix.FD, cmd: posix.FCNTL_Cmd, arg: c.int) -> (c.int, posix.Errno),
	write: proc(ctx: rawptr, fd: posix.FD, data: []u8) -> (int, posix.Errno),
}

// The lanes share standard error: one of them at a time changes its flags.
@(private)
spec_matrix_note_lock: sync.Mutex

// Called from the lane threads.
@(private = "file")
spec_matrix_note :: proc(text: string) {
	_ = spec_matrix_note_to(posix.STDERR_FILENO, text)
}

// One fcntl with an int argument. False when it failed or stayed interrupted.
@(private = "file")
note_control :: proc(ops: Note_Ops, fd: posix.FD, cmd: posix.FCNTL_Cmd, arg: c.int = 0) -> (c.int, bool) {
	for _ in 0 ..< NOTE_CONTROL_TRIES {
		value: c.int
		err: posix.Errno
		if ops.ctl != nil {
			value, err = ops.ctl(ops.ctx, fd, cmd, arg)
		} else {
			value = posix.fcntl(fd, cmd, arg)
			if value == -1 {err = posix.errno()}
		}
		if value != -1 {return value, true}
		if err != .EINTR {break}
	}
	return -1, false
}

// What fd takes at once. Any refusal, an interrupted write too, ends the line.
@(private = "file")
note_send :: proc(ops: Note_Ops, fd: posix.FD, line: string) -> bool {
	data := transmute([]u8)line
	done := 0
	for done < len(data) {
		wrote: int
		if ops.write != nil {
			wrote, _ = ops.write(ops.ctx, fd, data[done:])
		} else {
			rest := data[done:]
			wrote = int(posix.write(fd, raw_data(rest), uint(len(rest))))
		}
		if wrote <= 0 {return false}
		done += wrote
	}
	return true
}

// One advisory line that never waits for its reader: a lane holds up the join
// of the service while its lease is held. Nothing is written unless a closed
// reader cannot raise SIGPIPE and fd is nonblocking. What fd then takes at once
// is written; a refusal ends it, and a line that another lane keeps waiting is
// dropped. Both settings of fd are put back. No signal handler is touched. False
// means that not every byte was taken or a setting could not be restored.
@(private)
spec_matrix_note_to :: proc(fd: posix.FD, text: string, ops := Note_Ops{}) -> bool {
	line, failed := strings.concatenate({text, "\n"}, context.temp_allocator)
	if failed != nil {return false}
	locked := false
	for _ in 0 ..< NOTE_LOCK_TRIES {
		locked = sync.mutex_try_lock(&spec_matrix_note_lock)
		if locked {break}
		time.sleep(time.Millisecond)
	}
	if !locked {return false}
	defer sync.mutex_unlock(&spec_matrix_note_lock)

	quiet, quiet_read := note_control(ops, fd, NOTE_GET_NOSIGPIPE)
	flags, flags_read := note_control(ops, fd, .GETFL)
	if !quiet_read || !flags_read {return false}
	// First the protection: it must hold before the stream is changed or written.
	quiet_changed := false
	if quiet == 0 {
		if _, ok := note_control(ops, fd, NOTE_SET_NOSIGPIPE, 1); !ok {return false}
		quiet_changed = true
	}

	nonblock := transmute(c.int)posix.O_Flags{.NONBLOCK}
	flags_changed := false
	ready := flags & nonblock != 0
	if !ready {
		if _, ok := note_control(ops, fd, .SETFL, flags | nonblock); ok {
			flags_changed = true
			now, read := note_control(ops, fd, .GETFL)
			ready = read && now & nonblock != 0
		}
	}
	delivered := ready && note_send(ops, fd, line)

	// The stream is shared: both are tried, in this order, whatever came before.
	flags_back, quiet_back := true, true
	if flags_changed {_, flags_back = note_control(ops, fd, .SETFL, flags)}
	if quiet_changed {_, quiet_back = note_control(ops, fd, NOTE_SET_NOSIGPIPE, quiet)}
	return delivered && flags_back && quiet_back
}

@(private = "file")
spec_matrix_wipe :: proc(value: string) {
	if len(value) > 0 {mem.zero_explicit(raw_data(value), len(value))}
}

// A temporary copy that the caller wipes.
@(private = "file")
spec_matrix_token :: proc(name: string) -> (string, bool) {
	value, found := os.lookup_env_alloc(name, context.temp_allocator)
	if !found {return "", false}
	if len(value) == 0 || len(value) > secret.MAX_BYTES || !secret.visible(value) {
		spec_matrix_wipe(value)
		return "", false
	}
	return value, true
}

@(private = "file")
spec_matrix_cursor :: proc(ctx: ^Spec_Context) -> string {
	return ctx.command.values[.Cursor] if .Cursor in ctx.command.present else ""
}

// The workflow of this service for the jobs that wait, with an empty body.
@(private = "file")
spec_matrix_routing :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix) -> string {
	present := ctx.command.present
	routed := .Workflow in present
	if routed != (.Specialist_Config in present) || (!routed && .Variables in present) {return ROUTING_REQUIRED}
	if !routed {return ""}
	workflow := ctx.command.values[.Workflow]
	if workflow == "" {return ROUTING_REQUIRED}
	config, read := job_read_config(spec_joined(ctx.cwd, ctx.command.values[.Specialist_Config]))
	if !read {return "cannot read specialist config"}
	variables := strings.builder_make(context.temp_allocator)
	source := ctx.command.values[.Variables] if .Variables in present else "{}"
	if !cli.canonical(source, &variables) {return "invalid variables JSON"}
	text := strings.builder_make(context.temp_allocator)
	strings.write_string(&text, `{"body":"","specialistConfig":`)
	cli.write_string(&text, config)
	strings.write_string(&text, `,"variables":`)
	strings.write_string(&text, strings.to_string(variables))
	strings.write_string(&text, `,"workflow":`)
	cli.write_string(&text, workflow)
	strings.write_byte(&text, '}')
	routing := strings.builder_make(context.temp_allocator)
	if !cli.canonical(strings.to_string(text), &routing) {return "invalid --workflow"}
	copied, failed := strings.clone(strings.to_string(routing))
	if failed != nil {return "out of memory"}
	m.routing = copied
	return ""
}

// Reads and checks everything that intake needs. Writes nothing. The caller
// calls spec_matrix_close in every case.
@(private)
spec_matrix_config :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix) -> string {
	text, read := job_read_config(spec_joined(ctx.cwd, ctx.command.values[.Transport_Config]))
	if !read {return mx.config_error_text(.Unreadable)}
	if failed := mx.config_parse(text, &m.config); failed != .None {return mx.config_error_text(failed)}
	if .Classifier in ctx.command.present && !cli.classifier_matrix_only(text) {return "classifier requires a Matrix-only transport config"}
	token, set := spec_matrix_token(m.config.token_environment)
	if !set {return TOKEN_UNAVAILABLE}
	spec_matrix_wipe(token)
	if .Cursor in ctx.command.present {
		cursor := spec_matrix_cursor(ctx)
		if len(cursor) == 0 || len(cursor) > CURSOR_LIMIT || !utf8.valid_string(cursor) {return "invalid --cursor"}
		for i in 0 ..< len(cursor) {
			if cursor[i] < 0x20 || cursor[i] == 0x7f {return "invalid --cursor"}
		}
	}
	return spec_matrix_routing(ctx, m)
}

// The offline CLI fixture owns this setup through lane shutdown.
when ODIN_TEST {
	@(private, thread_local)
	spec_matrix_transport_test: ^transport.Test_Setup
}

// Opens the lanes. The store must exist. ctx and m must outlive them.
@(private)
spec_matrix_open :: proc(ctx: ^Spec_Context, m: ^Spec_Matrix) -> string {
	token, set := spec_matrix_token(m.config.token_environment)
	if !set {return TOKEN_UNAVAILABLE}
	settings := matrix_lanes.Settings{
		config = &m.config,
		root = ctx.job_root,
		open_directory = catalog_directory,
		routing = m.routing,
		classify = ctx.classifier != nil,
		position = spec_matrix_cursor(ctx),
		note = spec_matrix_note,
	}
	when ODIN_TEST {settings.test = spec_matrix_transport_test}
	halt := matrix_lanes.open(&m.lanes, settings, token)
	spec_matrix_wipe(token)
	if halt != .None {return matrix_lanes.halt_text(halt)}
	m.active = true
	return ""
}

// One pass of one lane, for --once. A request can outlast the lease, so the lane
// runs on its own thread while this one keeps the lease.
@(private)
spec_matrix_run_lane :: proc(m: ^Spec_Matrix, lease: ^Spec_Lease, kind: matrix_lanes.Lane_Kind) -> string {
	if !matrix_lanes.start(&m.lanes, kind, true) {return "out of memory"}
	lost := false
	for !matrix_lanes.done(&m.lanes, kind) {
		flowrun.darwin_wait(nil, 100)
		if !spec_lease_renew(lease) {lost = true}
		if lost || flowrun.darwin_cancelled(nil) {transport.cancel(&m.lanes.cancel)}
	}
	matrix_lanes.join(&m.lanes, kind)
	if lost {return job_status_text(.Lease_Held)}
	return matrix_lanes.halt_text(matrix_lanes.halted(&m.lanes))
}

// Joins the lanes and frees what the service holds. Safe to call twice.
@(private)
spec_matrix_close :: proc(m: ^Spec_Matrix) {
	if m.active {
		matrix_lanes.close(&m.lanes)
		m.active = false
	}
	mx.config_destroy(&m.config)
	if m.routing != "" {delete(m.routing)}
	m.routing = ""
}
