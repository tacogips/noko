// Independent public consumer of the finding selection for the Quint replay.
// Each argument is one step holding only the recorded inputs. One line of
// actual observables is printed per step. Expected values never reach this
// program.
//
//   op;gates;sets;gate;severity;confirmed
//   gates are step.execution.decision and sets are step.execution.s+s, both
//   joined by /
package main

import "core:fmt"
import "core:os"
import "core:strings"
import lb "../../../odin/loopbaseline"
import lv "../../../odin/loopviews"
import rp "../../../odin/reviewpersist"

MAX_SETS :: 4
MAX_ROWS :: 4

number :: proc(text: string) -> (value: u32) {
	if len(text) == 0 || len(text) > 4 { os.exit(2) }
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' { os.exit(2) }
		value = value * 10 + u32(text[i] - '0')
	}
	return
}

fields :: proc(text: string) -> []string {
	parts := strings.split(text, ".", context.temp_allocator)
	if len(parts) != 3 { os.exit(2) }
	return parts
}

main :: proc() {
	for step in os.args[1:] {
		f := strings.split(step, ";", context.temp_allocator)
		if len(f) != 6 { os.exit(2) }
		if f[0] == "init" {
			fmt.println("None,0,")
			continue
		}
		if f[0] != "select" { os.exit(2) }

		evidence: lb.Evidence
		evidence.id, evidence.revision = 1, 1
		if f[1] != "" {
			for text in strings.split(f[1], "/", context.temp_allocator) {
				parts := fields(text)
				decision, ok := lv.decision_parse(parts[2])
				if !ok || evidence.n_gates >= lb.MAX_GATES { os.exit(2) }
				evidence.gates[evidence.n_gates] = {decision, number(parts[0]), number(parts[1])}
				evidence.n_gates += 1
			}
		}

		storage: [MAX_SETS][MAX_ROWS]rp.Finding
		sets: [MAX_SETS]lb.Finding_Group
		n_sets := 0
		if f[2] != "" {
			for text in strings.split(f[2], "/", context.temp_allocator) {
				parts := fields(text)
				if n_sets >= MAX_SETS { os.exit(2) }
				n_rows := 0
				if parts[2] != "" {
					for severity in strings.split(parts[2], "+", context.temp_allocator) {
						if n_rows >= MAX_ROWS { os.exit(2) }
						storage[n_sets][n_rows].severity = rp.Severity(number(severity))
						n_rows += 1
					}
				}
				sets[n_sets] = {number(parts[0]), number(parts[1]), storage[n_sets][:n_rows]}
				n_sets += 1
			}
		}

		filter: lb.Finding_Filter
		switch f[3] {
		case "any":
		case "review": filter.gate = .Review
		case "accept": filter.gate = .Accept
		case: os.exit(2)
		}
		filter.severity = rp.Severity(number(f[4]))

		refs: [MAX_SETS * MAX_ROWS]lb.Finding_Ref
		n, selection := lb.select_findings(&evidence, sets[:n_sets], filter, refs[:])
		reason := lb.publish_findings(selection, f[5] == "1")
		if reason != .None { n = 0 }
		fmt.printf("%v,%d,", reason, n)
		for ref, i in refs[:n] {
			fmt.printf("%s%d.%d", "+" if i > 0 else "", ref.group, ref.row)
		}
		fmt.println()
		free_all(context.temp_allocator)
	}
}
