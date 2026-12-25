#+test
package runhost

import "../adapter"
import fr "../flowrun"
import rp "../runprogress"
import "core:testing"

@(test)
prompt_admission_handover_is_fixed_and_never_trims :: proc(t: ^testing.T) {
	dst: [fr.MAX_TEXT_BYTES]u8
	got, ok := assemble_repair(dst[:], .Local_Overflow, "shorter")
	testing.expect(t, ok)
	testing.expect_value(t, got, "[local handover: local overflow]\nshorter")
	got, ok = assemble_repair(dst[:], .Provider_Refusal, "shorter")
	testing.expect(t, ok)
	testing.expect_value(t, got, "[local handover: provider refusal]\nshorter")

	_, none := assemble_repair(dst[:], .None, "shorter")
	testing.expect(t, !none)
	for bad in ([]string{"", " \n\t", "a\x00b", "a\xffb"}) {
		_, accepted := assemble_repair(dst[:], .Local_Overflow, bad)
		testing.expect(t, !accepted)
	}

	long: [fr.MAX_TEXT_BYTES]u8
	for &b in long {
		b = 'a'
	}
	room := fr.MAX_TEXT_BYTES - len(HANDOVER_LOCAL_OVERFLOW)
	got, ok = assemble_repair(dst[:], .Local_Overflow, string(long[:room]))
	testing.expect(t, ok && len(got) == fr.MAX_TEXT_BYTES)
	_, ok = assemble_repair(dst[:], .Local_Overflow, string(long[:room + 1]))
	testing.expect(t, !ok)
}

@(test)
prompt_admission_grant_commitment_covers_route_and_effort :: proc(t: ^testing.T) {
	base := fr.Grant{executable = "/synthetic/agent", working_dir = "/synthetic/work", home = "/synthetic/home", model = "m"}
	first, ok := admission_grant_commitment(base)
	testing.expect(t, ok)

	effort := base
	effort.effort_medium = true
	second, ok2 := admission_grant_commitment(effort)
	testing.expect(t, ok2 && second != first)
	// The legacy fingerprint cannot see this substitution.
	testing.expect(t, grant_fingerprint(true, effort) == grant_fingerprint(true, base))

	child := base
	child.child_per_dispatch = true
	third, ok3 := admission_grant_commitment(child)
	testing.expect(t, ok3 && third != first)

	for field in 0 ..< 4 {
		changed := base
		switch field {
		case 0:
			changed.executable = "/synthetic/other"
		case 1:
			changed.working_dir = "/synthetic/other"
		case 2:
			changed.home = "/synthetic/other"
		case 3:
			changed.model = "other"
		}
		digest, accepted := admission_grant_commitment(changed)
		testing.expectf(t, accepted && digest != first, "field %d is not committed", field)
	}
	node := base
	node.standalone.node_id = "n"
	_, ok7 := admission_grant_commitment(node)
	testing.expect(t, !ok7)

	shifted := base
	shifted.executable, shifted.working_dir = "/synthetic/agent/", "synthetic/work"
	fourth, ok4 := admission_grant_commitment(shifted)
	testing.expect(t, ok4 && fourth != first)

	route := base
	route.route = .Codex
	_, ok5 := admission_grant_commitment(route)
	testing.expect(t, !ok5)
	stray := base
	stray.standalone.model = "m"
	_, ok6 := admission_grant_commitment(stray)
	testing.expect(t, !ok6)
}

// Sizes are written by hand. The empty record is 80 bytes and the encoded
// overflow handover line is 34 bytes. The rejected body is 100 plain bytes.
@(test)
prompt_admission_measures_the_assembled_repair_at_the_limit :: proc(t: ^testing.T) {
	decide :: proc(t: ^testing.T, old, body: string, limit: u64) -> rp.Repair_Deny {
		dst: [fr.MAX_TEXT_BYTES]u8
		assembled, ok := assemble_repair(dst[:], .Local_Overflow, body)
		testing.expect(t, ok)
		frame, sized := adapter.claude_frame_bytes(assembled)
		testing.expect(t, sized)
		grant := sha256(transmute([]u8)string("grant"))
		return rp.admit_repair(
			{
				rejection = .Local_Overflow, effects = .None_Outstanding, body = sha256(transmute([]u8)old),
				assembly = sha256(transmute([]u8)old), input_rev = 1, frame_bytes = 180,
			},
			{
				body = sha256(transmute([]u8)body), assembly = sha256(transmute([]u8)assembled),
				input_rev = 2, frame_bytes = frame,
			},
			{bound_grant = grant, supplied_grant = grant, consent = true, owner_ok = true},
			{
				final_limit = limit, scheduler_used = 1, step_limit = 4, step_ceiling = 4,
				max_replacements = 1, attempt = 1, max_attempts = 2, revision_room = true,
			},
		).deny
	}
	text: [100]u8
	for &b in text {
		b = 'a'
	}
	old := string(text[:])
	// 40 plain bytes assemble to 154.
	testing.expect_value(t, decide(t, old, old[:40], 155), rp.Repair_Deny.None)
	testing.expect_value(t, decide(t, old, old[:40], 154), rp.Repair_Deny.None)
	testing.expect_value(t, decide(t, old, old[:40], 153), rp.Repair_Deny.Too_Large)
	// The body alone fits 150 and the handover line pushes it over.
	bare, sized := adapter.claude_frame_bytes(old[:40])
	testing.expect(t, sized && bare <= 150)
	testing.expect_value(t, decide(t, old, old[:40], 150), rp.Repair_Deny.Too_Large)
	// Equal assembled length is not smaller.
	testing.expect_value(t, decide(t, old, old[:65], 179), rp.Repair_Deny.None)
	testing.expect_value(t, decide(t, old, old[:66], 179), rp.Repair_Deny.Not_Smaller)
	// Fewer raw bytes that expand under escaping are not smaller.
	control: [30]u8
	for &b in control {
		b = 1
	}
	testing.expect_value(t, decide(t, old, string(control[:]), 179), rp.Repair_Deny.Not_Smaller)
}
