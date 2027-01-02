package workflowhttp

// The effect sequence of `noko workflow run --http`:
//   usage -> plan -> access -> binding -> nodes -> signals -> credential ->
//   run -> wipe -> disarm -> usage line -> answer.
// Nothing is read from the credential descriptor before the whole plan, every
// agent node and the exact provider, model and base have been accepted.

import "core:c"
import "core:mem"
import "core:sys/posix"
import fr "../flowrun"
import "../flowusage"
import "../httpturns"

// Every outside effect of the command. Tests replace the table.
Host :: struct {
	ctx:      rawptr,
	snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot,
	write:    proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool,
	check:    proc(ctx: rawptr, req: Request) -> httpturns.Verdict,
	fd_open:  proc(ctx: rawptr, fd: i32) -> bool,
	arm:      proc(ctx: rawptr) -> bool,
	disarm:   proc(ctx: rawptr),
	// Reads the credential to its end and closes the descriptor in every case.
	secret:   proc(ctx: rawptr, fd: i32, buf: []u8, deadline_ms: u64) -> (n: int, ok: bool),
	stopped:  proc(ctx: rawptr) -> bool,
	now_ms:   proc(ctx: rawptr) -> u64,
	run:      proc(ctx: rawptr, plan: ^fr.Plan, cfg: fr.Run_Config, g: Grant, credential: string, revoke_fd: i32, a: mem.Allocator) -> fr.Run_Result,
}

// Host.run for a caller that also takes the nodes bound before the key was read.
@(private)
Bound_Run :: #type proc(ctx: rawptr, plan: ^fr.Plan, bound: ^Bound, cfg: fr.Run_Config, g: Grant, credential: string, revoke_fd: i32, a: mem.Allocator) -> fr.Run_Result

@(private)
refuse :: proc(h: Host, code: fr.Code) -> int {
	buf: [64]u8
	n := copy(buf[:], fr.PREFIX)
	n += copy(buf[n:len(buf) - 1], fr.code_text(code))
	buf[n] = '\n'
	_ = h.write(h.ctx, .Err, string(buf[:n + 1]))
	return fr.exit_code(code)
}

execute :: proc(tail: []string, h: Host, a: mem.Allocator) -> int {
	return execute_with(tail, h, nil, a)
}

// execute. A non-nil bound_run is called in place of h.run.
@(private)
execute_with :: proc(tail: []string, h: Host, bound_run: Bound_Run, a: mem.Allocator, completed: ^bool = nil) -> int {
	req, ok := decide(tail)
	if !ok {
		return refuse(h, .Usage)
	}
	if req.help {
		return 0 if h.write(h.ctx, .Out, HELP_TEXT) else refuse(h, .Write_Failed)
	}
	snap := h.snapshot(h.ctx, req.path, a)
	switch snap.status {
	case .Ok:
	case .Io:            return refuse(h, .Io)
	case .Limit:         return refuse(h, .Limit)
	case .Out_Of_Memory: return refuse(h, .Out_Of_Memory)
	}
	plan, code := fr.plan_compile(snap.bytes, a)
	mem.zero_explicit(raw_data(snap.backing), len(snap.backing))
	delete(snap.backing, a)
	if code != .None {
		return refuse(h, code)
	}
	defer fr.plan_release(&plan)
	if r := fr.turns_access_check(plan); r.refused {
		buf: [512]u8
		text := fr.access_refusal_text(buf[:], r)
		if text != "" {
			_ = h.write(h.ctx, .Err, fr.PREFIX) && h.write(h.ctx, .Err, text) && h.write(h.ctx, .Err, "\n")
			return fr.exit_code(.Access_Unsupported)
		}
		return refuse(h, .Access_Unsupported)
	}
	if plan.agents == 0 {
		return refuse(h, .Denied)
	}
	switch h.check(h.ctx, req) {
	case .Ok:
	case .Public_Unavailable:
		return refuse(h, .Denied)
	case .Unknown_Provider, .Provider_Mismatch, .Model_Mismatch, .Model_Invalid, .Endpoint_Mismatch, .Endpoint_Invalid:
		return refuse(h, .Usage)
	}
	if !h.fd_open(h.ctx, req.credential_fd) || (req.revoke_fd >= 0 && !h.fd_open(h.ctx, req.revoke_fd)) {
		return refuse(h, .Usage)
	}
	// Every node is bound before the one-use key is touched.
	// lifetime: `bound` borrows `plan` and argv, and run_armed joins every worker.
	bound: Bound
	if bcode := bind_plan(plan, Grant{req.provider, req.model, req.endpoint}, &bound); bcode != .None {
		return refuse(h, bcode)
	}

	collector: ^fr.Usage_Collector
	if req.usage {
		got, err := new(fr.Usage_Collector, a)
		if err != nil {
			return refuse(h, .Out_Of_Memory)
		}
		collector = got
	}
	defer if collector != nil { free(collector, a) }

	res, rcode := run_armed(h, bound_run, req, plan, &bound, collector, a)
	defer fr.run_result_release(&res)
	fr.note_joined_completion(completed, &res)
	if rcode != .None {
		return refuse(h, rcode)
	}
	if collector != nil {
		line_buf: [flowusage.MAX_LINE]u8
		line, ucode := flowusage.summary_line(collector, RUN_ID, line_buf[:], a)
		if ucode != .None {
			return refuse(h, ucode)
		}
		if !h.write(h.ctx, .Err, line) {
			return refuse(h, .Write_Failed)
		}
	}
	if !h.write(h.ctx, .Out, string(fr.result_bytes(&res))) || !h.write(h.ctx, .Out, "\n") {
		return refuse(h, .Write_Failed)
	}
	return 0
}

// lifetime: `secret` is the only copy of the credential outside the turn that
// uses it. Every worker is joined inside the run, so nothing borrows it after.
@(private)
run_armed :: proc(h: Host, bound_run: Bound_Run, req: Request, plan: ^fr.Plan, bound: ^Bound, collector: ^fr.Usage_Collector, a: mem.Allocator) -> (res: fr.Run_Result, code: fr.Code) {
	if !h.arm(h.ctx) {
		return {a = a}, .Io
	}
	defer h.disarm(h.ctx)
	secret: [httpturns.MAX_CREDENTIAL_BYTES + 1]u8
	defer mem.zero_explicit(raw_data(secret[:]), len(secret))
	start := h.now_ms(h.ctx)
	n, ok := h.secret(h.ctx, req.credential_fd, secret[:], start + req.deadline_ms)
	// A stop that arrived with or just after the key still prevents the run.
	if ok && h.stopped(h.ctx) {
		return {a = a}, .Cancelled
	}
	if !ok {
		if h.stopped(h.ctx) {
			return {a = a}, .Cancelled
		}
		return {a = a}, .Timeout if h.now_ms(h.ctx) >= start + req.deadline_ms else .Usage
	}
	left := start + req.deadline_ms
	now := h.now_ms(h.ctx)
	if now >= left {
		return {a = a}, .Timeout
	}
	cfg := fr.Run_Config{run_id = RUN_ID, max_steps = req.max_steps, deadline_ms = left - now, usage = collector}
	g := Grant{req.provider, req.model, req.endpoint}
	out: fr.Run_Result
	if bound_run != nil {
		out = bound_run(h.ctx, plan, bound, cfg, g, string(secret[:n]), req.revoke_fd, a)
	} else {
		out = h.run(h.ctx, plan, cfg, g, string(secret[:n]), req.revoke_fd, a)
	}
	return out, out.code
}

@(private)
host_check :: proc(ctx: rawptr, req: Request) -> httpturns.Verdict {
	return httpturns.check_binding(req.route, req.provider, req.grant_provider, req.model, req.grant_model, req.endpoint, req.grant_endpoint, .Public)
}

@(private)
host_fd_open :: proc(ctx: rawptr, fd: i32) -> bool {
	return posix.fcntl(posix.FD(fd), .GETFD) >= 0
}

// The one owner of the descriptors the process inherited. Only the command
// thread writes it. Workers poll `revoke` during the run, and it is closed
// after execute returned, which is after they were joined.
@(private)
Native :: struct {
	credential: i32, // negative once closed, or never inherited
	revoke:     httpturns.Fd_Probe, // negative without a revocation pipe
	stopped:    bool, // latched: a signal or a revocation
}

// Takes ownership before anything else is opened, so a number that was not
// inherited is never closed later.
@(private)
native_claim :: proc(tail: []string) -> Native {
	n := Native{credential = -1, revoke = {fd = -1}}
	req, ok := decide(tail)
	if !ok || req.help {
		return n
	}
	if host_fd_open(nil, req.credential_fd) {
		n.credential = req.credential_fd
	}
	if req.revoke_fd >= 0 && host_fd_open(nil, req.revoke_fd) {
		n.revoke.fd = c.int(req.revoke_fd)
	}
	return n
}

@(private)
native_release :: proc(n: ^Native) {
	if n.credential >= 0 {
		posix.close(posix.FD(n.credential))
		n.credential = -1
	}
	httpturns.fd_close(&n.revoke)
}

// Also the poll callback of the credential read, so a signal or a revocation
// ends the wait for a writer that sends nothing.
@(private)
host_stopped :: proc(ctx: rawptr) -> bool {
	n := (^Native)(ctx)
	if !n.stopped && (fr.native_signalled() || (n.revoke.fd >= 0 && httpturns.fd_revoked(&n.revoke))) {
		n.stopped = true
	}
	return n.stopped
}

@(private)
host_now :: proc(ctx: rawptr) -> u64 {
	return fr.native_now_ms()
}

@(private)
host_secret :: proc(ctx: rawptr, fd: i32, buf: []u8, deadline_ms: u64) -> (n: int, ok: bool) {
	owner := (^Native)(ctx)
	n, ok = httpturns.read_credential(c.int(fd), buf, ctx, host_stopped, host_now, deadline_ms)
	posix.close(posix.FD(fd))
	if owner.credential == fd {
		owner.credential = -1
	}
	return n, ok
}

@(private)
host_never_revoked :: proc(ctx: rawptr) -> bool {
	return false
}

// lifetime: the Native of ctx is on the frame of the command, which outlives
// every worker. Workers only poll its revocation descriptor.
@(private)
host_run_bound :: proc(ctx: rawptr, plan: ^fr.Plan, bound: ^Bound, cfg: fr.Run_Config, g: Grant, credential: string, revoke_fd: i32, a: mem.Allocator) -> fr.Run_Result {
	revoke := httpturns.Revoke{revoked = host_never_revoked}
	if revoke_fd >= 0 {
		revoke = {ctx = &(^Native)(ctx).revoke, revoked = httpturns.fd_revoked}
	}
	return run_native_bound(plan, bound, cfg, g, credential, revoke, a)
}

// lifetime: n is the caller's and outlives every use of the table.
@(private)
native_host :: proc(n: ^Native) -> Host {
	return Host {
		ctx      = n,
		snapshot = proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot { return fr.native_snapshot(path, a) },
		write    = proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool { return fr.native_write(stream, data) },
		check    = host_check,
		fd_open  = host_fd_open,
		arm      = proc(ctx: rawptr) -> bool { return fr.native_arm() },
		disarm   = proc(ctx: rawptr) { fr.native_disarm() },
		secret   = host_secret,
		stopped  = host_stopped,
		now_ms   = host_now,
	}
}

// `tail` is argv after `workflow run`.
process_main :: proc(tail: []string, completed: ^bool = nil) -> int {
	fr.native_ignore_sigpipe()
	native := native_claim(tail)
	defer native_release(&native)
	return execute_with(tail, native_host(&native), host_run_bound, context.allocator, completed)
}
