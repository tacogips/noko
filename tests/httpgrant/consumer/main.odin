// An external, offline consumer of the public odin/httpgrant API. It uses only
// exported procedures and types, a synthetic broker, clock and revocation probe,
// and the production dispatch whose public transport is closed. It reads no file,
// environment or network and prints one line on success.
//
// Scope. The positive dispatch path is reachable only through the package private
// Hooks seam, so the ITF replay of that path lives in odin/httpgrant/replay_test.odin.
// This consumer proves that the public surface alone is enough to issue, fence,
// settle uncharged and refuse, and that no public call reaches a broker redemption
// or a connection while PUBLIC_TRANSPORT_READY is false.
package main

import "core:fmt"
import "core:os"
import adapter "../../../odin/adapter"
import policy "../../../odin/agentpolicy"
import hg "../../../odin/httpgrant"
import httpturns "../../../odin/httpturns"
import tp "../../../odin/turnprofile"

PROVIDERS :: [5]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}
CAPS :: policy.Limits{deadline_ms = 10000, stream_bytes = 8192, result_bytes = 4096, events = 20}
RUN :: 1
PLAN :: 2
EPOCH :: 3
CLOCK_ID :: 77
RUN_END :: 100000
LEASE_END :: 50000
NOW :: 1000

failures := 0
checks := 0

check :: proc(ok: bool, what: string) {
	checks += 1
	if !ok {
		failures += 1
		fmt.eprintln("FAIL:", what)
	}
}

Fixture :: struct {
	l:        hg.Ledger,
	now:      u64,
	revoked:  bool,
	lease:    hg.Lease,
	redeems:  int,
	handle:   hg.Handle,
}

clock_proc :: proc(ctx: rawptr) -> u64 {
	return (^Fixture)(ctx).now
}

probe_proc :: proc(ctx: rawptr) -> bool {
	return (^Fixture)(ctx).revoked
}

lease_proc :: proc(ctx: rawptr, _: hg.Handle) -> (hg.Lease, bool) {
	return (^Fixture)(ctx).lease, true
}

// Counts the redemption and never calls use: the consumer holds no credential.
redeem_proc :: proc(ctx: rawptr, _: hg.Handle, _: hg.Redeem_Use, _: rawptr) -> bool {
	(^Fixture)(ctx).redeems += 1
	return false
}

setup :: proc(f: ^Fixture, vendor: string) -> (o: hg.Offer, a: hg.Authority) {
	base := tp.base_of(tp.profile_of(vendor))
	id := hg.Identity{run = RUN, plan = PLAN, owner_epoch = EPOCH, execution = 4, step = 5, node = 6, execution_index = 1, slot_generation = 7, attempt_ordinal = 1, dispatch_revision = 8, serial = 9}
	req := policy.Request{attempt = hg.attempt_of(id), vendor = vendor, model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All, endpoint = base}
	permit := policy.Http_Permit{true, base}
	o = hg.Offer {
		identity = id,
		names = {"exec-1", "step-1", "node-1"},
		request = req,
		limits = CAPS,
		launcher = {id = 20, revision = 3, vendor = vendor, model = req.model, restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS, http = permit},
		workspace = {id = 10, revision = 4, launcher_id = 20, isolated = true, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS, http = permit},
		authority = {consent = true, revision = 1, request = req, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, operations = {.Turn}, outputs = {.Text}, ceilings = CAPS, http = permit},
	}
	check(hg.ledger_init(&f.l, RUN, PLAN, EPOCH, CLOCK_ID, RUN_END), "ledger_init")
	f.handle = hg.Handle{5, 11, 1}
	f.now = NOW
	f.lease = hg.Lease{handle = f.handle, identity = id, provider = vendor, model = req.model, endpoint = base, clock_id = CLOCK_ID, end_ms = LEASE_END}
	a = hg.Authority {
		broker = {ctx = f, issuer = 5, lease = lease_proc, redeem = redeem_proc},
		handle = f.handle,
		revoke = httpturns.Revoke{f, probe_proc},
		clock = adapter.Clock{f, clock_proc},
	}
	return
}

// Each denial is paired with the passing control of the same fixture. The
// ledger stays empty and no redemption happens.
denied_leaves_nothing :: proc(vendor, what: string, mutate: proc(f: ^Fixture, o: ^hg.Offer, a: ^hg.Authority), want: hg.Result) {
	f: Fixture
	o, a := setup(&f, vendor)
	mutate(&f, &o, &a)
	_, result, _ := hg.issue(&f.l, o, a)
	check(result == want, what)
	check(f.l.count == 0 && f.redeems == 0, what)
	check(hg.state_of(&f.l, hg.key_of(o.identity)) == .Empty, what)
}

main :: proc() {
	for vendor in PROVIDERS {
		f: Fixture
		o, a := setup(&f, vendor)
		ticket, result, reason := hg.issue(&f.l, o, a)
		check(result == .Ok && reason == .None, "control issue")
		check(ticket == hg.ticket_of(o.identity), "ticket names the identity")
		check(hg.state_of(&f.l, hg.key_of(o.identity)) == .Issued, "issued state")
		_, again, _ := hg.issue(&f.l, o, a)
		check(again == .Duplicate, "no second issue")

		// The production dispatch keeps public transport closed. Nothing is
		// charged, redeemed or published, and the grant is spent.
		if httpturns.PUBLIC_TRANSPORT_READY {
			fmt.eprintln("FAIL: public transport is ready, this consumer needs its own reviewed positive path")
			failures += 1
			continue
		}
		d := hg.dispatch(&f.l, o, a, {}, context.allocator)
		check(d.result == .Settled, "closed transport settles")
		check(d.outcome.binding == .Public_Unavailable, "closed transport binding")
		check(!d.outcome.charged && !d.outcome.published && !d.outcome.unresolved, "closed transport charges nothing")
		check(d.text == "" && f.redeems == 0, "closed transport redeems nothing")
		hg.release(&d, context.allocator)
		stored, ok := hg.outcome_of(&f.l, hg.key_of(o.identity))
		check(ok && !stored.charged, "settled outcome is readable")
		_, retry, _ := hg.issue(&f.l, o, a)
		check(retry == .Duplicate, "no issue after settlement")
	}

	denied_leaves_nothing("openai", "local vendor", proc(_: ^Fixture, o: ^hg.Offer, _: ^hg.Authority) {o.request.vendor = "codex"}, .Denied)
	denied_leaves_nothing("openai", "no probe", proc(_: ^Fixture, _: ^hg.Offer, a: ^hg.Authority) {a.revoke.revoked = nil}, .Missing_Authority)
	denied_leaves_nothing("openai", "no clock", proc(_: ^Fixture, _: ^hg.Offer, a: ^hg.Authority) {a.clock.now_ms = nil}, .Missing_Authority)
	denied_leaves_nothing("openai", "no broker lease", proc(_: ^Fixture, _: ^hg.Offer, a: ^hg.Authority) {a.broker.lease = nil}, .Missing_Authority)
	denied_leaves_nothing("openai", "revoked", proc(f: ^Fixture, _: ^hg.Offer, _: ^hg.Authority) {f.revoked = true}, .Revoked)
	denied_leaves_nothing("openai", "lease equals now", proc(f: ^Fixture, _: ^hg.Offer, _: ^hg.Authority) {f.lease.end_ms = f.now}, .Expired)
	denied_leaves_nothing("openai", "now equals run end", proc(f: ^Fixture, _: ^hg.Offer, _: ^hg.Authority) {f.now = RUN_END}, .Expired)
	denied_leaves_nothing("openai", "stale endpoint", proc(f: ^Fixture, _: ^hg.Offer, _: ^hg.Authority) {f.lease.endpoint = "https://api.openai.com/v2"}, .Stale)
	denied_leaves_nothing("openai", "stale model", proc(f: ^Fixture, _: ^hg.Offer, _: ^hg.Authority) {f.lease.model = "model-2"}, .Stale)
	denied_leaves_nothing("openai", "stale generation", proc(f: ^Fixture, _: ^hg.Offer, _: ^hg.Authority) {f.lease.identity.slot_generation = 8}, .Stale)
	denied_leaves_nothing("openai", "workspace permission", proc(_: ^Fixture, o: ^hg.Offer, _: ^hg.Authority) {o.workspace.http.allow = false}, .Denied)
	denied_leaves_nothing("openai", "result cap plus one", proc(_: ^Fixture, o: ^hg.Offer, _: ^hg.Authority) {
		wide := policy.Limits{deadline_ms = 10000, stream_bytes = 65536, result_bytes = 65536, events = 20}
		o.launcher.ceilings, o.workspace.ceilings, o.authority.ceilings = wide, wide, wide
		o.limits = {deadline_ms = 10000, stream_bytes = 8194, result_bytes = 4097, events = 20}
	}, .Denied)

	{
		// Fence blocks the key for every owner, and a copied ledger is refused.
		f: Fixture
		o, a := setup(&f, "gemini")
		check(hg.ledger_fence(&f.l, o.identity) == .Ok, "fence")
		_, result, _ := hg.issue(&f.l, o, a)
		check(result == .Fenced, "fenced key is never issued")
		copied := f.l
		check(!hg.ledger_ok(&copied), "copied ledger is refused")
		_, refused, _ := hg.issue(&copied, o, a)
		check(refused == .Invalid, "copied ledger issues nothing")
		check(hg.ledger_adopt(&f.l, EPOCH + 1) && !hg.ledger_adopt(&f.l, EPOCH + 1), "the epoch only grows")
		check(hg.ledger_terminate(&f.l) == 0 && !hg.ledger_open(&f.l), "terminate closes the ledger")
	}
	{
		// Terminate revokes a live attempt and a later dispatch is refused.
		f: Fixture
		o, a := setup(&f, "anthropic")
		_, issued, _ := hg.issue(&f.l, o, a)
		check(issued == .Ok, "issue before terminate")
		check(hg.ledger_terminate(&f.l) == 1, "terminate revokes the live attempt")
		d := hg.dispatch(&f.l, o, a, {}, context.allocator)
		check(d.result == .Closed && f.redeems == 0, "closed ledger dispatches nothing")
		hg.release(&d, context.allocator)
	}

	if failures != 0 {
		os.exit(1)
	}
	fmt.printfln("httpgrant consumer matched %d checks", checks)
}
