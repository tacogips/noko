#+build darwin
#+test
// Faults of the staged source, injected through the per-invocation Files.
// NR_FIXTURE names an existing private canonical directory.
package host

import nr ".."
import fr "../../flowrun"
import runhost "../../runhost"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Fault :: struct {
	open_taken, close_fails, unlink_fails, rmdir_fails: bool,
	opens, closes, unlinks, rmdirs:                     int,
	launches:                                           int,
	out, err:                                           [dynamic]u8, // owner: the test
}

@(private = "file")
fault_files :: proc(f: ^Fault) -> Files {
	return {
		ctx = f,
		// A taken name: another writer's file is there when the exclusive open asks.
		open = proc(ctx: rawptr, path: cstring) -> posix.FD {
			f := (^Fault)(ctx)
			f.opens += 1
			native := native_files()
			fd := native.open(nil, path)
			if f.open_taken && fd >= 0 {
				_ = posix.close(fd)
				return -1
			}
			return fd
		},
		close = proc(ctx: rawptr, fd: posix.FD) -> bool {
			f := (^Fault)(ctx)
			f.closes += 1
			closed := posix.close(fd) == .OK
			return closed && !f.close_fails
		},
		unlink = proc(ctx: rawptr, path: cstring) -> bool {
			f := (^Fault)(ctx)
			f.unlinks += 1
			native := native_files()
			return !f.unlink_fails && native.unlink(nil, path)
		},
		rmdir = proc(ctx: rawptr, path: cstring) -> bool {
			f := (^Fault)(ctx)
			f.rmdirs += 1
			native := native_files()
			return !f.rmdir_fails && native.rmdir(nil, path)
		},
	}
}

@(private = "file")
exists :: proc(path: []u8) -> bool {
	info: posix.stat_t
	return posix.lstat(cstring(raw_data(path)), &info) == .OK
}

@(private = "file")
mode_of :: proc(path: []u8) -> u16 {
	info: posix.stat_t
	if posix.lstat(cstring(raw_data(path)), &info) != .OK {
		return 0
	}
	return u16(transmute(posix._mode_t)info.st_mode) & 0o777
}

// The process environment calls of the fixture, so a refusal can be injected.
@(private = "file")
Env :: struct {
	ctx:     rawptr, // lifetime: the caller's, for the whole call
	mkdtemp: proc(ctx: rawptr, template: [^]u8) -> bool,
	get:     proc(ctx: rawptr, name: cstring) -> cstring, // nil when absent
	set:     proc(ctx: rawptr, name, value: cstring) -> bool,
	unset:   proc(ctx: rawptr, name: cstring) -> bool,
}

@(private = "file")
native_env :: proc() -> Env {
	return {
		mkdtemp = proc(ctx: rawptr, template: [^]u8) -> bool {return posix.mkdtemp(template) != nil},
		get = proc(ctx: rawptr, name: cstring) -> cstring {return posix.getenv(name)},
		set = proc(ctx: rawptr, name, value: cstring) -> bool {return posix.setenv(name, value, true) == .OK},
		unset = proc(ctx: rawptr, name: cstring) -> bool {return posix.unsetenv(name) == .OK},
	}
}

// `base` + `name` + the mkdtemp pattern, with its terminator, or nothing.
@(private = "file")
private_template :: proc(dst: []u8, base, name: string) -> bool {
	SUFFIX :: "-XXXXXXXX"
	if len(base) == 0 || base[0] != '/' || len(base) + len(name) + len(SUFFIX) >= len(dst) {
		return false
	}
	n := copy(dst, base)
	n += copy(dst[n:], name)
	n += copy(dst[n:], SUFFIX)
	dst[n] = 0
	return true
}

// Runs `body` only while TMPDIR and NOKO_STATE_DIR both name fresh private
// directories under `base`. Both are put back as they were, set or absent.
@(private = "file")
with_private_env :: proc(env: Env, base: string, body: proc(ctx: rawptr), ctx: rawptr) -> (ran, restored: bool) {
	names := [2]cstring{"TMPDIR", "NOKO_STATE_DIR"}
	leaves := [2]string{"/tmp", "/state"}
	paths: [2][1024]u8
	for leaf, i in leaves {
		if !private_template(paths[i][:], base, leaf) || !env.mkdtemp(env.ctx, raw_data(paths[i][:])) {
			return false, true
		}
	}
	saved: [2][4096]u8 // copied before any write, which may move the values
	present: [2]bool
	for name, i in names {
		value := env.get(env.ctx, name)
		if value == nil {
			continue
		}
		text := string(value)
		if len(text) >= len(saved[i]) {
			return false, true
		}
		copy(saved[i][:], text)
		present[i] = true
	}
	ran = true
	for name, i in names {
		want := cstring(raw_data(paths[i][:]))
		if !env.set(env.ctx, name, want) {
			ran = false
			break
		}
		got := env.get(env.ctx, name)
		if got == nil || string(got) != string(want) {
			ran = false
			break
		}
	}
	if ran {
		body(ctx)
	}
	restored = true
	for name, i in names {
		prior := cstring(raw_data(saved[i][:]))
		now := env.get(env.ctx, name)
		if present[i] ? now != nil && string(now) == string(prior) : now == nil {
			continue
		}
		done := env.set(env.ctx, name, prior) if present[i] else env.unset(env.ctx, name)
		restored &&= done
	}
	return
}

@(private = "file")
record :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	f := (^Fault)(ctx)
	dst := &f.out if stream == .Out else &f.err
	n, err := append(dst, data)
	return err == nil && n == len(data)
}

@(private = "file")
launched :: proc(ctx: rawptr) {
	(^Fault)(ctx).launches += 1
}

@(private = "file")
invoke :: proc(f: ^Fault) -> int {
	clear(&f.out)
	clear(&f.err)
	f.launches = 0
	tail := []string{"pass", "--variables", `{"k":[1,2]}`}
	return run_with(.Rrun, tail, {f, record}, {ctx = f, admitted = launched}, fault_files(f), context.allocator)
}

// This test and the nested one below write the process environment and restore
// it. The task runs this package with one test thread.
@(test)
faults_of_the_staged_source_keep_the_outcome_and_the_ownership :: proc(t: ^testing.T) {
	base := string(posix.getenv("NR_FIXTURE"))
	if !testing.expect(t, len(base) > 0, "NR_FIXTURE is required") {
		return
	}
	ran, restored := with_private_env(native_env(), base, staged_faults, t)
	testing.expect(t, ran, "the private environment was not installed, nothing was invoked")
	testing.expect(t, restored, "the environment was not restored")
}

@(private = "file")
staged_faults :: proc(ctx: rawptr) {
	t := (^testing.T)(ctx)
	source := "{}"
	// Healthy: private modes, then nothing is left.
	{
		f: Fault
		s: Scratch
		testing.expect(t, scratch_stage(&s, transmute([]u8)source, fault_files(&f)))
		testing.expect_value(t, mode_of(s.dir[:]), u16(0o700))
		testing.expect_value(t, mode_of(s.file[:]), u16(0o600))
		testing.expect(t, scratch_remove(&s, fault_files(&f)) && !s.file_made && !s.dir_made)
		testing.expect(t, !exists(s.file[:]) && !exists(s.dir[:]))
		testing.expect_value(t, f.closes, 1)
	}
	// A refused exclusive open owns the directory only and unlinks nothing.
	{
		f := Fault{open_taken = true}
		s: Scratch
		testing.expect(t, !scratch_stage(&s, transmute([]u8)source, fault_files(&f)))
		testing.expect(t, s.dir_made && !s.file_made)
		testing.expect(t, !scratch_remove(&s, fault_files(&f)), "the other writer keeps the directory in use")
		testing.expect_value(t, f.unlinks, 0)
		testing.expect(t, s.dir_made && exists(s.file[:]))
		_ = posix.unlink(cstring(raw_data(s.file[:])))
		testing.expect(t, scratch_remove(&s, fault_files(&f)))
	}
	// A failed unlink keeps both marks, a failed rmdir the directory's.
	{
		f := Fault{unlink_fails = true}
		s: Scratch
		testing.expect(t, scratch_stage(&s, transmute([]u8)source, fault_files(&f)))
		testing.expect(t, !scratch_remove(&s, fault_files(&f)) && s.file_made && s.dir_made)
		testing.expect_value(t, f.rmdirs, 0)
		f.unlink_fails, f.rmdir_fails = false, true
		testing.expect(t, !scratch_remove(&s, fault_files(&f)) && !s.file_made && s.dir_made)
		f.rmdir_fails = false
		testing.expect(t, scratch_remove(&s, fault_files(&f)) && !s.dir_made)
	}

	f: Fault
	defer delete(f.out)
	defer delete(f.err)
	storage := nr.message(.Storage, .Rrun)
	// A close failure launches nothing, with and without cleanup trouble.
	f.close_fails = true
	testing.expect_value(t, invoke(&f), 1)
	testing.expect_value(t, f.launches, 0)
	testing.expect_value(t, len(f.out), 0)
	testing.expect_value(t, string(f.err[:]), strings.concatenate({storage, "\n"}, context.temp_allocator))
	f.unlink_fails = true
	testing.expect_value(t, invoke(&f), 1)
	testing.expect_value(t, f.launches, 0)
	testing.expect_value(t, string(f.err[:]), strings.concatenate({storage, "\n", CLEANUP_WARNING}, context.temp_allocator))

	// After a committed run the result and exit 0 stay, and the trouble shows.
	f.close_fails, f.unlink_fails = false, false
	Row :: struct {unlink, rmdir: bool}
	for row in ([?]Row{{true, false}, {false, true}, {false, false}}) {
		f.unlink_fails, f.rmdir_fails = row.unlink, row.rmdir
		testing.expect_value(t, invoke(&f), 0)
		testing.expect_value(t, f.launches, 1)
		testing.expect_value(t, string(f.out[:]), "{\"k\":[1,2]}\n")
		testing.expect_value(t, string(f.err[:]), CLEANUP_WARNING if row.unlink || row.rmdir else "")
	}

	// A capture that cannot grow takes a prefix only, which is a failed write.
	small: [4]u8
	short := Fault{out = mem.buffer_from_slice(small[:])}
	defer delete(short.err)
	testing.expect_value(t, invoke(&short), 1)
	testing.expect_value(t, short.launches, 1)
	testing.expect_value(t, string(short.out[:]), "{\"k\"")
	testing.expect_value(t, string(short.err[:]), strings.concatenate({nr.message(.Write, .Rrun), "\n"}, context.temp_allocator))
}

@(private = "file")
Fake_Env :: struct {
	values:          [2][128]u8, // NUL terminated
	present:         [2]bool,
	refuse, swallow: int, // the variable whose writes fail, or succeed unwritten; -1 none
	writes_left:     int, // writes allowed before every later one fails
	made, calls:     int, // templates created, bodies run
	seen:            [2]bool, // the body saw the private value
}

@(private = "file")
fake_slot :: proc(name: cstring) -> int {
	return 0 if string(name) == "TMPDIR" else 1
}

@(private = "file")
fake_write :: proc(f: ^Fake_Env, i: int, value: cstring) -> bool {
	if f.refuse == i || f.writes_left == 0 || (value != nil && len(string(value)) >= len(f.values[i])) {
		return false
	}
	f.writes_left -= 1
	if f.swallow == i {
		return true
	}
	f.values[i] = {}
	f.present[i] = value != nil
	if value != nil {
		copy(f.values[i][:], string(value))
	}
	return true
}

@(private = "file")
fake_env :: proc(f: ^Fake_Env) -> Env {
	return {
		ctx = f,
		mkdtemp = proc(ctx: rawptr, template: [^]u8) -> bool {
			(^Fake_Env)(ctx).made += 1
			return true
		},
		get = proc(ctx: rawptr, name: cstring) -> cstring {
			f := (^Fake_Env)(ctx)
			i := fake_slot(name)
			return cstring(raw_data(f.values[i][:])) if f.present[i] else nil
		},
		set = proc(ctx: rawptr, name, value: cstring) -> bool {
			return fake_write((^Fake_Env)(ctx), fake_slot(name), value)
		},
		unset = proc(ctx: rawptr, name: cstring) -> bool {
			return fake_write((^Fake_Env)(ctx), fake_slot(name), nil)
		},
	}
}

@(private = "file")
fake_body :: proc(ctx: rawptr) {
	f := (^Fake_Env)(ctx)
	f.calls += 1
	wants := [2]string{"/fx/tmp-XXXXXXXX", "/fx/state-XXXXXXXX"}
	for want, i in wants {
		f.seen[i] = f.present[i] && string(cstring(raw_data(f.values[i][:]))) == want
	}
}

@(private = "file")
inherited :: proc(present: bool) -> Fake_Env {
	f := Fake_Env{refuse = -1, swallow = -1, writes_left = 100}
	if present {
		copy(f.values[0][:], "/inherited/tmp")
		copy(f.values[1][:], "/inherited/store")
		f.present = {true, true}
	}
	return f
}

@(test)
the_fixture_runs_nothing_outside_its_private_environment :: proc(t: ^testing.T) {
	// 1024 bytes hold 1023 and the terminator: "/tmp" and "-XXXXXXXX" are 13.
	long: [1011]u8
	for &b in long {
		b = 'a'
	}
	long[0] = '/'
	dst: [1024]u8
	for &b in dst {
		b = 0xff
	}
	testing.expect(t, private_template(dst[:], string(long[:1010]), "/tmp"))
	testing.expect_value(t, dst[1023], 0)
	testing.expect_value(t, len(string(cstring(raw_data(dst[:])))), 1023)
	testing.expect(t, !private_template(dst[:], string(long[:1011]), "/tmp"))
	testing.expect(t, !private_template(dst[:], "relative", "/tmp"))
	testing.expect(t, !private_template(dst[:], "", "/tmp"))
	over := inherited(true)
	ran, restored := with_private_env(fake_env(&over), string(long[:]), fake_body, &over)
	testing.expect(t, !ran && restored)
	testing.expect_value(t, over.made, 0)
	testing.expect_value(t, over.calls, 0)

	for present in ([?]bool{true, false}) {
		healthy := inherited(present)
		before := healthy.values
		ran, restored = with_private_env(fake_env(&healthy), "/fx", fake_body, &healthy)
		testing.expect(t, ran && restored)
		testing.expect_value(t, healthy.calls, 1)
		testing.expect(t, healthy.seen[0] && healthy.seen[1])
		testing.expect(t, healthy.values == before && healthy.present == [2]bool{present, present})
		// Each installation refused, or accepted and not applied.
		for i in 0 ..< 2 {
			for swallow in ([?]bool{false, true}) {
				f := inherited(present)
				if swallow {
					f.swallow = i
				} else {
					f.refuse = i
				}
				ran, restored = with_private_env(fake_env(&f), "/fx", fake_body, &f)
				testing.expect(t, !ran && restored)
				testing.expect_value(t, f.calls, 0)
				testing.expect(t, f.values == before && f.present == [2]bool{present, present})
			}
		}
		// Both installs succeed and every later write fails.
		stuck := inherited(present)
		stuck.writes_left = 2
		ran, restored = with_private_env(fake_env(&stuck), "/fx", fake_body, &stuck)
		testing.expect(t, ran && !restored)
	}
}

// One invocation of a nested pair, with its own context and capture.
@(private = "file")
Nest :: struct {
	seen:       Fault, // owner of out and err: the test
	id:         u64,
	variables:  string,
	inner:      ^Nest, // lifetime: the test frame, nil for the inner one
	replace:    bool, // damage the own receipt before it is read back
	replaced:   bool,
	calls:      int,
	inner_code: int,
	signals:    ^Signal_Scope, // lifetime: the test frame, shared by the pair
	after_inner: Fake_Signals, // the handlers as the inner invocation left them
}

// Signal handlers as the native ones behave: arming and disarming both forget a
// stop.
@(private = "file")
Fake_Signals :: struct {
	arms, disarms:   int,
	pending, refuse: bool,
}

@(private = "file")
fake_signals :: proc(f: ^Fake_Signals) -> Signal_Scope {
	return {
		ctx = f,
		arm = proc(ctx: rawptr) -> bool {
			f := (^Fake_Signals)(ctx)
			f.arms += 1
			f.pending = false
			return !f.refuse
		},
		disarm = proc(ctx: rawptr) {
			f := (^Fake_Signals)(ctx)
			f.disarms += 1
			f.pending = false
		},
	}
}

@(private = "file")
nest_run :: proc(n: ^Nest) -> int {
	tail := []string{"pass", "--variables", n.variables}
	return run_with(.Rrun, tail, {&n.seen, record}, {ctx = n, fixed_id = n.id, after_execute = nest_after}, native_files(), context.allocator, n.signals)
}

@(private = "file")
nest_after :: proc(ctx: rawptr) {
	n := (^Nest)(ctx)
	n.calls += 1
	if n.inner != nil {
		// A stop the outer invocation has seen and not yet acted on.
		f := (^Fake_Signals)(n.signals.ctx)
		f.pending = true
		n.inner_code = nest_run(n.inner)
		n.after_inner = f^
	}
	if !n.replace {
		return
	}
	path := fmt.ctprintf("%s/h-%016x/receipt", string(posix.getenv("NOKO_STATE_DIR")), n.id)
	fd := posix.open(path, {.WRONLY, .NOFOLLOW})
	if fd < 0 {
		return
	}
	junk := "X"
	n.replaced = posix.write(fd, raw_data(junk), uint(len(junk))) == 1
	posix.close(fd)
}

@(test)
nested_invocations_keep_their_own_barrier :: proc(t: ^testing.T) {
	base := string(posix.getenv("NR_FIXTURE"))
	if !testing.expect(t, len(base) > 0, "NR_FIXTURE is required") {
		return
	}
	ran, restored := with_private_env(native_env(), base, nested_barriers, t)
	testing.expect(t, ran, "the private environment was not installed, nothing was invoked")
	testing.expect(t, restored, "the environment was not restored")
}

@(private = "file")
nested_barriers :: proc(ctx: rawptr) {
	t := (^testing.T)(ctx)
	// A hook of the process-wide form, installed around the pair. Both supply
	// their own, so it is never theirs to run.
	prior, prior_ctx := runhost.standalone_after_execute, runhost.standalone_after_execute_ctx
	defer {
		runhost.standalone_after_execute = prior
		runhost.standalone_after_execute_ctx = prior_ctx
	}
	process_wide := 0
	runhost.standalone_after_execute = proc(ctx: rawptr) {(^int)(ctx)^ += 1}
	runhost.standalone_after_execute_ctx = &process_wide // lifetime: this call, restored above
	// Which of the pair replaces its receipt late. The other one still exports.
	for outer_replaces in ([?]bool{false, true}) {
		first: u64 = 101 if !outer_replaces else 303
		handlers: Fake_Signals
		scope := fake_signals(&handlers)
		inner := Nest{id = first + 1, variables = `{"k":"inner"}`, replace = !outer_replaces, signals = &scope}
		outer := Nest{id = first, variables = `{"k":"outer"}`, replace = outer_replaces, inner = &inner, signals = &scope}
		defer {
			delete(inner.seen.out)
			delete(inner.seen.err)
			delete(outer.seen.out)
			delete(outer.seen.err)
		}
		code := nest_run(&outer)
		testing.expect_value(t, outer.calls, 1)
		testing.expect_value(t, inner.calls, 1)
		// Only the owner arms and disarms, also when the inner one is refused.
		testing.expect(t, outer.after_inner.pending, "the nested invocation cleared the pending stop")
		testing.expect_value(t, outer.after_inner.arms, 1)
		testing.expect_value(t, outer.after_inner.disarms, 0)
		testing.expect_value(t, handlers.arms, 1)
		testing.expect_value(t, handlers.disarms, 1)
		testing.expect(t, !scope.armed)
		testing.expect_value(t, process_wide, 0)
		refused, exported := &inner, &outer
		refused_code, exported_code := outer.inner_code, code
		if outer_replaces {
			refused, exported = &outer, &inner
			refused_code, exported_code = code, outer.inner_code
		}
		testing.expect(t, refused.replaced && !exported.replaced)
		testing.expect_value(t, refused_code, 1)
		testing.expect_value(t, len(refused.seen.out), 0)
		testing.expect_value(t, exported_code, 0)
		testing.expect_value(t, string(exported.seen.out[:]), "{\"k\":\"outer\"}\n" if exported == &outer else "{\"k\":\"inner\"}\n")
	}
	borrowed_and_refused_scopes(t)
}

// A borrowed scope is left armed by an invocation that fails, and an owner whose
// arming fails does no work.
@(private = "file")
borrowed_and_refused_scopes :: proc(t: ^testing.T) {
	Row :: struct {borrowed: bool, opens: int}
	for row in ([?]Row{{borrowed = true, opens = 1}, {borrowed = false, opens = 0}}) {
		handlers := Fake_Signals{refuse = !row.borrowed, pending = row.borrowed}
		scope := fake_signals(&handlers)
		scope.armed = row.borrowed
		f := Fault{open_taken = true}
		defer {
			delete(f.out)
			delete(f.err)
		}
		tail := []string{"pass", "--variables", `{"k":1}`}
		code := run_with(.Rrun, tail, {&f, record}, {ctx = &f, admitted = launched}, fault_files(&f), context.allocator, &scope)
		testing.expect_value(t, code, nr.exit_code(.Storage))
		testing.expect_value(t, f.opens, row.opens)
		testing.expect_value(t, f.launches, 0)
		testing.expect_value(t, handlers.arms, 0 if row.borrowed else 1)
		testing.expect_value(t, handlers.disarms, 0)
		testing.expect_value(t, handlers.pending, row.borrowed)
		testing.expect_value(t, scope.armed, row.borrowed)
		// The refused open left a file another writer owns; the fixture removes
		// its private tree.
	}
}
