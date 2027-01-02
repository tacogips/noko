package runhost

import fr "../flowrun"
import sg "../stepgrant"

// The option `--workflows DIR` of `workflow run`
// (docs/migration/noko-workflow-calls.md section 5). Pure.

// Removes the pair `--workflows DIR`. ok is false for a malformed or repeated
// pair. Without the pair out is rest itself.
strip_workflows :: proc(rest: []string, buf: ^[32]string) -> (out: []string, dir: string, found: bool, ok: bool) {
	at := -1
	for token, i in rest {
		if token == "--workflows" {
			if at >= 0 {return nil, "", false, false}
			at = i
		}
	}
	if at < 0 {return rest, "", false, true}
	if at + 1 >= len(rest) || len(rest) > len(buf) {return nil, "", false, false}
	dir = rest[at + 1]
	if !root_spelling_ok(dir) {return nil, "", false, false}
	n := 0
	for token, i in rest {
		if i == at || i == at + 1 {continue}
		buf[n] = token
		n += 1
	}
	return buf[:n], dir, true, true
}

// The typed form of the same rule: only an ordinary run takes a directory.
@(private)
workflows_request_ok :: proc(req: Request) -> bool {
	if !req.workflows {return len(req.workflow_dir) == 0}
	return req.op == .Run && step_modes_ok(req) && root_spelling_ok(req.workflow_dir)
}

// The time a child may run: up to its parent's end, so that the child's
// deadline is never earlier than the parent's. False once the parent is over.
@(private)
child_deadline_ms :: proc(parent_end, now: u64) -> (u64, bool) {
	if parent_end <= now {return 0, false}
	return min(parent_end - now, u64(fr.MAX_DEADLINE_MS)), true
}

// A child holds exactly the authorities of given, with the root's values. The
// repository comes with the push permission only when given holds it.
// lifetime: the strings copied into req stay borrowed from from.
@(private)
child_grants :: proc(req: ^Request, from: ^Request, given: sg.Needs) {
	if .Agent in given {req.has_grant, req.grant = true, from.grant}
	if .Command in given {req.commands, req.command_dir = true, from.command_dir}
	if .Records in given {req.state, req.state_grant, req.links = true, from.state_grant, from.links}
	if .Plugin in given {req.plugins, req.plugin_dir = true, from.plugin_dir}
	if .Container in given {req.containers = true}
	if .Git in given {req.git = {on = true, push = .Git_Push in given, repo = from.git.repo}}
}
