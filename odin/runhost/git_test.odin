#+test
package runhost

import "core:testing"
import fr "../flowrun"

@(private = "file")
hex_of :: proc(d: [32]u8, buf: ^[64]u8) -> string {
	HEX := "0123456789abcdef"
	for b, i in d {
		buf[2 * i], buf[2 * i + 1] = HEX[b >> 4], HEX[b & 15]
	}
	return string(buf[:])
}

@(test)
git_options_parse :: proc(t: ^testing.T) {
	buf: [32]string
	out, g, ok := strip_git({"--git-repo", "/w", "--allow-git-commit", "f"}, &buf)
	testing.expect(t, ok && g.on && !g.push && g.repo == "/w" && len(out) == 1 && out[0] == "f")
	out, g, ok = strip_git({"--allow-git-push", "a", "--git-repo", "/w", "b", "--allow-git-commit"}, &buf)
	testing.expect(t, ok && g.on && g.push && len(out) == 2 && out[0] == "a" && out[1] == "b")
	out, g, ok = strip_git({"--commands", "/c"}, &buf)
	testing.expect(t, ok && !g.on && len(out) == 2)
	for bad in ([?][]string{
		{"--git-repo"},
		{"--git-repo", "/w"},
		{"--allow-git-commit"},
		{"--allow-git-push"},
		{"--git-repo", "/w", "--allow-git-push"},
		{"--allow-git-commit", "--allow-git-push"},
		{"--git-repo", "w", "--allow-git-commit"},
		{"--git-repo", "/w/", "--allow-git-commit"},
		{"--git-repo", "/w", "--git-repo", "/w", "--allow-git-commit"},
		{"--git-repo", "/w", "--allow-git-commit", "--allow-git-commit"},
		{"--git-repo", "/w", "--allow-git-commit", "--allow-git-push", "--allow-git-push"},
	}) {
		_, _, good := strip_git(bad, &buf)
		testing.expectf(t, !good, "accepted: %v", bad)
	}

	req, kind := parse_request("run", {"--store", "/s", "--run-id", "7", "--git-repo", "/w", "--allow-git-commit",
		"--allow-git-push", "plan.json"})
	testing.expect(t, kind == .Ok && req.git.on && req.git.push && req.git.repo == "/w" && req.file == "plan.json")
	testing.expect(t, validate_request(req))
	req, kind = parse_request("resume", {"--store", "/s", "--run-id", "7", "--git-repo", "/w", "--allow-git-commit"})
	testing.expect(t, kind == .Ok && req.git.on && !req.git.push)
}

// The expected digests were computed beforehand with Python's hashlib over
// "noko-git-grant-1", the 32 base bytes 0..31, the repository's length as u32
// little endian, the repository and the push byte.
@(test)
git_fingerprint_covers_every_field :: proc(t: ^testing.T) {
	base: [32]u8
	for i in 0 ..< 32 {base[i] = u8(i)}
	hex: [64]u8
	testing.expect_value(t, hex_of(git_fingerprint(base, "/work/app", false), &hex),
		"bfcf078ece580ee403a7a1d77ff34ec61fb215c71a5377b890e8ffb0b7831d97")
	testing.expect_value(t, hex_of(git_fingerprint(base, "/work/app", true), &hex),
		"2ef75877b28dc3775b44b673e9cbbe127bd64c2e9d34596186829c2ef4e9a445")
	testing.expect_value(t, hex_of(git_fingerprint(base, "/work/apq", true), &hex),
		"5a91f30d6f34329c607f0e691f1aca248c2c5dca8a09256286baf6e9060551ad")
	other := base
	other[31] ~= 1
	testing.expect_value(t, hex_of(git_fingerprint(other, "/work/app", true), &hex),
		"94366ed8219d2d7d791fce98a18430b676fb952eb1a037e2d7ecbfa98d999c73")
}

@(test)
old_fingerprints_are_unchanged :: proc(t: ^testing.T) {
	grant := fr.Grant{model = "m"}
	req := Request{has_grant = true, grant = grant}
	testing.expect(t, request_fingerprint(&req) == grant_fingerprint(true, grant))
	req.commands, req.command_dir = true, "/c"
	testing.expect(t, request_fingerprint(&req) == command_fingerprint("/c", true, grant))
	req.git = {on = true, repo = "/w"}
	testing.expect(t, request_fingerprint(&req) == git_fingerprint(command_fingerprint("/c", true, grant), "/w", false))
	plain, kind := parse_request("resume", {"--store", "/s", "--run-id", "7"})
	testing.expect(t, kind == .Ok && !plain.git.on && plain.git.repo == "")
}

@(test)
git_grant_codes :: proc(t: ^testing.T) {
	plan := new(fr.Plan)
	defer free(plan)
	Row :: struct {gits, pushes: int, g: Git_Request, want: string}
	rows := [?]Row{
		{0, 0, {}, ""},
		{1, 0, {}, "denied"},
		{2, 1, {}, "denied"},
		{2, 1, {on = true}, "push_denied"},
		{1, 0, {on = true}, ""},
		{2, 1, {on = true, push = true}, ""},
		{0, 0, {on = true}, "denied"},
		{1, 0, {on = true, push = true}, "denied"},
	}
	for row, i in rows {
		plan.gits, plan.pushes = row.gits, row.pushes
		testing.expectf(t, git_grant_code(plan, row.g) == row.want, "row %d", i)
	}

	// A resume needs exactly the permissions of the plan and the sealed bytes.
	plan.gits, plan.pushes = 2, 1
	req := Request{git = {on = true, push = true, repo = "/w"}}
	sealed := request_fingerprint(&req)
	testing.expect(t, step_grants_match(&req, plan, sealed))
	req.git.push = false
	testing.expect(t, !step_grants_match(&req, plan, sealed))
	req.git = {on = true, push = true, repo = "/x"}
	testing.expect(t, !step_grants_match(&req, plan, sealed))
	req.git = {}
	testing.expect(t, !step_grants_match(&req, plan, sealed))
}

@(test)
git_refuses_other_run_modes :: proc(t: ^testing.T) {
	git := []string{"--git-repo", "/w", "--allow-git-commit"}
	head := []string{"--store", "/s", "--run-id", "7"}
	try :: proc(head, git, extra: []string) -> Parse_Kind {
		args: [32]string
		n := copy(args[:], head)
		n += copy(args[n:], git)
		n += copy(args[n:], extra)
		_, kind := parse_request("run", args[:n])
		return kind
	}
	testing.expect_value(t, try(head, git, {"plan.json"}), Parse_Kind.Ok)
	testing.expect_value(t, try(head, git, {"--commands", "/c", "--authorize-launch", "plan.json"}), Parse_Kind.Ok)
	testing.expect_value(t, try(head, git, {"--allow-model", "m", "plan.json"}), Parse_Kind.Usage)
	testing.expect_value(t, try(head, git, {"--durable-window", "plan.json"}), Parse_Kind.Usage)

	// Neither directory may contain the other, whatever the case.
	for pair in ([?][2]string{{"/s", "/s"}, {"/s/repo", "/s"}, {"/w", "/w/store"}, {"/W", "/w/store"}, {"/", "/s"}}) {
		testing.expectf(t, !git_paths_apart(pair[0], pair[1]), "%v", pair)
	}
	testing.expect(t, git_paths_apart("/work/app", "/work/application"))

	req := Request{op = .Run, verb = "run", root = "/s", run_id = 7, file = "f", max_steps = 1, deadline_ms = 1,
		git = {on = true, repo = "/w"}}
	testing.expect(t, validate_request(req))
	req.git.repo = "/s/inner"
	testing.expect(t, !validate_request(req))
	req.git.repo, req.pause_uncertain = "/w", true
	testing.expect(t, !validate_request(req))
	req.pause_uncertain = false
	req.git = {push = true}
	testing.expect(t, !validate_request(req))
}
