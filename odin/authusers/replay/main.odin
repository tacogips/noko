package main

// ITF replay runner for odin/authusers/authusers.qnt.
//
// A separate package over the public pure surface only. Trace text is untrusted
// data: names decode to enums and every integer is range checked. Each step
// calls the public decisions with decoded inputs. Expected fields are decoded
// on their own, compared, and never written into the state. A failed commit is
// a decision on a copy that is dropped, as the store does.
//
// A mutant build adds -define:AUTHUSERS_MUTANT=NAME. The mutants are
// inclusive_expiry, capacity_off_by_one, wrong_target, repeat_write and
// ignored_rollback.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import au ".."

STATE_VARS := [?]string {
	"op", "inName", "inDigest", "inNow", "inScope", "inCommit", "inCount", "inKey", "outcome", "changed",
	"aExists", "aEnabled", "bExists", "bEnabled", "exp1", "own1", "exp2", "own2", "exp3", "own3",
	"fillCount", "fillExpiry", "crowd", "key1", "key2", "deadA", "deadB", "gone1", "gone2", "stable",
}

MUTANT :: #config(AUTHUSERS_MUTANT, "")

SECOND :: i64(1_000_000_000)
MAX_VALUE :: 10_000

Op :: enum u8 {
	Init,
	Invite,
	Revoke_User,
	Revoke_Key,
	List,
	Reopen,
	Fill,
	Crowd,
	Bind,
}

OP_NAMES := [Op]string {
	.Init        = "init",
	.Invite      = "invite",
	.Revoke_User = "revokeUser",
	.Revoke_Key  = "revokeKey",
	.List        = "list",
	.Reopen      = "reopen",
	.Fill        = "fill",
	.Crowd       = "crowd",
	.Bind        = "bind",
}

Outcome :: enum u8 {
	Ok,
	Mismatch,
	Capacity,
	Collision,
	Disabled,
	Missing,
	Unavailable,
	Refused,
}

OUTCOME_NAMES := [Outcome]string {
	.Ok          = "ok",
	.Mismatch    = "mismatch",
	.Capacity    = "capacity",
	.Collision   = "collision",
	.Disabled    = "disabled",
	.Missing     = "missing",
	.Unavailable = "unavailable",
	.Refused     = "refused",
}

State :: struct {
	records: au.State,
	outcome: Outcome,
	changed: bool,
}

Action :: struct {
	op:                                      Op,
	name, digest, now, scope, count, key: int,
	commit:                                  bool,
}

Expected :: struct {
	outcome:                            Outcome,
	changed:                            bool,
	a_exists, a_enabled:                bool,
	b_exists, b_enabled:                bool,
	expiry, owner:                      [3]int,
	fill_count, fill_expiry, crowd:     int,
	keys:                               [2]int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(row: q.Record, name: string, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < 0 || x > hi {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	known := false
	for text, op in OP_NAMES {
		if text == name {out.op, known = op, true}
	}
	if !known {return {}, fault("unknown op")}
	out.name = ranged(row, "inName", 3) or_return
	out.digest = ranged(row, "inDigest", 3) or_return
	out.now = ranged(row, "inNow", MAX_VALUE) or_return
	out.scope = ranged(row, "inScope", 1) or_return
	out.count = ranged(row, "inCount", au.MAX_USERS) or_return
	out.key = ranged(row, "inKey", 2) or_return
	out.commit = q.expect_bool(q.field_value(row, "inCommit")) or_return
	return out, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "outcome")) or_return
	known := false
	for text, outcome in OUTCOME_NAMES {
		if text == name {r.outcome, known = outcome, true}
	}
	if !known {return {}, fault("unknown outcome")}
	r.changed = q.expect_bool(q.field_value(row, "changed")) or_return
	r.a_exists = q.expect_bool(q.field_value(row, "aExists")) or_return
	r.a_enabled = q.expect_bool(q.field_value(row, "aEnabled")) or_return
	r.b_exists = q.expect_bool(q.field_value(row, "bExists")) or_return
	r.b_enabled = q.expect_bool(q.field_value(row, "bEnabled")) or_return
	expiry_names := [3]string{"exp1", "exp2", "exp3"}
	owner_names := [3]string{"own1", "own2", "own3"}
	for i in 0 ..< 3 {
		r.expiry[i] = ranged(row, expiry_names[i], MAX_VALUE) or_return
		r.owner[i] = ranged(row, owner_names[i], 2) or_return
	}
	r.fill_count = ranged(row, "fillCount", au.MAX_INVITATIONS) or_return
	r.fill_expiry = ranged(row, "fillExpiry", MAX_VALUE) or_return
	r.crowd = ranged(row, "crowd", au.MAX_USERS) or_return
	r.keys[0] = ranged(row, "key1", 2) or_return
	r.keys[1] = ranged(row, "key2", 2) or_return
	return
}

NAMES := [4]string{"", "alice", "bob", "carol"}
KEY_NAMES := [3]string{"", "k1", "k2"}

user_id :: proc(n: int) -> (id: au.Id) {
	id[0] = u8(n)
	return
}

tracked_digest :: proc(n: int) -> (d: au.Digest) {
	for i in 0 ..< len(d) {d[i] = 'A'}
	d[0] = 'D'
	d[1] = u8('0' + n)
	return
}

filler_digest :: proc(n: int) -> (d: au.Digest) {
	for i in 0 ..< len(d) {d[i] = 'A'}
	d[0] = 'F'
	d[1] = u8('A' + n % 26)
	d[2] = u8('A' + n / 26)
	return
}

clone_state :: proc(s: ^au.State) -> (out: au.State) {
	out.users = make([dynamic]au.User, 0, len(s.users))
	append(&out.users, ..s.users[:])
	out.invitations = make([dynamic]au.Invitation, 0, len(s.invitations))
	append(&out.invitations, ..s.invitations[:])
	out.credentials = make([dynamic]au.Credential, 0, len(s.credentials))
	append(&out.credentials, ..s.credentials[:])
	return
}

// The store compares canonical origin text before it decides anything.
same_origin :: proc(scope: int) -> bool {
	stored, _ := au.parse_origin("https://one.example.test")
	given, _ := au.parse_origin("https://ONE.example.test:443" if scope == 0 else "https://two.example.test")
	return au.origin_text(&stored) == au.origin_text(&given)
}

outcome_of :: proc(o: au.Outcome) -> Outcome {
	switch o {
	case .Ok:
		return .Ok
	case .Capacity:
		return .Capacity
	case .Collision:
		return .Collision
	case .Disabled:
		return .Disabled
	case .Missing:
		return .Missing
	case .Invalid_Request, .Exhausted:
		return .Refused
	}
	return .Refused
}

decide :: proc(records: ^au.State, a: Action) -> au.Change {
	now := i64(a.now) * SECOND
	#partial switch a.op {
	case .Invite:
		when MUTANT == "inclusive_expiry" {
			for &item in records.invitations {
				if item.expires == now {item.expires += SECOND}
			}
		}
		when MUTANT == "capacity_off_by_one" {
			survivors := 0
			for item in records.invitations {
				if au.live(item.expires, now) {survivors += 1}
			}
			if survivors == au.MAX_INVITATIONS {
				for item, i in records.invitations {
					if item.digest[0] == 'F' {
						ordered_remove(&records.invitations, i)
						break
					}
				}
			}
		}
		return au.invite(records, NAMES[a.name], user_id(a.name), tracked_digest(a.digest), now)
	case .Revoke_User:
		target := a.name
		when MUTANT == "wrong_target" {
			if target < 3 {target = 3 - target}
		}
		return au.revoke_user(records, NAMES[target])
	case .Revoke_Key:
		return au.revoke_key(records, KEY_NAMES[a.key])
	}
	return {.Ok, false}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {return false}
	au.destroy(&s.records)
	s^ = {}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	s.outcome, s.changed = .Ok, false
	switch a.op {
	case .Init:
		return false
	case .Invite, .Revoke_User, .Revoke_Key, .List:
		if !same_origin(a.scope) {
			s.outcome = .Mismatch
			return true
		}
		if a.op == .List {return true}
		trial := clone_state(&s.records)
		change := decide(&trial, a)
		s.outcome = outcome_of(change.outcome)
		publish := change.outcome == .Ok && change.changed
		if publish && !a.commit {
			s.outcome = .Unavailable
			when MUTANT != "ignored_rollback" {publish = false}
		}
		s.changed = publish && a.commit
		when MUTANT == "repeat_write" {
			if change.outcome == .Ok && !change.changed {s.changed = true}
		}
		if publish {
			au.destroy(&s.records)
			s.records = trial
		} else {
			au.destroy(&trial)
		}
	case .Reopen:
	case .Fill:
		index := au.find_name(&s.records, NAMES[1])
		fillers := 0
		for item in s.records.invitations {
			if item.digest[0] == 'F' {fillers += 1}
		}
		if index < 0 || !s.records.users[index].enabled || fillers != 0 ||
		   len(s.records.invitations) + a.count > au.MAX_INVITATIONS {
			s.outcome = .Refused
			return true
		}
		for i in 0 ..< a.count {
			append(&s.records.invitations, au.Invitation{filler_digest(i), user_id(1), i64(a.now) * SECOND})
		}
		s.changed = true
	case .Crowd:
		others := 0
		for user in s.records.users {
			if user.name == "crowd" {others += 1}
		}
		if others != 0 || len(s.records.users) + a.count > au.MAX_USERS {
			s.outcome = .Refused
			return true
		}
		for i in 0 ..< a.count {
			id: au.Id
			id[1], id[2], id[15] = u8(i), u8(i >> 8), 9
			append(&s.records.users, au.User{id, "crowd", true})
		}
		s.changed = true
	case .Bind:
		bound := false
		for item in s.records.credentials {
			if item.id == KEY_NAMES[a.key] {bound = true}
		}
		if bound || au.find_name(&s.records, NAMES[a.key]) < 0 {
			s.outcome = .Refused
			return true
		}
		append(&s.records.credentials, au.Credential{id = KEY_NAMES[a.key], user = user_id(a.key), revoked = false})
		s.changed = true
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	r := &s.records
	a := au.find_name(r, NAMES[1])
	b := au.find_name(r, NAMES[2])
	expiry, owner: [3]int
	fill_count, fill_expiry, crowd: int
	keys: [2]int
	for item in r.invitations {
		if item.digest[0] == 'F' {
			fill_count += 1
			fill_expiry = int(item.expires / SECOND)
			continue
		}
		for n in 1 ..= 3 {
			if item.digest == tracked_digest(n) {
				expiry[n - 1] = int(item.expires / SECOND)
				owner[n - 1] = int(item.user[0])
			}
		}
	}
	for user in r.users {
		if user.name == "crowd" {crowd += 1}
	}
	for item in r.credentials {
		for k in 1 ..= 2 {
			if item.id == KEY_NAMES[k] {keys[k - 1] = 2 if item.revoked else 1}
		}
	}
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	ok = q.check_field(diffs, "changed", e.changed, s.changed) && ok
	ok = q.check_field(diffs, "aExists", e.a_exists, a >= 0) && ok
	ok = q.check_field(diffs, "aEnabled", e.a_enabled, a >= 0 && r.users[a].enabled) && ok
	ok = q.check_field(diffs, "bExists", e.b_exists, b >= 0) && ok
	ok = q.check_field(diffs, "bEnabled", e.b_enabled, b >= 0 && r.users[b].enabled) && ok
	ok = q.check_field(diffs, "exp1", e.expiry[0], expiry[0]) && ok
	ok = q.check_field(diffs, "own1", e.owner[0], owner[0]) && ok
	ok = q.check_field(diffs, "exp2", e.expiry[1], expiry[1]) && ok
	ok = q.check_field(diffs, "own2", e.owner[1], owner[1]) && ok
	ok = q.check_field(diffs, "exp3", e.expiry[2], expiry[2]) && ok
	ok = q.check_field(diffs, "own3", e.owner[2], owner[2]) && ok
	ok = q.check_field(diffs, "fillCount", e.fill_count, fill_count) && ok
	ok = q.check_field(diffs, "fillExpiry", e.fill_expiry, fill_expiry) && ok
	ok = q.check_field(diffs, "crowd", e.crowd, crowd) && ok
	ok = q.check_field(diffs, "key1", e.keys[0], keys[0]) && ok
	ok = q.check_field(diffs, "key2", e.keys[1], keys[1]) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return OP_NAMES[a.op]
}

cleanup :: proc(s: ^State) {
	au.destroy(&s.records)
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "authusers",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
