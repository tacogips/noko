// Independent public consumer of odin/loopbaseline for the Quint replay. Each
// argument is one step holding only the recorded inputs. One line of actual
// observables is printed per step. Expected values never reach this program.
//
//   op;writer;force;note;confirmed;granted;live;proposed
//   granted is ids joined by + and evidence is id:rev:contract:step.dec/...
package main

import "core:fmt"
import "core:os"
import "core:strings"
import lb "../../../odin/loopbaseline"
import lv "../../../odin/loopviews"

number :: proc(text: string) -> (value: u64) {
	if len(text) == 0 || len(text) > 9 { os.exit(2) }
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' { os.exit(2) }
		value = value * 10 + u64(text[i] - '0')
	}
	return
}

evidence :: proc(text: string, out: ^lb.Evidence) {
	out^ = {}
	parts := strings.split(text, ":", context.temp_allocator)
	if len(parts) != 4 { os.exit(2) }
	out.id, out.revision = number(parts[0]), number(parts[1])
	out.contract.definition[0] = u8(number(parts[2]))
	if parts[3] == "" { return }
	for gate, i in strings.split(parts[3], "/", context.temp_allocator) {
		fields := strings.split(gate, ".", context.temp_allocator)
		if len(fields) != 2 || i >= lb.MAX_GATES { os.exit(2) }
		decision, ok := lv.decision_parse(fields[1])
		if !ok { os.exit(2) }
		out.gates[i] = {decision, u32(number(fields[0])), u32(i + 1)}
		out.n_gates = i + 1
	}
}

main :: proc() {
	row, next: lb.Row
	seen: [3]u64
	for step in os.args[1:] {
		f := strings.split(step, ";", context.temp_allocator)
		if len(f) != 8 { os.exit(2) }
		op, writer := f[0], number(f[1])
		if writer > 2 { os.exit(2) }
		force, confirmed := f[2] == "1", f[4] == "1"
		granted: [lb.MAX_GRANTS]u64
		n := 0
		if f[5] != "" {
			for id in strings.split(f[5], "+", context.temp_allocator) {
				if n >= lb.MAX_GRANTS { os.exit(2) }
				granted[n] = number(id)
				n += 1
			}
		}
		live, proposed: lb.Evidence
		evidence(f[6], &live)
		evidence(f[7], &proposed)
		live_ref := &live if live.id != 0 else nil
		proposed_ref := &proposed if proposed.id != 0 else nil

		reason := lb.Reason.None
		comparison: lb.Comparison
		code := 0
		switch op {
		case "init":
			row, seen = {}, {}
		case "read":
			seen[writer] = row.generation
		case "reopen":
			seen = {}
		case "set", "clear":
			note: lb.Note
			if f[3] != "0" && !lb.note_set(&note, f[3]) { os.exit(2) }
			kind := lb.Op.Set if op == "set" else lb.Op.Clear
			changed, decision := lb.plan_write(kind, force, seen[writer], &row, live_ref, proposed_ref, &note, &next)
			reason = decision
			if reason == .None && changed {
				reason = lb.commit_gate(1, confirmed)
				if reason == .None { row = next }
			}
			code = 0 if reason == .None else 1
		case "regress":
			reason = lb.regress(&row, granted[:n], live_ref, proposed_ref, &comparison)
			code = lb.regress_exit(reason, comparison.regressed)
		case:
			os.exit(2)
		}
		stored := &row.evidence
		text := lb.note_text(&row.note)
		fmt.printf(
			"%v,%d,%d,%d,%d,%s,%v,%d,%v,%d\n",
			row.present, row.generation, stored.id, stored.revision, stored.contract.definition[0],
			text if row.note.present else "0", reason, comparison.compared, comparison.regressed, code,
		)
		free_all(context.temp_allocator)
	}
}
