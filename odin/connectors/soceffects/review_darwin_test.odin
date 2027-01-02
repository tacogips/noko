#+test
package soc_effects

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private)
Claim_Fixture :: struct {
	ctx: Context,
	key: Digest,
	now: i64,
	wire: Wire,
	phase: [1]Phase,
	plan: Plan,
	projection: Attempt,
	anchors: [8]Review_Chain,
	lookups, posted, inspected, published, expiry_checks, wire_cuts: int,
	decision: Decision_Status,
	refuse_exchange, exchange_boundary, interrupt_resolution,
	wrong_echo, wrong_evidence, revoke_lookup, revoked: bool,
}

@(private)
with_claim_directory :: proc(t: ^testing.T, use: proc(^testing.T, posix.FD)) {
	tmp, found := os.lookup_env_alloc("TMPDIR", context.allocator)
	defer delete(tmp)
	if !testing.expect(t, found && len(tmp) > 0 && tmp[0] == '/') {return}
	path, err := os.make_directory_temp(tmp, "social-claim-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(path)
	defer testing.expect(t, os.remove_all(path) == nil)
	name, alloc_err := strings.clone_to_cstring(path, context.allocator)
	if !testing.expect(t, alloc_err == nil) {return}
	defer delete(name)
	dir := posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	// The intent store requires a 0700 directory regardless of the caller's umask.
	if !testing.expect(t, posix.fchmod(dir, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	use(t, dir)
}

@(private)
claim_fixture :: proc(f: ^Claim_Fixture, dir: posix.FD, family: Family, operation: u16) -> bool {
	f.key, f.now = {0 = 17}, 1000
	f.ctx = {
		user = f, dir = dir, key = &f.key, deadline = time.tick_add(time.tick_now(), 30*time.Second),
		live = proc(_: rawptr) -> bool {return true},
		authorize = proc(user: rawptr, auth: Authorization) -> bool {
			f := (^Claim_Fixture)(user)
			if f.exchange_boundary {
				f.exchange_boundary = false
				return false
			}
			return !f.revoked && auth.access == f.plan.access
		},
		wall_seconds = proc(user: rawptr) -> i64 {
			f := (^Claim_Fixture)(user)
			f.expiry_checks += 1
			return f.now
		},
		post_claim = proc(user: rawptr, attempt: Attempt) -> bool {
			f := (^Claim_Fixture)(user)
			if !fixture_locked(f, attempt.intent) {return false}
			f.posted += 1
			f.projection = attempt
			return true
		},
		anchor = fixture_anchor,
		review_chain = fixture_chain,
		fault = proc(user: rawptr, at: Fault, _: u32) -> bool {
			f := (^Claim_Fixture)(user)
			if at != .Before_Wire {return true}
			f.wire_cuts += 1
			// This forces a refused exchange before a transport session can open.
			f.exchange_boundary = f.refuse_exchange
			return f.refuse_exchange
		},
	}
	host := "graph.facebook.com" if family == .Meta_Marketing else "rupload.facebook.com"
	f.wire = {
		authority = host, method = .POST, target = "/fixture",
		correlation = "" if family == .Meta_Marketing else "456",
		credential = Credential{host, "Authorization", "Bearer ", nil},
	}
	digest, valid := wire_digest(&f.wire)
	if !valid {return false}
	f.phase[0] = {mode = .Exact, wire = digest, reply = {0 = 9}}
	f.plan = {
		access = {family, operation, {0 = 1}, {0 = 2}, {0 = 3}},
		resource = {0 = 4}, action = {0 = 5}, operands = {0 = 6}, phases = f.phase[:],
		user = f,
		materialize = proc(user: rawptr, _: u32, _: Phase, _: ^Outcome, _: mem.Allocator) -> (Wire, bool) {
			return (^Claim_Fixture)(user).wire, true
		},
		match = proc(_: rawptr, _: u32, _: Phase, _: ^Wire, _: ^Response, _: mem.Allocator) -> Receipt {
			return {}
		},
	}
	return true
}

@(private)
fixture_locked :: proc(f: ^Claim_Fixture, id: Intent_ID) -> bool {
	lock := submission_lock(&f.ctx, id)
	if lock < 0 {return true}
	posix.close(lock)
	return false
}

@(private)
fixture_anchor :: proc(user: rawptr, point: Anchor_Point, id: Intent_ID, ordinal: u32, plan, tag: Digest) -> bool {
	f := (^Claim_Fixture)(user)
	if point == .Recover {return true}
	if ordinal != 1 || !fixture_locked(f, id) {return false}
	for &entry in f.anchors {
		if entry.intent != {} && entry.intent != id {continue}
		if entry.intent == {} {entry.intent, entry.plan = id, plan}
		if entry.plan != plan {return false}
		switch point {
		case .Claim: entry.claim = tag
		case .Receipt: entry.receipt = tag
		case .Reconcile:
			entry.resolution = tag
			f.published += 1
			return !f.interrupt_resolution
		case .Recover:
		}
		return true
	}
	return false
}

@(private)
fixture_chain :: proc(user: rawptr, expected: Review_Chain) -> (Digest, bool) {
	f := (^Claim_Fixture)(user)
	if !fixture_locked(f, expected.intent) {return {}, false}
	for entry in f.anchors {
		if entry.intent != expected.intent {continue}
		return entry.resolution, entry.plan == expected.plan && entry.claim == expected.claim &&
			entry.receipt == expected.receipt && (expected.resolution == {} || entry.resolution == expected.resolution)
	}
	return {}, expected.claim == {} && expected.receipt == {} && expected.resolution == {}
}

@(private)
fixture_proof :: proc(f: ^Claim_Fixture) -> Proof_Source {
	return {
		user = f,
		bind = proc(user: rawptr, original: Access, id: Intent_ID, plan: Digest, previous: Intent_ID) -> bool {
			f := (^Claim_Fixture)(user)
			expect, ok := plan_digest(&f.plan)
			return ok && original == f.plan.access && plan == expect && previous == f.plan.previous &&
				fixture_locked(f, id)
		},
		lookup = proc(user: rawptr, a: Attempt) -> Decision {
			f := (^Claim_Fixture)(user)
			f.lookups += 1
			if !fixture_locked(f, a.intent) || a != f.projection {return {}}
			if f.revoke_lookup {f.revoked = true}
			d := attempt_digest(a)
			audit := Digest{0 = 98}
			evidence := decision_evidence(d, f.decision, audit)
			if f.wrong_echo {d[0] ~= 1}
			if f.wrong_evidence {evidence[0] ~= 1}
			if f.decision == .Pending || f.decision == .Unavailable {audit = {}}
			return {f.decision, d, evidence, audit}
		},
	}
}

@(test)
meta_review_recovers_exact_anchor_and_allows_one_successor :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Claim_Fixture
		if !testing.expect(t, claim_fixture(&f, dir, .Meta_Marketing, 24)) {return}
		proof := fixture_proof(&f)
		a, issued := issue(&f.ctx, &f.plan)
		if !testing.expect_value(t, issued, Category.Complete) {return}
		buffer: [256]u8
		code, result := review(&f.ctx, f.plan.access, a.id, proof, buffer[:])
		testing.expect(t, code == 1 && result.out.category == .Unsent && result.out.phase == 0 &&
			!result.out.durable && result.resolution == .None && f.lookups == 0)
		_, stopped := execute(&f.ctx, &f.plan, a, {}, nil, context.allocator)
		if !testing.expect(t, stopped.category == .Unknown && f.posted == 1 && f.wire_cuts == 1) {return}
		plan, _ := plan_digest(&f.plan)
		testing.expect(t, f.projection.intent == a.id && f.projection.plan == plan &&
			f.projection.ordinal == 1 && f.projection.wire == f.phase[0].wire && f.projection.launch == {})

		f.now += APPROVAL_SECONDS + 1
		f.decision = .Pending
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 4 && result.out.phase == 1 && result.out.category == .Unknown && f.lookups == 1)
		f.decision, f.wrong_echo = .No_Effect, true
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 4 && result.resolution == .None && f.published == 0)
		f.wrong_echo, f.wrong_evidence = false, true
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 4 && result.resolution == .None && f.published == 0)
		f.wrong_evidence, f.revoke_lookup = false, true
		code, result = review(&f.ctx, f.plan.access, a.id, proof, buffer[:])
		testing.expect(t, code == 3 && result.out.written == 0 && f.published == 0)
		f.revoke_lookup, f.revoked, f.interrupt_resolution = false, false, true
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 4 && result.resolution == .None && f.published == 1)

		f.interrupt_resolution, f.decision = false, .Effect
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 4 && result.resolution == .None && f.published == 1)
		f.decision = .No_Effect
		code, result = review(&f.ctx, f.plan.access, a.id, proof, buffer[:])
		testing.expect(t, code == 0 && result.resolution == .Verified_No_Effect && result.out.durable &&
			result.out.category == .Unsent && result.out.confirmed == 0 && f.published == 1)
		id: [32]u8
		hex_write(id[:], a.id[:])
		exact: [256]u8
		expected := fmt.bprintf(exact[:], "{{\"intent\":\"%s\",\"phase\":1,\"category\":\"Unsent\",\"confirmed\":0,\"durable\":true,\"resolution\":\"verifiedNoEffect\"}}\n", string(id[:]))
		testing.expect_value(t, string(buffer[:result.out.written]), expected)
		short := [1]u8{42}
		lookups, expiry_checks := f.lookups, f.expiry_checks
		code, result = review(&f.ctx, f.plan.access, a.id, proof, short[:])
		testing.expect(t, code == 1 && result.out.written == 0 && short[0] == 42 && result.resolution == .Verified_No_Effect)
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 0 && result.resolution == .Verified_No_Effect &&
			f.lookups == lookups && f.expiry_checks == expiry_checks && f.wire_cuts == 1)

		f.plan.previous = a.id
		next, next_status := issue(&f.ctx, &f.plan)
		racer, racer_status := issue(&f.ctx, &f.plan)
		if !testing.expect(t, next_status == .Complete && racer_status == .Complete) {return}
		execute(&f.ctx, &f.plan, next, {}, nil, context.allocator)
		execute(&f.ctx, &f.plan, racer, {}, nil, context.allocator)
		testing.expect(t, f.posted == 2 && f.wire_cuts == 2)
	})
}

@(test)
meta_review_never_adjudicates_durable_unsent :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Claim_Fixture
		if !testing.expect(t, claim_fixture(&f, dir, .Meta_Marketing, 24)) {return}
		f.refuse_exchange = true
		a, issued := issue(&f.ctx, &f.plan)
		if !testing.expect_value(t, issued, Category.Complete) {return}
		_, result := execute(&f.ctx, &f.plan, a, {}, nil, context.allocator)
		if !testing.expect(t, result.category == .Unsent && result.durable) {return}
		f.decision = .No_Effect
		code, checked := review(&f.ctx, f.plan.access, a.id, fixture_proof(&f), nil)
		testing.expect(t, code == 1 && checked.out.phase == 1 && checked.out.durable &&
			checked.out.category == .Unsent && checked.resolution == .None && f.lookups == 0)
		f.plan.previous = a.id
		next, next_status := issue(&f.ctx, &f.plan)
		if !testing.expect_value(t, next_status, Category.Complete) {return}
		execute(&f.ctx, &f.plan, next, {}, nil, context.allocator)
		testing.expect(t, f.posted == 1 && f.published == 0 && f.wire_cuts == 1)
	})
}

@(private)
fixture_inspect :: proc(user: rawptr, attempt: Attempt, correlation: string, _: mem.Allocator) -> bool {
	f := (^Claim_Fixture)(user)
	f.inspected += 1
	return fixture_locked(f, attempt.intent) && attempt == f.projection && correlation == "456"
}

@(test)
instagram_locked_inspection_rejects_invalid_receipt :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Claim_Fixture
		if !testing.expect(t, claim_fixture(&f, dir, .Instagram, 41)) {return}
		f.plan.preview = {0 = 44}
		a, issued := issue(&f.ctx, &f.plan)
		if !testing.expect_value(t, issued, Category.Complete) {return}
		testing.expect(t, !inspect_upload(&f.ctx, f.plan.access, a.id, &f, fixture_inspect, context.allocator))
		launch := Digest{0 = 27}
		_, stopped := execute(&f.ctx, &f.plan, a, launch, nil, context.allocator)
		testing.expect(t, stopped.category == .Unknown && f.posted == 1 && f.wire_cuts == 1 &&
			f.projection.launch == launch)
		if !testing.expect(t, inspect_upload(&f.ctx, f.plan.access, a.id, &f, fixture_inspect, context.allocator)) {
			return
		}
		_, recovered := execute(&f.ctx, &f.plan, a, launch, nil, context.allocator)
		testing.expect(t, recovered.category == .Unknown && f.posted == 1 && f.wire_cuts == 1)
		// Even though ordinary status still reports Unknown, an invalid
		// receipt leaf must never enter the locked inspector.
		name := record_leaf(a.id, .Receipt, 1)
		fd := posix.openat(dir, cstring(&name[0]), {.WRONLY, .EXCL, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, fd >= 0) {return}
		if !testing.expect(t, posix.close(fd) == .OK) {return}
		_, ordinary := status(&f.ctx, f.plan.access, a.id, nil, context.allocator)
		testing.expect(t, ordinary.category == .Unknown &&
			!inspect_upload(&f.ctx, f.plan.access, a.id, &f, fixture_inspect, context.allocator) && f.inspected == 1)

		f.plan.action[0] += 1
		f.ctx.post_claim = nil
		unexported, next_status := issue(&f.ctx, &f.plan)
		if !testing.expect_value(t, next_status, Category.Complete) {return}
		_, frozen := execute(&f.ctx, &f.plan, unexported, launch, nil, context.allocator)
		testing.expect(t, frozen.category == .Unknown && f.posted == 1 && f.wire_cuts == 1)
	})
}

@(test)
attempt_projection_matches_independent_framing :: proc(t: ^testing.T) {
	attempt := Attempt{
		family = .Meta_Marketing, operation = 24, owner = {0 = 1}, generation = {0 = 2},
		intent = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}, ordinal = 1,
		plan = {0 = 3}, wire = {0 = 4}, tag = {0 = 5},
	}
	// Independent vectors use struct.pack("<Q", len(field)) and SHA-256.
	expected := [2]string{
		"104294b72aff7215055863d522ef8076859e124349552802e4d191513b89a48b",
		"b82b56972b241102f924b20b2340e08002502400652d4fbf3c7379ffe30e08cf",
	}
	for want, i in expected {
		if i == 1 {attempt.launch[0] = 6}
		encoded: [342]u8
		n, valid := attempt_encode(encoded[:], attempt)
		if !testing.expect(t, n == len(encoded) && valid) {return}
		d := attempt_digest(attempt)
		text: [64]u8
		hex_write(text[:], d[:])
		testing.expect_value(t, string(text[:]), want)
		decoded, ok := attempt_decode(encoded[:])
		testing.expect(t, ok && decoded == attempt)
		short: [2]u8 = {42, 43}
		_, short_ok := attempt_encode(short[:], attempt)
		testing.expect(t, !short_ok && short == [2]u8{42, 43})
		encoded[7] = encoded[0]
		encoded[0] = 0
		_, bad_endian := attempt_decode(encoded[:])
		_, partial := attempt_decode(encoded[:len(encoded)-1])
		testing.expect(t, !bad_endian && !partial)
	}
	evidence := decision_evidence(attempt_digest(attempt), .No_Effect, {0 = 7})
	text: [64]u8
	hex_write(text[:], evidence[:])
	testing.expect_value(t, string(text[:]), "805709680337e0a062ad37fa06af25c9d73080d01f426e824923b14d55c3cc01")
}

@(test)
meta_review_binds_unknown_receipt_and_reopens_verified_effect :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Claim_Fixture
		if !testing.expect(t, claim_fixture(&f, dir, .Meta_Marketing, 24)) {return}
		a, issued := issue(&f.ctx, &f.plan)
		if !testing.expect_value(t, issued, Category.Complete) {return}
		_, stopped := execute(&f.ctx, &f.plan, a, {}, nil, context.allocator)
		if !testing.expect(t, stopped.category == .Unknown && f.posted == 1) {return}
		// Install an authenticated simulated lost-reply receipt. The claim,
		// review, publication and reopen go through the public entrypoints.
		claim, present := record_read(&f.ctx, record_leaf(a.id, .Claim, 1), .Claim)
		if !testing.expect(t, present == .Verified) {return}
		receipt := child(&claim, .Receipt, 1, claim.tag)
		receipt.wire = claim.wire
		put_receipt(&receipt, {category = .Unknown})
		if !testing.expect(t, record_create(&f.ctx, record_leaf(a.id, .Receipt, 1), &receipt) == .Durable) {return}

		proof := fixture_proof(&f)
		f.decision = .Effect
		code, result := review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 4 && !result.out.durable && f.lookups == 0)
		f.anchors[0].receipt = receipt.tag
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 0 && result.out.category == .Complete && result.out.confirmed == 1 &&
			result.out.durable && result.resolution == .Verified_Effect && f.published == 1 && f.lookups == 1)
		f.decision = .Unavailable
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 0 && result.out.category == .Complete && result.resolution == .Verified_Effect &&
			f.published == 1 && f.lookups == 1)
		f.anchors[0].resolution[0] ~= 1
		code, result = review(&f.ctx, f.plan.access, a.id, proof, nil)
		testing.expect(t, code == 4 && result.out.category == .Unknown && result.resolution == .None && f.lookups == 1)
	})
}

@(test)
meta_review_preserves_direct_receipt_and_status_format :: proc(t: ^testing.T) {
	with_claim_directory(t, proc(t: ^testing.T, dir: posix.FD) {
		f: Claim_Fixture
		if !testing.expect(t, claim_fixture(&f, dir, .Meta_Marketing, 24)) {return}
		for category in ([?]Category{.Complete, .Rejected}) {
			a, issued := issue(&f.ctx, &f.plan)
			if !testing.expect_value(t, issued, Category.Complete) {return}
			_, stopped := execute(&f.ctx, &f.plan, a, {}, nil, context.allocator)
			if !testing.expect_value(t, stopped.category, Category.Unknown) {return}
			claim, present := record_read(&f.ctx, record_leaf(a.id, .Claim, 1), .Claim)
			if !testing.expect(t, present == .Verified) {return}
			receipt := child(&claim, .Receipt, 1, claim.tag)
			receipt.wire = claim.wire
			put_receipt(&receipt, {category = category, evidence = {0 = 88}})
			if !testing.expect(t, record_create(&f.ctx, record_leaf(a.id, .Receipt, 1), &receipt) == .Durable) {
				return
			}
			for &entry in f.anchors {
				if entry.intent == a.id {entry.receipt = receipt.tag; break}
			}
			f.decision = .No_Effect
			code, result := review(&f.ctx, f.plan.access, a.id, fixture_proof(&f), nil)
			complete := category == .Complete
			testing.expect(t, code == (0 if complete else 1) && result.out.category == category &&
				result.out.durable && result.out.confirmed == (1 if complete else 0) && result.resolution == .None &&
				f.lookups == 0 && f.published == 0)
			b: [256]u8
			_, ordinary := status(&f.ctx, f.plan.access, a.id, b[:], context.allocator)
			expect := "{\"category\":\"Complete\",\"phase\":1,\"confirmed\":1,\"acknowledged\":0,\"durable\":true}\n" if complete else
				"{\"category\":\"Rejected\",\"phase\":1,\"confirmed\":0,\"acknowledged\":0,\"durable\":true}\n"
			testing.expect_value(t, string(b[:ordinary.written]), expect)
			f.plan.action[0] += 1
		}
	})
}
