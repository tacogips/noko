#+build darwin
package connector_host

// Darwin front end of `noko connector`. Parsing and refusals precede every effect. Help
// and `list` need no store. Output is one complete JSON object per call on stdout and
// fixed reason codes on stderr, never paths, argv or data. A failed or partial stdout
// write is a failure exit, so delivery is never claimed from a partial write.

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:sys/posix"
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

@(private)
fd_write :: proc(fd: c.int, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		n := cli_write(fd, raw_data(data[done:]), c.size_t(len(data)) - c.size_t(done))
		if n > 0 {
			done += int(n)
			continue
		}
		if n < 0 && posix.errno() == .EINTR {continue}
		return false
	}
	return true
}

real_sink :: proc() -> Sink {
	return Sink {
		write_out = proc(ctx: rawptr, data: []u8) -> bool {return fd_write(1, data)},
		write_err = proc(ctx: rawptr, data: []u8) -> bool {return fd_write(2, data)},
	}
}

real_env :: proc(allocator: runtime.Allocator) -> Env {
	return Env {
		now = proc(ctx: rawptr) -> (u64, bool) {
			ns := time.to_unix_nanoseconds(time.now())
			if ns <= 0 {return 0, false}
			return u64(ns / 1_000_000_000), true
		},
		cancelled = proc(ctx: rawptr) -> bool {
			return intrinsics.atomic_load(&sigint_seen) != 0
		},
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
		pin, pw := verified_pin(r.id, r.release)
		if pw == .Unverified {pin, _ = computed_pin(r.id, r.release)}
		out_hex(&o, pin)
		out_put(&o, `","pinVerified":`)
		out_put(&o, "true" if pw == .None else "false")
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

// Run one invocation. argv is the tail after `connector`.
execute :: proc(argv: []string, sink: Sink, env: Env) -> int {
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
	act := Sigaction {
		handler = transmute(uintptr)on_sigint,
	}
	_ = cli_sigaction(SIGINT, &act, nil)

	if p.verb == .Create {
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

	s: Store
	if why := store_open(&s, p.store, false); why != .None {return fail(sink, "store", why)}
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
	buf: [2048]u8
	o := out_make(buf[:])
	switch p.verb {
	case .None, .List, .Create:
		return usage(sink)
	case .Inspect:
		ins, why := op_inspect(&s, route, p.store_id, env)
		if why != .None {return fail(sink, "inspect", why)}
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
		if why != .None {return fail(sink, VERB_NAMES[p.verb], why)}
		out_put(&o, `{"schema":"noko.connector.change/1","change":"`)
		out_put(&o, VERB_NAMES[p.verb])
		out_put(&o, `","confirmed":true,`)
		render_slot(&o, route, s.id, slot, 0, false, false, false)
	case .Resolve:
		res, why := op_resolve(&s, route, a, env)
		if why != .None {return fail(sink, "resolve", why)}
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
		defer invocation_release(&inv, env.allocator)
		if why != .None {return fail(sink, "invoke", why)}
		// The complete envelope or a failure. A short write is not a success.
		return emit(sink, inv.envelope)
	}
	out_put(&o, "}\n")
	if !o.ok {return fail(sink, "output", .Limit)}
	return emit(sink, buf[:o.n])
}

// `tail` is argv after "connector". SIGPIPE is ignored so a closed stdout is a write error.
process_main :: proc(tail: []string) -> int {
	ignore := Sigaction {
		handler = SIG_IGN,
	}
	_ = cli_sigaction(SIGPIPE, &ignore, nil)
	return execute(tail, real_sink(), real_env(context.allocator))
}
