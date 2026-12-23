package loopfixture

// Synthetic durable review runs for the loop view tests. The runs are produced
// by the real runhost.review_execute over real runstore files. Only the agent
// driver and the evidence hooks are scripted in process. No provider, process
// or network is used.

import "core:mem"
import "core:os"
import fr "../../../odin/flowrun"
import rp "../../../odin/reviewpersist"
import runhost "../../../odin/runhost"

Scenario :: enum u8 {
	Repaired,       // rejected, repaired, passed, accepted
	Clean,          // passed, accepted
	Other_Contract, // Clean under another verifier contract
	Other_Source,   // Clean from another definition
	Repeat,         // two equal rejections stop the run
	Drift,          // the tree changes after a pass and before Accept
	Initial,        // the process exits after the confirmed first head
	Passed_Only,    // the process exits after the pass and before Accept
	Dispatched,     // the process exits with one dispatched role
	Visits,         // two different rejections, then passed and accepted
	Targeted,       // typed gates, one rejection to each destination, accepted
	Unprintable,    // Repaired with defect bytes that are not UTF-8
}

PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"SYNTHETIC-LOOP-PROMPT"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private)
World :: struct {
	scenario:  Scenario,
	tree:      [32]u8,
	rejects:   int,
	completed: int,
	visit:     int, // rejections that asked for findings
	done:      runhost.Review_Completion,
}

@(private)
tree_hook :: proc(ctx: rawptr) -> ([32]u8, bool) {
	return (^World)(ctx).tree, true
}

@(private)
proof_hook :: proc(ctx: rawptr, tree: [32]u8) -> ([32]u8, bool) {
	digest := tree
	digest[31] = 0xA5
	return digest, true
}

@(private)
findings_hook :: proc(ctx: rawptr, reply: []u8, dst: []rp.Finding) -> (int, bool) {
	w := (^World)(ctx)
	w.visit += 1
	#partial switch w.scenario {
	case .Visits:
		// Rules are one byte, so canonical order is rule order. The writer
		// removes the repeated tuple of the first visit.
		low := rp.Finding{rule = "a", location = "src/a.odin", severity = .Low, defect = "low-é"}
		shared := rp.Finding{rule = "d", location = "src/d.odin", severity = .High, defect = "shared"}
		if w.visit == 1 {
			dst[0] = {rule = "c", location = "src/c.odin", severity = .Critical, defect = `q"uote\slash`}
			dst[1] = low
			dst[2] = {rule = "b", location = "src/b.odin", severity = .Medium, defect = "mid"}
			dst[3] = shared
			dst[4] = low
			return 5, true
		}
		dst[0] = shared
		dst[1] = {rule = "e", location = "src/e.odin", severity = .Low, defect = "later-visit"}
		return 2, true
	case .Unprintable:
		dst[0] = {rule = "a", location = "src/a.odin", severity = .High, defect = "\xff"}
		return 1, true
	}
	dst[0] = rp.Finding{rule = "SYNTHETIC-RULE", location = "src/SYNTHETIC-PATH.odin", severity = .High, defect = "SYNTHETIC-FINDING"}
	return 1, true
}

// Typed runs. The first rejection sends the repair to implementation and the
// second sends it back to design.
@(private)
targeted_hook :: proc(ctx: rawptr, reply: []u8, gate: rp.Target, rejected: bool, dst: []rp.Finding) -> (int, rp.Target, bool) {
	if !rejected { return 0, .Invalid, true }
	w := (^World)(ctx)
	w.visit += 1
	if w.visit == 1 {
		dst[0] = {rule = "a", location = "src/a.odin", severity = .Medium, defect = "to-implementation"}
		return 1, .Implementation, true
	}
	dst[0] = {rule = "b", location = "src/b.odin", severity = .Critical, defect = "to-design"}
	return 1, .Design, true
}

@(private)
now_hook :: proc(ctx: rawptr) -> u64 { return 1000 }
@(private)
cancelled_hook :: proc(ctx: rawptr) -> bool { return false }
@(private)
lease_hook :: proc(ctx: rawptr, grant: fr.Grant, device, inode: u64) -> bool { return true }

@(private)
start_hook :: proc(ctx: rawptr, job: ^runhost.Review_Job) -> bool {
	w := (^World)(ctx)
	w.done = {id = job.id, status = .Ok}
	switch job.id.role {
	case .Verify: w.done.verdict = .Passed
	case .Review:
		w.done.verdict = .Passed
		if w.rejects > 0 {
			w.rejects -= 1
			w.done.verdict = .Rejected
		}
	case .Repair:
		w.done.verdict = .Repaired
		w.tree[0] += 1
	case .Accept: w.done.verdict = .Accepted
	}
	return true
}

@(private)
poll_hook :: proc(ctx: rawptr, job: ^runhost.Review_Job) -> bool { return true }
@(private)
stop_hook :: proc(ctx: rawptr, job: ^runhost.Review_Job) {}
@(private)
join_hook :: proc(ctx: rawptr, job: ^runhost.Review_Job) -> runhost.Review_Completion {
	return (^World)(ctx).done
}
@(private)
idle_hook :: proc(ctx: rawptr, ms: u64) {}

@(private)
snapshot_hook :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	w := (^World)(ctx)
	buf, err := make([]u8, len(PLAN), a)
	if err != nil { return {status = .Out_Of_Memory} }
	copy(buf, PLAN)
	if w.scenario == .Other_Source {
		// Same shape, one changed literal byte.
		for i in 0 ..< len(buf) - 8 {
			if string(buf[i:i + 9]) == "SYNTHETIC" {
				buf[i] = 'X'
				break
			}
		}
	}
	return {status = .Ok, bytes = buf, backing = buf}
}

@(private)
platform_now :: proc(ctx: rawptr) -> (u64, bool) { return 1000, true }
@(private)
platform_boot :: proc(ctx: rawptr) -> ([16]u8, bool) { return {0 = 1}, true }
@(private)
platform_arm :: proc(ctx: rawptr) -> bool { return true }
@(private)
platform_disarm :: proc(ctx: rawptr) {}
@(private)
platform_signalled :: proc(ctx: rawptr) -> bool { return false }

@(private)
barrier_hook :: proc(ctx: rawptr, point: runhost.Barrier_Point) {
	w := (^World)(ctx)
	if point == .After_Receipt_Commit {
		w.completed += 1
		if w.completed == 2 {
			#partial switch w.scenario {
			case .Passed_Only: os.exit(0)
			case .Drift: w.tree[0] += 1
			}
		}
	}
	if (w.scenario == .Initial && point == .After_Create) || (w.scenario == .Dispatched && point == .After_Dispatch) {
		os.exit(0)
	}
}

// Create one run. The scenarios that leave an open run exit the process with
// status 0 from inside this call, so only a producer program may request them.
produce :: proc(root: string, run_id: u64, scenario: Scenario) -> (result: runhost.Review_Result, ok: bool) {
	w := World{scenario = scenario}
	w.tree[0] = 1
	if scenario == .Repaired || scenario == .Unprintable { w.rejects = 1 }
	if scenario == .Visits || scenario == .Targeted { w.rejects = 2 }
	if scenario == .Repeat { w.rejects = 10 }
	request := runhost.Review_Request{
		root = root, run_id = run_id, file = "wf.json", max_steps = 12, deadline_ms = 100000,
		steps = {0 = 1, 1 = 2, 2 = 3, 3 = 4}, contract = {0 = 9},
		grant = {executable = "/bin/claude", working_dir = "/tmp", home = "/tmp", model = "m-1"},
	}
	if scenario == .Other_Contract { request.contract = {0 = 8} }
	hooks := runhost.Review_Hooks{ctx = &w, tree = tree_hook, proof = proof_hook, findings = findings_hook}
	if scenario == .Targeted {
		request.target = .Design
		hooks.targeted = targeted_hook
	}
	driver := runhost.Review_Driver{
		ctx = &w, device = 5, inode = 6, now_ms = now_hook, cancelled = cancelled_hook, lease = lease_hook,
		start = start_hook, poll = poll_hook, stop = stop_hook, join = join_hook, wait = idle_hook,
	}
	platform := runhost.Platform{
		ctx = &w, snapshot = snapshot_hook, arm = platform_arm, disarm = platform_disarm, signalled = platform_signalled,
		wait_ms = idle_hook, now_ms = platform_now, boot_uuid = platform_boot, barrier = barrier_hook,
	}
	report: runhost.Report
	_ = runhost.review_execute(request, hooks, driver, platform, context.allocator, &report, &result)
	ok = report.kind != .Error && result.revision > 0
	return
}
