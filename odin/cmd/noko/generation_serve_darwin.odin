#+build darwin
package main

// Generation mode of `noko workflow serve`:
//
//   noko workflow serve --generation G --runtime N --store ROOT
//
// A trusted parent owns one local reader. It starts this process with private
// stdin and stdout pipes, sends the launch bearer as the first line and keeps
// stdin open as the control channel. The decisions live in odin/servingadmission.
// This file owns the pipes, the listener, the deadlines and one worker thread.
//
// The thread that runs main is the control owner. It applies control lines,
// publishes ACKs, enforces every deadline and decides when to start the next
// transport call. The worker runs exactly one pinned transport call at a time and
// reaches the shared state only through the gates below, each under one mutex
// and each preceded by a drain of control bytes already in the pipe. Only
// nonblocking, bounded pipe operations run under the mutex, never the transport
// or the store read. The design is docs/migration/noko-service-generation.md.

import "core:c"
import "core:mem"
import "core:net"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import rs "../../runtimesession"
import sa "../../servingadmission"
import gql "../../../vendor/odin-graphql/graphql"
import "../../../vendor/odin-graphql/graphql/transport"

foreign import gen_libc "system:c"

Gen_Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign gen_libc {
	@(link_name = "poll")
	gen_poll :: proc(fds: ^Gen_Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(link_name = "read")
	gen_read_fd :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "write")
	gen_write_fd :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(link_name = "lseek")
	gen_lseek :: proc(fd: c.int, offset: i64, whence: c.int) -> i64 ---
	@(link_name = "isatty")
	gen_isatty :: proc(fd: c.int) -> c.int ---
	@(link_name = "__error")
	gen_errno :: proc() -> ^c.int ---
	@(link_name = "_exit")
	gen_exit :: proc(code: c.int) ---
}

GEN_POLLIN :: c.short(0x1)
GEN_POLLOUT :: c.short(0x4)
GEN_POLLBAD :: c.short(0x8 | 0x20) // POLLERR, POLLNVAL

GEN_MAX_CALLS :: 16
GEN_MAX_CONTROLS :: 64
GEN_MAX_OUT :: 12 * 1024
GEN_MAX_STALE_NOTES :: 32
GEN_BOOT_NS :: u64(5) * 1_000_000_000
GEN_PARTIAL_NS :: u64(5) * 1_000_000_000
// The pinned transport waits up to 5 seconds per IO. The call limit adds a
// scheduling margin so a silent peer ends through the transport first.
GEN_CALL_NS :: u64(5_500) * 1_000_000
GEN_TOTAL_NS :: u64(60) * 1_000_000_000
GEN_DRAIN_NS :: u64(1) * 1_000_000_000

GEN_USAGE :: "usage: noko workflow serve --generation G --runtime N --store ROOT\n"
GEN_HELP :: `usage: noko workflow serve --generation G --runtime N --store ROOT
Serve the confirmed session receipt of run N on 127.0.0.1 over GraphQL for one
trusted parent. G is a positive decimal generation that the parent never reuses
and ROOT an absolute private store. stdin and stdout must be private pipes.
stdin carries 64 lowercase hex characters and one LF, then stays open for
control lines. stdout receives READY G PORT once, QUEUED G K for each request
and ACK G R STATE RUNNING QUEUED for each acknowledged control. Controls are
CLOSE G R [S], CONFIRM G R, OPEN G R and RETIRE G. A request sends
"Authorization: Bearer <secret>" and "X-Noko-Generation: G". RETIRE or the end of
stdin revokes the generation for good. At most 16 requests and 64 controls are
served within 60 seconds. Nothing launches, resumes, repairs or writes a run.
Query: { sessionStatus { sessionId revision terminal { cause } } }
`

Generation_Serve_Options :: struct {
	generation: u64,
	run_id:     u64,
	root:       string, // borrowed from argv
}

// Match the borrowed tail literally: `--generation G --runtime N --store ROOT`,
// or `--generation --help`. Anything else is invalid.
generation_serve_parse :: proc(tail: []string) -> (opts: Generation_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--generation" && tail[1] == "--help" { return {}, true, true }
	if len(tail) != 6 || tail[0] != "--generation" || tail[2] != "--runtime" || tail[4] != "--store" { return {}, false, false }
	generation, g_ok := sa.parse_u64(tail[1])
	run_id, id_ok := runhost.canonical_run_id(tail[3])
	if !g_ok || !id_ok || !runhost.root_spelling_ok(tail[5]) { return {}, false, false }
	return Generation_Serve_Options{generation = generation, run_id = run_id, root = tail[5]}, false, true
}

// Everything the control owner and the worker share. Keep it at a stable address
// until the worker is joined. Every field below mu is guarded by mu, except the
// launch operands which never change after setup.
Gen_Serve :: struct {
	mu:            sync.Mutex,
	st:            sa.State,
	conn:          Runtime_Server, // fresh for each transport call
	token:         [CATALOG_SERVE_TOKEN_BYTES]u8,
	authority:     [32]u8,
	authority_len: int,
	listener:      net.TCP_Socket,
	generation:    u64,
	root:          string,
	run_id:        u64,
	inner_read:    Runtime_Read_Proc,
	inner_ctx:     rawptr,
	in_fd:         c.int,
	out_fd:        c.int,
	start:         time.Tick,
	fixed_clock:   bool, // tests only: use clock instead of the monotonic tick
	clock:         u64,
	inbuf:         [sa.MAX_LINE]u8,
	inlen:         int,
	pending:       bool, // a partial control line is waiting
	partial_since: u64,
	controls:      int,
	out_bytes:     int,
	stale_notes:   int,
	eof:           bool,
	failed:        bool,
	code:          int,
	reason:        string,
	// The one worker and the call it runs.
	worker:        ^thread.Thread,
	calls:         int,
	ordinal:       u64,
	call_started:  u64,
	// Counters of the gates, read by tests and by nothing else.
	executes:      int,
	reads:         int,
	// Set only by the console variant. Both stay nil for the receipt reader.
	console:       rawptr,
	executor:      transport.Execute_Proc,
}

gen_clock :: proc(g: ^Gen_Serve) -> u64 {
	if g.fixed_clock { return g.clock }
	return u64(time.tick_since(g.start))
}

// Record the first failure and revoke the generation. Call with mu held.
gen_fail_locked :: proc(g: ^Gen_Serve, reason: string, code: int) {
	if !g.failed {
		g.failed = true
		g.reason = reason
		g.code = code
	}
	sa.retire(&g.st)
}

// Publish one whole line by a single nonblocking write. It refuses a broken or
// full pipe, an exhausted output budget and a short write. Call with mu held.
gen_emit_locked :: proc(g: ^Gen_Serve, data: []u8) -> bool {
	if len(data) == 0 || g.out_bytes + len(data) > GEN_MAX_OUT { return false }
	pfd := Gen_Pollfd{fd = g.out_fd, events = GEN_POLLOUT}
	if gen_poll(&pfd, 1, 0) != 1 || pfd.revents != GEN_POLLOUT { return false }
	if gen_write_fd(g.out_fd, raw_data(data), uint(len(data))) != len(data) { return false }
	g.out_bytes += len(data)
	return true
}

// Apply every complete control line in inbuf. Call with mu held.
gen_lines_locked :: proc(g: ^Gen_Serve, was_empty: bool) {
	consumed := false
	for !g.failed {
		lf := -1
		for i in 0 ..< g.inlen {
			if g.inbuf[i] == '\n' {
				lf = i
				break
			}
		}
		if lf < 0 {
			if g.inlen >= len(g.inbuf) { gen_fail_locked(g, "control", 1) }
			break
		}
		g.controls += 1
		if g.controls > GEN_MAX_CONTROLS {
			gen_fail_locked(g, "control", 1)
			break
		}
		parsed, parsed_ok := sa.parse_control(string(g.inbuf[:lf]))
		if !parsed_ok {
			gen_fail_locked(g, "control", 1)
			break
		}
		effect := sa.control(&g.st, parsed, gen_clock(g))
		rest := g.inlen - (lf + 1)
		copy(g.inbuf[:rest], g.inbuf[lf + 1:g.inlen])
		g.inlen = rest
		consumed = true
		switch effect.outcome {
		case .Ack:
			line: [sa.MAX_LINE]u8
			n := sa.format_ack(line[:], g.generation, effect)
			if n == 0 || !gen_emit_locked(g, line[:n]) { gen_fail_locked(g, "output", 1) }
		case .Stale:
			if g.stale_notes < GEN_MAX_STALE_NOTES {
				g.stale_notes += 1
				_ = pdfcli.write_all(.Err, "STALE\n")
			}
		case .Retired, .Ignored:
		}
	}
	if g.inlen == 0 {
		g.pending = false
	} else if was_empty || consumed {
		g.pending = true
		g.partial_since = gen_clock(g)
	}
}

// Read and apply the control bytes that are already available. It never
// blocks. A clean end of input at a line boundary revokes the generation, an
// end inside a line fails. Call with mu held.
gen_pump_locked :: proc(g: ^Gen_Serve) {
	for !g.eof && !g.failed {
		pfd := Gen_Pollfd{fd = g.in_fd, events = GEN_POLLIN}
		ready := gen_poll(&pfd, 1, 0)
		if ready < 0 {
			if gen_errno()^ == c.int(posix.Errno.EINTR) { continue }
			gen_fail_locked(g, "control", 1)
			return
		}
		if ready == 0 { return }
		if pfd.revents & GEN_POLLBAD != 0 {
			gen_fail_locked(g, "control", 1)
			return
		}
		got := gen_read_fd(g.in_fd, &g.inbuf[g.inlen], uint(len(g.inbuf) - g.inlen))
		if got < 0 {
			err := gen_errno()^
			if err == c.int(posix.Errno.EINTR) || err == c.int(posix.Errno.EAGAIN) { continue }
			gen_fail_locked(g, "control", 1)
			return
		}
		if got == 0 {
			if g.inlen != 0 {
				gen_fail_locked(g, "control", 1)
			} else {
				g.eof = true
				sa.retire(&g.st)
			}
			return
		}
		was_empty := g.inlen == 0
		g.inlen += got
		gen_lines_locked(g, was_empty)
	}
}

// Exactly one X-Noko-Generation header with a canonical positive decimal.
gen_header_generation :: proc(headers: []transport.Header) -> (u64, bool) {
	count := 0
	value: string
	for header in headers {
		if catalog_serve_fold_equal(header.name, "x-noko-generation") {
			count += 1
			value = header.value
		}
	}
	if count != 1 { return 0, false }
	return sa.parse_u64(value)
}

// Identify: the full bearer and Host contract, then the named generation, then
// the one queue slot. The private QUEUED line is published before the request
// body is read, so a parent can observe the exact moment of admission.
gen_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	g := cast(^Gen_Serve)ctx
	if g == nil || g.authority_len == 0 { return nil, false }
	if !serve_bearer_ok(headers, string(g.authority[:g.authority_len]), &g.token) { return nil, false }
	named, named_ok := gen_header_generation(headers)
	if !named_ok { return nil, false }
	sync.mutex_lock(&g.mu)
	defer sync.mutex_unlock(&g.mu)
	gen_pump_locked(g)
	if g.failed || named != g.generation { return nil, false }
	if !sa.queue(&g.st, named, g.ordinal, gen_clock(g)) { return nil, false }
	if !rs.rs_identify(&g.conn.session, true) {
		_ = sa.finish(&g.st, g.generation, g.ordinal)
		return nil, false
	}
	line: [sa.MAX_LINE]u8
	n := sa.format_queued(line[:], g.generation, g.ordinal)
	if n == 0 || !gen_emit_locked(g, line[:n]) {
		gen_fail_locked(g, "output", 1)
		_ = sa.finish(&g.st, g.generation, g.ordinal)
		return nil, false
	}
	return runtime_principal(&g.conn), true
}

// Execute: the start gate after the body is read. A foreign or missing
// principal, a retired or closed generation and a stale ticket are denied before
// the engine runs. Otherwise the production executor runs once.
gen_execute :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	g := cast(^Gen_Serve)ctx
	if g == nil || principal == nil || principal != runtime_principal(&g.conn) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	sync.mutex_lock(&g.mu)
	gen_pump_locked(g)
	started := !g.failed && sa.start(&g.st, g.generation, g.ordinal, gen_clock(g))
	if started { g.executes += 1 }
	sync.mutex_unlock(&g.mu)
	if !started { return gql.error_response(.Unauthenticated, allocator = allocator), .None }
	return runtime_server_execute_proc(&g.conn, principal, body, limits, allocator)
}

// The read gate behind the confirmed read callback. The grant is the
// linearization point. The store read itself runs outside the mutex.
gen_read :: proc(ctx: rawptr, root: string, id: u64) -> (runhost.Session_Status, bool) {
	g := cast(^Gen_Serve)ctx
	if g == nil || g.inner_read == nil { return {}, false }
	sync.mutex_lock(&g.mu)
	gen_pump_locked(g)
	granted := !g.failed && sa.read(&g.st, g.generation, g.ordinal)
	if granted { g.reads += 1 }
	sync.mutex_unlock(&g.mu)
	if !granted { return {}, false }
	return g.inner_read(g.inner_ctx, root, id)
}

// The call ended: settle a granted read, finish the wrapper and release the
// slot of exactly this generation and ticket, on every path.
gen_call_end :: proc(g: ^Gen_Serve, serr: transport.Serve_Error) {
	sync.mutex_lock(&g.mu)
	defer sync.mutex_unlock(&g.mu)
	if g.conn.session.read == .Granted { _ = rs.rs_settle(&g.conn.session, false) }
	fatal := serr != .None && serr != .Io
	_ = rs.rs_finish(&g.conn.session, !fatal)
	_ = sa.finish(&g.st, g.generation, g.ordinal)
	if fatal { gen_fail_locked(g, "serve", 1) }
}

gen_worker :: proc(t: ^thread.Thread) {
	g := cast(^Gen_Serve)t.data
	execute: transport.Execute_Proc = gen_execute
	if g.executor != nil { execute = g.executor }
	_, serr := transport.serve_one_with_executor(g.listener, execute, rawptr(g),gen_identify, rawptr(g), runtime_limits(), context.allocator)
	gen_call_end(g, serr)
}

// Release the finished call's wrapper in the order it dictates. The shared
// listener stays with the caller.
gen_conn_release :: proc(g: ^Gen_Serve) {
	_ = rs.rs_stop(&g.conn.session)
	for _ in 0 ..< 4 {
		if !rs.rs_release(&g.conn.session) { break }
	}
	g.conn.schema = {}
}

// Prepare a fresh Runtime_Server and wrapper for the next call and start the
// worker. A failure here revokes the generation. Control owner only.
gen_start_call :: proc(g: ^Gen_Serve) -> bool {
	sync.mutex_lock(&g.mu)
	g.calls += 1
	g.ordinal = u64(g.calls)
	g.call_started = gen_clock(g)
	prepared := runtime_server_init(&g.conn, g.root, g.run_id, gen_read, rawptr(g)) &&
		rs.rs_prepare(&g.conn.session, true) && rs.rs_bind(&g.conn.session, true) && rs.rs_begin(&g.conn.session)
	if !prepared { gen_fail_locked(g, "serve", 1) }
	sync.mutex_unlock(&g.mu)
	if !prepared { return false }
	worker := thread.create(gen_worker)
	if worker == nil {
		sync.mutex_lock(&g.mu)
		gen_fail_locked(g, "serve", 1)
		sync.mutex_unlock(&g.mu)
		return false
	}
	worker.data = g
	g.worker = worker
	thread.start(worker)
	return true
}

gen_fail :: proc(g: ^Gen_Serve, reason: string, code: int) {
	sync.mutex_lock(&g.mu)
	gen_fail_locked(g, reason, code)
	sync.mutex_unlock(&g.mu)
}

// One pass of the control owner's loop. done is true when the process should
// stop with status. Pending control has priority over the listener.
gen_loop :: proc(g: ^Gen_Serve) -> int {
	revoked := false
	revoked_at: u64
	for {
		if gen_clock(g) >= GEN_TOTAL_NS { gen_fail(g, "deadline", 124) }
		sync.mutex_lock(&g.mu)
		gen_pump_locked(g)
		now := gen_clock(g)
		if g.pending && now > g.partial_since && now - g.partial_since > GEN_PARTIAL_NS { gen_fail_locked(g, "control timeout", 1) }
		retired := g.st.retired
		exit_code := g.code if g.failed else 0
		sync.mutex_unlock(&g.mu)

		if g.worker != nil && thread.is_done(g.worker) {
			thread.join(g.worker)
			thread.destroy(g.worker)
			g.worker = nil
			gen_conn_release(g)
		}
		if retired && !revoked {
			revoked = true
			revoked_at = gen_clock(g)
		}
		if revoked {
			if g.worker == nil { return exit_code }
			if gen_clock(g) - revoked_at > GEN_DRAIN_NS {
				_ = pdfcli.write_all(.Err, "noko: workflow serve: drain\n")
				gen_exit(1)
			}
		} else if g.worker == nil && g.calls >= GEN_MAX_CALLS {
			return 0
		} else if g.worker != nil && gen_clock(g) > g.call_started && gen_clock(g) - g.call_started > GEN_CALL_NS {
			gen_fail(g, "timeout", 1)
			continue
		}

		fds: [2]Gen_Pollfd
		fds[0] = Gen_Pollfd{fd = g.in_fd, events = GEN_POLLIN}
		count := 1
		accepting := g.worker == nil && !revoked && g.calls < GEN_MAX_CALLS
		if accepting {
			fds[1] = Gen_Pollfd{fd = c.int(g.listener), events = GEN_POLLIN}
			count = 2
		}
		wait := c.int(50)
		if g.worker != nil || revoked { wait = 10 }
		ready := gen_poll(&fds[0], c.uint(count), wait)
		if ready < 0 {
			if gen_errno()^ != c.int(posix.Errno.EINTR) { gen_fail(g, "poll", 1) }
			continue
		}
		if ready == 0 || fds[0].revents != 0 { continue }
		if accepting {
			if fds[1].revents & GEN_POLLBAD != 0 {
				gen_fail(g, "accept", 1)
			} else if fds[1].revents & GEN_POLLIN != 0 {
				_ = gen_start_call(g)
			}
		}
	}
}

// Both streams must be private inherited pipes: no terminal, no ordinary file.
gen_private_pipes :: proc(in_fd, out_fd: c.int) -> bool {
	SEEK_CUR :: c.int(1)
	for fd in ([2]c.int{in_fd, out_fd}) {
		if gen_isatty(fd) != 0 { return false }
		if gen_lseek(fd, 0, SEEK_CUR) != -1 || gen_errno()^ != c.int(posix.Errno.ESPIPE) { return false }
	}
	return true
}

// Exactly the first line: 64 lowercase hex characters and one LF. It reads
// no further, so later bytes stay in the pipe as control. Bounded by the
// bootstrap limit.
gen_boot_secret :: proc(g: ^Gen_Serve) -> bool {
	stage: [CATALOG_SERVE_TOKEN_BYTES + 1]u8
	defer mem.zero_explicit(raw_data(stage[:]), len(stage))
	total := 0
	for total < len(stage) {
		if gen_clock(g) >= GEN_BOOT_NS { return false }
		pfd := Gen_Pollfd{fd = g.in_fd, events = GEN_POLLIN}
		ready := gen_poll(&pfd, 1, 50)
		if ready < 0 {
			if gen_errno()^ == c.int(posix.Errno.EINTR) { continue }
			return false
		}
		if ready == 0 { continue }
		if pfd.revents & GEN_POLLBAD != 0 { return false }
		got := gen_read_fd(g.in_fd, &stage[total], uint(len(stage) - total))
		if got < 0 {
			err := gen_errno()^
			if err == c.int(posix.Errno.EINTR) || err == c.int(posix.Errno.EAGAIN) { continue }
			return false
		}
		if got == 0 { return false }
		total += got
	}
	if stage[CATALOG_SERVE_TOKEN_BYTES] != '\n' { return false }
	for b in stage[:CATALOG_SERVE_TOKEN_BYTES] {
		if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')) { return false }
	}
	copy(g.token[:], stage[:CATALOG_SERVE_TOKEN_BYTES])
	return true
}

// Entry for argv after `workflow serve` when it begins with --generation.
generation_serve_main :: proc(tail: []string) -> int {
	// The console variant appends `--console PROFILE` and mounts only its queries.
	if len(tail) == 8 && tail[6] == "--console" { return console_serve_main(tail) }
	opts, help, ok := generation_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, GEN_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, GEN_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return generation_serve_run(opts, start)
}

@(private = "file")
generation_serve_run :: proc(opts: Generation_Serve_Options, start: time.Tick) -> int {
	g: Gen_Serve
	defer mem.zero_explicit(&g, size_of(g))
	state, state_ok := sa.init(opts.generation)
	if !state_ok { return catalog_serve_fail("operands", 1) }
	g.st = state
	g.generation, g.root, g.run_id = opts.generation, opts.root, opts.run_id
	g.inner_read, g.inner_ctx = runtime_read_confirmed, nil
	g.in_fd, g.out_fd = 0, 1
	g.start = start
	if !gen_private_pipes(g.in_fd, g.out_fd) { return catalog_serve_fail("pipes", 1) }
	if !gen_boot_secret(&g) { return catalog_serve_fail("secret", 1) }
	if !runtime_server_init(&g.conn, g.root, g.run_id, gen_read, rawptr(&g)) { return catalog_serve_fail("operands", 1) }
	if !runtime_server_mount_ok(&g.conn) { return catalog_serve_fail("mount", 1) }

	listener, port, listen_err := transport.listen(0)
	if listen_err != nil { return catalog_serve_fail("bind", 1) }
	g.listener = listener
	defer transport.close_listener(listener)
	endpoint, endpoint_err := net.bound_endpoint(listener)
	addr, is4 := endpoint.address.(net.IP4_Address)
	if endpoint_err != nil || !is4 || addr != net.IP4_Loopback || endpoint.port != port || port < 1 || port > 65535 {
		return catalog_serve_fail("bind", 1)
	}
	g.authority_len = catalog_serve_authority(g.authority[:], port)
	line: [sa.MAX_LINE]u8
	n := sa.format_ready(line[:], g.generation, port)
	sync.mutex_lock(&g.mu)
	announced := n != 0 && gen_emit_locked(&g, line[:n])
	sync.mutex_unlock(&g.mu)
	if !announced { return catalog_serve_fail("announce", 1) }

	code := gen_loop(&g)
	if g.failed { _ = catalog_serve_fail(g.reason, code) }
	return code
}
