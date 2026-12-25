#+test
package pluginpolicy

import "core:fmt"
import "core:testing"

DIGEST :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
RELEASE :: "fixture@1.0.0+sha256:" + DIGEST

@(test)
rules_match_the_grammar_in_full :: proc(t: ^testing.T) {
	for rule in ([]string{"delete", "remove all", "reader digest", "a-1 b-2"}) {
		testing.expect(t, valid_rule(rule), rule)
	}
	for rule in ([]string{"", " a", "a ", "a  b", "A", "a;b", "a_b", "é"}) {
		testing.expect(t, !valid_rule(rule), rule)
	}
}

@(test)
plugin_ids_are_bounded :: proc(t: ^testing.T) {
	long := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" // 65
	testing.expect(t, valid_plugin_id("fixture") && valid_plugin_id("a") && valid_plugin_id(long[:64]))
	for id in ([]string{"", long, "INVALID!", "-a", "a-", "a.b", "a_b", "a/b", "a b"}) {
		testing.expect(t, !valid_plugin_id(id), id)
	}
}

@(test)
release_ids_require_full_semver_and_digest :: proc(t: ^testing.T) {
	testing.expect(t, valid_release_id(RELEASE))
	testing.expect(t, valid_release_id("a@0.0.0-rc.1+build.7+sha256:" + DIGEST))
	for version in ([]string{"1", "1.0", "01.0.0", "1.0.0-", "1.0.0-01", "1.0.0+", "1.0.0.0", "99999999999999999999.0.0"}) {
		testing.expect(t, !valid_semver(version), version)
	}
	testing.expect(t, !valid_release_id("fixture@1.0.0+sha256:abc"))
	testing.expect(t, !valid_release_id("fixture@1.0.0+sha256:g123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"))
	testing.expect(t, !valid_release_id("fixture+sha256:" + DIGEST))
}

@(test)
project_scope_only_restricts :: proc(t: ^testing.T) {
	testing.expect_value(t, admit({op = .Deny, scope = .Project, operand = "writer"}), Refusal.None)
	testing.expect_value(t, admit({op = .Set_Auto_Install, scope = .Project}), Refusal.None)
	for r in ([]Request {
		{op = .Allow, scope = .Project, operand = "writer"},
		{op = .Set_Auto_Install, scope = .Project, enabled = true},
		{op = .Set_Sandbox, scope = .Project, enabled = true, has_release = true, operand = RELEASE},
		{op = .Set_Egress, scope = .Project, has_release = true, clear = true, operand = RELEASE},
	}) {
		testing.expect_value(t, admit(r), Refusal.Project_Relax)
	}
}

@(private = "file")
refuse_without_evidence :: proc(r: Request) -> Refusal {
	change, refusal := decide_release(nil, r, {})
	assert(!change.add && change.drop == NO_DROP)
	return refusal
}

// Without evidence or a stored receipt every release transition refuses.
@(test)
release_transitions_always_refuse :: proc(t: ^testing.T) {
	one := []string{"example.test"}
	two := []string{"b.example.test", "a.example.test", "a.example.test"}
	testing.expect_value(t, admit({op = .Set_Sandbox}), Refusal.Sandbox_Approval)
	testing.expect_value(t, refuse_without_evidence({op = .Set_Sandbox, has_release = true, operand = RELEASE}), Refusal.Sandbox_Approval)
	testing.expect_value(t, refuse_without_evidence({op = .Set_Sandbox, has_release = true, enabled = true, operand = RELEASE}), Refusal.Sandbox_Revocation)
	testing.expect_value(t, refuse_without_evidence({op = .Set_Egress, has_release = true, clear = true, operand = RELEASE}), Refusal.Egress_Revocation)
	testing.expect_value(t, refuse_without_evidence({op = .Set_Egress, has_release = true, hosts = one, operand = RELEASE}), Refusal.Egress_Approval)
	testing.expect_value(t, refuse_without_evidence({op = .Set_Egress, has_release = true, hosts = two, operand = RELEASE}), Refusal.Egress_Approval)
	testing.expect_value(t, admit({op = .Set_Egress, has_release = true, operand = RELEASE}), Refusal.Usage)
	testing.expect_value(t, admit({op = .Set_Egress, has_release = true, hosts = one, operand = "bad"}), Refusal.Bad_Release)
}

@(test)
owned_ids_and_hosts_are_exact :: proc(t: ^testing.T) {
	long := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" // 64
	testing.expect(t, valid_owned_id("fixture") && valid_owned_id(long[:63]) && valid_owned_id("nokoa"))
	for id in ([]string{long, "ab-", "apple", "apple-x", "kaiba1", "monja", "noko", "all", "local"}) {
		testing.expect(t, !valid_owned_id(id), id)
	}
	for host in ([]string{"example.test", "A.Example.Test", "a-1.b.test"}) {
		testing.expect(t, valid_host(host), host)
	}
	for host in ([]string{"", "test", "*.example.test", ".example.test", "example.test.", "a..test", "-a.test",
		"a-.test", "10.0.0.1", "a.test:443", "https://a.test", "a.test/x", " a.test", "a_b.test", "a.t3st",
		"é.test", fmt.tprintf("%s.test", long)}) {
		testing.expect(t, !valid_host(host), host)
	}
}

@(test)
release_decisions_bind_evidence_and_key :: proc(t: ^testing.T) {
	identity := Identity{"alpha", "fixture", "1.0.0", "any", DIGEST}
	proven := Found{.Proven, identity, DIGEST}
	grant := Request{op = .Set_Sandbox, has_release = true, operand = RELEASE}
	revoke := Request{op = .Set_Sandbox, has_release = true, enabled = true, operand = RELEASE}
	change, refusal := decide_release(nil, grant, proven)
	testing.expect(t, refusal == .None && change.add && change.drop == NO_DROP)

	other_kind := Receipt{identity = identity, kind = .Egress}
	held := Receipt{identity = identity, kind = .Unsandboxed}
	receipts := []Receipt{other_kind, held}
	change, refusal = decide_release(receipts, grant, proven)
	testing.expect(t, refusal == .None && change.add && change.drop == 1)
	change, refusal = decide_release(receipts, revoke, {})
	testing.expect(t, refusal == .None && !change.add && change.drop == 1)

	moved := proven
	moved.identity.registry = "beta"
	change, refusal = decide_release(receipts, grant, moved)
	testing.expect(t, refusal == .Release_Conflict && !change.add && change.drop == NO_DROP)
	refusals := [Proof]Refusal {
		.Unproven = .Sandbox_Approval,
		.Proven   = .None,
		.Shadowed = .Project_Shadow,
		.Changed  = .Release_Changed,
	}
	for expected, proof in refusals {
		evidence := proven
		evidence.proof = proof
		change, refusal = decide_release(nil, grant, evidence)
		testing.expect_value(t, refusal, expected)
		testing.expect_value(t, change.add, expected == .None)
	}
	other_release := proven
	other_release.identity.version = "1.0.0+build"
	_, refusal = decide_release(nil, grant, other_release)
	testing.expect_value(t, refusal, Refusal.Sandbox_Approval)
}

@(test)
hosts_are_lowercased_sorted_and_unique :: proc(t: ^testing.T) {
	hosts, err := normalize_hosts({"B.Example.Test", "a.example.test", "b.example.test"}, context.allocator)
	testing.expect(t, err == nil)
	defer destroy_hosts(hosts, context.allocator)
	testing.expect_value(t, len(hosts), 2)
	testing.expect_value(t, hosts[0], "a.example.test")
	testing.expect_value(t, hosts[1], "b.example.test")
}

@(test)
merge_and_apply_keep_order_and_absence :: proc(t: ^testing.T) {
	user := Settings{has_rules = true, rules = {"delete"}, auto_install = false}
	project := Settings{has_rules = true, rules = {"delete", "remove all"}, auto_install = true}
	merged, err := merge(user, project, context.allocator)
	testing.expect(t, err == nil)
	defer destroy_settings(&merged, context.allocator)
	testing.expect_value(t, len(merged.rules), 2)
	testing.expect_value(t, merged.rules[1], "remove all")
	testing.expect_value(t, merged.auto_install.? or_else true, false)

	empty, empty_err := merge({}, {}, context.allocator)
	testing.expect(t, empty_err == nil)
	defer destroy_settings(&empty, context.allocator)
	_, present := empty.auto_install.?
	testing.expect(t, !present && !empty.has_rules && len(empty.rules) == 0)

	again, again_err := apply(user, {op = .Deny, operand = "delete"}, context.allocator)
	testing.expect(t, again_err == nil)
	defer destroy_settings(&again, context.allocator)
	testing.expect_value(t, len(again.rules), 1)

	refused, refused_err := apply(user, {op = .Allow, scope = .Project, operand = "delete"}, context.allocator)
	testing.expect(t, refused_err == nil)
	defer destroy_settings(&refused, context.allocator)
	testing.expect_value(t, len(refused.rules), 1)
}

@(test)
any_changed_snapshot_is_stale :: proc(t: ^testing.T) {
	held := Stamp{true, 1, 2, "a"}
	testing.expect(t, !stale(held, held) && !stale({}, {}))
	for other in ([]Stamp{{}, {true, 9, 2, "a"}, {true, 1, 9, "a"}, {true, 1, 2, "b"}}) {
		testing.expect(t, stale(held, other))
	}
	testing.expect(t, stale({}, held))
}
