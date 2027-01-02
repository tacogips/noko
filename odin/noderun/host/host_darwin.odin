#+build darwin
// Filesystem and Darwin composition of `noko node run` and `noko rrun`.
// Parsing, admission and projection decisions live in odin/noderun. The durable
// run, the reload and the result export are the production runhost paths.
package host

import nr ".."
import fpl "../../flowplan"
import fr "../../flowrun"
import runhost "../../runhost"
import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"

// The process streams, or a test capture.
IO :: struct {
	ctx:   rawptr,
	write: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool,
}

// Deterministic test barriers. The CLI passes the zero value.
Hooks :: struct {
	ctx:      rawptr,
	fixed_id: u64, // replaces the random run ID when nonzero
	// After admission of the staged source and before the run starts.
	prepared: proc(ctx: rawptr, source_path: string, root: string, id: u64),
	// Inside the owner, after the one-use decision allowed the create.
	admitted: proc(ctx: rawptr),
	// After the execution and before its receipt is read back and exported.
	after_execute: proc(ctx: rawptr),
	// After the owner claims a plugin run, before dispatch.
	claimed: proc(ctx: rawptr),
}

@(private)
Run :: struct {
	io:       IO,
	hooks:    Hooks,
	spelling: nr.Spelling,
	a:        mem.Allocator,
	gate:     nr.Gate,
	files:    Files,
	signals:  ^Signal_Scope, // lifetime: the caller's, outlives the invocation; nil arms its own
}

// The signal handlers of an invocation. The invocation that finds the scope
// unarmed owns it: it arms, and alone disarms after its last path. A nested
// invocation is lent the armed scope, because arming again would clear a stop
// the owner has not acted on and disarming would drop the owner's handlers.
@(private)
Signal_Scope :: struct {
	ctx:    rawptr, // lifetime: the caller's, as long as the scope
	arm:    proc(ctx: rawptr) -> bool, // false leaves nothing installed
	disarm: proc(ctx: rawptr),
	armed:  bool,
}

@(private)
native_signals :: proc() -> Signal_Scope {
	return {
		arm = proc(ctx: rawptr) -> bool {return fr.native_arm()},
		disarm = proc(ctx: rawptr) {fr.native_disarm()},
	}
}

// The calls on the staged source that can fail after something was acquired.
// Each invocation carries its own, so a test fault reaches no other run.
@(private)
Files :: struct {
	ctx:    rawptr, // lifetime: the caller's, for the whole invocation
	open:   proc(ctx: rawptr, path: cstring) -> posix.FD, // exclusive, 0600
	close:  proc(ctx: rawptr, fd: posix.FD) -> bool,
	unlink: proc(ctx: rawptr, path: cstring) -> bool, // true when the name is gone
	rmdir:  proc(ctx: rawptr, path: cstring) -> bool, // true when the name is gone
}

@(private)
native_files :: proc() -> Files {
	return {
		open = proc(ctx: rawptr, path: cstring) -> posix.FD {
			return posix.open(path, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		},
		close = proc(ctx: rawptr, fd: posix.FD) -> bool {return posix.close(fd) == .OK},
		unlink = proc(ctx: rawptr, path: cstring) -> bool {return posix.unlink(path) == .OK || posix.errno() == .ENOENT},
		rmdir = proc(ctx: rawptr, path: cstring) -> bool {return posix.rmdir(path) == .OK || posix.errno() == .ENOENT},
	}
}

// Says that a staged file or its directory was left behind. No path is named.
@(private)
CLEANUP_WARNING :: "node cleanup incomplete\n"

@(private)
Capture :: struct {
	buf: [fr.MAX_RESULT_BYTES]u8,
	n:   int,
	ok:  bool,
}

@(private)
native_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	return fr.native_write(stream, data)
}

process_main :: proc(spelling: nr.Spelling, tail: []string) -> int {
	fr.native_ignore_sigpipe()
	return run(spelling, tail, {write = native_write}, {}, context.allocator)
}

// One invocation. Returns the process exit code.
run :: proc(spelling: nr.Spelling, tail: []string, io: IO, hooks: Hooks, a: mem.Allocator) -> int {
	return run_with(spelling, tail, io, hooks, native_files(), a)
}

@(private)
run_with :: proc(spelling: nr.Spelling, tail: []string, io: IO, hooks: Hooks, files: Files, a: mem.Allocator, signals: ^Signal_Scope = nil) -> int {
	r := Run{io = io, hooks = hooks, spelling = spelling, a = a, files = files, signals = signals}
	req, rerr := new(nr.Request, a)
	if rerr != nil {
		return fail(&r, .Out_Of_Memory, "")
	}
	defer free(req, a)
	parsed := nr.parse(spelling, tail, req)
	if parsed.help {
		if !io.write(io.ctx, .Out, nr.help_text(spelling)) {
			return fail(&r, .Write, "")
		}
		return 0
	}
	if parsed.failure != .None {
		return fail(&r, parsed.failure, parsed.name)
	}
	inputs: nr.Inputs
	defer nr.inputs_destroy(&inputs)
	for f in nr.Field {
		option := nr.field_option(f)
		if option not_in req.present {
			continue
		}
		if failure := load_field(&r, &inputs, f, req.values[option]); failure != .None {
			return fail(&r, failure, "")
		}
	}
	if .Plugins in req.present {
		return run_plugin(&r, req, &inputs)
	}
	prepared, failure := nr.prepare(req, &inputs, a)
	if failure != .None {
		return fail(&r, failure, "")
	}
	defer nr.prepared_destroy(&prepared)
	return execute_prepared(&r, req, &prepared)
}

@(private)
fail :: proc(r: ^Run, failure: nr.Failure, name: string) -> int {
	buf: [1024]u8
	n := copy(buf[:], nr.message(failure, r.spelling))
	n += copy(buf[n:], name)
	n += copy(buf[n:], "\n")
	_ = r.io.write(r.io.ctx, .Err, string(buf[:n]))
	return nr.exit_code(failure)
}

// Inline JSON, or exactly one leading `@` followed by a path. Never expanded again.
@(private)
load_field :: proc(r: ^Run, inputs: ^nr.Inputs, f: nr.Field, value: string) -> nr.Failure {
	if len(value) == 0 || value[0] != '@' {
		return nr.decode_field(inputs, f, transmute([]u8)value, r.a)
	}
	buf, err := make([]u8, nr.MAX_INPUT_BYTES + 1, r.a)
	if err != nil {
		return .Out_Of_Memory
	}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, r.a)
	}
	n, ok := read_input_file(value[1:], buf)
	if !ok || n > nr.MAX_INPUT_BYTES {
		return nr.input_failure(f)
	}
	return nr.decode_field(inputs, f, buf[:n], r.a)
}

@(private)
regular :: proc(s: posix.stat_t) -> bool {
	return transmute(posix._mode_t)s.st_mode & 0o170000 == 0o100000
}

@(private)
same_file :: proc(x, y: posix.stat_t) -> bool {
	return x.st_dev == y.st_dev && x.st_ino == y.st_ino && x.st_size == y.st_size
}

// A regular file only. `dst` holds one byte more than the bound, so an over
// long file is visible. The identity must not change across the read.
@(private)
read_input_file :: proc(path: string, dst: []u8) -> (int, bool) {
	name: [4096]u8
	if len(path) == 0 || len(path) >= len(name) {
		return 0, false
	}
	copy(name[:], path)
	cpath := cstring(raw_data(name[:]))
	fd := posix.open(cpath, {.NONBLOCK, .CLOEXEC})
	if fd < 0 {
		return 0, false
	}
	defer posix.close(fd)
	before, after, named: posix.stat_t
	if posix.fstat(fd, &before) != .OK || !regular(before) {
		return 0, false
	}
	done := 0
	for done < len(dst) {
		rest := len(dst) - done
		n := posix.read(fd, raw_data(dst[done:]), uint(rest))
		if n < 0 {
			return 0, false
		}
		if n == 0 {
			break
		}
		done += int(n)
	}
	if posix.fstat(fd, &after) != .OK || posix.stat(cpath, &named) != .OK {
		return 0, false
	}
	if !same_file(before, after) || !same_file(before, named) {
		return 0, false
	}
	if done < len(dst) && i64(done) != i64(before.st_size) {
		return 0, false
	}
	return done, true
}

// A private 0700 directory holding the one generated source file. Only what
// this invocation made is marked and removed.
@(private)
Scratch :: struct {
	dir:       [1100]u8, // NUL terminated
	file:      [1200]u8, // NUL terminated
	n:         int,      // file path length
	dir_made:  bool,
	file_made: bool,
}

// Removes what is owned. False leaves the marks of what is still there.
@(private)
scratch_remove :: proc(s: ^Scratch, files: Files) -> bool {
	if s.file_made {
		if !files.unlink(files.ctx, cstring(raw_data(s.file[:]))) {
			return false
		}
		s.file_made = false
	}
	if s.dir_made {
		if !files.rmdir(files.ctx, cstring(raw_data(s.dir[:]))) {
			return false
		}
		s.dir_made = false
	}
	return true
}

// True only when the whole source was written and the file closed. The caller
// removes what was acquired, after either answer.
@(private)
scratch_stage :: proc(s: ^Scratch, source: []u8, files: Files) -> bool {
	base := string(posix.getenv("TMPDIR"))
	if len(base) == 0 {
		base = "/private/tmp"
	}
	raw: [1024]u8
	if len(base) >= len(raw) {
		return false
	}
	copy(raw[:], base)
	canonical: [posix.PATH_MAX]u8
	if posix.realpath(cstring(raw_data(raw[:])), raw_data(canonical[:])) == nil {
		return false
	}
	root := string(cstring(raw_data(canonical[:])))
	SUFFIX :: "/noko-node-XXXXXXXX"
	FILE :: "/plan.json"
	if len(root) + len(SUFFIX) >= len(s.dir) {
		return false
	}
	n := copy(s.dir[:], root)
	n += copy(s.dir[n:], SUFFIX)
	if posix.mkdtemp(raw_data(s.dir[:])) == nil {
		return false
	}
	s.dir_made = true
	s.n = copy(s.file[:], s.dir[:n])
	s.n += copy(s.file[s.n:], FILE)
	fd := files.open(files.ctx, cstring(raw_data(s.file[:])))
	if fd < 0 {
		return false
	}
	s.file_made = true
	done := 0
	for done < len(source) {
		rest := len(source) - done
		w := posix.write(fd, raw_data(source[done:]), uint(rest))
		if w <= 0 {
			break
		}
		done += int(w)
	}
	// Closed exactly once, whatever it answers: the descriptor is gone either way.
	closed := files.close(files.ctx, fd)
	return closed && done == len(source)
}

@(private)
digest_of :: proc(data: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return
}

@(private)
decimal :: proc(dst: []u8, v: u64) -> string {
	i := len(dst)
	rest := v
	for {
		i -= 1
		dst[i] = u8('0' + rest % 10)
		rest /= 10
		if rest == 0 {
			break
		}
	}
	return string(dst[i:])
}

@(private)
fresh_id :: proc() -> u64 {
	for {
		bytes: [8]u8
		crypto.rand_bytes(bytes[:])
		v: u64
		for b in bytes {
			v = v << 8 | u64(b)
		}
		if v != 0 {
			return v
		}
	}
}

@(private)
admit :: proc(ctx: rawptr, facts: runhost.Standalone_Facts) -> bool {
	r := (^Run)(ctx)
	// The runhost call site holds the live owner and found both entries absent.
	allowed := nr.admit_create(&r.gate, {
		selection_supported = true,
		bytes_unchanged = facts.bytes_unchanged,
		root_unchanged = facts.root_unchanged,
		no_grant = facts.no_grant,
		owner_live = true,
		run_absent = true,
		host_absent = true,
		cancelled = facts.cancelled,
	})
	if allowed && r.hooks.admitted != nil {
		r.hooks.admitted(r.hooks.ctx)
	}
	return allowed
}

@(private)
capture_write :: proc(ctx: rawptr, data: []u8) -> bool {
	c := (^Capture)(ctx)
	if c.ok || len(data) > len(c.buf) {
		return false
	}
	c.n = copy(c.buf[:], data)
	c.ok = true
	return true
}

@(private)
cause_of :: proc(name: string) -> nr.Cause {
	switch name {
	case "": return .None
	case "succeeded": return .Succeeded
	case "cancelled": return .Cancelled
	}
	return .Failed
}

@(private)
execute_prepared :: proc(r: ^Run, req: ^nr.Request, prepared: ^nr.Prepared, plugin: ^Plugin_Run = nil) -> int {
	state := string(posix.getenv("NOKO_STATE_DIR"))
	if len(state) == 0 || !runhost.root_spelling_ok(state) {
		return fail(r, .Storage, "")
	}
	// Signals stay armed through completion, so a cancellation is never lost.
	own := native_signals()
	scope := r.signals if r.signals != nil else &own
	owner := !scope.armed
	if owner {
		if !scope.arm(scope.ctx) {
			return fail(r, .Storage, "")
		}
		scope.armed = true
	}
	defer if owner {
		scope.disarm(scope.ctx)
		scope.armed = false
	}
	scratch: Scratch
	code: int
	if scratch_stage(&scratch, prepared.source, r.files) {
		code = execute_staged(r, req, prepared, state, string(scratch.file[:scratch.n]), plugin)
	} else {
		code = fail(r, .Storage, "")
	}
	// After every path of the run. The outcome stays; a committed effect is not
	// undone by a file that could not be removed.
	if !scratch_remove(&scratch, r.files) {
		_ = r.io.write(r.io.ctx, .Err, CLEANUP_WARNING)
	}
	return code
}

// The run of the staged source at `path`, which the caller owns.
@(private)
execute_staged :: proc(r: ^Run, req: ^nr.Request, prepared: ^nr.Prepared, state, path: string, plugin: ^Plugin_Run) -> int {
	id := r.hooks.fixed_id if r.hooks.fixed_id != 0 else fresh_id()
	id_buf: [20]u8
	id_text := decimal(id_buf[:], id)
	tail := [10]string{"--store", state, "--run-id", id_text, "--max-steps", "2" if prepared.steps == 2 else "1", "", "", "", ""}
	n := 6
	if plugin != nil {
		tail[n] = "--plugins"
		tail[n + 1] = req.values[.Plugins]
		tail[n + 2] = "--authorize-launch"
		n += 3
	}
	tail[n] = path
	request, kind := runhost.parse("run", tail[:n + 1])
	if kind != .Ok {
		return fail(r, .Storage, "")
	}
	intent, code := runhost.launch_prepare(request, r.a)
	if len(code) != 0 {
		switch code {
		case "out_of_memory": return fail(r, .Out_Of_Memory, "")
		case "io", "stale", "denied": return fail(r, .Storage, "")
		}
		return fail(r, .Execution, "")
	}
	entry := "input" if prepared.steps == 2 else "node"
	if intent.agents != 0 || intent.legacy || intent.effective != prepared.steps ||
	   string(intent.entry[:intent.entry_len]) != entry || intent.digest != digest_of(prepared.source) {
		return fail(r, .Execution, "")
	}
	if r.hooks.prepared != nil {
		r.hooks.prepared(r.hooks.ctx, path, state, id)
	}
	hooks := runhost.Standalone_Hooks{ctx = r.hooks.ctx, after_execute = r.hooks.after_execute, claimed = r.hooks.claimed}
	report: runhost.Standalone_Report
	if plugin != nil {
		report = runhost.standalone_plugin_execute(&intent, &plugin.target, plugin.timeout, r.hooks.admitted, r.a, hooks)
	} else {
		report = runhost.standalone_execute(&intent, admit, r, r.a, hooks)
	}
	return report_result(r, req, prepared.kind, state, id, report)
}

@(private)
report_result :: proc(
	r: ^Run, req: ^nr.Request, kind: fpl.Node_Kind, state: string, id: u64, report: runhost.Standalone_Report,
) -> int {
	if !report.confirmed {
		if report.out_of_memory {
			return fail(r, .Out_Of_Memory, "")
		}
		if fr.native_signalled() {
			return fail(r, .Cancelled, "")
		}
		// A refusal before the create left nothing behind.
		return fail(r, .Execution if report.started else .Storage, "")
	}

	cause := cause_of(report.cause)
	// Too large for the stack.
	capture, cerr := new(Capture, r.a)
	if cerr != nil {
		return fail(r, .Out_Of_Memory, "")
	}
	defer {
		mem.zero_explicit(capture, size_of(Capture))
		free(capture, r.a)
	}
	verified := false
	if cause == .Succeeded {
		exported := runhost.root_result_export_confirmed(state, id, report.receipt, capture_write, capture, r.a)
		verified = exported == .Written && capture.ok
	}
	// The receipt must still say the same after the output was captured.
	again, reason := runhost.session_read(state, id)
	stable := reason == .None && again == report.receipt
	outcome, has_output := nr.project({
		confirmed = report.confirmed && stable,
		same_run = report.same_run,
		same_definition = report.same_definition,
		same_revision = report.same_revision,
		same_terminal = report.same_terminal,
		cause = cause,
		output_verified = verified,
	})
	if outcome == .Unconfirmed {
		return fail(r, .Execution, "")
	}
	out, err := make([]u8, nr.MAX_OUTPUT_BYTES, r.a)
	if err != nil {
		return fail(r, .Out_Of_Memory, "")
	}
	defer {
		mem.zero_explicit(raw_data(out), len(out))
		delete(out, r.a)
	}
	bytes := capture.buf[:capture.n] if has_output else nil
	n, failure := nr.render(outcome, kind, id, nr.json_output(req), bytes, out, r.a)
	if failure != .None {
		return fail(r, failure, "")
	}
	if !r.io.write(r.io.ctx, .Out, string(out[:n])) {
		return fail(r, .Write, "")
	}
	if outcome != .Completed {
		return fail(r, .Execution, "")
	}
	return 0
}
