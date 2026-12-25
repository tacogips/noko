#+build darwin
// Package gitstep_local runs git for the two git step operations: repository
// admission, the commit effect and the push effect
// (docs/migration/noko-git-steps.md sections 6, 7 and 9). Every git child runs
// through commandrun; every decision is a procedure of package gitstep.
package gitstep_local

import "core:mem"
import "core:strings"
import "core:time"
import cr "../../commandrun"
import gs ".."

Cut      :: enum u8 {Before_Update, After_Update, Index_Compared, Refs_Held, After_Sync, Before_Send, After_Send}
// nil in production. The check driver stops or pauses the process here.
Cut_Hook :: #type proc "contextless" (at: Cut)
Env      :: struct {home, path, ssh_auth_sock, xdg_config_home, gh_config_dir: string}

// One environment variable of a git child.
@(private)
Env_Pair :: cr.Env_Entry

// Every string is borrowed for one call.
Host :: struct {
	guard, git, repo: string,
	env:       Env,
	cancelled: cr.Cancel_Check,
	ctx:       rawptr,
	cut:       Cut_Hook,
	// nil in production. The check driver shortens a write of an index copy.
	write:     Write_Once, // called with ctx
	a:         mem.Allocator, // thread safe; all of it is freed before return
}

Attempt :: struct {token: string, repeated: bool, now_s: i64}
Outcome :: enum u8 {Done, Refused, Lost, Not_Launched, Stopped}

// One call of commit, push or preflight.
@(private)
Run :: struct {
	h:       ^Host, // lifetime: the caller's, for the whole call
	a:       mem.Allocator, // the arena of the call
	begun:   time.Tick,
	started: bool, // a git child of this step ran
	// nil in production. local_test.odin changes a file while it is being read.
	probe:     File_Probe,
	probe_ctx: rawptr, // lifetime: the test's, for the whole call
	write:     Write_Once, // Host.write
	write_ctx: rawptr, // lifetime: the Host's ctx
}

// Settle ignores cancel and has its own limit; it is used once an update or a
// send has begun.
@(private)
Mode :: enum u8 {Normal, Settle}

@(private)
Git_Status :: enum u8 {Ok, Exit, Cancelled, Timeout, Lost, Not_Launched, Overflow}

@(private)
Git_End :: struct {status: Git_Status, code: int, out: []u8}

@(private)
Sink_State :: struct {buf: [dynamic]u8, overflow: bool}

@(private)
sink :: proc(ctx: rawptr, data: []u8) {
	s := (^Sink_State)(ctx)
	if s.overflow {return}
	if len(data) > gs.MAX_OUTPUT - len(s.buf) {
		s.overflow = true
		return
	}
	if _, err := append(&s.buf, ..data); err != nil {s.overflow = true}
}

// The eleven settings every git call starts with.
@(private)
SETTINGS := [?]string{
	"core.hooksPath=/dev/null", "core.fsmonitor=false", "core.splitIndex=false", "core.untrackedCache=false",
	"core.attributesFile=/dev/null", "core.askPass=", "credential.interactive=never", "gc.auto=0",
	"maintenance.auto=false", "protocol.allow=never", "core.logAllRefUpdates=true",
}

@(private)
parent_of :: proc(path: string) -> string {
	at := strings.last_index_byte(path, '/')
	if at <= 0 {return "/"}
	return path[:at]
}

// Sets one variable, replacing an entry of the same name.
@(private)
env_set :: proc(env: ^[dynamic]cr.Env_Entry, name, value: string) -> bool {
	for &e in env {
		if e.name == name {
			e.value = value
			return true
		}
	}
	_, err := append(env, cr.Env_Entry{name, value})
	return err == nil
}

// The exact environment of a git child; nothing is inherited.
@(private)
base_env :: proc(r: ^Run) -> (env: [dynamic]cr.Env_Entry, ok: bool) {
	env = make([dynamic]cr.Env_Entry, r.a)
	pairs := [?]cr.Env_Entry{
		{"PATH", "/usr/bin:/bin"}, {"HOME", "/var/empty"}, {"LC_ALL", "C"}, {"GIT_CONFIG_NOSYSTEM", "1"},
		{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_ATTR_NOSYSTEM", "1"}, {"GIT_TERMINAL_PROMPT", "0"},
		{"GIT_OPTIONAL_LOCKS", "0"}, {"GIT_LITERAL_PATHSPECS", "1"}, {"GIT_NO_REPLACE_OBJECTS", "1"},
		{"GIT_GRAFT_FILE", "/dev/null"}, {"GIT_PAGER", "cat"}, {"GIT_CEILING_DIRECTORIES", parent_of(r.h.repo)},
	}
	if _, err := append(&env, ..pairs[:]); err != nil {return env, false}
	return env, true
}

// Runs git in the repository. args follow the settings; env is the whole
// environment of the child.
@(private)
git_run_env :: proc(r: ^Run, args: []string, stdin: []u8, env: []cr.Env_Entry, mode: Mode) -> Git_End {
	limit_ms := u64(gs.SETTLE_MS)
	cancelled := cr.Cancel_Check(nil)
	if mode == .Normal {
		spent := i64(time.duration_milliseconds(time.tick_since(r.begun)))
		if spent >= gs.STEP_MS {return {status = .Timeout}}
		limit_ms = u64(i64(gs.STEP_MS) - spent)
		cancelled = r.h.cancelled
	}
	argv, aerr := make([dynamic]string, r.a)
	if aerr != nil {return {status = .Not_Launched}}
	if _, err := append(&argv, r.h.git); err != nil {return {status = .Not_Launched}}
	for setting in SETTINGS {
		if _, err := append(&argv, "-c", setting); err != nil {return {status = .Not_Launched}}
	}
	if _, err := append(&argv, ..args); err != nil {return {status = .Not_Launched}}
	capture, cerr := new(cr.Capture, r.a)
	state, serr := new(Sink_State, r.a)
	if cerr != nil || serr != nil {return {status = .Not_Launched}}
	state.buf.allocator = r.a
	capture.sink, capture.sink_ctx = sink, state
	end, status := cr.run(
		r.h.guard,
		{argv = argv[:], cwd = r.h.repo, env = env, stdin = stdin},
		{timeout_ms = limit_ms, grace_ms = cr.DEFAULT_GRACE_MS, hello_ms = cr.DEFAULT_HELLO_MS},
		cancelled, r.h.ctx, capture, r.a,
	)
	switch status {
	case .Not_Launched: return {status = .Not_Launched}
	case .Cancelled:
		r.started = true
		return {status = .Cancelled}
	case .Lost:
		r.started = true
		return {status = .Lost}
	case .Ended:
	}
	if end.kind == .Spawn_Failed {return {status = .Not_Launched}}
	r.started = true
	if end.kind == .Timed_Out {return {status = .Timeout}}
	if end.kind == .Signalled {return {status = .Lost}}
	if state.overflow {return {status = .Overflow}}
	if end.code != 0 {return {status = .Exit, code = int(end.code), out = state.buf[:]}}
	return {status = .Ok, out = state.buf[:]}
}

// git_run_env with the base environment and the given additions.
@(private)
git_run :: proc(r: ^Run, args: []string, stdin: []u8, extra: []cr.Env_Entry, mode: Mode) -> Git_End {
	env, ok := base_env(r)
	if !ok {return {status = .Not_Launched}}
	for e in extra {
		if !env_set(&env, e.name, e.value) {return {status = .Not_Launched}}
	}
	return git_run_env(r, args, stdin, env[:], mode)
}

// Why a step cannot go on. The zero value means it can.
@(private)
Stop_Kind :: enum u8 {Go, Refuse, Lost, Stopped, Not_Launched}

@(private)
Problem :: struct {kind: Stop_Kind, reason: gs.Reason}

@(private)
refuse :: proc(reason: gs.Reason) -> Problem {
	return {.Refuse, reason}
}

// The problem of a git call that had to succeed.
@(private)
check :: proc(end: Git_End) -> Problem {
	switch end.status {
	case .Ok:           return {}
	case .Exit:         return {.Refuse, .Git}
	case .Cancelled:    return {kind = .Stopped}
	case .Timeout:      return {.Refuse, .Timeout}
	case .Lost:         return {kind = .Lost}
	case .Not_Launched: return {kind = .Not_Launched}
	case .Overflow:     return {.Refuse, .Git}
	}
	return {kind = .Lost}
}

// The end of a step that did not succeed. known says that reconciliation has
// established what earlier attempts did; until then a repeated attempt cannot
// report a definite failure. updating says that an update or send has begun.
@(private)
finish :: proc(r: ^Run, at: Attempt, op: gs.Op, p: Problem, known, updating: bool, out: []u8, commit := "") -> (int, Outcome) {
	reason := p.reason
	switch p.kind {
	case .Go, .Lost:
		return 0, .Lost
	case .Stopped:
		return 0, .Stopped
	case .Not_Launched:
		if !r.started && !at.repeated {return 0, .Not_Launched}
		reason = .Git
	case .Refuse:
	}
	if reason == .Memory {
		if !r.started && !at.repeated {return 0, .Not_Launched}
		if at.repeated || updating {return 0, .Lost}
		reason = .Git
	}
	if at.repeated && !known {return 0, .Lost}
	n, ok := gs.render_failure(out, op, reason, commit)
	if !ok {return 0, .Lost}
	return n, .Refused
}

@(private)
cancel_seen :: proc(r: ^Run) -> bool {
	return r.h.cancelled != nil && r.h.cancelled(r.h.ctx)
}

@(private)
at_cut :: proc(r: ^Run, point: Cut) {
	if r.h.cut != nil {r.h.cut(point)}
}

@(private)
start_tick :: proc() -> time.Tick {
	return time.tick_now()
}
