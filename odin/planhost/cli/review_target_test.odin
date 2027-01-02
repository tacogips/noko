#+build darwin
#+test
package cli

import "core:strings"
import "core:testing"
import rp "../../reviewpersist"

@(private = "file")
parse :: proc(text: string, gate: rp.Target, rejected: bool) -> (n: int, destination: rp.Target, ok: bool) {
	findings: [rp.MAX_FINDINGS]rp.Finding
	return review_target_reply(transmute([]u8)text, gate, rejected, findings[:])
}

@(test)
target_reply_accepts_one_agreed_destination :: proc(t: ^testing.T) {
	n, to, ok := parse("noko-target-2 design\nprose says implementation\nfinding implementation r1 src/a.txt high d1\nfinding implementation r2 src/b.txt low d2\n", .Design, true)
	testing.expect(t, ok && n == 2 && to == .Implementation)
	n, to, ok = parse("noko-target-2 implementation", .Implementation, false)
	testing.expect(t, ok && n == 0 && to == .Invalid)
}

@(test)
target_reply_rejects_whole_malformed_batches :: proc(t: ^testing.T) {
	good := "noko-target-2 design\nfinding design r1 src/a.txt high d1\n"
	bad := []string{
		"",
		"checked",
		"finding design r1 src/a.txt high d1",
		"noko-target-2 implementation\nfinding design r1 src/a.txt high d1",
		"noko-target-2 design \nfinding design r1 src/a.txt high d1",
		"noko-target-2 design\r\nfinding design r1 src/a.txt high d1",
		"noko-target-2 design\nnoko-target-2 design\nfinding design r1 src/a.txt high d1",
		"noko-target-2 design\nnoko-findings-1 00\nfinding design r1 src/a.txt high d1",
		"noko-target-2 design",
		"noko-target-2 design\nfinding r1 src/a.txt high d1",
		"noko-target-2 design\nfinding release r1 src/a.txt high d1",
		"noko-target-2 design\nfinding design r1 src/a.txt urgent d1",
		"noko-target-2 design\nfinding design r1 src/a.txt high d1\nfinding implementation r2 src/b.txt low d2",
		"noko-target-2 design\nfinding design r1 src/a.txt high d1\nfinding design r2",
	}
	for text in bad {
		_, _, ok := parse(text, .Design, true)
		testing.expectf(t, !ok, "accepted %q", text)
	}
	// No other verdict carries findings and no invalid gate is answered.
	_, _, passing := parse(good, .Design, false)
	testing.expect(t, !passing)
	_, _, unbound := parse(good, .Invalid, true)
	testing.expect(t, !unbound)

	line := "finding design r1 src/a.txt high d1\n"
	lines := strings.repeat(line, rp.MAX_FINDINGS)
	defer delete(lines)
	full := strings.concatenate({"noko-target-2 design\n", lines})
	defer delete(full)
	n, _, ok := parse(full, .Design, true)
	testing.expect(t, ok && n == rp.MAX_FINDINGS)
	over := strings.concatenate({full, line})
	defer delete(over)
	_, _, overflow := parse(over, .Design, true)
	testing.expect(t, !overflow)
}
