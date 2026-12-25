package runhost

// The command grant: the route selector `--commands DIR` beside
// `--authorize-launch` (docs/migration/noko-command-steps.md section 6.5). Pure.

import fr "../flowrun"

COMMAND_GRANT_TAG :: "noko-command-grant-1"

// Removes the pair `--commands DIR`. If no --claude remains, exactly one
// --authorize-launch must remain and is removed too. ok is false for a
// malformed or repeated pair. Without the pair out is rest itself.
strip_commands :: proc(rest: []string, buf: ^[32]string) -> (out: []string, dir: string, found: bool, ok: bool) {
	at := -1
	for token, i in rest {
		if token == "--commands" {
			if at >= 0 {return nil, "", false, false}
			at = i
		}
	}
	if at < 0 {return rest, "", false, true}
	if at + 1 >= len(rest) || len(rest) > len(buf) {return nil, "", false, false}
	dir = rest[at + 1]
	if !root_spelling_ok(dir) {return nil, "", false, false}
	claude := false
	authorized := 0
	for token, i in rest {
		if i == at || i == at + 1 {continue}
		if token == "--claude" {claude = true}
		if token == "--authorize-launch" {authorized += 1}
	}
	if !claude && authorized != 1 {return nil, "", false, false}
	n := 0
	for token, i in rest {
		if i == at || i == at + 1 || !claude && token == "--authorize-launch" {continue}
		buf[n] = token
		n += 1
	}
	return buf[:n], dir, true, true
}

// Seals the command directory together with the agent grant, if any.
command_fingerprint :: proc(dir: string, has_grant: bool, grant: fr.Grant) -> [32]u8 {
	buf: [len(COMMAND_GRANT_TAG) + 4 + 1023 + 32]u8
	n := copy(buf[:], COMMAND_GRANT_TAG)
	put_le(buf[n:n + 4], u64(len(dir)))
	n += 4
	n += copy(buf[n:], dir)
	agent := grant_fingerprint(has_grant, grant)
	n += copy(buf[n:], agent[:])
	return sha256(buf[:n])
}

// The one access rule of commands: nothing can enforce less than full access,
// so any other level is refused before anything exists.
command_access_check :: proc(plan: ^fr.Plan) -> fr.Access_Refusal {
	if plan == nil {return {}}
	for i in 0 ..< plan.n_nodes {
		n := &plan.nodes[i]
		if n.kind == .Command && n.access.level != .Danger_Full_Access {
			return {true, fr.plan_text(plan, n.id), "command", n.access.level}
		}
	}
	return {}
}
