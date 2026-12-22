#+build darwin
package main

// `noko events`: the offline R5 local event ledger. Exact leaves are init,
// receive, replay, deliver and ack. Every flag is required exactly once and
// takes one value. Help and syntax errors perform no I/O beyond output. There
// is no schedule, background activity, network, environment or user path
// lookup. The store is an explicit private absolute directory.
//
// Exit 0 for success including exact retries, 2 for usage and 1 for refusal or
// failure. Success and failure each write one JSON line to stdout. Failure
// also writes one bounded slug to stderr. No error carries payload bytes.

import "core:sys/posix"
import es "../../eventstore"
import operator "../../operator"
import pdfcli "../../pdfcli"

@(private = "file")
Ev_Flag :: enum u8 {
	Store,
	Instance,
	Source,
	Event,
	Cursor,
	File,
	Token,
}

@(private = "file")
Ev_Flags :: struct {
	value: [Ev_Flag]string,
	seen:  bit_set[Ev_Flag],
}

@(private = "file")
Ev_Leaf :: enum u8 {
	Init,
	Receive,
	Replay,
	Deliver,
	Ack,
}

@(private = "file")
EV_LEAF_NAMES := [Ev_Leaf]string {
	.Init    = "init",
	.Receive = "receive",
	.Replay  = "replay",
	.Deliver = "deliver",
	.Ack     = "ack",
}

@(private = "file")
EV_LEAF_IDS := [Ev_Leaf]string {
	.Init    = "noko.events.init",
	.Receive = "noko.events.receive",
	.Replay  = "noko.events.replay",
	.Deliver = "noko.events.deliver",
	.Ack     = "noko.events.ack",
}

@(private = "file")
EV_LEAF_FLAGS := [Ev_Leaf]bit_set[Ev_Flag] {
	.Init    = {.Store, .Instance},
	.Receive = {.Store, .Instance, .Source, .Event, .Cursor, .File},
	.Replay  = {.Store, .Instance, .Source, .Event},
	.Deliver = {.Store, .Instance, .Source, .Event, .Cursor, .Token},
	.Ack     = {.Store, .Instance, .Source, .Event, .Cursor, .Token},
}

@(private = "file")
ev_flag_of :: proc(text: string) -> (Ev_Flag, bool) {
	switch text {
	case "--store":
		return .Store, true
	case "--instance":
		return .Instance, true
	case "--source":
		return .Source, true
	case "--event":
		return .Event, true
	case "--cursor":
		return .Cursor, true
	case "--file":
		return .File, true
	case "--token":
		return .Token, true
	}
	return .Store, false
}

// Every wanted flag exactly once, each with one non-empty value that does not
// look like a flag. Unknown, repeated, missing and extra arguments fail.
@(private = "file")
ev_parse_flags :: proc(args: []string, want: bit_set[Ev_Flag], out: ^Ev_Flags) -> bool {
	if len(args) != 2 * card(want) {
		return false
	}
	for i := 0; i < len(args); i += 2 {
		flag, known := ev_flag_of(args[i])
		if !known || flag not_in want || flag in out.seen {
			return false
		}
		text := args[i + 1]
		if len(text) == 0 || (len(text) >= 2 && text[:2] == "--") {
			return false
		}
		out.value[flag] = text
		out.seen += {flag}
	}
	return out.seen == want
}

@(private = "file")
ev_on_signal :: proc "c" (sig: posix.Signal) {
	es.request_cancel()
}

@(private = "file")
ev_prepare_process :: proc() {
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	posix.signal(.SIGINT, ev_on_signal)
	posix.signal(.SIGTERM, ev_on_signal)
}

@(private = "file")
ev_write :: proc(stream: pdfcli.Stream, text: string) -> bool {
	return pdfcli.write_all(stream, text)
}

@(private = "file")
ev_usage :: proc(leaf: Ev_Leaf, known: bool) -> int {
	_ = ev_write(.Err, "noko: error: usage\n")
	buf: [4096]u8
	if known {
		if block, ok := operator.render_operation(EV_LEAF_IDS[leaf], buf[:]); ok {
			_ = ev_write(.Err, string(block))
			return 2
		}
	}
	_ = ev_write(.Err, "Run noko events --help for the six commands.\n")
	return 2
}

@(private = "file")
ev_help :: proc(leaf: Ev_Leaf, known: bool) -> int {
	buf: [4096]u8
	if known {
		block, ok := operator.render_operation(EV_LEAF_IDS[leaf], buf[:])
		if !ok || !ev_write(.Out, string(block)) {
			return 1
		}
		return 0
	}
	if !ev_write(.Out, "Usage: noko events <command>\nAn offline local event ledger in one explicit private store.\n") {
		return 1
	}
	for each in Ev_Leaf {
		block, ok := operator.render_operation(EV_LEAF_IDS[each], buf[:])
		if !ok || !ev_write(.Out, string(block)) {
			return 1
		}
	}
	block, ok := operator.render_operation("noko.events.occurrence", buf[:])
	if !ok || !ev_write(.Out, string(block)) {
		return 1
	}
	return 0
}

@(private = "file")
Ev_Out :: struct {
	data: [dynamic]u8,
}

@(private = "file")
ev_put :: proc(o: ^Ev_Out, text: string) {
	append(&o.data, text)
}

@(private = "file")
ev_put_int :: proc(o: ^Ev_Out, v: i64) {
	buf: [24]u8
	i := len(buf)
	neg := v < 0
	x := u64(v) if !neg else u64(-(v + 1)) + 1
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	if neg {
		i -= 1
		buf[i] = '-'
	}
	ev_put(o, string(buf[i:]))
}

@(private = "file")
ev_put_bool :: proc(o: ^Ev_Out, v: bool) {
	ev_put(o, "true" if v else "false")
}

@(private = "file")
ev_put_hex :: proc(o: ^Ev_Out, data: []u8) {
	digits := "0123456789abcdef"
	for b in data {
		append(&o.data, digits[b >> 4])
		append(&o.data, digits[b & 15])
	}
}

@(private = "file")
ev_phase_name :: proc(p: es.Phase) -> string {
	switch p {
	case .Pending:
		return "pending"
	case .Issued:
		return "issued"
	case .Uncertain:
		return "uncertain"
	case .Confirmed:
		return "confirmed"
	}
	return "pending"
}

// Identifiers are restricted ASCII, so they need no escaping.
@(private = "file")
ev_render :: proc(o: ^Ev_Out, leaf: Ev_Leaf, s: ^es.Snapshot, ok: bool, slug: string, with_payload: bool) {
	ev_put(o, `{"ok":`)
	ev_put_bool(o, ok)
	ev_put(o, `,"op":"`)
	ev_put(o, EV_LEAF_NAMES[leaf])
	ev_put(o, `"`)
	if !ok {
		ev_put(o, `,"error":"`)
		ev_put(o, slug)
		ev_put(o, `"`)
	}
	if s.found {
		ev_put(o, `,"duplicate":`)
		ev_put_bool(o, s.duplicate)
		ev_put(o, `,"instance":"`)
		ev_put(o, s.instance)
		ev_put(o, `","source":"`)
		ev_put(o, s.source)
		ev_put(o, `","event":"`)
		ev_put(o, s.event)
		ev_put(o, `","cursor":`)
		ev_put_int(o, s.position)
		ev_put(o, `,"committed":`)
		ev_put_int(o, s.committed)
		ev_put(o, `,"phase":"`)
		ev_put(o, ev_phase_name(s.phase))
		ev_put(o, `","published":`)
		ev_put_bool(o, s.published)
		ev_put(o, `,"token":"`)
		ev_put(o, s.token)
		ev_put(o, `","receipt":`)
		if s.has_receipt {
			ev_put_int(o, s.receipt)
		} else {
			ev_put(o, "null")
		}
		if with_payload {
			ev_put(o, `,"payload_hex":"`)
			ev_put_hex(o, s.payload)
			ev_put(o, `"`)
		}
	}
	ev_put(o, "}\n")
}

@(private = "file")
ev_finish :: proc(leaf: Ev_Leaf, s: ^es.Snapshot, e: es.Error) -> int {
	o: Ev_Out
	o.data = make([dynamic]u8, context.allocator)
	defer delete(o.data)
	ok := e == .None
	slug := es.error_slug(e)
	if leaf == .Init && ok {
		ev_put(&o, "{\"ok\":true,\"op\":\"init\"}\n")
	} else {
		ev_render(&o, leaf, s, ok, slug, ok && leaf == .Replay)
	}
	written := ev_write(.Out, string(o.data[:]))
	if !ok {
		_ = ev_write(.Err, "noko: error: ")
		_ = ev_write(.Err, slug)
		_ = ev_write(.Err, "\n")
		return 2 if e == .Invalid_Input else 1
	}
	if !written {
		_ = ev_write(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}

events_main :: proc(args: []string) -> int {
	if len(args) == 0 {
		return ev_usage(.Init, false)
	}
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return ev_help(.Init, false)
	}
	if args[0] == "occurrence" {
		return occurrence_main(args[1:])
	}
	leaf: Ev_Leaf
	known := false
	for each in Ev_Leaf {
		if args[0] == EV_LEAF_NAMES[each] {
			leaf, known = each, true
		}
	}
	if !known {
		return ev_usage(.Init, false)
	}
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		return ev_help(leaf, true)
	}
	flags: Ev_Flags
	if !ev_parse_flags(args[1:], EV_LEAF_FLAGS[leaf], &flags) {
		return ev_usage(leaf, true)
	}
	position: i64
	if .Cursor in flags.seen {
		parsed, valid := es.parse_cursor(flags.value[.Cursor])
		if !valid {
			return ev_usage(leaf, true)
		}
		position = parsed
	}
	ev_prepare_process()
	ident := es.Ident {
		instance = flags.value[.Instance],
		source   = flags.value[.Source],
		event    = flags.value[.Event],
	}
	snap: es.Snapshot
	defer es.snapshot_destroy(&snap)
	e: es.Error
	switch leaf {
	case .Init:
		e = es.store_init(flags.value[.Store], flags.value[.Instance])
	case .Receive:
		snap, e = es.receive(flags.value[.Store], es.Receive_Request{ident = ident, position = position, file = flags.value[.File]})
	case .Replay:
		snap, e = es.replay(flags.value[.Store], ident)
	case .Deliver:
		snap, e = es.deliver(flags.value[.Store], es.Authority_Request{ident = ident, position = position, token = flags.value[.Token]})
	case .Ack:
		snap, e = es.ack(flags.value[.Store], es.Authority_Request{ident = ident, position = position, token = flags.value[.Token]})
	}
	return ev_finish(leaf, &snap, e)
}
