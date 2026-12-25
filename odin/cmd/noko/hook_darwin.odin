#+build darwin
package main

// `noko hook intake --once`: one verified local hook request on the literal IPv4
// loopback address. Exactly one leaf exists. Every flag is required exactly once
// and takes one value, except --once which takes none. Help and syntax errors
// perform no I/O beyond output: stdin is not read, nothing binds and no store is
// opened. There is no environment, provider or path lookup and no ambient grant.
// The synthetic registration, with the signing key, is read from stdin only.
//
// Order after parsing: install the stop handlers, read the bounded registration
// from stdin, bind, announce the bound address, serve one exchange, report.
//
// Exit 0 for a successful exchange including drops, accepted duplicates and
// durable dead letters, 2 for usage and 1 for refusal or failure. Output is one
// JSON line on stdout per phase. Failure also writes one bounded slug to stderr.
// No output ever carries request bytes, tags, keys or delivery tokens.

import "core:sys/posix"
import ev "../../eventstore/policy"
import hi "../../hookintake"
import operator "../../operator"
import pdfcli "../../pdfcli"

@(private = "file")
Hk_Flag :: enum u8 {
	Store,
	Instance,
	Source,
	Scope,
	Address,
	Port,
	Body_Limit,
	Skew,
	Deadline_Ms,
	Key_Quota,
	Outcome_Quota,
}

@(private = "file")
HK_ALL :: bit_set[Hk_Flag]{.Store, .Instance, .Source, .Scope, .Address, .Port, .Body_Limit, .Skew, .Deadline_Ms, .Key_Quota, .Outcome_Quota}

@(private = "file")
HK_LEAF_ID :: "noko.hook.intake"

@(private = "file")
hk_flag_of :: proc(text: string) -> (Hk_Flag, bool) {
	switch text {
	case "--store":
		return .Store, true
	case "--instance":
		return .Instance, true
	case "--source":
		return .Source, true
	case "--scope":
		return .Scope, true
	case "--address":
		return .Address, true
	case "--port":
		return .Port, true
	case "--body-limit":
		return .Body_Limit, true
	case "--skew":
		return .Skew, true
	case "--deadline-ms":
		return .Deadline_Ms, true
	case "--key-quota":
		return .Key_Quota, true
	case "--outcome-quota":
		return .Outcome_Quota, true
	}
	return .Store, false
}

@(private = "file")
Hk_Options :: struct {
	store:    string,
	instance: string,
	source:   string,
	scope:    string,
	port:     int,
	config:   hi.Serve_Config,
}

// Canonical decimal without sign or leading zero, at most ten digits, within max.
@(private = "file")
hk_number :: proc(text: string, max: i64) -> (v: i64, ok: bool) {
	if len(text) < 1 || len(text) > 10 || (len(text) > 1 && text[0] == '0') {
		return 0, false
	}
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' {
			return 0, false
		}
		v = v * 10 + i64(text[i] - '0')
	}
	return v, v <= max
}

// Every flag exactly once, plus --once exactly once. Values are checked here,
// before any effect. The address must be the literal 127.0.0.1.
@(private = "file")
hk_parse :: proc(args: []string) -> (opts: Hk_Options, ok: bool) {
	if len(args) != 1 + 2 * card(HK_ALL) {
		return {}, false
	}
	value: [Hk_Flag]string
	seen: bit_set[Hk_Flag]
	once := false
	for i := 0; i < len(args); {
		if args[i] == "--once" {
			if once {
				return {}, false
			}
			once = true
			i += 1
			continue
		}
		flag, known := hk_flag_of(args[i])
		if !known || flag in seen || i + 1 >= len(args) {
			return {}, false
		}
		text := args[i + 1]
		if len(text) == 0 || (len(text) >= 2 && text[:2] == "--") {
			return {}, false
		}
		value[flag] = text
		seen += {flag}
		i += 2
	}
	if !once || seen != HK_ALL {
		return {}, false
	}
	if len(value[.Store]) < 2 || value[.Store][0] != '/' || value[.Address] != hi.LOOPBACK_ADDRESS {
		return {}, false
	}
	for id in ([]string{value[.Instance], value[.Source], value[.Scope]}) {
		if !ev.valid_id(id) {
			return {}, false
		}
	}
	port, p_ok := hk_number(value[.Port], 65535)
	body, b_ok := hk_number(value[.Body_Limit], 32768)
	skew, s_ok := hk_number(value[.Skew], 300)
	deadline, d_ok := hk_number(value[.Deadline_Ms], 10000)
	keys, k_ok := hk_number(value[.Key_Quota], i64(1 << 20))
	outs, o_ok := hk_number(value[.Outcome_Quota], i64(1 << 20))
	if !p_ok || !b_ok || !s_ok || !d_ok || !k_ok || !o_ok || body < 1 || deadline < 1 || keys < 1 || outs < 1 {
		return {}, false
	}
	opts = Hk_Options {
		store    = value[.Store],
		instance = value[.Instance],
		source   = value[.Source],
		scope    = value[.Scope],
		port     = int(port),
		config   = hi.Serve_Config{store = value[.Store], body_limit = int(body), skew = skew, deadline_ms = int(deadline), key_quota = keys, outcome_quota = outs},
	}
	return opts, true
}

@(private = "file")
hk_usage :: proc() -> int {
	_ = pdfcli.write_all(.Err, "noko: error: usage\n")
	buf: [4096]u8
	if block, ok := operator.render_operation(HK_LEAF_ID, buf[:]); ok {
		_ = pdfcli.write_all(.Err, string(block))
		return 2
	}
	_ = pdfcli.write_all(.Err, "Run noko hook --help for the one command.\n")
	return 2
}

@(private = "file")
hk_help :: proc(known: bool) -> int {
	buf: [4096]u8
	block, ok := operator.render_operation(HK_LEAF_ID, buf[:])
	if !ok {
		return 1
	}
	if !known && !pdfcli.write_all(.Out, "Usage: noko hook intake --once [options]\nOne verified local hook request on 127.0.0.1, then exit.\n") {
		return 1
	}
	return 0 if pdfcli.write_all(.Out, string(block)) else 1
}

// One short output line. Identifiers are restricted ASCII and slugs are static.
@(private = "file")
Hk_Line :: struct {
	buf: [512]u8,
	n:   int,
}

@(private = "file")
hk_put :: proc(l: ^Hk_Line, text: string) {
	if l.n + len(text) <= len(l.buf) {
		l.n += copy(l.buf[l.n:], text)
	}
}

@(private = "file")
hk_put_int :: proc(l: ^Hk_Line, v: i64) {
	tmp: [24]u8
	i := len(tmp)
	x := u64(v) if v >= 0 else u64(-(v + 1)) + 1
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	if v < 0 {
		i -= 1
		tmp[i] = '-'
	}
	hk_put(l, string(tmp[i:]))
}

@(private = "file")
hk_put_bool :: proc(l: ^Hk_Line, v: bool) {
	hk_put(l, "true" if v else "false")
}

@(private = "file")
hk_emit :: proc(l: ^Hk_Line) -> bool {
	hk_put(l, "}\n")
	return pdfcli.write_all(.Out, string(l.buf[:l.n]))
}

@(private = "file")
hk_fail :: proc(slug: string) -> int {
	line: Hk_Line
	hk_put(&line, `{"ok":false,"op":"intake","error":"`)
	hk_put(&line, slug)
	hk_put(&line, `"`)
	_ = hk_emit(&line)
	_ = pdfcli.write_all(.Err, "noko: error: ")
	_ = pdfcli.write_all(.Err, slug)
	_ = pdfcli.write_all(.Err, "\n")
	return 1
}

@(private = "file")
hk_on_signal :: proc "c" (sig: posix.Signal) {
	hi.stop_request()
}

@(private = "file")
hk_prepare_process :: proc() {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	posix.signal(.SIGINT, hk_on_signal)
	posix.signal(.SIGTERM, hk_on_signal)
}

// Reports the exchange. Event and receipt appear only after a stored outcome.
@(private = "file")
hk_report :: proc(ex: ^hi.Exchange) -> int {
	line: Hk_Line
	hk_put(&line, `{"ok":`)
	hk_put_bool(&line, ex.success)
	hk_put(&line, `,"op":"intake","status":`)
	hk_put_int(&line, i64(ex.status))
	hk_put(&line, `,"outcome":"`)
	hk_put(&line, ex.slug)
	hk_put(&line, `","replied":`)
	hk_put_bool(&line, ex.replied)
	hk_put(&line, `,"committed":`)
	hk_put_bool(&line, ex.committed)
	if ex.has_relay {
		hk_put(&line, `,"event":"`)
		hk_put(&line, string(ex.relay_id[:]))
		hk_put(&line, `","receipt":`)
		hk_put_int(&line, ex.receipt)
		hk_put(&line, `,"dead":`)
		hk_put_bool(&line, ex.dead)
	}
	written := hk_emit(&line)
	if !ex.success {
		_ = pdfcli.write_all(.Err, "noko: error: ")
		_ = pdfcli.write_all(.Err, ex.slug)
		_ = pdfcli.write_all(.Err, "\n")
		return 1
	}
	if !written {
		_ = pdfcli.write_all(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}

// `args` is argv after `hook` as main routes it: `intake ...` or one family help alias.
hook_main :: proc(args: []string) -> int {
	if args[0] != "intake" {
		return hk_help(false)
	}
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		return hk_help(true)
	}
	opts, ok := hk_parse(args[1:])
	if !ok {
		return hk_usage()
	}
	return hk_run(opts)
}

@(private = "file")
hk_run :: proc(opts: Hk_Options) -> int {
	hk_prepare_process()
	reg, rerr := hi.read_registration(0, hi.Binding{instance = opts.instance, source = opts.source, scope = opts.scope})
	defer hi.registration_wipe(&reg)
	if rerr != .None {
		return hk_fail(hi.error_slug(rerr))
	}
	l, bound := hi.listen(opts.port)
	if !bound {
		return hk_fail("bind")
	}
	defer hi.listener_close(&l)
	line: Hk_Line
	hk_put(&line, `{"ok":true,"op":"intake","listening":"`)
	hk_put(&line, hi.listener_authority(&l))
	hk_put(&line, `"`)
	if !hk_emit(&line) {
		return hk_fail("announce")
	}
	ex := hi.serve_once(&l, &reg, opts.config)
	// A report that blocks on a full pipe must not hold queued clients.
	hi.listener_close(&l)
	return hk_report(&ex)
}
