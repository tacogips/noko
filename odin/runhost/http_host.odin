package runhost

// Typed durable HTTP host (docs/migration/noko-grant-durable-host.md, Gate A).
// execute_with_turns composes the existing coordinator, Effect_Pool and store
// with the typed requests and trusted context of flowrun.run_with_turns. It
// adds no scheduler, event loop or journal. A worker starts only by consuming
// the Right minted from an acknowledged Dispatch, and the checked usage
// snapshot reaches the collector only after the exact committed success.

import fr "../flowrun"
import "../httpgrant"
import rs "../runstate"
import "../turnprofile"
import "base:intrinsics"
import "core:mem"
import "core:unicode/utf8"

// Borrowed typed inputs. They must stay immutable until the call returns.
@(private)
Http_Input :: struct {
	turns: []fr.Turn_Request,
	ctx:   fr.Turn_Context,
	usage: ^fr.Usage_Collector,
}

// Host side session clock of the workers and of the httpgrant ledger. On every
// sample it reads the platform clock and boot identity and compares the boot
// value with the admitted one. Any read failure, boot change or sample below
// the admission start returns max(u64), so every expiry check refuses, and
// latches `lost`, which the revocation probe reports. A lost clock is never a
// timestamp.
@(private)
Http_Clock :: struct {
	platform: Platform,
	boot:     [16]u8,
	start_ms: u64,
	lost:     u32, // atomic
}

@(private)
http_clock_now :: proc(ctx: rawptr) -> u64 {
	c := (^Http_Clock)(ctx)
	if c == nil || c.start_ms == 0 {
		return max(u64)
	}
	now, ok_now := now_of(c.platform)
	boot, ok_boot := boot_of(c.platform)
	if !ok_now || !ok_boot || boot != c.boot || now < c.start_ms {
		intrinsics.atomic_store(&c.lost, 1)
		return max(u64)
	}
	return now
}

// The worker revocation probe. A lost clock or boot change, and an external
// signal of the platform, revoke.
@(private)
http_clock_revoked :: proc(ctx: rawptr) -> bool {
	c := (^Http_Clock)(ctx)
	if c == nil {
		return true
	}
	_ = http_clock_now(ctx)
	if intrinsics.atomic_load(&c.lost) != 0 {
		return true
	}
	return c.platform.signalled != nil && c.platform.signalled(c.platform.ctx)
}

// The checked snapshot of one joined job, held privately until its exact
// success is proven committed. Never exposed and never persisted.
@(private)
Http_Pending :: struct {
	valid:    bool,
	env:      Envelope,
	snap:     fr.Usage_Snapshot,
	ref:      rs.Ref,
	// The proposal handed to the store was exactly Complete/Success of env.key.
	proposed: bool,
}

// The typed sibling of execute. Absent grants and empty typed inputs keep the
// plain behavior byte for byte. Any partial or mixed input is refused with
// "denied" and no durable change.
execute_with_turns :: proc(
	req: Request, platform: Platform, turns: []fr.Turn_Request, ctx: fr.Turn_Context, usage: ^fr.Usage_Collector,
	a: mem.Allocator, out: ^Report,
) -> int {
	empty_ctx := ctx.broker.lease == nil && ctx.broker.redeem == nil && ctx.broker.issuer == 0 && ctx.broker.ctx == nil &&
		len(ctx.offers) == 0 && ctx.revoke.revoked == nil && ctx.revoke.ctx == nil && ctx.progress.emit == nil &&
		ctx.progress.ctx == nil && ctx.plan == 0 && ctx.owner_epoch == 0 && ctx.execution == 0 && ctx.clock_id == 0
	if len(turns) == 0 && empty_ctx && usage == nil {
		return execute(req, platform, a, out)
	}
	if len(turns) == 0 || len(turns) > fr.MAX_TURN_NODES || len(ctx.offers) != len(turns) {
		out^ = {}
		out.verb = req.verb
		out.op = req.op
		report_error(out, "denied")
		return exit_for_report(out)
	}
	in_ := Http_Input{turns = turns, ctx = ctx, usage = usage}
	return execute_in(req, platform, a, out, &in_)
}

// Actual prompt gate at dispatch. Nonblank, bounded, without NUL, valid UTF-8.
@(private)
http_prompt_ok :: proc(prompt: string) -> bool {
	return turnprofile.prompt_shape_valid(prompt) && utf8.valid_string(prompt)
}

// Admission checks that need no durable state and mint no right. A false
// answer is a refusal before Dispatch is proposed.
@(private)
http_preflight :: proc(s: ^Session, key: rs.Key, prompt: string) -> bool {
	if !s.http_on || s.http == nil || !http_prompt_ok(prompt) {
		return false
	}
	if key.attempt == 0 || key.ticket.serial == 0 || key.ticket.run_id != s.identity.run_id {
		return false
	}
	// Checked successors of the generation and revision. Neither is consumed.
	if s.next_gen == max(u64) || s.head.revision == max(u64) {
		return false
	}
	free_slot := false
	for slot in s.slots {
		if !slot.in_use {
			free_slot = true
		}
	}
	if !free_slot || is_terminal(s) || !http_live_ok(s, key) {
		return false
	}
	return true
}

// Revocation, session clock, binding and a non redeeming lease check of the
// attempt, all before Dispatch can burn a durable attempt. The lease call reads
// no credential and consumes nothing.
@(private)
http_live_ok :: proc(s: ^Session, key: rs.Key) -> bool {
	ctx := s.typed.ctx
	if ctx.revoke.revoked == nil || ctx.revoke.revoked(ctx.revoke.ctx) || http_clock_revoked(&s.http_clock) {
		return false
	}
	now := http_clock_now(&s.http_clock)
	if now == max(u64) || now < s.head.last_ms || !recheck_binding(s) {
		return false
	}
	_, rem_ok := fr.remaining_ms(s.head.header.start_ms, now, s.head.header.deadline_ms)
	if !rem_ok {
		return false
	}
	if ctx.broker.lease == nil {
		return false
	}
	node_id := fr.plan_node_id(s.plan, key.ticket.step)
	turn: ^fr.Turn_Request
	for i in 0 ..< len(s.typed.turns) {
		if s.typed.turns[i].node_id == node_id {
			turn = &s.typed.turns[i]
		}
	}
	handle: httpgrant.Handle
	found := false
	for o in ctx.offers {
		if o.node_id == node_id {
			handle, found = o.handle, true
		}
	}
	if turn == nil || !found {
		return false
	}
	lease, ok := ctx.broker.lease(ctx.broker.ctx, handle)
	base := turnprofile.base_of(turnprofile.profile_of(turn.request.vendor))
	return ok && lease.handle == handle && lease.provider == turn.request.vendor && lease.model == turn.request.model &&
		lease.endpoint == base && lease.clock_id == ctx.clock_id && lease.end_ms > now
}

// Collects the pending snapshot once, only for a head that holds the exact
// committed success: the matching receipt, ticket, attempt and result digest.
@(private)
http_collect :: proc(s: ^Session) {
	p := s.pend
	s.pend = {}
	if !p.valid || s.typed == nil || s.typed.usage == nil || s.head == nil {
		return
	}
	idx := int(p.env.key.ticket.serial) - 1
	if idx < 0 || idx >= len(s.head.receipts) {
		return
	}
	r := s.head.receipts[idx]
	if r.disposition != .Success || r.ticket != p.env.key.ticket || r.attempt != p.env.key.attempt || r.output != p.ref {
		return
	}
	fr.usage_collect(s.typed.usage, s.identity.run_id, p.env.key.ticket, p.snap, false)
}

// An uncertain commit resolved once against the exact proposal. Only a
// conclusive selection of the proposed Complete/Success consumes the snapshot.
@(private)
http_resolved :: proc(s: ^Session, selected: bool) {
	p := s.pend
	s.pend = {}
	if !selected || !p.valid || !p.proposed || s.typed == nil || s.typed.usage == nil {
		return
	}
	fr.usage_collect(s.typed.usage, s.identity.run_id, p.env.key.ticket, p.snap, false)
}
