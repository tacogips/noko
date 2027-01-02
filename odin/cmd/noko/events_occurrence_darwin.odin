#+build darwin
package main

// `noko events occurrence`: one foreground inspect-first evaluation of the
// latest due occurrence of one authorized routine in an explicit private
// store. The observation, instance, routine, cursor and overlap counts are all
// flags. There is no clock read, timer, background job, workflow start or
// network access. Without --accept the store is only read.
//
// Exit 0 for success including no match, stale, skipped and duplicate. Exit 2
// for usage and invalid values. Exit 1 for a full queue, conflicts, ledger
// refusals and operational failures. One JSON line goes to stdout. Failure
// also writes one bounded slug to stderr.

import "core:sys/posix"
import es "../../eventstore"
import "../../occurrence"
import operator "../../operator"
import pdfcli "../../pdfcli"

@(private = "file")
Oc_Flag :: enum u8 {
	Store,
	Instance,
	Routine,
	Cursor,
	At,
	Zone,
	Cron,
	Every,
	Active,
	Queued,
	Binding_Policy,
	Binding_Max_Queued,
	Binding_Max_Concurrent,
	Workflow_Policy,
	Workflow_Max_Queued,
	Workflow_Max_Concurrent,
}

@(private = "file")
OC_REQUIRED :: bit_set[Oc_Flag]{.Store, .Instance, .Routine, .Cursor, .At, .Zone, .Active, .Queued}

@(private = "file")
oc_flag_of :: proc(text: string) -> (Oc_Flag, bool) {
	switch text {
	case "--store":
		return .Store, true
	case "--instance":
		return .Instance, true
	case "--routine":
		return .Routine, true
	case "--cursor":
		return .Cursor, true
	case "--at":
		return .At, true
	case "--zone":
		return .Zone, true
	case "--cron":
		return .Cron, true
	case "--every":
		return .Every, true
	case "--active":
		return .Active, true
	case "--queued":
		return .Queued, true
	case "--binding-policy":
		return .Binding_Policy, true
	case "--binding-max-queued":
		return .Binding_Max_Queued, true
	case "--binding-max-concurrent":
		return .Binding_Max_Concurrent, true
	case "--workflow-policy":
		return .Workflow_Policy, true
	case "--workflow-max-queued":
		return .Workflow_Max_Queued, true
	case "--workflow-max-concurrent":
		return .Workflow_Max_Concurrent, true
	}
	return .Store, false
}

@(private = "file")
Oc_Args :: struct {
	value:  [Oc_Flag]string,
	seen:   bit_set[Oc_Flag],
	accept: bool,
}

// Each flag at most once with one non-empty value that does not look like a
// flag. --accept takes no value. Unknown and extra arguments fail.
@(private = "file")
oc_parse_flags :: proc(args: []string, out: ^Oc_Args) -> bool {
	i := 0
	for i < len(args) {
		if args[i] == "--accept" {
			if out.accept {
				return false
			}
			out.accept = true
			i += 1
			continue
		}
		flag, known := oc_flag_of(args[i])
		if !known || flag in out.seen || i + 1 >= len(args) {
			return false
		}
		text := args[i + 1]
		if len(text) == 0 || (len(text) >= 2 && text[:2] == "--") {
			return false
		}
		out.value[flag] = text
		out.seen += {flag}
		i += 2
	}
	if out.seen & OC_REQUIRED != OC_REQUIRED {
		return false
	}
	return (.Cron in out.seen) != (.Every in out.seen)
}

// Canonical unsigned 32-bit decimal.
@(private = "file")
oc_parse_u32 :: proc(text: string) -> (value: u32, ok: bool) {
	if len(text) < 1 || len(text) > 10 || (len(text) > 1 && text[0] == '0') {
		return 0, false
	}
	v: u64
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + u64(c - '0')
	}
	if v > u64(max(u32)) {
		return 0, false
	}
	return u32(v), true
}

@(private = "file")
oc_layer :: proc(args: ^Oc_Args, policy, queued, concurrent: Oc_Flag) -> (layer: occurrence.Layer, ok: bool) {
	if policy in args.seen {
		layer.policy = args.value[policy]
	}
	if queued in args.seen {
		layer.max_queued, ok = oc_parse_u32(args.value[queued])
		if !ok {
			return {}, false
		}
		layer.has_queued = true
	}
	if concurrent in args.seen {
		layer.max_concurrent, ok = oc_parse_u32(args.value[concurrent])
		if !ok {
			return {}, false
		}
		layer.has_concurrent = true
	}
	return layer, true
}

@(private = "file")
oc_write :: proc(stream: pdfcli.Stream, text: string) -> bool {
	return pdfcli.write_all(stream, text)
}

@(private = "file")
oc_usage :: proc() -> int {
	_ = oc_write(.Err, "noko: error: usage\n")
	buf: [4096]u8
	if block, ok := operator.render_operation("noko.events.occurrence", buf[:]); ok {
		_ = oc_write(.Err, string(block))
	}
	return 2
}

@(private = "file")
oc_on_signal :: proc "c" (sig: posix.Signal) {
	es.request_cancel()
}

@(private = "file")
Oc_Out :: struct {
	data: [dynamic]u8,
}

@(private = "file")
oc_put :: proc(o: ^Oc_Out, text: string) {
	append(&o.data, text)
}

@(private = "file")
oc_put_int :: proc(o: ^Oc_Out, v: i64) {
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
	oc_put(o, string(buf[i:]))
}

@(private = "file")
oc_put_bool :: proc(o: ^Oc_Out, v: bool) {
	oc_put(o, "true" if v else "false")
}

@(private = "file")
oc_put_cap :: proc(o: ^Oc_Out, v: u32) {
	if v == 0 {
		oc_put(o, "null")
	} else {
		oc_put_int(o, i64(v))
	}
}

@(private = "file")
oc_verdict_name :: proc(v: es.Occurrence_Verdict) -> string {
	switch v {
	case .No_Match:
		return "no_match"
	case .Stale:
		return "stale"
	case .Skipped:
		return "skipped"
	case .New:
		return "new"
	case .Duplicate:
		return "duplicate"
	}
	return "no_match"
}

@(private = "file")
oc_render :: proc(o: ^Oc_Out, r: ^es.Occurrence_Result, e: es.Error, args: ^Oc_Args, position: i64) {
	ok := e == .None
	oc_put(o, `{"ok":`)
	oc_put_bool(o, ok)
	oc_put(o, `,"op":"occurrence","mode":"`)
	oc_put(o, "accept" if args.accept else "preview")
	oc_put(o, `"`)
	if !ok {
		oc_put(o, `,"error":"`)
		oc_put(o, es.error_slug(e))
		oc_put(o, `"`)
	}
	if r.evaluated {
		ev := &r.evaluation
		if ok {
			oc_put(o, `,"verdict":"`)
			oc_put(o, oc_verdict_name(r.verdict))
			oc_put(o, `","accepted":`)
			oc_put_bool(o, r.accepted)
		}
		oc_put(o, `,"outcome":"`)
		oc_put(o, occurrence.outcome_name(ev.outcome))
		oc_put(o, `","zone":"`)
		oc_put(o, args.value[.Zone])
		oc_put(o, `","observed":"`)
		oc_put(o, args.value[.At])
		oc_put(o, `","policy":"`)
		oc_put(o, occurrence.policy_name(ev.resolved.policy))
		oc_put(o, `","origin":"`)
		oc_put(o, occurrence.origin_name(ev.resolved.origin))
		oc_put(o, `","max_queued":`)
		oc_put_cap(o, ev.resolved.max_queued)
		oc_put(o, `,"max_concurrent":`)
		oc_put_cap(o, ev.resolved.max_concurrent)
		if ev.outcome != .No_Match {
			sel: [20]u8
			oc_put(o, `,"selected":"`)
			oc_put(o, occurrence.format_second(ev.selected, sel[:]))
			oc_put(o, `","age":`)
			oc_put_int(o, ev.age)
			oc_put(o, `,"source":"`)
			oc_put(o, es.occurrence_source(r))
			oc_put(o, `"`)
		}
		if ev.outcome == .Eligible {
			oc_put(o, `,"event":"`)
			oc_put(o, es.occurrence_event(r))
			oc_put(o, `","cursor":`)
			oc_put_int(o, position)
			oc_put(o, `,"decision":"`)
			oc_put(o, occurrence.decision_name(ev.decision))
			oc_put(o, `","active":`)
			oc_put_int(o, i64(ev.projected.active))
			oc_put(o, `,"queued":`)
			oc_put_int(o, i64(ev.projected.queued))
		}
	}
	s := &r.snapshot
	if s.found {
		oc_put(o, `,"duplicate":`)
		oc_put_bool(o, s.duplicate)
		oc_put(o, `,"committed":`)
		oc_put_int(o, s.committed)
		oc_put(o, `,"phase":"`)
		oc_put(o, ev_phase_name_pub(s.phase))
		oc_put(o, `","published":`)
		oc_put_bool(o, s.published)
		oc_put(o, `,"token":"`)
		oc_put(o, s.token)
		oc_put(o, `","receipt":`)
		if s.has_receipt {
			oc_put_int(o, s.receipt)
		} else {
			oc_put(o, "null")
		}
	}
	oc_put(o, "}\n")
}

@(private = "file")
ev_phase_name_pub :: proc(p: es.Phase) -> string {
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

occurrence_main :: proc(args: []string) -> int {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		buf: [4096]u8
		block, ok := operator.render_operation("noko.events.occurrence", buf[:])
		if !ok || !oc_write(.Out, string(block)) {
			return 1
		}
		return 0
	}
	flags: Oc_Args
	if !oc_parse_flags(args, &flags) {
		return oc_usage()
	}
	position, pok := es.parse_cursor(flags.value[.Cursor])
	active, aok := oc_parse_u32(flags.value[.Active])
	queued, qok := oc_parse_u32(flags.value[.Queued])
	binding, bok := oc_layer(&flags, .Binding_Policy, .Binding_Max_Queued, .Binding_Max_Concurrent)
	workflow, wok := oc_layer(&flags, .Workflow_Policy, .Workflow_Max_Queued, .Workflow_Max_Concurrent)
	if !pok || !aok || !qok || !bok || !wok {
		return oc_usage()
	}
	if len(flags.value[.Cron]) > occurrence.EXPR_MAX || len(flags.value[.Every]) > occurrence.EXPR_MAX || len(flags.value[.Zone]) > occurrence.ZONE_MAX {
		return oc_usage()
	}
	ignore := posix.SIG_IGN
	posix.signal(.SIGPIPE, cast(proc "c" (posix.Signal))ignore)
	posix.signal(.SIGINT, oc_on_signal)
	posix.signal(.SIGTERM, oc_on_signal)

	result, e := es.occurrence_run(
		flags.value[.Store],
		es.Occurrence_Request {
			instance = flags.value[.Instance],
			routine = flags.value[.Routine],
			observed = flags.value[.At],
			zone = flags.value[.Zone],
			cron = flags.value[.Cron],
			every = flags.value[.Every],
			position = position,
			binding = binding,
			workflow = workflow,
			counts = occurrence.Counts{active = active, queued = queued},
			accept = flags.accept,
		},
	)
	defer es.occurrence_result_destroy(&result)
	out: Oc_Out
	out.data = make([dynamic]u8, context.allocator)
	defer delete(out.data)
	oc_render(&out, &result, e, &flags, position)
	written := oc_write(.Out, string(out.data[:]))
	if e != .None {
		_ = oc_write(.Err, "noko: error: ")
		_ = oc_write(.Err, es.error_slug(e))
		_ = oc_write(.Err, "\n")
		return 2 if e == .Invalid_Input else 1
	}
	if !written {
		_ = oc_write(.Err, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}
