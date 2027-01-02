package main

// An independent consumer of the public rerun API. It imports only runhost and
// rerunevidence and uses what an outside operator tool may use: the pure argv
// boundary, the help text, the request values and the pure decisions. Nothing
// is opened. Exits 0 and prints one line on success. Any failure prints the
// reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import "core:strings"
import re "../../../odin/rerunevidence"
import runhost "../../../odin/runhost"

failed := false

expect :: proc(cond: bool, what: string, args: ..any) {
	if !cond {
		failed = true
		fmt.eprintf("rerun consumer: ")
		fmt.eprintfln(what, ..args)
	}
}

main :: proc() {
	head := []string{"--store", "/store", "--run-id", "8", "--from-run", "7", "--from-step", "review"}
	args, kind := runhost.parse_rerun(head)
	expect(kind == .Ok && args.root == "/store" && args.child == 8 && args.parent == 7 && args.step_id == "review" && !args.has_grant, "plain parse")

	_, help := runhost.parse_rerun({"--help"})
	expect(help == .Help, "sole help")
	expect(strings.has_prefix(runhost.HELP_RERUN, "usage: noko workflow rerun --store ROOT --run-id NEW --from-run SOURCE --from-step STEP [GRANT]\n"), "help syntax")
	expect(strings.has_prefix(runhost.HELP_LINEAGE, "usage: noko session lineage ID --store ROOT [--output json]\n"), "lineage help syntax")

	// No file, budget, model, profile or evidence operand is accepted.
	for extra in ([]string{"--max-steps", "--deadline-ms", "--allow-model", "--profile", "--default-profile", "--file", "--input", "plan.json"}) {
		tail: [9]string
		copy(tail[:], head)
		tail[8] = extra
		_, k := runhost.parse_rerun(tail[:])
		expect(k == .Usage, "extra operand %q was accepted", extra)
	}
	_, same := runhost.parse_rerun({"--store", "/store", "--run-id", "7", "--from-run", "7", "--from-step", "a"})
	expect(same == .Usage, "equal ids")

	id, root, ok := runhost.parse_lineage({"lineage", "8", "--store", "/store", "--output", "json"})
	expect(ok && id == 8 && root == "/store", "lineage parse")
	_, _, bad := runhost.parse_lineage({"lineage", "8", "--store", "store"})
	expect(!bad, "relative store")

	// The same pure decisions every reader and the host call.
	records := []re.Record{{kind = .Reserve, serial = 1}, {kind = .Dispatch, serial = 1}, {kind = .Dispatch, serial = 1}, {kind = .Accept, serial = 1}, {kind = .Import}, {kind = .Import}}
	counts, counted := re.tally(records)
	expect(counted && counts.reservations == 1 && counts.executed == 1 && counts.accepted == 1 && counts.imports == 2, "tally %v", counts)
	origins := []re.Origin{{slot = 0}, {slot = 1}}
	out: [2]re.Delivery
	n, dok := re.deliveries(9, 7, origins, out[:])
	expect(dok && n == 2 && out[1].child == 9 && out[1].source == 7 && out[1].slot == 1, "deliveries")
	expect(!re.depth_ok(re.MAX_DEPTH + 1).ok && re.depth_ok(re.MAX_DEPTH).ok, "depth bound")

	if failed {
		os.exit(1)
	}
	fmt.println("rerun consumer ok")
}
