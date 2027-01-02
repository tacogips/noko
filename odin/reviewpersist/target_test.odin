#+test
package reviewpersist

import "core:mem"
import "core:testing"

@(private = "file")
digest :: proc(n: u8) -> (d: Digest) {
	d[0] = n
	return
}

@(test)
target_histories_are_independent_and_ordered_by_destination :: proc(t: ^testing.T) {
	for first in ([2]Target{.Design, .Implementation}) {
		second: Target = .Implementation if first == .Design else .Design
		p := paired_create()
		testing.expect_value(t, paired_reject(&p, first, digest(1)), Next.Repair)
		testing.expect_value(t, paired_reject(&p, second, digest(1)), Next.Repair)
		testing.expect_value(t, paired_reject(&p, first, digest(1)), Next.Stop_Repeat)
		a, b := paired_history(&p, first), paired_history(&p, second)
		testing.expect(t, a.visits == 2 && a.streak == 2 && a.stopped)
		testing.expect(t, b.visits == 1 && b.streak == 1 && !b.stopped)
		testing.expect(t, paired_valid(p))
	}
}

@(test)
target_cap_wins_and_pass_clears_one_gate :: proc(t: ^testing.T) {
	p := paired_create()
	for set in ([3]u8{1, 2, 3}) {
		testing.expect_value(t, paired_reject(&p, .Design, digest(set)), Next.Repair)
		testing.expect_value(t, paired_reject(&p, .Implementation, digest(9)), Next.Repair if set == 1 else Next.Stop_Repeat)
		if set == 2 {break}
	}
	testing.expect(t, paired_pass(&p, .Design))
	testing.expect(t, p.design.visits == 2 && p.design.streak == 0 && !p.design.has_previous)
	testing.expect(t, p.implementation.visits == 2 && p.implementation.streak == 2)

	p = paired_create()
	testing.expect_value(t, paired_reject(&p, .Design, digest(1)), Next.Repair)
	testing.expect_value(t, paired_reject(&p, .Implementation, digest(3)), Next.Repair)
	testing.expect_value(t, paired_reject(&p, .Design, digest(2)), Next.Repair)
	testing.expect_value(t, paired_reject(&p, .Design, digest(3)), Next.Repair)
	testing.expect_value(t, paired_reject(&p, .Design, digest(3)), Next.Stop_Cap)
	testing.expect(t, p.implementation.visits == 1 && p.implementation.streak == 1)

	testing.expect_value(t, paired_reject(&p, .Invalid, digest(1)), Next.Rejected_State)
	testing.expect(t, !paired_pass(&p, .Invalid))
}

@(test)
target_stored_set_accepts_only_its_tag_and_canonical_bytes :: proc(t: ^testing.T) {
	findings := []Finding{
		{rule = "r2", location = "b/two.odin", severity = .Low, defect = "d2"},
		{rule = "r1", location = "a/one.odin", severity = .High, defect = "d1"},
		{rule = "r1", location = "a/one.odin", severity = .High, defect = "d1"},
	}
	set, legacy, err := canonical_set(findings)
	defer delete(set)
	testing.expect_value(t, err, Finding_Error.None)
	blob := tagged_set(.Design, set, context.allocator)
	defer delete(blob)
	body, sum, ok := tagged_set_valid(blob, .Design)
	testing.expect(t, ok && string(body) == string(set))
	testing.expect(t, sum == target_set_digest(.Design, set))
	testing.expect(t, sum != legacy && sum != target_set_digest(.Implementation, set))
	_, _, crossed := tagged_set_valid(blob, .Implementation)
	testing.expect(t, !crossed)
	_, _, short := tagged_set_valid(blob[:len(blob) - 1], .Design)
	testing.expect(t, !short)
	testing.expect(t, tagged_set(.Invalid, set, context.allocator) == nil)
	// An allocation failure yields no partial set.
	testing.expect(t, tagged_set(.Design, set, mem.nil_allocator()) == nil)
	testing.expect(t, target_proof_digest(.Design, digest(4)) != target_proof_digest(.Implementation, digest(4)))
	name, known := target_parse("implementation")
	testing.expect(t, known && name == .Implementation && target_name(name) == "implementation")
	_, unknown := target_parse("Design")
	testing.expect(t, !unknown)
}
