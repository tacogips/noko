// Parsing and help for `noko specialist`, `noko drone` and the delegated form of
// the work review actions. Pure and portable. It borrows argv, never echoes it
// and rejects every malformed form before any IO.
package workcli

import operator "../operator"
import wb "../workboard"

// The closed status of the one local operation a delegated run can execute.
Literal_Status :: enum u8 {
	Ok,
	Failed,
}

// Implemented by the executable. It borrows input, fills the caller's buffer
// and retains neither slice.
Literal_Runner :: #type proc(ctx: rawptr, input: string, out: []u8) -> (n: int, status: Literal_Status)

Verb_Kind :: enum u8 {
	Preview,
	List,
	Status,
	Monitor,
	Edit,
	Approve,
}

// The private app root of proposal resolution when --store is omitted.
DRONE_ROOT_ENV :: "NOKO_DRONE_ROOT"

Verb :: struct {
	group, action: string,
	kind:          Verb_Kind,
	route:         wb.Route,
}

@(rodata)
VERBS := [?]Verb {
	{"specialist", "preview", .Preview, .None},
	{"specialist", "delegate", .Edit, .Delegate},
	{"specialist", "renew", .Edit, .Renew},
	{"specialist", "run", .Edit, .Run},
	{"specialist", "handover", .Edit, .Handover},
	{"specialist", "release", .Edit, .Release},
	{"specialist", "resume", .Edit, .Resume},
	{"specialist", "retry", .Edit, .Retry},
	{"drone", "list", .List, .None},
	{"drone", "status", .Status, .None},
	{"drone", "monitor", .Monitor, .None},
	{"drone", "answer", .Edit, .Answer},
	{"drone", "cancel", .Edit, .Cancel},
	{"drone", "approve", .Approve, .Approve},
	{"work", "accept", .Edit, .Accept},
	{"work", "reject", .Edit, .Reject},
	{"work", "supersede", .Edit, .Supersede},
	{"work", "reopen", .Edit, .Reopen},
}

Flag :: enum u8 {
	Store,
	Topics,
	Bot,
	Topic,
	Task,
	Name,
	Json,
	Worker,
	Reviewer,
	Ttl,
	Input,
	Attempt,
	Epoch,
	Phase,
	After,
	Profile,
	Target,
	Operation,
	Write,
	Expected,
	Request,
	Signature,
	// Only `drone approve` accepts it.
	Decline,
}

Flags :: bit_set[Flag;u32]

@(rodata)
FLAG_NAMES := [Flag]string {
	.Store     = "--store",
	.Topics    = "--topics",
	.Bot       = "--bot",
	.Topic     = "--topic",
	.Task      = "--task",
	.Name      = "--name",
	.Json      = "--json",
	.Worker    = "--worker",
	.Reviewer  = "--reviewer",
	.Ttl       = "--ttl",
	.Input     = "--input",
	.Attempt   = "--attempt",
	.Epoch     = "--epoch",
	.Phase     = "--phase",
	.After     = "--after",
	.Profile   = "--profile",
	.Target    = "--target",
	.Operation = "--operation",
	.Write     = "--write",
	.Expected  = "--expected",
	.Request   = "--request",
	.Signature = "--signature",
	.Decline   = "--reject",
}

Approve_Args :: struct {
	id:       string, // borrowed from argv
	store:    string, // empty when --store is omitted
	decision: wb.Proposal_Decision,
	json:     bool,
}

// args are the arguments after `approve`: one proposal id and the options in any
// order, each at most once.
parse_approve :: proc(args: []string) -> (p: Approve_Args, ok: bool) {
	seen: Flags
	i := 0
	for i < len(args) {
		arg := args[i]
		i += 1
		flag: Flag
		switch arg {
		case FLAG_NAMES[.Store]: flag = .Store
		case FLAG_NAMES[.Json]: flag = .Json
		case FLAG_NAMES[.Decline]: flag = .Decline
		case:
			if p.id != "" || !wb.proposal_id_valid(arg) {return {}, false}
			p.id = arg
			continue
		}
		if flag in seen {return {}, false}
		seen += {flag}
		#partial switch flag {
		case .Store:
			if i >= len(args) || !path_ok(args[i]) {return {}, false}
			p.store = args[i]
			i += 1
		case .Json: p.json = true
		case .Decline: p.decision = .Reject
		}
	}
	return p, p.id != ""
}

MAX_ENVELOPE :: 16 * 1024
LIST_LIMIT :: 32

Delegation_Args :: struct {
	verb:                    Verb,
	seen:                    Flags,
	values:                  [Flag]string,
	topic:                   wb.Topic_ID,
	name:                    wb.Name,
	bot, task, ttl:          u64,
	attempt, epoch, after:   u64,
	expected:                u64,
	worker, reviewer:        wb.Key,
	phase:                   wb.Phase,
}

@(private)
verb_find :: proc(group, action: string) -> (Verb, bool) {
	for v in VERBS {
		if v.group == group && v.action == action {return v, true}
	}
	return {}, false
}

@(private)
allowed_flags :: proc(v: Verb) -> (allowed, required: Flags) {
	required = {.Store, .Topics, .Bot, .Topic}
	if v.kind != .List {required += {.Task, .Name}}
	allowed = required + {.Json}
	switch v.kind {
	case .Preview:
		required += {.Worker, .Reviewer, .Ttl, .Input}
		allowed += {.Worker, .Reviewer, .Ttl, .Input}
	case .List:
		allowed += {.Phase, .After}
	case .Monitor:
		required += {.Attempt, .Epoch}
		allowed += {.Attempt, .Epoch}
	case .Status:
	case .Approve:
		// Parsed by parse_approve, which has its own closed grammar.
		return {}, {}
	case .Edit:
		// Missing authority is a denial, decided later, not a usage error.
		required += {.Request, .Signature}
		allowed += {.Profile, .Target, .Operation, .Write, .Expected, .Request, .Signature}
	}
	return
}

// args are the arguments after the action word.
parse_delegation :: proc(v: Verb, args: []string) -> (p: Delegation_Args, ok: bool) {
	p.verb = v
	allowed, required := allowed_flags(v)
	i := 0
	for i < len(args) {
		flag: Flag
		found := false
		for f in Flag {
			if FLAG_NAMES[f] == args[i] {
				flag, found = f, true
				break
			}
		}
		if !found || flag not_in allowed || flag in p.seen {return {}, false}
		p.seen += {flag}
		i += 1
		if flag == .Json || flag == .Write {continue}
		if i >= len(args) {return {}, false}
		p.values[flag] = args[i]
		i += 1
	}
	if required - p.seen != {} {return {}, false}
	if !path_ok(p.values[.Store]) || !path_ok(p.values[.Topics]) {return {}, false}
	p.topic = wb.topic_make(p.values[.Topic]) or_return
	for f in ([]Flag{.Bot, .Task, .Ttl, .Attempt, .Epoch, .After, .Expected}) {
		if f not_in p.seen {continue}
		value := parse_u64(p.values[f]) or_return
		// Zero is a board version or a cursor, never an identifier.
		if value == 0 && f != .After && f != .Expected {return {}, false}
		#partial switch f {
		case .Bot: p.bot = value
		case .Task: p.task = value
		case .Ttl: p.ttl = value
		case .Attempt: p.attempt = value
		case .Epoch: p.epoch = value
		case .After: p.after = value
		case .Expected: p.expected = value
		}
	}
	if p.ttl > wb.MAX_TTL {return {}, false}
	if .Name in p.seen {p.name = wb.name_make(p.values[.Name]) or_return}
	if .Worker in p.seen && !hex_decode(p.values[.Worker], p.worker[:]) {return {}, false}
	if .Reviewer in p.seen && !hex_decode(p.values[.Reviewer], p.reviewer[:]) {return {}, false}
	if .Input in p.seen && !text_ok(p.values[.Input]) {return {}, false}
	if .Phase in p.seen {
		found := false
		for phase in wb.Phase {
			if PHASE_NAMES[phase] == p.values[.Phase] {p.phase, found = phase, true}
		}
		if !found {return {}, false}
	}
	return p, true
}

@(private)
usage_line :: proc(b: ^Buffer, v: Verb) {
	put(b, "  noko ")
	put(b, v.group)
	put(b, " ")
	put(b, v.action)
	if v.kind == .Approve {
		put(b, " <proposal-id> [--reject] [--store DIR] [--json]\n")
		return
	}
	put(b, " --store DIR --topics DIR --bot B --topic topic:SLUG")
	if v.kind != .List {put(b, " --task T --name NAME")}
	switch v.kind {
	case .Preview: put(b, " --worker HEX --reviewer HEX --ttl S --input TEXT")
	case .List: put(b, " [--phase PHASE] [--after T]")
	case .Monitor: put(b, " --attempt A --epoch E")
	case .Status:
	case .Edit:
		put(b, " EDIT")
	case .Approve:
	}
	put(b, " [--json]\n")
}

// Help reads no file, opens no store and grants nothing.
delegation_help :: proc(b: ^Buffer, group, action: string) {
	put(b, "noko ")
	put(b, group)
	put(b, ": local specialist delegation over one private board and one private topic policy\n")
	if action == "" && group != "work" {
		e, found := operator.lookup(group == "drone" ? "noko.drone" : "noko.specialist")
		if found {put_entry(b, e, true)}
	}
	for v in VERBS {
		if v.group != group || (action != "" && v.action != action) {continue}
		usage_line(b, v)
	}
	if group == "specialist" && action == "" {
		put(b, "Review of a delivered run by the designated reviewer\n")
		for v in VERBS {
			if v.group == "work" {usage_line(b, v)}
		}
	}
	put(b, "EDIT is --profile local --target local --operation noko.")
	put(b, group)
	put(b, ".ACTION --write --expected VERSION --request HEX --signature HEX\n")
	put(b, "The request is a canonical NKWHREQ2 envelope signed offline. No private key is read.\n")
	if group == "drone" && action == "" {
		put(b, "Without --store and --topics, drones started by noko send:\n")
		put(b, "  noko drone list [--topic SLUG] [--status STATUS] [--output text|json]\n")
		put(b, "  noko drone status ID [--follow] [--output text|json]\n")
		put(b, "  noko drone cancel ID [--output text|json]\n")
		put(b, "Remote workers and serving tickets are not supported; the signed forms take no provider or model.\n")
		return
	}
	put(b, "Remote workers, providers, models and serving tickets are not supported.\n")
}
