#+build darwin
package tui

// The private local service worker of `noko tui --control`. It is the only
// place of the control mode that touches the profile or the run store. It serves
// one request at a time over the two inherited pipes and exits when they close.

import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import "core:time"
import host "../runhost"
import lc "../localconfig"
import tc "../tuicontrol"

// Test builds only: a fault file in the profile root can lose or stall a reply.
TUI_CONTROL_FAULTS :: #config(TUI_CONTROL_FAULTS, false)

WORKER_ARG :: "__control-worker"

@(private)
WORKER_IN :: posix.FD(3)
@(private)
WORKER_OUT :: posix.FD(4)

// Both ends are the same image, so the frames are the values themselves.
@(private)
Wire_Request :: struct {
	length:     u32,
	kind:       tc.Effect_Kind,
	generation: u64,
	request:    u64,
	revision:   u64,
	chain:      [32]u8,
	pin:        [32]u8,
}

@(private)
Wire_Reply :: struct {
	length:     u32,
	status:     tc.Status,
	generation: u64,
	request:    u64,
	target:     tc.Target,
	head:       tc.Head,
	view:       host.View,
}

// The operator's selection. The strings borrow argv.
@(private)
Selection :: struct {
	dir, name, id: string,
	run_id:        u64,
}

// One admitted reading of the selection. store borrows path.
@(private)
Pinned :: struct {
	path:     [lc.MAX_PATH_BYTES + 1]u8,
	path_len: int,
	receipt:  host.Receipt_Data,
	target:   tc.Target,
}

@(private)
pinned_store :: proc(p: ^Pinned) -> string {
	return string(p.path[:p.path_len])
}

@(private)
store_identity :: proc(path: ^[lc.MAX_PATH_BYTES + 1]u8) -> (id: [2]u64, ok: bool) {
	meta: posix.stat_t
	if posix.lstat(cstring(&path[0]), &meta) != .OK || !posix.S_ISDIR(meta.st_mode) {return}
	return {u64(meta.st_dev), u64(meta.st_ino)}, true
}

@(private)
hash_value :: proc(ctx: ^sha2.Context_256, value: ^$T) {
	sha2.update(ctx, mem.ptr_to_bytes(value))
}

// Resolve, admit and read through the same public APIs as `noko session status`.
// The pin commits the locator, settings revision, store directory, run ID and
// full binding. Nothing is written.
@(private)
read_pinned :: proc(sel: Selection, p: ^Pinned) -> bool {
	loc, lr := lc.resolve(sel.dir, sel.name)
	if lr != .None {return false}
	state := lc.open_state(loc)
	if lc.reload(&state) != .None {return false}
	snap, admitted := lc.current(&state)
	if !admitted {return false}
	leaf, _ := lc.effective(&snap.settings, .Run_Store)
	p.path = {}
	store, joined := lc.join_path(p.path[:lc.MAX_PATH_BYTES], lc.locator_root(&loc), lc.locator_name(&loc), leaf)
	if !joined {return false}
	p.path_len = len(store)
	before, found := store_identity(&p.path)
	if !found {return false}
	receipt, reason := host.session_read(store, sel.run_id)
	if reason != .None {return false}
	after, still := store_identity(&p.path)
	if !still || after != before {return false}
	p.receipt = receipt
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	// Lengths keep adjacent strings apart.
	lengths := [2]u64{u64(len(sel.dir)), u64(len(sel.name))}
	hash_value(&ctx, &lengths)
	sha2.update(&ctx, transmute([]u8)sel.dir)
	sha2.update(&ctx, transmute([]u8)sel.name)
	revision, run_id := snap.settings.revision, sel.run_id
	hash_value(&ctx, &revision)
	sha2.update(&ctx, transmute([]u8)store)
	hash_value(&ctx, &before)
	hash_value(&ctx, &run_id)
	hash_value(&ctx, &p.receipt.binding)
	p.target.run_id = sel.run_id
	sha2.final(&ctx, p.target.pin[:])
	return true
}

@(private)
serve_read :: proc(sel: Selection, reply: ^Wire_Reply) {
	p: Pinned
	if !read_pinned(sel, &p) {return}
	terminal := p.receipt.terminal.cause != .None
	reply.target = p.target
	reply.head = {revision = p.receipt.revision, chain = p.receipt.chain, terminal = terminal}
	// The detailed view is shown only when it names exactly this head. A held
	// owner refuses it, and the receipt alone is shown then.
	report := new(host.Report)
	if report == nil {return}
	defer free(report)
	argv := [4]string{"--store", pinned_store(&p), "--run-id", sel.id}
	_ = host.status_snapshot(argv[:], report)
	if report.kind == .View_Report && report.view.revision == p.receipt.revision && report.view.digest == p.receipt.chain {
		reply.view = report.view
	} else {
		reply.view = {}
		reply.view.identity.run_id = sel.run_id
		reply.view.revision = p.receipt.revision
		reply.view.digest = p.receipt.chain
		reply.view.terminal = p.receipt.terminal
		reply.view.has_terminal = terminal
	}
	reply.status = .Ok
}

// Borrowed by the owner callbacks for one synchronous call.
@(private)
Admit :: struct {
	sel:      Selection,
	pin:      [32]u8,
	revision: u64,
	chain:    [32]u8,
	started:  time.Tick,
}

// The request is live while the parent still waits: nothing further was sent,
// its pipe is open and the budget has not run out.
@(private)
request_live :: proc(a: ^Admit) -> bool {
	if time.tick_since(a.started) >= time.Duration(tc.CONTROL_BUDGET_MS) * time.Millisecond {return false}
	waiting := [1]posix.pollfd{{fd = WORKER_IN, events = {.IN}}}
	return posix.poll(raw_data(waiting[:]), 1, 0) == 0
}

@(private)
matches_proposal :: proc(a: ^Admit, p: ^Pinned) -> bool {
	return p.target.pin == a.pin && p.receipt.revision == a.revision && p.receipt.chain == a.chain && p.receipt.terminal.cause == .None
}

// Called by the owner under exclusive ownership, immediately before effects.
@(private)
admit_cancel :: proc(ctx: rawptr) -> bool {
	a := (^Admit)(ctx)
	p: Pinned
	return read_pinned(a.sel, &p) && matches_proposal(a, &p) && request_live(a)
}

@(private)
owner_signalled :: proc(ctx: rawptr) -> bool {
	return !request_live((^Admit)(ctx))
}

@(private)
owner_arm :: proc(ctx: rawptr) -> bool {return true}

@(private)
owner_disarm :: proc(ctx: rawptr) {}

// One guarded cancel. It is never retried here or by the caller.
@(private)
serve_cancel :: proc(sel: Selection, q: ^Wire_Request, reply: ^Wire_Reply) {
	a := Admit{sel = sel, pin = q.pin, revision = q.revision, chain = q.chain, started = time.tick_now()}
	p: Pinned
	if !read_pinned(sel, &p) {
		reply.status = .Refused
		return
	}
	if !matches_proposal(&a, &p) {
		reply.status = .Refused
		return
	}
	digits: [20]u8
	req, ok := host.control_request(.Cancel, sel.id, pinned_store(&p), lc.format_u64(&digits, q.revision), "", nil)
	if !ok {return}
	guard := host.Control_Guard{op = .Cancel, revision = q.revision, admit = admit_cancel, admit_ctx = &a}
	platform := host.native_control_platform(owner_signalled, &a, owner_arm, owner_disarm)
	result := host.control_execute(req, &guard, platform, context.allocator)
	switch result.outcome {
	case .Confirmed:
		reply.status = .Ok
		reply.target = p.target
		reply.head = {revision = result.revision, terminal = result.terminal}
	case .Refused:
		reply.status = .Refused
	case .Unavailable:
		reply.status = .Busy
	case .Failed:
		reply.status = .Failed
	}
}

@(private)
read_exact :: proc(fd: posix.FD, data: []u8) -> bool {
	used := 0
	for used < len(data) {
		n := posix.read(fd, raw_data(data[used:]), c.size_t(int(len(data)) - used))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		used += int(n)
	}
	return true
}

@(private)
write_exact :: proc(fd: posix.FD, data: []u8) -> bool {
	used := 0
	for used < len(data) {
		n := posix.write(fd, raw_data(data[used:]), c.size_t(int(len(data)) - used))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		used += int(n)
	}
	return true
}

when TUI_CONTROL_FAULTS {
	@(private)
	fault_is :: proc(sel: Selection, want: string) -> bool {
		buf: [lc.MAX_PATH_BYTES + 32]u8
		n := copy(buf[:], sel.dir)
		copy(buf[n:], "/tui-control-fault")
		fd := posix.open(cstring(&buf[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if fd < 0 {return false}
		defer posix.close(fd)
		text: [32]u8
		got := posix.read(fd, raw_data(text[:]), len(text))
		return got > 0 && string(text[:got]) == want
	}
}

// The selection arguments of both control entries, after their mode token.
@(private)
parse_selection :: proc(args: []string) -> (sel: Selection, ok: bool) {
	if len(args) != 6 || args[0] != "--profile-dir" || args[2] != "--profile" || args[4] != "--run-id" {return}
	sel = {dir = args[1], name = args[3], id = args[5]}
	sel.run_id, ok = host.canonical_run_id(sel.id)
	return
}

@(private)
worker_main :: proc(tail: []string) -> int {
	sel, parsed := parse_selection(tail)
	if !parsed || len(sel.dir) > lc.MAX_PATH_BYTES {return 2}
	// Only a controller's pipes may drive this entry.
	for fd in ([]posix.FD{WORKER_IN, WORKER_OUT}) {
		meta: posix.stat_t
		if posix.fstat(fd, &meta) != .OK || !posix.S_ISFIFO(meta.st_mode) {return 2}
	}
	reply := new(Wire_Reply)
	if reply == nil {return 1}
	defer free(reply)
	for {
		q: Wire_Request
		if !read_exact(WORKER_IN, mem.ptr_to_bytes(&q)) {return 0}
		if q.length != u32(size_of(Wire_Request)) {return 1}
		reply^ = {}
		reply.length = u32(size_of(Wire_Reply))
		reply.status = .Failed
		reply.generation, reply.request = q.generation, q.request
		#partial switch q.kind {
		case .Start, .Read:
			when TUI_CONTROL_FAULTS {
				if fault_is(sel, "stall-read") {time.sleep(10 * time.Second)}
			}
			serve_read(sel, reply)
		case .Cancel:
			serve_cancel(sel, &q, reply)
			when TUI_CONTROL_FAULTS {
				// The commit stands, the reply is lost.
				if fault_is(sel, "drop-cancel-reply") {return 1}
			}
		case:
			return 1
		}
		if !write_exact(WORKER_OUT, mem.ptr_to_bytes(reply)) {return 0}
	}
}
