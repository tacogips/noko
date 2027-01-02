package launch_host

// Native fixture host of the trust launch acceptance
// (docs/migration/noko-transport-launch.md). It links the production entry and
// launcher of odin/providertransport unchanged and calls host_entry before
// anything else, so the same binary is also the private helper. The build opts
// in with NOKO_LAUNCH_ACCEPTANCE=true. There is no fixture branch in the
// launcher. Each scenario prints key=value lines for the driver (check.py) and
// ends with RESULT. It starts only its own short lived synthetic helpers and
// never resolves a name, connects, or evaluates a real certificate chain.

import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"
import pt "../../../../odin/providertransport"
import "../../../../vendor/odin-http-client/odin/http"

foreign import hc "system:c"

@(default_calling_convention = "c")
foreign hc {
	@(link_name = "socketpair")
	c_socketpair :: proc(domain, kind, protocol: i32, sv: ^[2]i32) -> i32 ---
	@(link_name = "setenv")
	c_setenv :: proc(name, value: cstring, overwrite: i32) -> i32 ---
	@(link_name = "getpid")
	c_getpid :: proc() -> i32 ---
}

Ctl :: struct {
	cancel: u32,
}

cancelled :: proc(ctx: rawptr) -> bool { return sync.atomic_load(&(^Ctl)(ctx).cancel) != 0 }
revoked :: proc(ctx: rawptr) -> bool { return false }
now_ms :: proc(ctx: rawptr) -> i64 { return 0 }

LIM :: http.Limits{connect = 10 * time.Second, request = 10 * time.Second, idle = 10 * time.Second}

DER := [?]u8{0x30, 0x03, 0x02, 0x01, 0x00} // synthetic, not a certificate

ctl: Ctl
end_ns: i64
failures: int

mono :: proc() -> i64 { return time.tick_now()._nsec }

say :: proc(key: string, value: any) {
	fmt.printfln("%s=%v", key, value)
}

check :: proc(ok: bool, what: string) {
	if !ok {
		failures += 1
		fmt.printfln("FAIL %s", what)
	}
}

open_session :: proc(turn_ms: i64) -> pt.Handle {
	end_ns = mono() + turn_ms * 1_000_000
	h, status := pt.open(.OpenAi, "", pt.Control{ctx = &ctl, cancelled = cancelled, revoked = revoked, now_ms = now_ms, end_ms = turn_ms})
	check(status == .Ok, "open")
	return h
}

report :: proc() {
	t := pt.acceptance_timing()
	say("end_ns", end_ns)
	say("admit_ns", t.admit_ns)
	say("detect_ns", t.detect_ns)
	say("invalidate_ns", t.invalidate_ns)
	say("spawn_return_ns", t.spawn_return_ns)
	say("kill_ns", t.kill_ns)
	say("reap_ns", t.reap_ns)
	say("worker_done_ns", t.worker_done_ns)
	say("return_ns", t.return_ns)
}

// Stalls the exact live helper repeatedly for a while, from a worker thread. A
// stall counts only when it took hold while the reservation had not returned.
Stall :: struct {
	ms:       int,
	returned: ^u32, // atomic, set when reserve returned
	stalled:  ^u32, // atomic
}

stall_loop :: proc(s: Stall) {
	until := mono() + i64(s.ms) * 1_000_000
	for mono() < until {
		if pt.acceptance_stall_child() && sync.atomic_load(s.returned) == 0 { sync.atomic_store(s.stalled, 1) }
		time.sleep(time.Millisecond)
	}
}

cancel_later :: proc(c: ^Ctl) {
	time.sleep(60 * time.Millisecond)
	sync.atomic_store(&c.cancel, 1)
}

// One full session: reserve, claim, one exchange with synthetic DER, release.
exchange_once :: proc(label: string) {
	h := open_session(20_000)
	defer pt.release(&h)
	check(pt.reserve(h, LIM) == .Ok, fmt.tprintf("%s reserve", label))
	verdict, status := pt.acceptance_exchange(h, DER[:])
	say("verdict", verdict)
	say("status", status)
	check(status == .Ok && verdict == .Denied, fmt.tprintf("%s synthetic DER is refused safely", label))
	again, second := pt.acceptance_exchange(h, DER[:])
	check(second != .Ok && again != .Trusted, fmt.tprintf("%s the exchange is single use", label))
	check(pt.reserve(h, LIM) == .Already_Reserved, fmt.tprintf("%s one reservation per session", label))
	check(!pt.unreserve(h), fmt.tprintf("%s claimed reservation cannot be released as unused", label))
}

// Open descriptors and an environment full of markers must not reach the
// helper. The helper itself refuses to start when any descriptor above 3 is
// open or its environment holds anything but CoreFoundation's own text encoding
// entry, so a successful exchange is the proof.
scenario_sentinels :: proc(scratch: string) {
	for i in 0 ..< 6 {
		path := fmt.ctprintf("%s/sentinel-%d", scratch, i)
		check(posix.open(path, {.RDWR, .CREAT}, {.IRUSR, .IWUSR}) >= 0, "sentinel file") // inheritable on purpose
	}
	for _ in 0 ..< 2 {
		pair: [2]i32
		check(c_socketpair(1, 1, 0, &pair) == 0, "sentinel socket pair") // inheritable on purpose
	}
	check(c_setenv("NOKO_SECRET_MARKER", "must-not-leak", 1) == 0, "marker")
	check(c_setenv("DYLD_INSERT_LIBRARIES", "/nonexistent", 1) == 0, "dyld marker")
	exchange_once("sentinels")
	exchange_once("sentinels again") // sequential reuse of the same slot
}

// A reservation held while the worker is blocked, to measure the owner bound.
scenario_blocked :: proc(after_spawn: bool) {
	pt.acceptance_hold(after_spawn, 600)
	h := open_session(150)
	defer pt.release(&h)
	status := pt.reserve(h, LIM)
	say("status", status)
	check(status == .Timeout, "reserve times out")
	pt.acceptance_hold(after_spawn, 0)
	report()
	freed := false
	for _ in 0 ..< 3000 {
		if pt.supervise() {
			freed = true
			break
		}
		time.sleep(time.Millisecond)
	}
	say("supervised_free", freed)
	check(freed, "the supervisor frees the slot after the late worker ends")
}

scenario_cancel :: proc() {
	pt.acceptance_hold(true, 400)
	h := open_session(20_000)
	defer pt.release(&h)
	// lifetime: ctl is a global.
	canceller := thread.create_and_start_with_poly_data(&ctl, cancel_later)
	check(canceller != nil, "canceller thread")
	if canceller == nil { return }
	status := pt.reserve(h, LIM)
	thread.destroy(canceller)
	say("status", status)
	check(status == .Cancelled, "cancellation wins")
	pt.acceptance_hold(true, 0)
	report()
	for _ in 0 ..< 3000 {
		if pt.supervise() { break }
		time.sleep(time.Millisecond)
	}
	check(pt.supervise(), "slot free after cancellation")
}

// Stalls a real helper before the request is sent and measures the stop.
scenario_stall :: proc(big: bool) {
	h := open_session(1500)
	defer pt.release(&h)
	check(pt.reserve(h, LIM) == .Ok, "reserve")
	check(pt.acceptance_stall_child(), "the exact helper was stalled")
	der := DER[:]
	if big {
		der = make([]u8, 900_000)
		der[0] = 0x30
	}
	verdict, status := pt.acceptance_exchange(h, der)
	say("verdict", verdict)
	say("status", status)
	check(status == .Timeout && verdict != .Trusted, "the stalled exchange times out")
	report()
	pt.release(&h)
	check(pt.supervise(), "slot free after the stalled exchange")
}

// A stall loop during startup. Whether the stall takes hold before the helper is
// ready depends on scheduling: the driver retries that miss and requires a
// measured stalled sample.
scenario_startup :: proc() {
	returned, stalled: u32
	// lifetime: returned and stalled are in this frame and the thread is joined here.
	t := thread.create_and_start_with_poly_data(Stall{ms = 500, returned = &returned, stalled = &stalled}, stall_loop)
	check(t != nil, "stall thread")
	if t == nil { return }
	h := open_session(600)
	defer pt.release(&h)
	status := pt.reserve(h, LIM)
	sync.atomic_store(&returned, 1)
	thread.destroy(t)
	say("status", status)
	say("stalled", sync.atomic_load(&stalled) != 0)
	report()
	pt.release(&h)
	for _ in 0 ..< 3000 {
		if pt.supervise() { break }
		time.sleep(time.Millisecond)
	}
	check(pt.supervise(), "slot free after the startup stall")
}

// A reservation nobody claims expires by itself and cannot be claimed late.
scenario_expiry :: proc() {
	h := open_session(60_000)
	defer pt.release(&h)
	check(pt.reserve(h, LIM) == .Ok, "reserve")
	fmt.printfln("RESERVED pid=%d", c_getpid())
	time.sleep(5800 * time.Millisecond)
	_, status := pt.acceptance_exchange(h, DER[:])
	check(status != .Ok, "an expired reservation cannot be claimed")
	check(pt.unreserve(h), "the expired reservation is released")
	check(pt.supervise(), "slot free after expiry")
}

// Two sessions and the one slot, double release and reuse.
scenario_exclusion :: proc() {
	a := open_session(20_000)
	b := open_session(20_000)
	defer pt.release(&a)
	defer pt.release(&b)
	check(pt.reserve(a, LIM) == .Ok, "first reservation")
	check(pt.reserve(b, LIM) != .Ok, "a second simultaneous reservation is refused")
	released := pt.unreserve(a)
	if !released { report() }
	check(released, "release")
	check(!pt.unreserve(a), "double release is refused")
	check(pt.reserve(b, LIM) == .Ok, "the slot is reusable after release")
	released = pt.unreserve(b)
	if !released { report() }
	check(released, "release again")
	check(pt.supervise(), "slot free")
}

main :: proc() {
	if handled, code := pt.host_entry(); handled {
		os.exit(int(code))
	}
	if len(os.args) < 3 {
		fmt.println("usage: host <scenario> <scratch>")
		os.exit(2)
	}
	switch os.args[1] {
	case "ready":        exchange_once("ready")
	case "sentinels":    scenario_sentinels(os.args[2])
	case "blocked_before_pid": scenario_blocked(false)
	case "blocked_after_pid":  scenario_blocked(true)
	case "cancel":       scenario_cancel()
	case "stall_reply":  scenario_stall(false)
	case "stall_request": scenario_stall(true)
	case "stall_startup": scenario_startup()
	case "expiry":       scenario_expiry()
	case "exclusion":    scenario_exclusion()
	case:
		fmt.println("unknown scenario")
		os.exit(2)
	}
	if failures == 0 {
		report()
	}
	fmt.printfln("RESULT %s", "ok" if failures == 0 else "fail")
	os.exit(0 if failures == 0 else 1)
}
