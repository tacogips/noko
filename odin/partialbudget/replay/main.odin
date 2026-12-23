package main

// ITF replay runner for odin/partialbudget/model.qnt. It is an external
// consumer of the public package. Each row decodes its complete input from
// `inp`, runs the production transition on the runner's own state and compares
// every field and the result with `s` and `res`.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import pb ".."

STATE_VARS := [?]string{"s", "inp", "res"}
INP_FIELDS := [?]string{
	"op", "wall", "mono", "epoch", "ok", "canc", "gen", "ord", "lim", "budget", "parent", "maxb",
	"backoff", "maxra", "kind", "applied", "retry", "ra", "clean", "hist", "cc",
}
S_FIELDS := [?]string{
	"phase", "effect", "stop", "limit", "spent", "ticket", "gen", "epoch", "budget", "startWall",
	"startMono", "expiry", "lastWall", "lastMono", "debit", "backoff", "maxRa", "due", "seen",
	"seenApplied", "seenRetry", "seenRetryMs", "seenMono", "conflicted", "applied", "joined", "accepted",
}

PHASES := [pb.Phase]string{.Empty = "empty", .Queued = "queued", .Dispatched = "dispatched", .Closed = "closed"}
EFFECTS := [pb.Effect]string{
	.Not_Dispatched = "not_dispatched", .Pending = "pending", .Not_Applied = "not_applied",
	.Applied = "applied", .Unknown = "unknown",
}
STOPS := [pb.Stop]string{
	.None = "none", .Cancelled = "cancelled", .Expired = "expired", .Clock_Regressed = "clock_regressed",
	.Clock_Lost = "clock_lost", .Epoch_Changed = "epoch_changed", .Cancel_Source_Lost = "cancel_source_lost",
	.Attempts_Exhausted = "attempts_exhausted", .Delay_Does_Not_Fit = "delay_does_not_fit",
	.Bad_Retry_After = "bad_retry_after", .Rejected = "rejected",
}
KINDS := [pb.Kind]string{
	.None = "none", .Success = "success", .Untouched_Transient = "transient",
	.Untouched_Permanent = "permanent", .Disconnected = "disconnected", .Unreadable = "unreadable",
	.Ambiguous = "ambiguous",
}
RETRIES := [pb.Retry_After]string{.Absent = "absent", .Value = "value", .Malformed = "malformed"}
OPS := [pb.Op]string{
	.Admit = "admit", .Check = "check", .Dispatch = "dispatch", .Observe = "observe", .Join = "join",
	.Reopen = "reopen",
}
RESULTS := [pb.Result]string{
	.Ok = "ok", .Invalid = "invalid", .Stale = "stale", .Ignored = "ignored", .Stopped = "stopped",
	.Waiting = "waiting",
}

Action :: struct {
	is_init: bool,
	event:   pb.Event,
}

Expected :: struct {
	state:  pb.State,
	result: pb.Result,
}

State :: struct {
	value:  pb.State,
	result: pb.Result,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(r: q.Record, name: string) -> (out: u64, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(r, name), i64) or_return
	if x < 0 {
		return 0, fault("negative number")
	}
	return u64(x), nil
}

flag :: proc(r: q.Record, name: string) -> (out: bool, err: q.Decode_Error) {
	return q.expect_bool(q.field_value(r, name))
}

choice :: proc(r: q.Record, name: string, names: [$E]string) -> (out: E, err: q.Decode_Error) {
	names := names
	text := q.expect_string(q.field_value(r, name)) or_return
	for item, value in names {
		if item == text {
			return value, nil
		}
	}
	return out, fault("value outside the model alphabet")
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op := q.expect_string(q.field_value(inp, "op")) or_return
	if op == "init" {
		act.is_init = true
		return
	}
	e := &act.event
	e.op = choice(inp, "op", OPS) or_return
	e.at.wall_ms = number(inp, "wall") or_return
	e.at.mono_ms = number(inp, "mono") or_return
	e.at.epoch = number(inp, "epoch") or_return
	e.at.ok = flag(inp, "ok") or_return
	e.cancelled = flag(inp, "canc") or_return
	e.generation = number(inp, "gen") or_return
	e.ordinal = u32(number(inp, "ord") or_return)
	e.limit = u32(number(inp, "lim") or_return)
	e.budget_ms = number(inp, "budget") or_return
	e.parent_ms = number(inp, "parent") or_return
	e.max_budget_ms = number(inp, "maxb") or_return
	e.backoff_ms = number(inp, "backoff") or_return
	e.max_retry_after_ms = number(inp, "maxra") or_return
	e.kind = choice(inp, "kind", KINDS) or_return
	e.applied = u8(number(inp, "applied") or_return)
	e.retry = choice(inp, "retry", RETRIES) or_return
	e.retry_after_ms = number(inp, "ra") or_return
	e.cleanup_ok = flag(inp, "clean") or_return
	e.history_continuous = flag(inp, "hist") or_return
	e.cancel_continuous = flag(inp, "cc") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (out: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	out.result = choice(row, "res", RESULTS) or_return
	s := &out.state
	s.phase = choice(st, "phase", PHASES) or_return
	s.effect = choice(st, "effect", EFFECTS) or_return
	s.stop = choice(st, "stop", STOPS) or_return
	s.limit = u32(number(st, "limit") or_return)
	s.spent = u32(number(st, "spent") or_return)
	s.ticket = u32(number(st, "ticket") or_return)
	s.generation = number(st, "gen") or_return
	s.epoch = number(st, "epoch") or_return
	s.budget_ms = number(st, "budget") or_return
	s.start_wall_ms = number(st, "startWall") or_return
	s.start_mono_ms = number(st, "startMono") or_return
	s.expiry_wall_ms = number(st, "expiry") or_return
	s.last_wall_ms = number(st, "lastWall") or_return
	s.last_mono_ms = number(st, "lastMono") or_return
	s.debit_ms = number(st, "debit") or_return
	s.backoff_ms = number(st, "backoff") or_return
	s.max_retry_after_ms = number(st, "maxRa") or_return
	s.due_mono_ms = number(st, "due") or_return
	s.seen = choice(st, "seen", KINDS) or_return
	s.seen_applied = u8(number(st, "seenApplied") or_return)
	s.seen_retry = choice(st, "seenRetry", RETRIES) or_return
	s.seen_retry_ms = number(st, "seenRetryMs") or_return
	s.seen_mono_ms = number(st, "seenMono") or_return
	s.conflicted = flag(st, "conflicted") or_return
	s.applied = u8(number(st, "applied") or_return)
	s.joined = flag(st, "joined") or_return
	s.accepted = flag(st, "accepted") or_return
	return
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	if !act.is_init {
		return false
	}
	s^ = {}
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if act.is_init {
		return false
	}
	s.value, s.result = pb.apply(s.value, act.event)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a, b := e.state, s.value
	q.check_field(diffs, "res", e.result, s.result)
	q.check_field(diffs, "phase", a.phase, b.phase)
	q.check_field(diffs, "effect", a.effect, b.effect)
	q.check_field(diffs, "stop", a.stop, b.stop)
	q.check_field(diffs, "limit", a.limit, b.limit)
	q.check_field(diffs, "spent", a.spent, b.spent)
	q.check_field(diffs, "ticket", a.ticket, b.ticket)
	q.check_field(diffs, "gen", a.generation, b.generation)
	q.check_field(diffs, "epoch", a.epoch, b.epoch)
	q.check_field(diffs, "budget", a.budget_ms, b.budget_ms)
	q.check_field(diffs, "startWall", a.start_wall_ms, b.start_wall_ms)
	q.check_field(diffs, "startMono", a.start_mono_ms, b.start_mono_ms)
	q.check_field(diffs, "expiry", a.expiry_wall_ms, b.expiry_wall_ms)
	q.check_field(diffs, "lastWall", a.last_wall_ms, b.last_wall_ms)
	q.check_field(diffs, "lastMono", a.last_mono_ms, b.last_mono_ms)
	q.check_field(diffs, "debit", a.debit_ms, b.debit_ms)
	q.check_field(diffs, "backoff", a.backoff_ms, b.backoff_ms)
	q.check_field(diffs, "maxRa", a.max_retry_after_ms, b.max_retry_after_ms)
	q.check_field(diffs, "due", a.due_mono_ms, b.due_mono_ms)
	q.check_field(diffs, "seen", a.seen, b.seen)
	q.check_field(diffs, "seenApplied", a.seen_applied, b.seen_applied)
	q.check_field(diffs, "seenRetry", a.seen_retry, b.seen_retry)
	q.check_field(diffs, "seenRetryMs", a.seen_retry_ms, b.seen_retry_ms)
	q.check_field(diffs, "seenMono", a.seen_mono_ms, b.seen_mono_ms)
	q.check_field(diffs, "conflicted", a.conflicted, b.conflicted)
	q.check_field(diffs, "applied", a.applied, b.applied)
	q.check_field(diffs, "joined", a.joined, b.joined)
	q.check_field(diffs, "accepted", a.accepted, b.accepted)
	return len(diffs^) == 0
}

action_name :: proc(act: Action) -> string {
	return act.is_init ? "init" : OPS[act.event.op]
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "partialbudget",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
