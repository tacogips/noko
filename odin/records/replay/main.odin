package main

// ITF replay runner for odin/records/service_records.qnt.
//
// Trace text is untrusted. Names are matched against static tables, integers
// are range checked and nothing from a trace is printed as text. Every step
// drives the public production decisions from the decoded inputs alone:
// records.valid_scope and records.admit_key for admission, records.decide for
// the checked transition, and memory.stage, memory.select and memory.reopen
// for the pending write, its commit and recovery. Expected state is read only
// in compare, so an expected value is never used as the actual answer.
//
// The scoped heads and the two channel slots belong to this runner. The owner
// process that persists them is a separate package and is not exercised here.
//
// Targeted faults are compiled into the production package, not into this
// runner: build with -define:MEMORY_MUTANT=NAME to apply one. The trace set in
// tests/service_records/model_check.py names the intended divergence for each of
// stale_accept, tombstone_reset, scope_leak, select_early and reopen_promote.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import memory "../../memory"
import records ".."

SCOPE_COUNT :: 2
CHANNEL_COUNT :: 2

// The model fixes one key per scope and spells key classes out by name.
SCOPES := [SCOPE_COUNT]string{"a", "b"}
STREAM_KEY :: "k"
KEY_PAGE :: records.PAGE_STATE_PREFIX + STREAM_KEY
KEY_GATEWAY :: records.GATEWAY_PREFIX + STREAM_KEY
KEY_BLANK :: " \t"

// The model abstracts the value to a live or deleted state. Any fixed nonzero
// digest stands for a stored value.
VALUE_DIGEST := memory.Digest{0 = 1}

STATE_VARS := [?]string{"inp", "ha", "hb", "p1", "p2", "up", "out", "adv"}
INP_FIELDS := [?]string{"op", "ch", "scope", "verb", "expected", "key", "at"}
HEAD_FIELDS := [?]string{"live", "rev"}
PEND_FIELDS := [?]string{"active", "scope", "parent", "rev", "live"}

HEAD_LIVE_NAMES := [SCOPE_COUNT]string{"ha.live", "hb.live"}
HEAD_REV_NAMES := [SCOPE_COUNT]string{"ha.rev", "hb.rev"}
HEAD_EXISTS_NAMES := [SCOPE_COUNT]string{"ha.exists", "hb.exists"}
PEND_ACTIVE_NAMES := [CHANNEL_COUNT]string{"p1.active", "p2.active"}
PEND_SCOPE_NAMES := [CHANNEL_COUNT]string{"p1.scope", "p2.scope"}
PEND_PARENT_NAMES := [CHANNEL_COUNT]string{"p1.parent", "p2.parent"}
PEND_REV_NAMES := [CHANNEL_COUNT]string{"p1.rev", "p2.rev"}
PEND_LIVE_NAMES := [CHANNEL_COUNT]string{"p1.live", "p2.live"}

Op :: enum u8 {
	Init,
	Submit,
	Commit,
	Seed,
	Crash,
	Reopen,
}

Key_Class :: enum u8 {
	Ok,
	Page,
	Gateway,
	Blank,
}

Outcome :: enum u8 {
	Init,
	Staged,
	Denied,
	Noop,
	Conflict,
	Overflow,
	Committed,
	Unselected,
	Seeded,
	Crashed,
	Reopened,
}

OUTCOME_NAMES := [Outcome]string {
	.Init       = "Init",
	.Staged     = "Staged",
	.Denied     = "Denied",
	.Noop       = "Noop",
	.Conflict   = "Conflict",
	.Overflow   = "Overflow",
	.Committed  = "Committed",
	.Unselected = "Unselected",
	.Seeded     = "Seeded",
	.Crashed    = "Crashed",
	.Reopened   = "Reopened",
}

// Decoded inputs of one step. Indexes are zero based. Unused ones stay zero.
Action :: struct {
	op:        Op,
	channel:   int,
	scope:     int,
	at:        int,
	set:       bool, // false is a delete
	expected:  u64,
	key_class: Key_Class,
}

Head_View :: struct {
	live: bool,
	rev:  u64,
}

Pend_View :: struct {
	active:       bool,
	scope:        string,
	parent, rev:  u64,
	live:         bool,
}

Expected :: struct {
	heads:   [SCOPE_COUNT]Head_View,
	pending: [CHANNEL_COUNT]Pend_View,
	up:      bool,
	out:     string,
	adv:     i64,
}

State :: struct {
	heads:   [SCOPE_COUNT]records.Head,
	pending: [CHANNEL_COUNT]memory.Pending,
	up:      bool,
	out:     Outcome,
	adv:     i64, // revision gained by the head that committed in this step
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_u64 :: proc(r: q.Record, name: string) -> (v: u64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), u64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
}

get_i64 :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_record :: proc(r: q.Record, name: string) -> (v: q.Record, err: q.Decode_Error) {
	rec, e := q.expect_record(q.field_value(r, name))
	if e != nil {
		return nil, q.in_field(e, name)
	}
	return rec, nil
}

// The index of a scope name, or -1 when it names no scope.
scope_index :: proc(name: string) -> int {
	for scope, i in SCOPES {
		if scope == name {
			return i
		}
	}
	return -1
}

// A scope name that must name a scope, or the empty name that must be unused.
decode_scope :: proc(name: string, used: bool) -> (index: int, err: q.Decode_Error) {
	if !used {
		if name != "" {
			return 0, fault("unexpected scope")
		}
		return 0, nil
	}
	index = scope_index(name)
	if index < 0 {
		return 0, fault("unknown scope")
	}
	return index, nil
}

key_of :: proc(c: Key_Class) -> string {
	switch c {
	case .Ok:
		return STREAM_KEY
	case .Page:
		return KEY_PAGE
	case .Gateway:
		return KEY_GATEWAY
	case .Blank:
		return KEY_BLANK
	}
	return ""
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return

	switch get_str(inp, "op") or_return {
	case "init":
		act.op = .Init
	case "submit":
		act.op = .Submit
	case "commit":
		act.op = .Commit
	case "seed":
		act.op = .Seed
	case "crash":
		act.op = .Crash
	case "reopen":
		act.op = .Reopen
	case:
		return act, fault("unknown operation")
	}

	uses_channel := act.op == .Submit || act.op == .Commit
	channel := get_i64(inp, "ch") or_return
	if uses_channel {
		if channel < 1 || channel > CHANNEL_COUNT {
			return act, fault("channel out of range")
		}
		act.channel = int(channel) - 1
	} else if channel != 0 {
		return act, fault("unexpected channel")
	}

	act.scope = decode_scope(get_str(inp, "scope") or_return, act.op == .Submit || act.op == .Seed) or_return
	act.at = decode_scope(get_str(inp, "at") or_return, act.op == .Commit) or_return

	verb := get_str(inp, "verb") or_return
	key := get_str(inp, "key") or_return
	expected := get_u64(inp, "expected") or_return
	if act.op == .Submit {
		switch verb {
		case "set":
			act.set = true
		case "del":
			act.set = false
		case:
			return act, fault("unknown verb")
		}
		switch key {
		case "ok":
			act.key_class = .Ok
		case "page":
			act.key_class = .Page
		case "gateway":
			act.key_class = .Gateway
		case "blank":
			act.key_class = .Blank
		case:
			return act, fault("unknown key class")
		}
		act.expected = expected
	} else if verb != "" || key != "" || expected != 0 {
		return act, fault("unexpected submit field")
	}
	return
}

decode_head :: proc(row: q.Record, name: string) -> (v: Head_View, err: q.Decode_Error) {
	r := get_record(row, name) or_return
	q.require_exact_fields(r, HEAD_FIELDS[:]) or_return
	v.live = get_bool(r, "live") or_return
	v.rev = get_u64(r, "rev") or_return
	return
}

decode_pend :: proc(row: q.Record, name: string) -> (v: Pend_View, err: q.Decode_Error) {
	r := get_record(row, name) or_return
	q.require_exact_fields(r, PEND_FIELDS[:]) or_return
	v.active = get_bool(r, "active") or_return
	v.scope = get_str(r, "scope") or_return
	v.parent = get_u64(r, "parent") or_return
	v.rev = get_u64(r, "rev") or_return
	v.live = get_bool(r, "live") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.heads[0] = decode_head(row, "ha") or_return
	e.heads[1] = decode_head(row, "hb") or_return
	e.pending[0] = decode_pend(row, "p1") or_return
	e.pending[1] = decode_pend(row, "p2") or_return
	e.up = get_bool(row, "up") or_return
	e.out = get_str(row, "out") or_return
	e.adv = get_i64(row, "adv") or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State {
		up  = true,
		out = .Init,
	}
	return true
}

// Admission and the checked decision. Only an accepted change stages.
submit :: proc(s: ^State, a: Action) -> bool {
	if !s.up || s.pending[a.channel].active {
		return false
	}
	scope := SCOPES[a.scope]
	key := key_of(a.key_class)
	if !records.valid_scope(scope) || records.admit_key(key) != .None {
		s.out = .Denied
		return true
	}
	head := s.heads[a.scope]
	op := records.Op.Set if a.set else records.Op.Delete
	digest := VALUE_DIGEST if a.set else memory.Digest{}
	d := records.decide(op, head, a.expected, digest)
	switch d.verdict {
	case .Applied:
		verb := memory.Verb.Delete
		state := memory.State.Deleted
		if a.set {
			verb = .Update if head.live else .Put
			state = .Live
		}
		req := memory.Request {
			scope    = scope,
			key      = key,
			verb     = verb,
			expected = a.expected,
			digest   = digest,
		}
		rev := memory.Revision {
			version = d.revision,
			parent  = head.revision,
			state   = state,
			digest  = digest,
		}
		s.pending[a.channel] = memory.stage(req, memory.Decision{outcome = .Append, rev = rev})
		s.out = .Staged
	case .Noop:
		s.out = .Noop
	case .Conflict:
		s.out = .Conflict
	case .Overflow:
		s.out = .Overflow
	}
	return true
}

// Commit at a scope. The pending write is consumed whatever the answer.
commit :: proc(s: ^State, a: Action) -> bool {
	p := s.pending[a.channel]
	if !s.up || !p.active {
		return false
	}
	target := scope_index(p.scope)
	if target < 0 {
		return false
	}
	at_head := s.heads[a.at]
	observed := memory.Head {
		exists  = at_head.exists,
		version = at_head.revision,
		state   = .Live if at_head.live else .Deleted,
	}
	s.pending[a.channel] = {}
	if !memory.select(p, SCOPES[a.at], p.key, observed) {
		s.out = .Unselected
		return true
	}
	before := s.heads[target].revision
	s.heads[target] = records.Head {
		exists   = true,
		live     = p.rev.state == .Live,
		revision = p.rev.version,
	}
	s.adv = i64(p.rev.version) - i64(before)
	s.out = .Committed
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	s.adv = 0
	switch a.op {
	case .Init:
		return false
	case .Submit:
		return submit(s, a)
	case .Commit:
		return commit(s, a)
	case .Seed:
		// Restore a fresh stream at the signed maximum.
		if !s.up || s.heads[a.scope].revision != 0 {
			return false
		}
		s.heads[a.scope] = records.Head {
			exists   = true,
			live     = true,
			revision = memory.MAX_VERSION,
		}
		s.out = .Seeded
	case .Crash:
		if !s.up {
			return false
		}
		for &p in s.pending {
			p = memory.reopen(p)
		}
		s.up = false
		s.out = .Crashed
	case .Reopen:
		if s.up {
			return false
		}
		s.up = true
		s.out = .Reopened
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	for h, i in s.heads {
		ok = q.check_field(diffs, HEAD_LIVE_NAMES[i], e.heads[i].live, h.live) && ok
		ok = q.check_field(diffs, HEAD_REV_NAMES[i], e.heads[i].rev, h.revision) && ok
		// A stream has a row exactly when its revision is positive.
		ok = q.check_field(diffs, HEAD_EXISTS_NAMES[i], e.heads[i].rev > 0, h.exists) && ok
	}
	for p, i in s.pending {
		view := e.pending[i]
		ok = q.check_field(diffs, PEND_ACTIVE_NAMES[i], view.active, p.active) && ok
		ok = q.check_field(diffs, PEND_SCOPE_NAMES[i], view.scope, p.scope) && ok
		ok = q.check_field(diffs, PEND_PARENT_NAMES[i], view.parent, p.parent) && ok
		ok = q.check_field(diffs, PEND_REV_NAMES[i], view.rev, p.rev.version) && ok
		ok = q.check_field(diffs, PEND_LIVE_NAMES[i], view.live, p.rev.state == .Live) && ok
	}
	ok = q.check_field(diffs, "up", e.up, s.up) && ok
	ok = q.check_field(diffs, "outcome", e.out, OUTCOME_NAMES[s.out]) && ok
	ok = q.check_field(diffs, "adv", e.adv, s.adv) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:
		return "init"
	case .Submit:
		return "submit"
	case .Commit:
		return "commit"
	case .Seed:
		return "seed"
	case .Crash:
		return "crash"
	case .Reopen:
		return "reopen"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "servicerecords",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
