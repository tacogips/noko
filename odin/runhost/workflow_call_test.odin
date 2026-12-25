#+test
#+build darwin
package runhost

import fr "../flowrun"
import sg "../stepgrant"
import "core:testing"

@(test)
the_workflows_pair_is_removed_once_and_whole :: proc(t: ^testing.T) {
	buf: [32]string
	plain := []string{"--store", "/s", "plan.json"}
	out, dir, found, ok := strip_workflows(plain, &buf)
	testing.expect(t, ok && !found && dir == "" && len(out) == 3 && raw_data(out) == raw_data(plain))

	out, dir, found, ok = strip_workflows({"--store", "/s", "--workflows", "/defs", "plan.json"}, &buf)
	testing.expect(t, ok && found && dir == "/defs" && len(out) == 3 && out[0] == "--store" && out[1] == "/s" && out[2] == "plan.json")

	bad := [?][]string{
		{"--workflows"},
		{"plan.json", "--workflows"},
		{"--workflows", "defs"},
		{"--workflows", ""},
		{"--workflows", "/a/../b"},
		{"--workflows", "/defs/"},
		{"--workflows", "/a", "--workflows", "/a"},
	}
	for rest in bad {
		_, _, _, accepted := strip_workflows(rest, &buf)
		testing.expectf(t, !accepted, "accepted %v", rest)
	}
}

@(test)
other_run_modes_refuse_calls :: proc(t: ^testing.T) {
	SOURCE :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"x"},{"id":"w","kind":"workflow","workflow":{"id":"c"}}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"w"}}]}`
	// Only the profiles that carry the kind admit it.
	_, refused := admit_source(transmute([]u8)string(SOURCE), false, context.allocator)
	testing.expect(t, refused != "")
	ad, code := admit_source(transmute([]u8)string(SOURCE), false, context.allocator, workflow = true)
	if !testing.expect_value(t, code, "") {return}
	defer admitted_release(&ad)
	plan := admitted_plan(&ad)
	// Versioned, so execute refuses every other run mode before anything durable.
	testing.expect(t, fr.plan_versioned(plan) && plan.calls == 1)
	testing.expect(t, versioned_request_ok({}, false))
	testing.expect(t, !versioned_request_ok({}, true))
	testing.expect(t, !versioned_request_ok({pause_uncertain = true}, false))
	testing.expect(t, !versioned_request_ok({progress = {enabled = true}}, false))
	testing.expect(t, !versioned_request_ok({durable_window = true}, false))
	testing.expect(t, !versioned_request_ok({has_snapshot = true}, false))

	// The typed form of --workflows takes an ordinary run and nothing else.
	base := Request{op = .Run, workflows = true, workflow_dir = "/defs"}
	testing.expect(t, workflows_request_ok(base))
	testing.expect(t, workflows_request_ok({}))
	testing.expect(t, !workflows_request_ok({workflow_dir = "/defs"}))
	rows: [8]Request
	for &row in rows {row = base}
	rows[0].op = .Resume
	rows[1].pause_uncertain = true
	rows[2].profile_mode = true
	rows[3].progress.enabled = true
	rows[4].has_snapshot = true
	rows[5].durable_window = true
	rows[6].allow_model = "m"
	rows[7].workflow_dir = "defs"
	for row, i in rows {
		testing.expectf(t, !workflows_request_ok(row), "row %d", i)
	}
}

@(test)
a_child_gets_only_the_grants_it_needs :: proc(t: ^testing.T) {
	root := Request{has_grant = true, grant = {model = "m"}, commands = true, command_dir = "/work",
		state = true, state_grant = {dir = "/st"}, plugins = true, plugin_dir = "/p", containers = true,
		git = {on = true, push = true, repo = "/r"}}
	for mask in 0 ..< 128 {
		given: sg.Needs
		for a, i in ([7]sg.Authority{.Agent, .Command, .Records, .Plugin, .Container, .Git, .Git_Push}) {
			if mask & (1 << uint(i)) != 0 {given += {a}}
		}
		if .Git_Push in given && .Git not_in given {continue}
		child: Request
		child_grants(&child, &root, given)
		testing.expect_value(t, child.has_grant, .Agent in given)
		testing.expect_value(t, child.grant.model, "m" if .Agent in given else "")
		testing.expect_value(t, child.commands, .Command in given)
		testing.expect_value(t, child.command_dir, "/work" if .Command in given else "")
		testing.expect_value(t, child.state_grant.dir, "/st" if .Records in given else "")
		testing.expect_value(t, child.plugin_dir, "/p" if .Plugin in given else "")
		testing.expect_value(t, child.containers, .Container in given)
		testing.expect_value(t, child.git.repo, "/r" if .Git in given else "")
		testing.expect_value(t, child.git.push, .Git_Push in given)
		testing.expect_value(t, request_given(&child, false), given)
	}
}

@(test)
the_child_deadline_is_not_before_the_parents :: proc(t: ^testing.T) {
	// The parent started at 1000 with 5000 ms; the child is created at 1700.
	left, live := child_deadline_ms(1000 + 5000, 1700)
	testing.expect(t, live && left >= 4300)
	testing.expect_value(t, left, u64(4300))
	_, at_end := child_deadline_ms(6000, 6000)
	_, after := child_deadline_ms(6000, 6001)
	testing.expect(t, !at_end && !after)
	longest, ok := child_deadline_ms(max(u64), 1)
	testing.expect(t, ok && longest == u64(fr.MAX_DEADLINE_MS))
}
