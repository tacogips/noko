// ITF replay of odin/pluginpolicy/consent.qnt through the production release
// decision. Each row supplies one operation and inputs. The evidence handed to
// the decision is derived from the replayed world, as the adapter would.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import policy "../../../odin/pluginpolicy"
import q "../../../vendor/raven/quint-odin"

STATE_VARS := [?]string{"st", "inp"}
S_FIELDS := [?]string{"a", "b", "world", "result", "write"}
WORLD_FIELDS := [?]string{"installed", "origin", "shadow", "drift"}
RECEIPT_FIELDS := [?]string{"kind", "rel", "origin", "hosts"}
INP_FIELDS := [?]string{"op", "owner", "kind", "rel", "revoke", "hosts", "flag", "origin"}

DIGEST :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
VERSIONS := [?]string{"", "1.0.0", "2.0.0"}
ORIGINS := [?]string{"", "alpha", "beta"}
// Index 0 of each set is unused so model codes index directly.
HOST_NAMES := [?]string{"", "a.example.test", "b.example.test", "c.example.test"}

Action :: struct {
	op, owner, kind: string,
	rel, hosts:      int,
	origin:          int,
	revoke, flag:    bool,
}

Expected :: struct {
	a, b:          string,
	result, write: string,
}

State :: struct {
	owners:        [2][dynamic]policy.Receipt,
	installed:     int,
	origin:        int,
	shadow, drift: bool,
	result, write: string,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < 0 || x > i64(hi) {return 0, fault(detail)}
	return int(x), nil
}

// One line per receipt, the same spelling for model and production values.
describe :: proc(b: ^strings.Builder, kind: string, version, origin: string, hosts: []string) {
	fmt.sbprintf(b, "%s %s %s", kind, version, origin)
	for host in hosts {fmt.sbprintf(b, " %s", host)}
	strings.write_byte(b, '\n')
}

decode_receipts :: proc(v: q.Value) -> (out: string, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	b := strings.builder_make(context.temp_allocator)
	for item in list {
		r := q.expect_record(item) or_return
		q.require_exact_fields(r, RECEIPT_FIELDS[:]) or_return
		kind := q.expect_string(q.field_value(r, "kind")) or_return
		rel := ranged(q.field_value(r, "rel"), 2, "rel") or_return
		origin := ranged(q.field_value(r, "origin"), 2, "origin") or_return
		codes := q.expect_list(q.field_value(r, "hosts")) or_return
		hosts := make([]string, len(codes), context.temp_allocator)
		for code, i in codes {
			index := ranged(code, len(HOST_NAMES) - 1, "host") or_return
			hosts[i] = HOST_NAMES[index]
		}
		describe(&b, kind, VERSIONS[rel], ORIGINS[origin], hosts)
	}
	return strings.to_string(b), nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.owner = q.expect_string(q.field_value(inp, "owner")) or_return
	act.kind = q.expect_string(q.field_value(inp, "kind")) or_return
	act.rel = ranged(q.field_value(inp, "rel"), 2, "rel") or_return
	act.hosts = ranged(q.field_value(inp, "hosts"), 3, "hosts") or_return
	act.origin = ranged(q.field_value(inp, "origin"), 2, "origin") or_return
	act.revoke = q.expect_bool(q.field_value(inp, "revoke")) or_return
	act.flag = q.expect_bool(q.field_value(inp, "flag")) or_return
	if act.owner != "a" && act.owner != "b" {return act, fault("owner")}
	if act.kind != "sandbox" && act.kind != "egress" {return act, fault("kind")}
	switch act.op {
	case "start", "install", "shadow", "drift", "edit":
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	world := q.expect_record(q.field_value(st, "world")) or_return
	q.require_exact_fields(world, WORLD_FIELDS[:]) or_return
	e.a = decode_receipts(q.field_value(st, "a")) or_return
	e.b = decode_receipts(q.field_value(st, "b")) or_return
	e.result = q.expect_string(q.field_value(st, "result")) or_return
	e.write = q.expect_string(q.field_value(st, "write")) or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	s.origin = 1
	s.result, s.write = "ok", "none"
	return true
}

refusal_name :: proc(r: policy.Refusal) -> string {
	#partial switch r {
	case .None:
		return "ok"
	case .Usage:
		return "usage"
	case .Bad_Host:
		return "bad_host"
	case .Project_Shadow:
		return "project_shadow"
	case .Release_Changed:
		return "release_changed"
	case .Release_Conflict:
		return "release_conflict"
	case .Sandbox_Approval:
		return "sandbox_approval"
	case .Egress_Approval:
		return "egress_approval"
	case .Sandbox_Revocation:
		return "sandbox_revocation"
	case .Egress_Revocation:
		return "egress_revocation"
	}
	return "unexpected"
}

identity :: proc(version, origin: int) -> policy.Identity {
	return {ORIGINS[origin], "widget", VERSIONS[version], "any", DIGEST}
}

edit :: proc(s: ^State, act: Action) -> bool {
	release := fmt.tprintf("widget@%s+sha256:%s", VERSIONS[act.rel], DIGEST)
	inputs := [?][]string {
		{},
		{"B.Example.Test", "a.example.test", "a.example.test"},
		{"c.example.test"},
		{"*.example.test"},
	}
	r := policy.Request{has_release = true, operand = release}
	if act.kind == "egress" {
		r.op = .Set_Egress
		r.clear = act.revoke
		if !act.revoke {r.hosts = inputs[act.hosts]}
	} else {
		r.op = .Set_Sandbox
		r.enabled = act.revoke
	}
	found: policy.Found
	switch {
	case s.shadow:
		found.proof = .Shadowed
	case s.installed == 0:
		found.proof = .Unproven
	case:
		proof: policy.Proof = .Proven
		if s.drift {proof = .Changed}
		found = {proof, identity(s.installed, s.origin), DIGEST}
	}
	owner := &s.owners[act.owner == "a" ? 0 : 1]
	change, refusal := policy.decide_release(owner^[:], r, found)
	s.result = refusal_name(refusal)
	s.write = "none"
	if refusal != .None {return true}
	if change.add {
		hosts, err := policy.normalize_hosts(r.hosts, context.allocator)
		if err != nil {return false}
		if _, append_err := append(owner, policy.Receipt{found.identity, found.tree_digest, "", policy.kind_of(r), hosts}); append_err != nil {
			return false
		}
		s.write = change.drop == policy.NO_DROP ? "add" : "replace"
	} else {
		s.write = "drop"
	}
	if change.drop != policy.NO_DROP {
		policy.destroy_hosts(owner^[change.drop].hosts, context.allocator)
		ordered_remove(owner, change.drop)
	}
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if act.op == "edit" {return edit(s, act)}
	switch act.op {
	case "install":
		s.installed, s.origin = act.rel, act.origin
	case "shadow":
		s.shadow = act.flag
	case "drift":
		s.drift = act.flag
	case:
		return false
	}
	s.result, s.write = "ok", "none"
	return true
}

rendered :: proc(receipts: []policy.Receipt) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in receipts {
		describe(&b, r.kind == .Egress ? "egress" : "sandbox", r.identity.version, r.identity.registry, r.hosts)
	}
	return strings.to_string(b)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "st.a", e.a, rendered(s.owners[0][:]))
	ok = q.check_field(diffs, "st.b", e.b, rendered(s.owners[1][:])) && ok
	ok = q.check_field(diffs, "st.result", e.result, s.result) && ok
	ok = q.check_field(diffs, "st.write", e.write, s.write) && ok
	return ok
}

cleanup :: proc(s: ^State) {
	for &owner in s.owners {
		for r in owner {policy.destroy_hosts(r.hosts, context.allocator)}
		delete(owner)
	}
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "plugin-consent",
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
