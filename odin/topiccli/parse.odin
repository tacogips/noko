// The noko topic command over one private topic-policy store.
//
// parse turns borrowed argv into a typed Request or a usage refusal without
// any effect: no clock, no storage, no input stream and no payload file. It checks
// shape, scope and consent in that order and decodes values last, so a denied
// command never consumes title bytes. run (run_darwin.odin) then performs at
// most one store call. Nothing here reads a board, a grant or a plan.
package topiccli

import tp "../topics"
import wb "../workboard"

// Compile-time seeded defects for negative controls. Empty in production.
MUTANT :: #config(TOPICCLI_MUTANT, "")

Action :: enum u8 {
	List,
	Show,
	Create,
	Rename,
	Reorder,
	Pin,
	Unpin,
	Pause,
	Snooze,
	Resume,
	Settle,
	Archive,
	Set_Policy,
	Activity,
}

@(rodata)
ACTION_NAMES := [Action]string {
	.List     = "list",
	.Show     = "show",
	.Create   = "create",
	.Rename   = "rename",
	.Reorder  = "reorder",
	.Pin      = "pin",
	.Unpin    = "unpin",
	.Pause    = "pause",
	.Snooze   = "snooze",
	.Resume   = "resume",
	.Settle   = "settle",
	.Archive  = "archive",
	.Set_Policy = "set-policy",
	.Activity = "activity",
}

Flag :: enum u8 {
	Store,
	Bot,
	Topic,
	Title,
	Order,
	Index,
	Until,
	Cursor,
	Limit,
	Output,
	Profile,
	Target,
	Operation,
	Write, // bare switch, takes no value
	Expected,
	Allow_Delegate_Tag, // repeatable
	Allow_Node, // repeatable
	Local_Only, // bare switch
	Preferred_Workflow, // repeatable
	Sync_Mode,
}
Flags :: bit_set[Flag;u32]

@(rodata)
FLAG_NAMES := [Flag]string {
	.Store     = "--store",
	.Bot       = "--bot",
	.Topic     = "--topic",
	.Title     = "--title",
	.Order     = "--order",
	.Index     = "--index",
	.Until     = "--until",
	.Cursor    = "--cursor",
	.Limit     = "--limit",
	.Output    = "--output",
	.Profile   = "--profile",
	.Target    = "--target",
	.Operation = "--operation",
	.Write     = "--write",
	.Expected  = "--expected",
	.Allow_Delegate_Tag = "--allow-delegate-tag",
	.Allow_Node         = "--allow-node",
	.Local_Only         = "--local-only",
	.Preferred_Workflow = "--preferred-workflow",
	.Sync_Mode          = "--sync-mode",
}

MAX_STORE :: 1024
DEFAULT_LIMIT :: tp.MAX_HISTORY
OPERATION_PREFIX :: "noko.topic."

CONSENT_FLAGS :: Flags{.Profile, .Target, .Operation, .Write, .Expected}
// Delegation settings accepted by create and set-policy.
POLICY_FLAGS :: Flags{.Allow_Delegate_Tag, .Allow_Node, .Local_Only, .Preferred_Workflow, .Sync_Mode}
REPEATABLE_FLAGS :: Flags{.Allow_Delegate_Tag, .Allow_Node, .Preferred_Workflow}
SWITCH_FLAGS :: Flags{.Write, .Local_Only}

is_write :: proc "contextless" (a: Action) -> bool {
	return a >= .Create && a <= .Set_Policy
}

// Flags an action accepts and the subset it requires.
allowed :: proc "contextless" (a: Action) -> (all, required: Flags) {
	switch a {
	case .List:
		return {.Store, .Bot, .Output}, {.Store, .Bot}
	case .Show:
		return {.Store, .Bot, .Topic, .Output}, {.Store, .Bot, .Topic}
	case .Activity:
		r := Flags{.Store, .Bot, .Topic, .Cursor, .Limit}
		return r + {.Output}, r
	case .Create, .Rename, .Reorder, .Pin, .Unpin, .Pause, .Snooze, .Resume, .Settle, .Archive, .Set_Policy:
		base := Flags{.Store, .Bot, .Topic} + CONSENT_FLAGS
		extra: Flags
		#partial switch a {
		case .Create:
			extra = {.Title, .Order}
		case .Rename:
			extra = {.Title}
		case .Reorder:
			extra = {.Order, .Index}
		case .Pin, .Unpin:
			extra = {.Order}
		case .Snooze:
			extra = {.Until}
		}
		optional: Flags
		if a == .Create || a == .Set_Policy {optional = POLICY_FLAGS}
		return base + extra + optional, base + extra
	}
	return {}, {}
}

Usage :: enum u8 {
	None,
	Help_Root,
	Help_Action,
	Bad,
	Repository_Required, // a well formed sync mode on a topic without a repository
	Unsupported_Mode, // remote-ref in the repository grammar, a failure before IO
}

// A parsed invocation. Every string borrows argv.
Request :: struct {
	action:   Action,
	store:    string,
	bot:      tp.MainBot_ID,
	topic:    tp.Topic_ID,
	title:    string,
	order:    tp.Order_Version,
	index:    u8,
	until:    tp.Tick,
	expected: tp.Revision,
	cursor:   tp.Cursor,
	limit:    int,
	json:     bool,
	policy:   tp.Policy,
	// The repository grammar only. The path borrows argv.
	positional: bool,
	local:      bool, // the default store of the trusted home
	variant:    Variant,
	path:       string,
	sync:       tp.Sync_Request,
}

// Canonical decimal through 2^63 minus 1. No sign, no leading zero, no space.
parse_u63 :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) < 1 || len(s) > 19 || (len(s) > 1 && s[0] == '0') {
		return 0, false
	}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (U63_MAX - d) / 10 {
			return 0, false
		}
		v = v * 10 + d
	}
	return v, true
}

U63_MAX :: u64(1 << 63 - 1)

// Exact local consent for one write: every consent flag present, profile and
// target local, the operation naming this very action, and the required
// version. Create must observe revision zero. Reads need none of it.
consent_ok :: proc(a: Action, seen: Flags, profile, target, operation: string, expected: tp.Revision) -> bool {
	when MUTANT == "skip_consent" {
		return true
	}
	if !is_write(a) || CONSENT_FLAGS - seen != {} {return false}
	if profile != "local" || target != "local" {return false}
	if len(operation) != len(OPERATION_PREFIX) + len(ACTION_NAMES[a]) {return false}
	if operation[:len(OPERATION_PREFIX)] != OPERATION_PREFIX || operation[len(OPERATION_PREFIX):] != ACTION_NAMES[a] {return false}
	if a == .Create && expected != 0 {return false}
	return true
}

// Both the bot and the topic of a cursor must equal the explicit selectors.
cursor_scope_ok :: proc(bot: tp.MainBot_ID, topic: tp.Topic_ID, c: tp.Cursor) -> bool {
	when MUTANT == "cursor_scope" {
		return c.bot == bot
	}
	return c.bot == bot && c.topic == topic
}

// B/topic:SLUG/AFTER with a nonzero bot and a typed topic.
parse_cursor :: proc(s: string) -> (c: tp.Cursor, ok: bool) {
	first, second := -1, -1
	for i in 0 ..< len(s) {
		if s[i] == '/' {
			if first < 0 {
				first = i
			} else if second < 0 {
				second = i
			} else {
				return {}, false
			}
		}
	}
	if first < 0 || second < 0 {return {}, false}
	b, bok := parse_u63(s[:first])
	after, aok := parse_u63(s[second + 1:])
	topic, tok := wb.topic_make(s[first + 1:second])
	if !bok || !aok || !tok || b == 0 {return {}, false}
	return tp.Cursor{bot = tp.MainBot_ID(b), topic = topic, after = tp.Sequence(after)}, true
}

parse :: proc(args: []string) -> (req: Request, usage: Usage) {
	if len(args) == 0 {
		return {}, .Bad
	}
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return {}, .Help_Root
	}
	found := false
	for name, a in ACTION_NAMES {
		if args[0] == name {
			req.action = a
			found = true
		}
	}
	if !found {
		return {}, .Bad
	}
	if len(args) == 2 && (args[1] == "--help" || args[1] == "-h") {
		return req, .Help_Action
	}
	if repository_form(req.action, args[1:]) {
		return parse_repository(req.action, args[1:])
	}
	return parse_explicit(args)
}

// The explicit selector grammar. args[0] is an already recognized action.
@(private)
parse_explicit :: proc(args: []string) -> (req: Request, usage: Usage) {
	for name, a in ACTION_NAMES {
		if args[0] == name {req.action = a}
	}

	// Phase one: shape. Collect borrowed values, reject unknown, repeated,
	// extraneous and valueless options. Nothing is decoded yet.
	all, required := allowed(req.action)
	when MUTANT == "skip_consent" {
		required -= CONSENT_FLAGS
	}
	seen: Flags
	vals: [Flag]string
	// Borrowed values of the repeatable flags in the order given.
	repeated: [Flag][tp.MAX_ENTRIES]string
	counts: [Flag]int
	i := 1
	for i < len(args) {
		flag: Flag
		known := false
		for name, f in FLAG_NAMES {
			if args[i] == name {
				flag = f
				known = true
			}
		}
		when MUTANT == "skip_consent" {
			if known && flag in CONSENT_FLAGS && flag not_in all {
				all += {flag}
			}
		}
		if !known || flag not_in all || (flag in seen && flag not_in REPEATABLE_FLAGS) {
			return {}, .Bad
		}
		seen += {flag}
		i += 1
		if flag in SWITCH_FLAGS {
			continue
		}
		if i >= len(args) {
			return {}, .Bad
		}
		if flag in REPEATABLE_FLAGS {
			if counts[flag] == tp.MAX_ENTRIES {return {}, .Bad}
			repeated[flag][counts[flag]] = args[i]
			counts[flag] += 1
		} else {
			vals[flag] = args[i]
		}
		i += 1
	}
	if required - seen != {} {
		return {}, .Bad
	}
	if .Local_Only in seen && .Allow_Node in seen {
		return {}, .Bad
	}

	// Phase two: scope. Bot, topic and cursor are typed and must agree.
	if .Store in seen {
		req.store = vals[.Store]
		if len(req.store) < 1 || len(req.store) > MAX_STORE {return {}, .Bad}
		for c in transmute([]u8)req.store {
			if c == 0 {return {}, .Bad}
		}
	}
	n, ok := parse_u63(vals[.Bot])
	if !ok || n == 0 {return {}, .Bad}
	req.bot = tp.MainBot_ID(n)
	if .Topic in seen {
		req.topic, ok = wb.topic_make(vals[.Topic])
		if !ok {return {}, .Bad}
	}
	if .Cursor in seen {
		req.cursor, ok = parse_cursor(vals[.Cursor])
		if !ok || !cursor_scope_ok(req.bot, req.topic, req.cursor) {return {}, .Bad}
	}

	// Phase three: consent, before any other value is decoded.
	if .Expected in seen {
		n, ok = parse_u63(vals[.Expected])
		if !ok {return {}, .Bad}
		req.expected = tp.Revision(n)
	}
	if is_write(req.action) && !consent_ok(req.action, seen, vals[.Profile], vals[.Target], vals[.Operation], req.expected) {
		return {}, .Bad
	}

	// Phase four: remaining values, including title bytes.
	if .Title in seen {
		req.title = vals[.Title]
		if len(req.title) > tp.MAX_TITLE || !wb.text_valid(req.title) {return {}, .Bad}
	}
	if .Order in seen {
		n, ok = parse_u63(vals[.Order])
		if !ok {return {}, .Bad}
		req.order = tp.Order_Version(n)
	}
	if .Index in seen {
		n, ok = parse_u63(vals[.Index])
		if !ok || n >= tp.MAX_TOPICS {return {}, .Bad}
		req.index = u8(n)
	}
	if .Until in seen {
		n, ok = parse_u63(vals[.Until])
		if !ok {return {}, .Bad}
		req.until = tp.Tick(n)
	}
	req.limit = DEFAULT_LIMIT
	if .Limit in seen {
		n, ok = parse_u63(vals[.Limit])
		if !ok || n < 1 || n > tp.MAX_HISTORY {return {}, .Bad}
		req.limit = int(n)
	}
	if .Output in seen {
		switch vals[.Output] {
		case "json": req.json = true
		case "text": req.json = false
		case: return {}, .Bad
		}
	}
	for k in 0 ..< counts[.Allow_Delegate_Tag] {
		if !tp.list_add(&req.policy.tags, repeated[.Allow_Delegate_Tag][k]) {return {}, .Bad}
	}
	for k in 0 ..< counts[.Allow_Node] {
		if !tp.list_add(&req.policy.nodes, repeated[.Allow_Node][k]) {return {}, .Bad}
	}
	for k in 0 ..< counts[.Preferred_Workflow] {
		if !tp.list_add(&req.policy.workflows, repeated[.Preferred_Workflow][k]) {return {}, .Bad}
	}
	req.policy.restrict_nodes = .Allow_Node in seen || .Local_Only in seen
	// Seeded defect: an empty allowlist becomes an absent one.
	when MUTANT == "collapse_local_only" {
		req.policy.restrict_nodes = .Allow_Node in seen
	}
	// The explicit selector form never changes a sync mode.
	if .Sync_Mode in seen {
		switch vals[.Sync_Mode] {
		case "bundle", "presynced": return {}, .Repository_Required
		case: return {}, .Bad
		}
	}
	return req, .None
}
