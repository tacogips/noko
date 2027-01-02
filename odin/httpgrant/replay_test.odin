#+test
package httpgrant

// ITF replay of odin/httpgrant/grant.qnt against the real issue, reservation,
// admission, lifecycle and settlement code of this package. Contract and key
// list: tests/httpgrant/itf.md. Driver and mutation gate: tests/httpgrant/model_check.py.
//
// This file is internal because the positive dispatch path is reachable only
// through the package private Hooks and dispatch_with seam. The broker, the
// clock, the revocation probe and the transport below are synthetic. No socket,
// credential, file other than the trace list, or live account is used.
//
// Rules of the replay:
//   * Each ITF step is replayed from its recorded action input only. The
//     expected projection of the same step is decoded separately and is only
//     compared with what the production calls left behind. It never feeds the
//     production side and no second state machine is kept here.
//   * Counts come from production state (grant, lifecycle, entries) or from
//     the synthetic broker and transport counters of the harness. The harness
//     also keeps what a fresh ledger cannot hold after a restart, named below.
//   * A model crash is a snapshot of the production entry at the crash point.
//     It is restored after the call returns, so nothing after the crash point
//     is counted.
//   * Production counts above their bound fail before the model is compared.
//
// Configuration comes from the environment, so one build replays any list:
//   HTTPGRANT_REPLAY_LIST  file with one ITF trace path per line
//   HTTPGRANT_REPLAY_OUT   result file, one TRACE line per trace and a SUMMARY
// Without HTTPGRANT_REPLAY_LIST the test logs that replay is not configured.
// model_check.py always sets both and fails when the SUMMARY line is missing.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "../adapter"
import policy "../agentpolicy"
import "../httpturns"
import "../turnprofile"
import agent "../../vendor/miko/agent"
import q "../../vendor/raven/quint-odin"

@(private = "file")
RP_KEYS :: 2

@(private = "file")
RP_MAX_SERIALS :: 64

// Fixed values of the harness. They are inputs of every step, never outputs.
@(private = "file")
RP_RUN :: 1
@(private = "file")
RP_PLAN :: 2
@(private = "file")
RP_CLOCK_ID :: 77
@(private = "file")
RP_ISSUER :: 5
@(private = "file")
RP_HANDLE_ID :: 11
@(private = "file")
RP_OTHER_HANDLE_ID :: 12

// The widest ceilings a valid limits set allows. The requested limits of each
// step are what the admission checks against the production caps.
@(private = "file")
RP_CEILINGS :: policy.Limits{deadline_ms = 300000, stream_bytes = 1048576, result_bytes = 65536, events = 4096}

@(private = "file")
RP_PROVIDERS :: [5]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}

@(private = "file")
Rp_Inp :: struct {
	label, provider, branch:                                                              string,
	key, serial, epoch, gen, lease_gen, now, lease_end, deadline, result_bytes, stream_bytes, later: u64,
	f_policy, f_launcher, f_workspace, f_permission:                                      bool,
	broker, probe, clock, handle_ok, lease_ok, model_ok, endpoint_ok, route_same:         bool,
	revoked, revoke_pre, preflight_ok, stop_post, usage:                                  bool,
}

@(private = "file")
Rp_Obs :: struct {
	kind, label, res, why, deny: string,
	key, arg:                    u64,
	inp:                         Rp_Inp,
}

@(private = "file")
Rp_Entry :: struct {
	st, pending, cause:                                               string,
	owner, gen, serial, start, end_ms:                                u64,
	issues, holds, charges, redeems, posts, results, usage:           u64,
	stopped_seen, unresolved, uncertain, published:                   bool,
}

@(private = "file")
Rp_View :: struct {
	epoch, last_ms, run_end: u64,
	closed:                  bool,
	serials:                 [RP_MAX_SERIALS]u64,
	nserials:                int,
	entries:                 [RP_KEYS + 1]Rp_Entry,
}

// What a fresh ledger cannot hold after a restart. The dead owner's own record
// of its attempt, kept by the harness like the cumulative counters.
@(private = "file")
Rp_Carry :: struct {
	issues, holds, charges: u64,
	start, end_ms:          u64,
	cause:                  string,
	stopped_seen:           bool,
	hist:                   bool,
}

@(private = "file")
Rp_Counts :: struct {
	redeems, posts, results, usage: u64,
}

@(private = "file")
Rp_Crash :: struct {
	armed:       bool,
	idx:         int,
	entry:       Entry,
	last_ms:     u64,
	closed:      bool,
	quarantined: bool,
	cum:         [RP_KEYS + 1]Rp_Counts,
}

@(private = "file")
Rp_Set :: struct {
	items: [16]string,
	n:     int,
}

@(private = "file")
Rp_Cov :: struct {
	st, res, branch: [RP_KEYS + 1]Rp_Set,
	published:       bool,
	fenced:          bool,
}

@(private = "file")
Rp :: struct {
	l:                      ^Ledger,
	alloc:                  mem.Allocator,
	cum:                    [RP_KEYS + 1]Rp_Counts,
	carry:                  [RP_KEYS + 1]Rp_Carry,
	provider:               [RP_KEYS + 1]string,
	cur:                    Rp_Inp,
	lease:                  Lease,
	reads, probes:          int,
	crash:                  Rp_Crash,
	dispatched_not_fenced:  int,
}

@(private = "file")
rp_active: ^Rp

@(private = "file")
RP_INP_FIELDS := [?]string{
	"label", "key", "provider", "serial", "epoch", "gen", "lease_gen", "now", "lease_end", "deadline",
	"result_bytes", "stream_bytes", "policy", "launcher", "workspace", "permission", "broker", "probe",
	"clock", "handle_ok", "lease_ok", "model_ok", "endpoint_ok", "route_same", "revoked", "revoke_pre",
	"preflight_ok", "later", "stop_post", "usage", "branch",
}

@(private = "file")
RP_OBS_FIELDS := [?]string{"kind", "label", "inp", "key", "arg", "res", "why", "deny", "prev_ms", "prev_state", "prev_pending", "prev_sum"}

@(private = "file")
RP_LED_FIELDS := [?]string{"epoch", "last_ms", "closed", "run_end", "serials", "entries"}

@(private = "file")
RP_E_FIELDS := [?]string{
	"st", "provider", "owner", "gen", "serial", "issues", "holds", "charges", "redeems", "posts", "results",
	"usage", "start", "end_ms", "lease_end", "pending", "cause", "stopped_seen", "unresolved", "uncertain",
	"published", "adm_known", "sample",
}

// ---------------------------------------------------------------------------
// Decoding of one ITF step. Every field is required and typed.
// ---------------------------------------------------------------------------

@(private = "file")
rp_decode_inp :: proc(v: q.Value, in_: ^Rp_Inp) -> (err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, RP_INP_FIELDS[:]) or_return
	in_.label = q.expect_string(q.field_value(rec, "label")) or_return
	in_.provider = q.expect_string(q.field_value(rec, "provider")) or_return
	in_.branch = q.expect_string(q.field_value(rec, "branch")) or_return
	in_.key = q.expect_int(q.field_value(rec, "key"), u64) or_return
	in_.serial = q.expect_int(q.field_value(rec, "serial"), u64) or_return
	in_.epoch = q.expect_int(q.field_value(rec, "epoch"), u64) or_return
	in_.gen = q.expect_int(q.field_value(rec, "gen"), u64) or_return
	in_.lease_gen = q.expect_int(q.field_value(rec, "lease_gen"), u64) or_return
	in_.now = q.expect_int(q.field_value(rec, "now"), u64) or_return
	in_.lease_end = q.expect_int(q.field_value(rec, "lease_end"), u64) or_return
	in_.deadline = q.expect_int(q.field_value(rec, "deadline"), u64) or_return
	in_.result_bytes = q.expect_int(q.field_value(rec, "result_bytes"), u64) or_return
	in_.stream_bytes = q.expect_int(q.field_value(rec, "stream_bytes"), u64) or_return
	in_.later = q.expect_int(q.field_value(rec, "later"), u64) or_return
	in_.f_policy = q.expect_bool(q.field_value(rec, "policy")) or_return
	in_.f_launcher = q.expect_bool(q.field_value(rec, "launcher")) or_return
	in_.f_workspace = q.expect_bool(q.field_value(rec, "workspace")) or_return
	in_.f_permission = q.expect_bool(q.field_value(rec, "permission")) or_return
	in_.broker = q.expect_bool(q.field_value(rec, "broker")) or_return
	in_.probe = q.expect_bool(q.field_value(rec, "probe")) or_return
	in_.clock = q.expect_bool(q.field_value(rec, "clock")) or_return
	in_.handle_ok = q.expect_bool(q.field_value(rec, "handle_ok")) or_return
	in_.lease_ok = q.expect_bool(q.field_value(rec, "lease_ok")) or_return
	in_.model_ok = q.expect_bool(q.field_value(rec, "model_ok")) or_return
	in_.endpoint_ok = q.expect_bool(q.field_value(rec, "endpoint_ok")) or_return
	in_.route_same = q.expect_bool(q.field_value(rec, "route_same")) or_return
	in_.revoked = q.expect_bool(q.field_value(rec, "revoked")) or_return
	in_.revoke_pre = q.expect_bool(q.field_value(rec, "revoke_pre")) or_return
	in_.preflight_ok = q.expect_bool(q.field_value(rec, "preflight_ok")) or_return
	in_.stop_post = q.expect_bool(q.field_value(rec, "stop_post")) or_return
	in_.usage = q.expect_bool(q.field_value(rec, "usage")) or_return
	return
}

// The action and the expected answer of the action. The input record is decoded
// only for issue and dispatch, whose other kinds carry the placeholder INP0.
@(private = "file")
rp_decode_obs :: proc(v: q.Value, ob: ^Rp_Obs) -> (err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, RP_OBS_FIELDS[:]) or_return
	ob.kind = q.expect_string(q.field_value(rec, "kind")) or_return
	ob.label = q.expect_string(q.field_value(rec, "label")) or_return
	ob.res = q.expect_string(q.field_value(rec, "res")) or_return
	ob.why = q.expect_string(q.field_value(rec, "why")) or_return
	ob.deny = q.expect_string(q.field_value(rec, "deny")) or_return
	ob.key = q.expect_int(q.field_value(rec, "key"), u64) or_return
	ob.arg = q.expect_int(q.field_value(rec, "arg"), u64) or_return
	if ob.kind == "issue" || ob.kind == "dispatch" {
		rp_decode_inp(q.field_value(rec, "inp"), &ob.inp) or_return
	}
	return
}

@(private = "file")
rp_decode_entry :: proc(v: q.Value, out: ^Rp_Entry) -> (err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, RP_E_FIELDS[:]) or_return
	out.st = q.expect_string(q.field_value(rec, "st")) or_return
	out.pending = q.expect_string(q.field_value(rec, "pending")) or_return
	out.cause = q.expect_string(q.field_value(rec, "cause")) or_return
	out.owner = q.expect_int(q.field_value(rec, "owner"), u64) or_return
	out.gen = q.expect_int(q.field_value(rec, "gen"), u64) or_return
	out.serial = q.expect_int(q.field_value(rec, "serial"), u64) or_return
	out.start = q.expect_int(q.field_value(rec, "start"), u64) or_return
	out.end_ms = q.expect_int(q.field_value(rec, "end_ms"), u64) or_return
	out.issues = q.expect_int(q.field_value(rec, "issues"), u64) or_return
	out.holds = q.expect_int(q.field_value(rec, "holds"), u64) or_return
	out.charges = q.expect_int(q.field_value(rec, "charges"), u64) or_return
	out.redeems = q.expect_int(q.field_value(rec, "redeems"), u64) or_return
	out.posts = q.expect_int(q.field_value(rec, "posts"), u64) or_return
	out.results = q.expect_int(q.field_value(rec, "results"), u64) or_return
	out.usage = q.expect_int(q.field_value(rec, "usage"), u64) or_return
	out.stopped_seen = q.expect_bool(q.field_value(rec, "stopped_seen")) or_return
	out.unresolved = q.expect_bool(q.field_value(rec, "unresolved")) or_return
	out.uncertain = q.expect_bool(q.field_value(rec, "uncertain")) or_return
	out.published = q.expect_bool(q.field_value(rec, "published")) or_return
	return
}

@(private = "file")
rp_decode_led :: proc(v: q.Value, out: ^Rp_View) -> (err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, RP_LED_FIELDS[:]) or_return
	out.epoch = q.expect_int(q.field_value(rec, "epoch"), u64) or_return
	out.last_ms = q.expect_int(q.field_value(rec, "last_ms"), u64) or_return
	out.run_end = q.expect_int(q.field_value(rec, "run_end"), u64) or_return
	out.closed = q.expect_bool(q.field_value(rec, "closed")) or_return
	serials := q.expect_set(q.field_value(rec, "serials")) or_return
	if len(serials) > RP_MAX_SERIALS {
		return q.Decode_Fault{.Overflow, "too many serials", 0}
	}
	for item in serials {
		out.serials[out.nserials] = q.expect_int(item, u64) or_return
		out.nserials += 1
	}
	entries := q.expect_map(q.field_value(rec, "entries")) or_return
	if len(entries) != RP_KEYS {
		return q.Decode_Fault{.Type_Mismatch, "the model keeps exactly two keys", 0}
	}
	for item in entries {
		k := q.expect_int(item.key, int) or_return
		if k < 1 || k > RP_KEYS {
			return q.Decode_Fault{.Type_Mismatch, "key outside the model scale", 0}
		}
		rp_decode_entry(item.value, &out.entries[k]) or_return
	}
	return
}

// ---------------------------------------------------------------------------
// Names. The model uses the lowercase spelling of every enum value.
// ---------------------------------------------------------------------------

@(private = "file")
rp_state_name :: proc(s: Entry_State) -> string {
	switch s {
	case .Empty:
		return "empty"
	case .Issued:
		return "issued"
	case .Held:
		return "held"
	case .Dispatched:
		return "dispatched"
	case .Settled:
		return "settled"
	case .Fenced:
		return "fenced"
	}
	return "?"
}

@(private = "file")
rp_result_name :: proc(r: Result) -> string {
	switch r {
	case .Ok:
		return "ok"
	case .Invalid:
		return "invalid"
	case .Missing_Authority:
		return "missing_authority"
	case .Denied:
		return "denied"
	case .Duplicate:
		return "duplicate"
	case .Fenced:
		return "fenced"
	case .Stale:
		return "stale"
	case .Expired:
		return "expired"
	case .Revoked:
		return "revoked"
	case .Ledger_Full:
		return "ledger_full"
	case .Closed:
		return "closed"
	case .Settled:
		return "settled"
	}
	return "?"
}

// `why` is the class of a policy denial. A transport that is no HTTP profile
// keeps its own name. Every other denial reason is the model's `denied`.
@(private = "file")
rp_why :: proc(r: Result, reason: policy.Reason) -> string {
	if r == .Denied {
		if reason == .Unsupported_Transport {
			return "unsupported_transport"
		}
		return "denied"
	}
	return "none"
}

// The model's class of a settled cause, from the production outcome only.
@(private = "file")
rp_cause :: proc(o: Outcome) -> string {
	#partial switch o.cause {
	case .Revoked:
		return "revoked"
	case .Cancelled:
		return "cancelled"
	case .Timeout:
		return "timeout"
	case .Permission_Denied:
		return "permission_denied"
	case .Protocol:
		return "protocol"
	case .Limit:
		return "limit"
	case .Sink_Closed:
		return "sink_closed"
	}
	#partial switch o.verdict {
	case .Invalid_Usage:
		return "invalid_usage"
	case .Invalid_Result:
		return "invalid_result"
	case .Transport:
		if o.status != 0 {
			return "status"
		}
		return "lost"
	}
	// Charged, redeemed once and no turn ran: the broker could not redeem.
	if o.charged && o.redeems == 1 && o.runs == 0 {
		return "redeem"
	}
	return "none"
}

// A stop of the authorities: revocation, cancellation or the absolute end.
@(private = "file")
rp_stop_seen :: proc(o: Outcome) -> bool {
	return o.cause == .Revoked || o.cause == .Cancelled || o.cause == .Timeout
}

@(private = "file")
rp_b2u :: proc(b: bool) -> u64 {
	if b {
		return 1
	}
	return 0
}

@(private = "file")
rp_key :: proc(key: u64) -> Key {
	return Key{RP_RUN, RP_PLAN, 4, 5, 6, key}
}

@(private = "file")
rp_set_add :: proc(s: ^Rp_Set, x: string) {
	for i in 0 ..< s.n {
		if s.items[i] == x {
			return
		}
	}
	if s.n < len(s.items) {
		s.items[s.n] = x
		s.n += 1
	}
}

// ---------------------------------------------------------------------------
// Production projection.
// ---------------------------------------------------------------------------

@(private = "file")
rp_entry_view :: proc(rp: ^Rp, e: ^Entry, k: int, out: ^Rp_Entry) {
	c := rp.carry[k]
	cum := rp.cum[k]
	out.st = rp_state_name(e.state)
	out.owner = e.identity.owner_epoch
	out.gen = e.identity.slot_generation
	out.serial = e.identity.serial
	out.start = e.start_ms
	out.end_ms = e.end_ms
	// issues is the grant issue, holds is controlled_begin and charges is
	// lifecycle_dispatch. A fenced entry of a fresh ledger holds none of them.
	out.issues = c.issues + rp_b2u(e.grant.state != .Invalid)
	out.holds = c.holds + rp_b2u(e.life.phase != .Idle)
	out.charges = c.charges + rp_b2u(e.life.charged)
	out.redeems = cum.redeems
	out.posts = cum.posts
	out.results = cum.results
	out.usage = cum.usage

	o: Outcome
	if e.state == .Settled || e.state == .Fenced || e.state == .Dispatched {
		o = e.outcome
	}
	out.unresolved = o.unresolved
	out.uncertain = o.uncertain
	out.published = o.published
	out.cause = "none"
	out.stopped_seen = false
	if e.state == .Settled {
		out.cause = rp_cause(o)
		out.stopped_seen = rp_stop_seen(o)
	}
	if e.state == .Fenced && c.hist {
		out.start, out.end_ms, out.cause, out.stopped_seen = c.start, c.end_ms, c.cause, c.stopped_seen
	}
	// A latched stop of a key that has not charged. A charged settlement has
	// consumed it and reports it as the cause.
	out.pending = "none"
	if sync.atomic_load(&e.control.revoked) != 0 {
		out.pending = "revoked"
	} else if sync.atomic_load(&e.control.cancelled) != 0 {
		out.pending = "cancelled"
	}
	if e.state == .Settled && e.outcome.charged {
		out.pending = "none"
	}
}

// Fills the view from the production ledger. A non empty string is a fault of
// the production side that stops the replay before any model comparison.
@(private = "file")
rp_project :: proc(rp: ^Rp, v: ^Rp_View) -> string {
	l := rp.l
	v^ = {}
	for k in 0 ..= RP_KEYS {
		v.entries[k] = Rp_Entry{st = "empty", pending = "none", cause = "none"}
	}
	v.epoch, v.last_ms, v.run_end, v.closed = l.epoch, l.last_ms, l.run_end_ms, l.closed
	if l.quarantined {
		return "production ledger is quarantined"
	}
	seen: [RP_KEYS + 1]int
	first: [RP_KEYS + 1]^Entry
	for i in 0 ..< l.count {
		e := &l.entries[i]
		k := int(e.key.ordinal)
		if k < 1 || k > RP_KEYS {
			return "production entry outside the model keys"
		}
		seen[k] += 1
		if seen[k] == 1 {
			first[k] = e
		}
		if v.nserials < RP_MAX_SERIALS {
			dup := false
			for j in 0 ..< v.nserials {
				if v.serials[j] == e.identity.serial {
					dup = true
				}
			}
			if !dup {
				v.serials[v.nserials] = e.identity.serial
				v.nserials += 1
			}
		}
	}
	for k in 1 ..= RP_KEYS {
		if seen[k] > 1 {
			return fmt.tprintf("production key %d holds %d ledger entries, issues above 1", k, seen[k])
		}
		if seen[k] == 1 {
			rp_entry_view(rp, first[k], k, &v.entries[k])
		}
	}
	return ""
}

// Per key bounds of the contract, checked on production counts alone.
@(private = "file")
rp_bounds :: proc(v: ^Rp_View) -> string {
	for k in 1 ..= RP_KEYS {
		e := v.entries[k]
		if e.issues > 1 || e.holds > e.issues || e.charges > e.holds || e.posts > e.charges {
			return fmt.tprintf("key %d: posts %d charges %d holds %d issues %d break posts <= charges <= holds <= issues <= 1", k, e.posts, e.charges, e.holds, e.issues)
		}
		if e.redeems > e.charges || e.posts > e.redeems {
			return fmt.tprintf("key %d: redeems %d outside posts %d <= redeems <= charges %d", k, e.redeems, e.posts, e.charges)
		}
		if e.results > e.posts || e.usage > e.results {
			return fmt.tprintf("key %d: usage %d results %d posts %d break usage <= results <= posts", k, e.usage, e.results, e.posts)
		}
		if e.issues == 0 && (e.st != "empty" || e.holds + e.charges + e.redeems + e.posts + e.results + e.usage != 0) {
			return fmt.tprintf("key %d: unissued key is not empty", k)
		}
		if e.usage > 0 && !e.published && e.st != "fenced" {
			return fmt.tprintf("key %d: usage without publication", k)
		}
	}
	return ""
}

// ---------------------------------------------------------------------------
// Synthetic authorities. They carry the recorded inputs and nothing else.
// ---------------------------------------------------------------------------

@(private = "file")
rp_clock :: proc(ctx: rawptr) -> u64 {
	rp := (^Rp)(ctx)
	rp.reads += 1
	if rp.reads == 1 {
		return rp.cur.now
	}
	return rp.cur.later
}

// The first answer is `revoked`, the second is `revoke_pre`, later ones are live.
@(private = "file")
rp_probe :: proc(ctx: rawptr) -> bool {
	rp := (^Rp)(ctx)
	rp.probes += 1
	switch rp.probes {
	case 1:
		return rp.cur.revoked
	case 2:
		return rp.cur.revoke_pre
	}
	return false
}

@(private = "file")
rp_lease :: proc(ctx: rawptr, _: Handle) -> (Lease, bool) {
	rp := (^Rp)(ctx)
	return rp.lease, true
}

@(private = "file")
rp_crash_take :: proc(rp: ^Rp) {
	l := rp.l
	for i in 0 ..< l.count {
		if l.entries[i].key == rp_key(rp.cur.key) {
			rp.crash = Rp_Crash{armed = true, idx = i, entry = l.entries[i], last_ms = l.last_ms, closed = l.closed, quarantined = l.quarantined, cum = rp.cum}
			return
		}
	}
}

@(private = "file")
rp_redeem :: proc(ctx: rawptr, _: Handle, use: Redeem_Use, user: rawptr) -> bool {
	rp := (^Rp)(ctx)
	key := int(rp.cur.key)
	switch rp.cur.branch {
	case "crash_before_send":
		// The owner dies after the charge and before the broker is asked.
		rp_crash_take(rp)
		return false
	case "redeem_fail":
		rp.cum[key].redeems += 1
		return false
	case "cancel_before_send":
		rp.cum[key].redeems += 1
		_ = ledger_cancel(rp.l, rp_key(rp.cur.key))
	case:
		rp.cum[key].redeems += 1
	}
	use(user, "synthetic-credential")
	return true
}

@(private = "file")
rp_preflight :: proc(_: adapter.Route, _, _, _, _, _, _: string) -> httpturns.Verdict {
	if rp_active.cur.preflight_ok {
		return .Ok
	}
	return .Model_Mismatch
}

// The synthetic transport. Every call is one connection that wrote a request.
@(private = "file")
rp_run :: proc(_: httpturns.Run_Input, _: agent.Event_Sink, _: agent.Cancel, a: mem.Allocator) -> (adapter.Step_Outcome, httpturns.Facts) {
	rp := rp_active
	key := int(rp.cur.key)
	rp.cum[key].posts += 1
	// A failed turn as the real adapter reports it: Miko returned one attempt with
	// a transport error, so the facts are captured and the prompt diagnostic is set.
	failed := adapter.Step_Outcome{
		miko = adapter.Miko_Facts{captured = true, attempts = 1, primary = .Transport},
		reason = .Transport_Failed, turn_ran = true, turn_kind = .Transport, miko_kind = .Transport,
		counts = {opens = 1, prompts = 1, closes = 1},
	}
	switch rp.cur.branch {
	case "status_429":
		// A definite refusal by the provider: the response arrived, nothing is unknown.
		return failed, httpturns.Facts{status = 429, latch = .Status}
	case "lost_response":
		// The request was written and no response arrived.
		failed.miko.primary_unknown = true
		failed.unknown_outcome = true
		return failed, httpturns.Facts{latch = .Other, possible_write = true}
	case "crash_after_send":
		rp_crash_take(rp)
		failed.miko.primary_unknown = true
		failed.unknown_outcome = true
		return failed, httpturns.Facts{latch = .Other, possible_write = true}
	case "cancel_mid_stream":
		_ = ledger_cancel(rp.l, rp_key(rp.cur.key))
		return adapter.Step_Outcome{reason = .Cancelled, turn_ran = true, counts = {opens = 1, prompts = 1}}, httpturns.Facts{possible_write = true}
	}
	text := "answer text"
	sample := agent.Usage{}
	if rp.cur.usage {
		sample = {present = {.Input, .Output}, input_tokens = 3, output_tokens = 4}
	}
	if rp.cur.branch == "invalid_usage" {
		sample = {present = {.Cost_USD}, cost_usd = -1}
	}
	if rp.cur.branch == "malformed_result" {
		text = "   "
	}
	owned, _ := strings.clone(text, a)
	if rp.cur.stop_post && rp.cur.branch == "success" {
		// A stop that lands after the result and before publication.
		_ = ledger_revoke(rp.l, rp_key(rp.cur.key))
	}
	// A completed turn carries the facts Miko recorded: one attempt, a completed
	// stop and published text. Without them production never treats it as complete.
	miko := adapter.Miko_Facts{captured = true, attempts = 1, stop = .Completed, published = true}
	return adapter.Step_Outcome{miko = miko, turn_ran = true, turn_completed = true, evidence = adapter.ALL_EVIDENCE, stop = .Completed, counts = {opens = 1, prompts = 1, closes = 1}, result_text = owned, usage = sample}, httpturns.Facts{status = 200}
}

// Builds the production call of one step from the recorded input. Every field of
// the input has one production counterpart and a false flag changes only it.
@(private = "file")
rp_build :: proc(rp: ^Rp, in_: ^Rp_Inp, dispatching: bool) -> (o: Offer, a: Authority) {
	base := turnprofile.base_of(turnprofile.profile_of(in_.provider))
	id := Identity {
		run = RP_RUN, plan = RP_PLAN, owner_epoch = in_.epoch, execution = 4, step = 5, node = 6, execution_index = 1,
		slot_generation = in_.gen, attempt_ordinal = in_.key, dispatch_revision = 8, serial = in_.serial,
	}
	req := policy.Request{attempt = attempt_of(id), vendor = in_.provider, model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = base}
	if dispatching && !in_.route_same {
		// A different request at dispatch than the one the grant was issued for.
		req.prompt = "other"
	}
	permit := policy.Http_Permit{true, base}
	o = Offer {
		identity = id,
		names = {"exec-1", "step-1", "node-1"},
		request = req,
		limits = {deadline_ms = in_.deadline, stream_bytes = in_.stream_bytes, result_bytes = in_.result_bytes, events = 20},
		launcher = {id = 20, revision = 3, vendor = in_.provider, model = req.model, restricted_profile = in_.f_launcher, operations = {.Turn}, outputs = {.Text}, ceilings = RP_CEILINGS, http = permit},
		workspace = {id = 10, revision = 4, launcher_id = 20, isolated = in_.f_workspace, operations = {.Turn}, outputs = {.Text}, ceilings = RP_CEILINGS, http = {allow = in_.f_permission, endpoint = base}},
		authority = {consent = in_.f_policy, revision = 1, request = req, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, operations = {.Turn}, outputs = {.Text}, ceilings = RP_CEILINGS, http = permit},
	}

	handle := Handle{RP_ISSUER, RP_HANDLE_ID, 1}
	lease_id := id
	lease_id.slot_generation = in_.lease_gen
	rp.lease = Lease{handle = handle, identity = lease_id, provider = in_.provider, model = "model-1", endpoint = base, clock_id = RP_CLOCK_ID, end_ms = in_.lease_end}
	if !in_.lease_ok {
		rp.lease.handle.id = RP_OTHER_HANDLE_ID
	}
	if !in_.model_ok {
		rp.lease.model = "model-2"
	}
	if !in_.endpoint_ok {
		rp.lease.endpoint = "https://example.invalid/v1"
	}
	a = Authority {
		broker = {ctx = rp, issuer = RP_ISSUER, lease = rp_lease, redeem = rp_redeem},
		handle = handle,
		revoke = {rp, rp_probe},
		clock = {rp, rp_clock},
	}
	if !in_.broker {
		a.broker.lease = nil
	}
	if !in_.probe {
		a.revoke.revoked = nil
	}
	if !in_.clock {
		a.clock.now_ms = nil
	}
	if !in_.handle_ok {
		a.handle.id = 0
	}
	return
}

// ---------------------------------------------------------------------------
// Actions.
// ---------------------------------------------------------------------------

@(private = "file")
Rp_Answer :: struct {
	res, why: string,
	bad:      string,
}

@(private = "file")
rp_init :: proc(rp: ^Rp, run_end: u64) -> string {
	rp.l = new(Ledger, rp.alloc)
	if !ledger_init(rp.l, RP_RUN, RP_PLAN, 1, RP_CLOCK_ID, run_end) {
		free(rp.l, rp.alloc)
		rp.l = nil
		return "ledger_init refused the recorded initial state"
	}
	return ""
}

@(private = "file")
rp_begin_call :: proc(rp: ^Rp, in_: Rp_Inp) -> string {
	if in_.key < 1 || in_.key > RP_KEYS {
		return "action key outside the model scale"
	}
	rp.cur = in_
	rp.reads, rp.probes = 0, 0
	rp.crash = {}
	rp_active = rp
	return ""
}

@(private = "file")
rp_issue :: proc(rp: ^Rp, ob: ^Rp_Obs) -> (ans: Rp_Answer) {
	ans.bad = rp_begin_call(rp, ob.inp)
	if ans.bad != "" {
		return
	}
	o, a := rp_build(rp, &rp.cur, false)
	_, result, reason := issue(rp.l, o, a)
	if result == .Ok {
		rp.provider[ob.inp.key] = ob.inp.provider
	}
	ans.res, ans.why = rp_result_name(result), rp_why(result, reason)
	return
}

// A crash is the snapshot of the entry and of the counters at the crash point.
// The durable record of a charged attempt that never concluded is unresolved,
// and it may have reached the provider exactly when a request was written.
@(private = "file")
rp_crash_restore :: proc(rp: ^Rp) {
	l := rp.l
	c := rp.crash
	l.entries[c.idx] = c.entry
	l.last_ms, l.closed, l.quarantined = c.last_ms, c.closed, c.quarantined
	rp.cum = c.cum
	e := &l.entries[c.idx]
	if existing_result(e) != .Fenced {
		rp.dispatched_not_fenced += 1
	}
	o := outcome_from(e)
	o.unresolved = true
	o.uncertain = rp.cum[e.key.ordinal].posts > 0
	e.outcome = o
	rp.crash = {}
}

@(private = "file")
rp_dispatch :: proc(rp: ^Rp, ob: ^Rp_Obs) -> (ans: Rp_Answer) {
	ans.bad = rp_begin_call(rp, ob.inp)
	if ans.bad != "" {
		return
	}
	o, a := rp_build(rp, &rp.cur, true)
	d := dispatch_with(rp.l, o, a, {}, rp.alloc, Hooks{run = rp_run, preflight = rp_preflight})
	defer release(&d, rp.alloc)
	if rp.crash.armed {
		rp_crash_restore(rp)
		ans.res, ans.why = "crashed", "none"
		return
	}
	if d.result == .Settled && d.outcome.published && len(d.text) > 0 {
		key := int(ob.inp.key)
		rp.cum[key].results += 1
		if d.outcome.usage_present {
			rp.cum[key].usage += 1
		}
	}
	ans.res, ans.why = rp_result_name(d.result), rp_why(d.result, d.reason)
	return
}

// A new owner. Every key that was not empty is fenced from its own identity.
// The harness keeps what the fresh ledger cannot: the counts that were already
// reached, the span of the old budget and the old settled cause.
@(private = "file")
rp_reopen :: proc(rp: ^Rp, epoch: u64) -> string {
	old := rp.l
	before: Rp_View
	if fault := rp_project(rp, &before); fault != "" {
		return fault
	}
	fresh := new(Ledger, rp.alloc)
	if !ledger_init(fresh, old.run, old.plan, epoch, old.clock_id, old.run_end_ms) {
		free(fresh, rp.alloc)
		return "ledger_init refused the new owner"
	}
	for i in 0 ..< old.count {
		src := &old.entries[i]
		if ledger_fence(fresh, src.identity) != .Ok {
			free(fresh, rp.alloc)
			return "ledger_fence refused a recovered key"
		}
		k := int(src.key.ordinal)
		was := before.entries[k]
		rp.carry[k] = Rp_Carry{issues = was.issues, holds = was.holds, charges = was.charges, start = was.start, end_ms = was.end_ms, cause = was.cause, stopped_seen = was.stopped_seen, hist = true}
	}
	rp.l = fresh
	free(old, rp.alloc)
	return ""
}

@(private = "file")
rp_act :: proc(rp: ^Rp, ob: ^Rp_Obs) -> (ans: Rp_Answer) {
	ans.why = "none"
	switch ob.kind {
	case "issue":
		return rp_issue(rp, ob)
	case "dispatch":
		return rp_dispatch(rp, ob)
	case "revoke", "cancel":
		if ob.key < 1 || ob.key > RP_KEYS {
			ans.bad = "action key outside the model scale"
			return
		}
		ok := ledger_revoke(rp.l, rp_key(ob.key)) if ob.kind == "revoke" else ledger_cancel(rp.l, rp_key(ob.key))
		ans.res = "ok" if ok else "false"
	case "terminate":
		_ = ledger_terminate(rp.l)
		ans.res = "ok"
	case "adopt":
		ans.res = "ok" if ledger_adopt(rp.l, ob.arg) else "false"
	case "fence":
		if ob.key < 1 || ob.key > RP_KEYS {
			ans.bad = "action key outside the model scale"
			return
		}
		// The recovered durable Dispatch names the key and its serial only.
		id := Identity{run = RP_RUN, plan = RP_PLAN, execution = 4, step = 5, node = 6, attempt_ordinal = ob.key, serial = ob.arg}
		result := ledger_fence(rp.l, id)
		if result == .Ok {
			// A durable Dispatch is an issue, a hold and a charge that happened.
			rp.carry[ob.key] = Rp_Carry{issues = 1, holds = 1, charges = 1}
		}
		ans.res = rp_result_name(result)
	case "reopen":
		ans.bad = rp_reopen(rp, ob.arg)
		ans.res = "ok"
	case:
		ans.bad = "unknown action kind"
	}
	return
}

// ---------------------------------------------------------------------------
// Comparison.
// ---------------------------------------------------------------------------

@(private = "file")
Rp_Diff :: struct {
	field, detail: string,
}

@(private = "file")
rp_cmp_u :: proc(d: ^Rp_Diff, field: string, k: int, want, got: u64) {
	if d.field == "" && want != got {
		d.field = field
		d.detail = fmt.tprintf("key %d expected %d actual %d", k, want, got)
	}
}

@(private = "file")
rp_cmp_s :: proc(d: ^Rp_Diff, field: string, k: int, want, got: string) {
	if d.field == "" && want != got {
		d.field = field
		d.detail = fmt.tprintf("key %d expected %s actual %s", k, want, got)
	}
}

@(private = "file")
rp_cmp_b :: proc(d: ^Rp_Diff, field: string, k: int, want, got: bool) {
	if d.field == "" && want != got {
		d.field = field
		d.detail = fmt.tprintf("key %d expected %v actual %v", k, want, got)
	}
}

@(private = "file")
rp_sorted :: proc(v: ^Rp_View) {
	for i in 1 ..< v.nserials {
		x := v.serials[i]
		j := i - 1
		for j >= 0 && v.serials[j] > x {
			v.serials[j + 1] = v.serials[j]
			j -= 1
		}
		v.serials[j + 1] = x
	}
}

@(private = "file")
rp_compare :: proc(want, got: ^Rp_View) -> (d: Rp_Diff) {
	rp_cmp_u(&d, "led.epoch", 0, want.epoch, got.epoch)
	rp_cmp_u(&d, "led.last_ms", 0, want.last_ms, got.last_ms)
	rp_cmp_b(&d, "led.closed", 0, want.closed, got.closed)
	rp_cmp_u(&d, "led.run_end", 0, want.run_end, got.run_end)
	rp_sorted(want)
	rp_sorted(got)
	rp_cmp_u(&d, "led.serials", 0, u64(want.nserials), u64(got.nserials))
	if d.field == "" {
		for i in 0 ..< want.nserials {
			rp_cmp_u(&d, "led.serials", 0, want.serials[i], got.serials[i])
		}
	}
	for k in 1 ..= RP_KEYS {
		w, g := want.entries[k], got.entries[k]
		rp_cmp_s(&d, "st", k, w.st, g.st)
		rp_cmp_u(&d, "owner", k, w.owner, g.owner)
		rp_cmp_u(&d, "gen", k, w.gen, g.gen)
		rp_cmp_u(&d, "serial", k, w.serial, g.serial)
		rp_cmp_u(&d, "start", k, w.start, g.start)
		rp_cmp_u(&d, "end_ms", k, w.end_ms, g.end_ms)
		rp_cmp_u(&d, "issues", k, w.issues, g.issues)
		rp_cmp_u(&d, "holds", k, w.holds, g.holds)
		rp_cmp_u(&d, "charges", k, w.charges, g.charges)
		rp_cmp_u(&d, "redeems", k, w.redeems, g.redeems)
		rp_cmp_u(&d, "posts", k, w.posts, g.posts)
		rp_cmp_u(&d, "results", k, w.results, g.results)
		rp_cmp_u(&d, "usage", k, w.usage, g.usage)
		rp_cmp_s(&d, "pending", k, w.pending, g.pending)
		rp_cmp_s(&d, "cause", k, w.cause, g.cause)
		rp_cmp_b(&d, "stopped_seen", k, w.stopped_seen, g.stopped_seen)
		rp_cmp_b(&d, "unresolved", k, w.unresolved, g.unresolved)
		rp_cmp_b(&d, "uncertain", k, w.uncertain, g.uncertain)
		rp_cmp_b(&d, "published", k, w.published, g.published)
	}
	return
}

// The model's denial class is checked against the input that was changed and the
// production state before the step, never against production text.
@(private = "file")
rp_deny_explained :: proc(rp: ^Rp, ob: ^Rp_Obs, pre: ^Rp_View) -> bool {
	in_ := ob.inp
	k := int(in_.key)
	e := pre.entries[k]
	known := false
	for p in RP_PROVIDERS {
		if p == in_.provider {
			known = true
		}
	}
	switch ob.deny {
	case "identity":
		if in_.serial == 0 || in_.gen == 0 || in_.epoch == 0 {
			return true
		}
		return ob.kind == "dispatch" && (in_.serial != e.serial || in_.gen != e.gen || in_.epoch != e.owner)
	case "transport":
		return !known
	case "probe":
		return !in_.probe
	case "broker":
		return !in_.broker
	case "clock":
		return !in_.clock
	case "handle":
		return !in_.handle_ok
	case "clock_back":
		return in_.now < pre.last_ms
	case "run_end":
		return in_.now >= pre.run_end
	case "revoked":
		return in_.revoked
	case "lease":
		return !in_.lease_ok
	case "model":
		return !in_.model_ok
	case "endpoint":
		return !in_.endpoint_ok
	case "generation":
		return in_.gen != in_.lease_gen
	case "lease_end":
		return in_.lease_end <= in_.now
	case "policy":
		return !in_.f_policy
	case "launcher":
		return !in_.f_launcher
	case "workspace":
		return !in_.f_workspace
	case "permission":
		return !in_.f_permission
	case "deadline":
		if in_.deadline == 0 {
			return true
		}
		if in_.now >= pre.run_end || in_.now >= in_.lease_end {
			return false
		}
		return min(in_.deadline, pre.run_end - in_.now, in_.lease_end - in_.now) > 300000
	case "result_cap":
		return in_.result_bytes > 4096
	case "stream_ratio":
		return 2 * in_.result_bytes > in_.stream_bytes
	case "stream_cap":
		return in_.stream_bytes > 1048576
	case "closed":
		return pre.closed
	case "epoch":
		return in_.epoch != pre.epoch
	case "key":
		return e.st != "empty"
	case "serial":
		for i in 0 ..< pre.nserials {
			if pre.serials[i] == in_.serial {
				return true
			}
		}
		return false
	case "missing":
		return e.st == "empty"
	case "budget":
		return in_.now < e.start || in_.now >= e.end_ms
	case "route":
		return !in_.route_same || in_.provider != rp.provider[k]
	}
	return false
}

// ---------------------------------------------------------------------------
// One trace.
// ---------------------------------------------------------------------------

@(private = "file")
rp_write_set :: proc(sb: ^strings.Builder, name: string, k: int, s: Rp_Set) {
	fmt.sbprintf(sb, " %s%d=", name, k)
	for i in 0 ..< s.n {
		if i > 0 {
			fmt.sbprint(sb, "|")
		}
		fmt.sbprint(sb, s.items[i])
	}
}

@(private = "file")
rp_trace_name :: proc(path: string) -> string {
	name := path
	if i := strings.last_index_byte(name, '/'); i >= 0 {
		name = name[i + 1:]
	}
	if strings.has_suffix(name, ".itf.json") {
		name = name[:len(name) - len(".itf.json")]
	}
	return name
}

@(private = "file")
rp_fail_line :: proc(sb: ^strings.Builder, name: string, steps, step: int, ob: ^Rp_Obs, field, detail: string) {
	fmt.sbprintfln(sb, "TRACE %s steps=%d status=FAIL step=%d kind=%s label=%s field=%s detail=%s", name, steps, step, ob.kind, ob.label, field, detail)
}

// Replays one decoded trace. Returns true when every step matched. Appends one
// TRACE line. The harness state is rebuilt for each trace.
@(private = "file")
rp_replay_trace :: proc(tr: ^q.Trace, name: string, sb: ^strings.Builder) -> bool {
	rp := new(Rp, context.allocator)
	defer free(rp, context.allocator)
	rp.alloc = context.allocator
	defer if rp.l != nil {
		free(rp.l, rp.alloc)
	}
	cov: Rp_Cov
	n := len(tr.states)
	if n == 0 {
		fmt.sbprintfln(sb, "TRACE %s steps=0 status=FAIL step=0 kind=none label=none field=trace detail=the trace has no state", name)
		return false
	}
	prev: Rp_View
	for i in 0 ..< n {
		free_all(context.temp_allocator)
		stub := Rp_Obs{kind = "none", label = "none"}
		row, is_row := tr.states[i].(q.Record)
		if !is_row {
			rp_fail_line(sb, name, n, i, &stub, "decode", "state is not a record")
			return false
		}
		if derr := q.require_exact_fields(row, {"led", "obs"}); derr != nil {
			rp_fail_line(sb, name, n, i, &stub, "decode", q.error_string(derr))
			return false
		}
		ob: Rp_Obs
		if derr := rp_decode_obs(q.field_value(row, "obs"), &ob); derr != nil {
			rp_fail_line(sb, name, n, i, &stub, "decode.obs", q.error_string(derr))
			return false
		}
		want: Rp_View
		if derr := rp_decode_led(q.field_value(row, "led"), &want); derr != nil {
			rp_fail_line(sb, name, n, i, &ob, "decode.led", q.error_string(derr))
			return false
		}

		ans: Rp_Answer
		if i == 0 {
			if ob.kind != "init" {
				rp_fail_line(sb, name, n, i, &ob, "kind", "the first state must be the init state")
				return false
			}
			// The initial run end is the one input of init.
			ans.bad = rp_init(rp, want.run_end)
			ans.res, ans.why = "ok", "none"
		} else {
			ans = rp_act(rp, &ob)
		}
		if ans.bad != "" {
			rp_fail_line(sb, name, n, i, &ob, "harness", ans.bad)
			return false
		}

		got: Rp_View
		if fault := rp_project(rp, &got); fault != "" {
			rp_fail_line(sb, name, n, i, &ob, "production", fault)
			return false
		}
		if fault := rp_bounds(&got); fault != "" {
			rp_fail_line(sb, name, n, i, &ob, "bound", fault)
			return false
		}

		if ans.res != ob.res {
			rp_fail_line(sb, name, n, i, &ob, "res", fmt.tprintf("expected %s actual %s", ob.res, ans.res))
			return false
		}
		if ans.why != ob.why {
			rp_fail_line(sb, name, n, i, &ob, "why", fmt.tprintf("expected %s actual %s", ob.why, ans.why))
			return false
		}
		if ob.kind == "issue" || ob.kind == "dispatch" {
			denied := ob.deny != "none"
			accepted := ob.res == "ok" || ob.res == "settled" || ob.res == "crashed"
			if denied == accepted {
				rp_fail_line(sb, name, n, i, &ob, "deny", fmt.tprintf("deny class %s with result %s", ob.deny, ob.res))
				return false
			}
			if denied && !rp_deny_explained(rp, &ob, &prev) {
				rp_fail_line(sb, name, n, i, &ob, "deny", fmt.tprintf("class %s is not explained by the changed input", ob.deny))
				return false
			}
		}
		if diff := rp_compare(&want, &got); diff.field != "" {
			rp_fail_line(sb, name, n, i, &ob, diff.field, diff.detail)
			return false
		}

		// Coverage of the production side only.
		for k in 1 ..= RP_KEYS {
			rp_set_add(&cov.st[k], got.entries[k].st)
			if got.entries[k].published {
				cov.published = true
			}
			if got.entries[k].st == "fenced" {
				cov.fenced = true
			}
		}
		if ob.kind == "issue" || ob.kind == "dispatch" {
			k := int(ob.inp.key)
			rp_set_add(&cov.res[k], ans.res)
			if ob.kind == "dispatch" {
				rp_set_add(&cov.branch[k], ob.inp.branch)
			}
		}
		prev = got
	}

	fmt.sbprintf(sb, "TRACE %s steps=%d status=PASS published=%v fenced=%v dispatched_not_fenced=%d", name, n, cov.published, cov.fenced, rp.dispatched_not_fenced)
	for k in 1 ..= RP_KEYS {
		rp_write_set(sb, "st", k, cov.st[k])
		rp_write_set(sb, "res", k, cov.res[k])
		rp_write_set(sb, "branch", k, cov.branch[k])
	}
	fmt.sbprintln(sb)
	return true
}

@(test)
replay_itf_traces :: proc(t: ^testing.T) {
	list_path := os.get_env_alloc("HTTPGRANT_REPLAY_LIST", context.allocator)
	defer delete(list_path)
	out_path := os.get_env_alloc("HTTPGRANT_REPLAY_OUT", context.allocator)
	defer delete(out_path)
	if list_path == "" {
		// Unconfigured ordinary run only. The mandatory gate is tests/httpgrant/model_check.py,
		// which always sets the list, so a configured run never reaches this branch.
		fmt.eprintln("HTTPGRANT_REPLAY_LIST is not set: ITF replay is not configured here, run tests/httpgrant/model_check.py")
		return
	}
	if !testing.expect(t, out_path != "", "HTTPGRANT_REPLAY_OUT must name the result file") {
		return
	}
	listing, read_err := os.read_entire_file(list_path, context.allocator)
	if !testing.expect(t, read_err == nil, "the trace list cannot be read") {
		return
	}
	defer delete(listing)
	lines := strings.split_lines(string(listing), context.allocator)
	defer delete(lines)

	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	traces, passed := 0, 0
	for line in lines {
		path := strings.trim_space(line)
		if path == "" {
			continue
		}
		traces += 1
		name := rp_trace_name(path)
		tr: q.Trace
		derr, oerr := q.read_trace(&tr, path, context.allocator)
		if oerr != nil {
			fmt.sbprintfln(&sb, "TRACE %s steps=0 status=FAIL step=0 kind=none label=none field=read detail=the trace file cannot be read", name)
			continue
		}
		if derr != nil {
			fmt.sbprintfln(&sb, "TRACE %s steps=0 status=FAIL step=0 kind=none label=none field=decode detail=%s", name, q.error_string(derr))
			continue
		}
		if rp_replay_trace(&tr, name, &sb) {
			passed += 1
		}
		q.destroy_trace(&tr)
	}
	fmt.sbprintfln(&sb, "SUMMARY traces=%d pass=%d fail=%d", traces, passed, traces - passed)
	written := os.write_entire_file_from_string(out_path, strings.to_string(sb))
	testing.expect(t, written == nil, "the replay result file cannot be written")
	testing.expect(t, traces > 0, "the trace list names no trace")
	testing.expectf(t, passed == traces, "%d of %d traces diverged from production, see %s", traces - passed, traces, out_path)
}
