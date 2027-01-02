#+build darwin
package connector_host

// Darwin front end of `noko connector`. Parsing and refusals precede every effect. Help
// and `list` need no store. Output is one complete JSON object per call on stdout and
// fixed reason codes on stderr, never paths, argv or data. A failed or partial stdout
// write is a failure exit, so delivery is never claimed from a partial write.

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:time"
import catalog "../catalog"

foreign import cli_libc "system:c"

@(default_calling_convention = "c")
foreign cli_libc {
	@(private, link_name = "sigaction")
	cli_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
	@(private, link_name = "write")
	cli_write :: proc(fd: c.int, buf: rawptr, n: c.size_t) -> c.ssize_t ---
}

@(private)
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

@(private) SIGINT :: 2
@(private) SIGPIPE :: 13
@(private) SIG_IGN :: uintptr(1)

@(private)
sigint_seen: u32

@(private)
on_sigint :: proc "c" (sig: c.int) {
	intrinsics.atomic_store(&sigint_seen, 1)
}

Sink :: struct {
	ctx:       rawptr,
	write_out: proc(ctx: rawptr, data: []u8) -> bool,
	write_err: proc(ctx: rawptr, data: []u8) -> bool,
}

// Whether an interrupt or termination request was latched.
@(private)
sigint_latched :: proc() -> bool {
	return intrinsics.atomic_load(&sigint_seen) != 0
}

real_sink :: proc() -> Sink {
	return Sink {
		write_out = proc(ctx: rawptr, data: []u8) -> bool {return write_bounded(1, data, OUTPUT_TIME, .Result)},
		write_err = proc(ctx: rawptr, data: []u8) -> bool {return write_bounded(2, data, OUTPUT_TIME, .Diagnostic)},
	}
}

real_env :: proc(allocator: runtime.Allocator) -> Env {
	return Env {
		now = proc(ctx: rawptr) -> (u64, bool) {
			ns := time.to_unix_nanoseconds(time.now())
			if ns <= 0 {return 0, false}
			return u64(ns / 1_000_000_000), true
		},
		cancelled = proc(ctx: rawptr) -> bool {return sigint_latched()},
		allocator = allocator,
	}
}

@(private)
fail :: proc(sink: Sink, class: string, why: Reason) -> int {
	buf: [128]u8
	o := out_make(buf[:])
	out_put(&o, "noko: connector: ")
	out_put(&o, class)
	out_put(&o, ": ")
	out_put(&o, reason_text(why))
	out_put(&o, "\n")
	_ = sink.write_err(sink.ctx, buf[:o.n])
	return reason_exit(why)
}

@(private)
usage :: proc(sink: Sink) -> int {
	msg := "noko: connector: usage: syntax\n"
	_ = sink.write_err(sink.ctx, transmute([]u8)msg)
	return 2
}

@(private)
emit :: proc(sink: Sink, data: []u8) -> int {
	if !sink.write_out(sink.ctx, data) {return fail(sink, "output", .IO)}
	return 0
}

HELP_TEXT :: "noko connector: versioned local connector host (read-only, local, offline)\n\n" +
	"usage:\n" +
	"  noko connector list\n" +
	"  noko connector create --store ABS\n" +
	"  noko connector install --store ABS --store-id HEX --operation ID --release N --generation G --pin HEX\n" +
	"  noko connector inspect --store ABS --store-id HEX --operation ID\n" +
	"  noko connector activate --store ABS --store-id HEX --operation ID --generation G --pin HEX --authorize-read\n" +
	"      --directory ABS --file LEAF --content-digest HEX --expires YYYY-MM-DDTHH:MM:SSZ [--max-input-bytes N] [--max-output-bytes N]\n" +
	"  noko connector resolve|invoke --store ABS --store-id HEX --operation ID --generation G --pin HEX\n" +
	"      --directory ABS --file LEAF [--max-input-bytes N] [--max-output-bytes N]\n" +
	"  noko connector revoke|remove --store ABS --store-id HEX --operation ID --generation G --pin HEX\n" +
	"  noko connector upgrade --store ABS --store-id HEX --operation ID --generation G --pin HEX --release N --new-pin HEX\n\n" +
	"operations: noko.document.detect, noko.document.convert, noko.pdf.info (releases 1 and 2)\n" +
	"authority: only activate takes --authorize-read. It grants one file read for a finite time and nothing else.\n" +
	"exit status: 0 ok, 1 failure, 2 usage or refusal, 3 stale generation or existing store, 4 unknown write, 130 cancelled\n" +
	"stdout: one JSON object per call. Results are untrusted data. stderr: fixed reason codes only.\n"

@(private)
render_list :: proc(sink: Sink) -> int {
	buf: [8192]u8
	o := out_make(buf[:])
	out_put(&o, `{"schema":"noko.connector.list/1","operations":[`)
	t := catalog.registration_table()
	cache: Pin_Cache
	for r, i in t {
		if i > 0 {out_byte(&o, ',')}
		out_put(&o, `{"id":"`)
		out_put(&o, r.id)
		out_put(&o, `","release":`)
		out_u64(&o, u64(r.release))
		out_put(&o, `,"schema":`)
		out_u64(&o, u64(r.schema))
		out_put(&o, `,"effect":"read","inputCeiling":`)
		out_u64(&o, r.input_ceiling)
		out_put(&o, `,"outputCeiling":`)
		out_u64(&o, r.output_ceiling)
		out_put(&o, `,"pin":"`)
		pin, verified := listed_pin(r, PINS_LOCK, &cache)
		out_hex(&o, pin)
		out_put(&o, `","pinVerified":`)
		out_put(&o, "true" if verified else "false")
		out_byte(&o, '}')
	}
	out_put(&o, "]}\n")
	if !o.ok {return fail(sink, "output", .Limit)}
	return emit(sink, buf[:o.n])
}

@(private)
render_slot :: proc(o: ^Out, route: int, store: Digest, slot: Slot, now: u64, live: bool, verified: bool, extra: bool) {
	out_put(o, `"store":"`)
	out_hex(o, store)
	out_put(o, `","operation":"`)
	out_put(o, route_id(route))
	out_put(o, `","state":"`)
	out_put(o, state_text(slot.state))
	out_put(o, `","release":`)
	out_u64(o, u64(slot.release))
	out_put(o, `,"floor":`)
	out_u64(o, u64(slot.floor))
	out_put(o, `,"generation":`)
	out_u64(o, slot.generation)
	out_put(o, `,"pin":"`)
	out_hex(o, slot.pin)
	out_put(o, `"`)
	if extra {
		out_put(o, `,"pinVerified":`)
		out_put(o, "true" if verified else "false")
		out_put(o, `,"authority":"`)
		switch {
		case slot.state != .Active: out_put(o, "none")
		case live: out_put(o, "live")
		case: out_put(o, "expired")
		}
		out_put(o, `"`)
		if slot.state == .Active {
			tmp: [20]u8
			out_put(o, `,"expires":"`)
			out_put(o, format_utc(slot.grant.expiry, tmp[:]))
			out_put(o, `","expiresUnix":`)
			out_u64(o, slot.grant.expiry)
			out_put(o, `,"inputCap":`)
			out_u64(o, slot.grant.input_cap)
			out_put(o, `,"outputCap":`)
			out_u64(o, slot.grant.output_cap)
		}
		out_put(o, `,"now":`)
		out_u64(o, now)
	}
}

// What one verb on a store has to say. It owns the bytes, so the store is closed and
// its lock released before any of it reaches a sink.
@(private)
Answer :: struct {
	class:      string, // set with a refusal or failure
	why:        Reason,
	buf:        [2048]u8,
	n:          int, // bytes of buf, unless the invocation holds the envelope
	invocation: Invocation, // owned; released by the caller
}

@(private)
refusal :: proc(class: string, why: Reason) -> Answer {
	return Answer{class = class, why = why}
}

// One verb under the exclusive lock, which ends with this procedure. Nothing is
// written here.
@(private)
perform :: proc(p: ^Parsed, route: int, env: Env) -> Answer {
	s: Store
	if why := store_open(&s, p.store, false); why != .None {return refusal("store", why)}
	defer store_close(&s)
	a := Args {
		store_id   = p.store_id,
		generation = p.generation,
		pin        = p.pin,
		release    = p.release,
		new_pin    = p.new_pin,
		dir        = p.directory,
		leaf       = p.file,
		content    = p.content,
		expires    = p.expires,
		max_input  = p.max_input,
		max_output = p.max_output,
	}
	answer: Answer
	o := out_make(answer.buf[:])
	switch p.verb {
	case .None, .List, .Create:
		return refusal("refused", .Invalid_Request)
	case .Inspect:
		ins, why := op_inspect(&s, route, p.store_id, env)
		if why != .None {return refusal("inspect", why)}
		out_put(&o, `{"schema":"noko.connector.inspect/1",`)
		render_slot(&o, route, s.id, ins.slot, ins.now, ins.live, ins.verified, true)
	case .Install, .Activate, .Revoke, .Upgrade, .Remove:
		kind := Change.Install
		#partial switch p.verb {
		case .Activate: kind = .Activate
		case .Revoke: kind = .Revoke
		case .Upgrade: kind = .Upgrade
		case .Remove: kind = .Remove
		}
		slot, why := op_change(&s, kind, route, a, env)
		if why != .None {return refusal(VERB_NAMES[p.verb], why)}
		out_put(&o, `{"schema":"noko.connector.change/1","change":"`)
		out_put(&o, VERB_NAMES[p.verb])
		out_put(&o, `","confirmed":true,`)
		render_slot(&o, route, s.id, slot, 0, false, false, false)
	case .Resolve:
		res, why := op_resolve(&s, route, a, env)
		if why != .None {return refusal("resolve", why)}
		out_put(&o, `{"schema":"noko.connector.resolve/1",`)
		render_slot(&o, route, s.id, res.slot, 0, false, false, false)
		out_put(&o, `,"inputBytes":`)
		out_u64(&o, res.input_size)
		out_put(&o, `,"inputCap":`)
		out_u64(&o, res.input_cap)
		out_put(&o, `,"outputCap":`)
		out_u64(&o, res.output_cap)
	case .Invoke:
		inv, why := op_invoke(&s, route, a, env)
		if why != .None {
			invocation_release(&inv)
			return refusal("invoke", why)
		}
		// The envelope moves to the answer.
		return Answer{invocation = inv}
	}
	out_put(&o, "}\n")
	if !o.ok {return refusal("output", .Limit)}
	answer.n = o.n
	return answer
}

// Run one invocation. argv is the tail after `connector`.
execute :: proc(argv: []string, sink: Sink, env: Env) -> int {
	return execute_shared(argv, sink, env, &process_signals)
}

// execute with the share that holds SIGINT, so a test can fail its setup and restoration.
// lifetime: share is the caller's and outlives the call.
@(private)
execute_shared :: proc(argv: []string, sink: Sink, env: Env, share: ^Signal_Share) -> int {
	p: Parsed
	if !parse(argv, &p) {return usage(sink)}
	if p.help {
		help := HELP_TEXT
		return emit(sink, transmute([]u8)help)
	}
	if p.verb == .List {return render_list(sink)}
	route := 0
	if .Operation in p.seen {
		r, ok := route_of_id(p.operation)
		if !ok {return fail(sink, "refused", .Unsupported)}
		route = r
	}
	if .Store in p.seen && !valid_abs(p.store) {return fail(sink, "refused", .Invalid_Request)}
	if .Directory in p.seen && !valid_abs(p.directory) {return fail(sink, "refused", .Invalid_Request)}
	if p.verb == .Install || p.verb == .Upgrade {
		if _, ok := catalog.registration_lookup(p.operation, p.release); !ok {return fail(sink, "refused", .Unsupported)}
	}
	// Signals are latched only after admission, so an early interrupt ends the process
	// by default action with nothing on stdout.
	// The share is the same one a bounded write takes, so overlapping calls in one
	// process restore the handler that was there before the first of them.
	// Without the latch nothing is created or dispatched.
	latched, ok := signals_acquire(share, {.Int})
	if !ok {return fail(sink, "signals", .IO)}
	code := run_admitted(&p, route, sink, env)
	// A handler that could not be put back is a failure. It never hides an earlier one,
	// and nothing is repeated.
	if !signals_release(share, latched) && code == 0 {return fail(sink, "signals", .IO)}
	return code
}

// An admitted verb that needs a store, while the caller holds SIGINT.
@(private)
run_admitted :: proc(p: ^Parsed, route: int, sink: Sink, env: Env) -> int {
	if p.verb == .Create {
		// op_create releases the lock before it returns.
		id, why := op_create(p.store)
		if why != .None {return fail(sink, "store", why)}
		buf: [256]u8
		o := out_make(buf[:])
		out_put(&o, `{"schema":"noko.connector.create/1","store":"`)
		out_hex(&o, id)
		out_put(&o, `"}`)
		out_byte(&o, '\n')
		return emit(sink, buf[:o.n])
	}

	answer := perform(p, route, env)
	defer invocation_release(&answer.invocation)
	if answer.class != "" {return fail(sink, answer.class, answer.why)}
	// The complete envelope or a failure. A short write is not a success.
	if answer.invocation.envelope != nil {return emit(sink, answer.invocation.envelope)}
	return emit(sink, answer.buf[:answer.n])
}

// The sink a test puts in place of the process's, to run the entry point itself.
when ODIN_TEST {
	// lifetime: the test's, which clears it before its frame ends. Thread local.
	@(private, thread_local)
	entry_sink: ^Sink
}

// `tail` is argv after "connector". No handler is installed here: each write of the sink
// ignores SIGPIPE for its own duration, so a closed stdout is a write error and the
// caller's disposition is unchanged on return.
process_main :: proc(tail: []string) -> int {
	sink := real_sink()
	when ODIN_TEST {
		if entry_sink != nil {sink = entry_sink^}
	}
	return execute(tail, sink, real_env(context.allocator))
}
