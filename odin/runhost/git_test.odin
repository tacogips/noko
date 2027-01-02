#+test
package runhost

import "core:testing"
import fr "../flowrun"
import sg "../stepgrant"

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

// The expected digests were computed beforehand with Python's hashlib by an
// independent encoder of docs/migration/noko-step-union.md section 4.1.
@(test)
git_fingerprint_covers_every_field :: proc(t: ^testing.T) {
	hex: [64]u8
	git :: proc(repo: string, push: bool) -> [32]u8 {
		return seal_of_request({git = {on = true, push = push, repo = repo}})
	}
	testing.expect_value(t, hex_of(git("/work/app", false), &hex),
		"3cb1e88bfcd52ae264c42e011df11ce95328329fdd570ff21b6024b18848544f")
	testing.expect_value(t, hex_of(git("/work/app", true), &hex),
		"30f19f4d7102b12406a855685f75d9cecbe966fa665f249affb45819c854eca5")
	testing.expect_value(t, hex_of(git("/work/apq", true), &hex),
		"cd403774f879763ec15e5eb559c3c0dfb4fd57da268ce9eeb1e332baf01a4a08")
	with_commands := Request{commands = true, command_dir = "/c", git = {on = true, push = true, repo = "/work/app"}}
	testing.expect_value(t, hex_of(seal_of_request(with_commands), &hex),
		"f8495016c8f32b6cde852982a8f11b8a0816b92d2e7554f28d17b65f1d9ea726")
}

@(test)
old_fingerprints_are_unchanged :: proc(t: ^testing.T) {
	grant := fr.Grant{model = "m"}
	req := Request{has_grant = true, grant = grant}
	testing.expect(t, seal_of_request(req) == grant_fingerprint(true, grant))
	// The base bytes of a command grant: the tag, f(dir), the agent value.
	req.commands, req.command_dir = true, "/c"
	agent := grant_fingerprint(true, grant)
	testing.expect(t, seal_of_request(req) == sha256_parts(transmute([]u8)string("noko-command-grant-1\x02\x00\x00\x00/c"), agent[:]))
	with_git := req
	with_git.git = {on = true, repo = "/w"}
	testing.expect(t, seal_of_request(with_git) != seal_of_request(req))
	plain, kind := parse_request("resume", {"--store", "/s", "--run-id", "7"})
	testing.expect(t, kind == .Ok && !plain.git.on && plain.git.repo == "")
}

@(test)
git_grant_codes :: proc(t: ^testing.T) {
	plan := new(fr.Plan)
	defer free(plan)
	code :: proc(plan: ^fr.Plan, g: Git_Request) -> string {
		req := Request{git = g}
		verdict := sg.admit_run(plan_needs(plan), request_given(&req, false))
		return "" if verdict == .Granted else verdict_code(verdict)
	}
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
		testing.expectf(t, code(plan, row.g) == row.want, "row %d", i)
	}

	// A resume needs exactly the permissions of the plan and the sealed bytes.
	plan.gits, plan.pushes = 2, 1
	req := Request{git = {on = true, push = true, repo = "/w"}}
	sealed := seal_of_request(req)
	matches :: proc(plan: ^fr.Plan, req: Request, sealed: [32]u8) -> bool {
		req := req
		given := request_given(&req, false)
		verdict, _ := sg.admit_resume(plan_needs(plan), given, seal_of_request(req) == sealed, false)
		return verdict == .Granted
	}
	testing.expect(t, matches(plan, req, sealed))
	req.git.push = false
	testing.expect(t, !matches(plan, req, sealed))
	req.git = {on = true, push = true, repo = "/x"}
	testing.expect(t, !matches(plan, req, sealed))
	req.git = {}
	testing.expect(t, !matches(plan, req, sealed))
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
