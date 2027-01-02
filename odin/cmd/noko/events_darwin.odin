#+build darwin
package main

// `noko events`: the offline local event ledger. Exact leaves are init,
// receive, replay, deliver, ack and reconcile. Every flag is required exactly
// once and takes one value. The only extras are init --bind, which repeats up
// to the binding bound, and the pair --sink and --revision on deliver and ack,
// which select the version 2 store. Plain forms keep the version 1 behavior.
// Help and syntax errors perform no I/O beyond output. There is no schedule,
// background activity, network, environment or user path lookup. The store is
// an explicit private absolute directory.
//
// Exit 0 for success including exact retries, 2 for usage and 1 for refusal or
// failure. Success and failure each write one JSON line to stdout. Failure
// also writes one bounded slug to stderr. No error carries payload bytes.

import "core:sys/posix"
import es "../../eventstore"
import eventsserve "../../eventsserve"
import eventvalidationcli "../../eventvalidationcli"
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
	Sink,
	Revision,
	Action,
	Bind,
}

@(private = "file")
Ev_Flags :: struct {
	value:      [Ev_Flag]string,
	seen:       bit_set[Ev_Flag],
	binds:      [es.BINDINGS_MAX]string,
	bind_count: int,
}

@(private = "file")
Ev_Leaf :: enum u8 {
	Init,
	Receive,
	Replay,
	Deliver,
	Ack,
	Reconcile,
}

@(private = "file")
EV_LEAF_NAMES := [Ev_Leaf]string {
	.Init      = "init",
	.Receive   = "receive",
	.Replay    = "replay",
	.Deliver   = "deliver",
	.Ack       = "ack",
	.Reconcile = "reconcile",
}

@(private = "file")
EV_LEAF_IDS := [Ev_Leaf]string {
	.Init      = "noko.events.init",
	.Receive   = "noko.events.receive",
	.Replay    = "noko.events.replay",
	.Deliver   = "noko.events.deliver",
	.Ack       = "noko.events.ack",
	.Reconcile = "noko.events.reconcile",
}

@(private = "file")
EV_LEAF_FLAGS := [Ev_Leaf]bit_set[Ev_Flag] {
	.Init      = {.Store, .Instance},
	.Receive   = {.Store, .Instance, .Source, .Event, .Cursor, .File},
	.Replay    = {.Store, .Instance, .Source, .Event},
	.Deliver   = {.Store, .Instance, .Source, .Event, .Cursor, .Token},
	.Ack       = {.Store, .Instance, .Source, .Event, .Cursor, .Token},
	.Reconcile = {.Store, .Instance, .Source, .Event, .Cursor, .Token, .Sink, .Revision, .Action},
}

// Flags a leaf may add. Bind may repeat. Sink and Revision come together.
@(private = "file")
EV_LEAF_OPTIONAL := [Ev_Leaf]bit_set[Ev_Flag] {
	.Init      = {.Bind},
	.Receive   = {},
	.Replay    = {},
	.Deliver   = {.Sink, .Revision},
	.Ack       = {.Sink, .Revision},
	.Reconcile = {},
}

@(private = "file")
EV_PAIRED :: bit_set[Ev_Flag]{.Sink, .Revision}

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
	case "--sink":
		return .Sink, true
	case "--revision":
		return .Revision, true
	case "--action":
		return .Action, true
	case "--bind":
		return .Bind, true
	}
	return .Store, false
}

// Every wanted flag exactly once, each with one non-empty value that does not
// look like a flag. Optional flags are the repeated bind entries up to the
// bound and the sink and revision pair, which is all or nothing. Unknown,
// repeated, missing and extra arguments fail.
@(private = "file")
ev_parse_flags :: proc(args: []string, want, optional: bit_set[Ev_Flag], out: ^Ev_Flags) -> bool {
	if len(args) % 2 != 0 {
		return false
	}
	for i := 0; i < len(args); i += 2 {
		flag, known := ev_flag_of(args[i])
		if !known || (flag not_in want && flag not_in optional) {
			return false
		}
		text := args[i + 1]
		if len(text) == 0 || (len(text) >= 2 && text[:2] == "--") {
			return false
		}
		if flag == .Bind {
			if out.bind_count >= es.BINDINGS_MAX {
				return false
			}
			out.binds[out.bind_count] = text
			out.bind_count += 1
		} else if flag in out.seen {
			return false
		}
		out.value[flag] = text
		out.seen += {flag}
	}
	if want - out.seen != {} {
		return false
	}
	extra := optional & EV_PAIRED
	return out.seen & extra == {} || out.seen & extra == extra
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
	_ = ev_write(.Err, "Run noko events --help for the seven commands.\n")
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
ev_outcome_name :: proc(o: es.Attempt_Outcome) -> string {
	switch o {
	case .None:
		return "none"
	case .Open:
		return "open"
	case .Published:
		return "published"
	case .Uncertain:
		return "uncertain"
	}
	return "none"
}

@(private = "file")
ev_evidence_name :: proc(e: es.Evidence) -> string {
	switch e {
	case .Missing:
		return "missing"
	case .Mismatch:
		return "mismatch"
	case .Verified:
		return "verified"
	}
	return "missing"
}

@(private = "file")
ev_action_name :: proc(a: es.Reconcile_Action) -> string {
	switch a {
	case .Retry:
		return "retry"
	case .Quarantine:
		return "quarantine"
	}
	return "retry"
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

// Version 2 state. The sink is a fixed literal and the fault a bounded slug.
@(private = "file")
ev_render_bound :: proc(o: ^Ev_Out, s: ^es.Snapshot) {
	ev_put(o, `,"sink":"`)
	ev_put(o, s.sink)
	ev_put(o, `","revision":`)
	ev_put_int(o, s.revision)
	ev_put(o, `,"generation":`)
	ev_put_int(o, s.generation)
	ev_put(o, `,"armed":`)
	ev_put_bool(o, s.armed)
	ev_put(o, `,"outcome":"`)
	ev_put(o, ev_outcome_name(s.outcome))
	ev_put(o, `","fault":`)
	if s.fault == .None {
		ev_put(o, "null")
	} else {
		ev_put(o, `"`)
		ev_put(o, es.error_slug(s.fault))
		ev_put(o, `"`)
	}
	ev_put(o, `,"quarantined":`)
	ev_put_bool(o, s.quarantined)
	ev_put(o, `,"waiting":`)
	ev_put_bool(o, s.waiting)
}

// The typed reconciliation decision. A repeat shows the stored decision and
// the duplicate field above is true.
@(private = "file")
ev_render_decision :: proc(o: ^Ev_Out, s: ^es.Snapshot) {
	ev_put(o, `,"action":"`)
	ev_put(o, ev_action_name(s.action))
	ev_put(o, `","evidence":"`)
	ev_put(o, ev_evidence_name(s.evidence))
	ev_put(o, `","input_revision":`)
	ev_put_int(o, s.input_revision)
	ev_put(o, `,"result_revision":`)
	ev_put_int(o, s.result_revision)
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
		if s.bound {
			ev_render_bound(o, s)
		}
		if s.reconciled {
			ev_render_decision(o, s)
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
ev_finish :: proc(leaf: Ev_Leaf, s: ^es.Snapshot, e: es.Error, bound_init := false) -> int {
	o: Ev_Out
	o.data = make([dynamic]u8, context.allocator)
	defer delete(o.data)
	ok := e == .None
	slug := es.error_slug(e)
	if leaf == .Init && ok {
		ev_put(&o, "{\"ok\":true,\"op\":\"init\"")
		if bound_init {
			ev_put(&o, ",\"format\":\"bound\"")
		}
		ev_put(&o, "}\n")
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
	if args[0] == "schedules" {
		if len(args) > 1 && args[1] == "topic" {return topic_jobs_main(args[2:])}
		return schedules_main(args[1:])
	}
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return ev_help(.Init, false)
	}
	if args[0] == "occurrence" {
		return occurrence_main(args[1:])
	}
	if eventvalidationcli.claims(args) {
		return eventvalidationcli.run(args, {open_root = catalog_read_root, close_root = catalog_close_root})
	}
	if eventsserve.claims(args) {
		return events_emit_serve_main(args)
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
	if !ev_parse_flags(args[1:], EV_LEAF_FLAGS[leaf], EV_LEAF_OPTIONAL[leaf], &flags) {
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
	revision: i64
	if .Revision in flags.seen {
		parsed, valid := es.parse_cursor(flags.value[.Revision])
		if !valid {
			return ev_usage(leaf, true)
		}
		revision = parsed
	}
	action: es.Reconcile_Action
	if .Action in flags.seen {
		parsed, valid := es.parse_action(flags.value[.Action])
		if !valid {
			return ev_usage(leaf, true)
		}
		action = parsed
	}
	bindings: [es.BINDINGS_MAX]es.Binding
	for i in 0 ..< flags.bind_count {
		parsed, valid := es.parse_binding(flags.binds[i])
		if !valid {
			return ev_usage(leaf, true)
		}
		bindings[i] = parsed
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
	auth := es.Authority_Request{ident = ident, position = position, token = flags.value[.Token]}
	versioned := .Sink in flags.seen
	switch leaf {
	case .Init:
		if flags.bind_count > 0 {
			e = es.store_init_bound(flags.value[.Store], flags.value[.Instance], bindings[:flags.bind_count])
		} else {
			e = es.store_init(flags.value[.Store], flags.value[.Instance])
		}
	case .Receive:
		snap, e = es.receive(flags.value[.Store], es.Receive_Request{ident = ident, position = position, file = flags.value[.File]})
	case .Replay:
		snap, e = es.replay(flags.value[.Store], ident)
	case .Deliver:
		if versioned {
			snap, e = es.deliver_bound(flags.value[.Store], es.Bound_Request{auth = auth, sink = flags.value[.Sink], revision = revision})
		} else {
			snap, e = es.deliver(flags.value[.Store], auth)
		}
	case .Ack:
		if versioned {
			snap, e = es.ack_bound(flags.value[.Store], es.Bound_Request{auth = auth, sink = flags.value[.Sink], revision = revision})
		} else {
			snap, e = es.ack(flags.value[.Store], auth)
		}
	case .Reconcile:
		request := es.Reconcile_Request{auth = auth, sink = flags.value[.Sink], revision = revision, action = action}
		snap, e = es.reconcile(flags.value[.Store], request)
	}
	return ev_finish(leaf, &snap, e, leaf == .Init && flags.bind_count > 0)
}
