#+test
package flowplan

import "core:strings"
import "core:testing"

@(private = "file")
COMMIT :: `"kind":"git","git":{"op":"noko/git-commit","config":{"allowCommit":true,"commitMessageTemplate":"m","committedFilesTemplate":["a"]}}`
@(private = "file")
PUSH :: `"kind":"git","git":{"op":"noko/git-push","config":{"allowPush":true,"expectedCommitHashTemplate":"{{git.commitHash}}"}}`
@(private = "file")
PASS :: `"kind":"pass"`

@(private = "file")
code_of :: proc(source: string, kinds: bit_set[Node_Kind; u16] = {.Git}) -> Code {
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if d.code != .None {return d.code}
	defer release(&plan)
	return admit(&plan, {roles = {.Compute}, kinds = kinds}).code
}

// The literal entry "s" followed by the nodes in a row, each its own step.
@(private = "file")
chain :: proc(nodes: ..string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"}`)
	for node, i in nodes {
		strings.write_string(&b, `,{"id":"n`)
		strings.write_int(&b, i)
		strings.write_string(&b, `",`)
		strings.write_string(&b, node)
		strings.write_string(&b, `}`)
	}
	strings.write_string(&b, `],"steps":[{"id":"s","nodeId":"s"}`)
	for _, i in nodes {
		strings.write_string(&b, `,{"id":"n`)
		strings.write_int(&b, i)
		strings.write_string(&b, `","nodeId":"n`)
		strings.write_int(&b, i)
		strings.write_string(&b, `"}`)
	}
	strings.write_string(&b, `],"transitions":[`)
	for _, i in nodes {
		if i > 0 {strings.write_string(&b, `,`)}
		strings.write_string(&b, `{"fromStepId":"`)
		if i == 0 {
			strings.write_string(&b, `s`)
		} else {
			strings.write_string(&b, `n`)
			strings.write_int(&b, i - 1)
		}
		strings.write_string(&b, `","target":{"kind":"local","toStepId":"n`)
		strings.write_int(&b, i)
		strings.write_string(&b, `"}}`)
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

@(test)
git_nodes_compile :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, code_of(chain(COMMIT)), Code.None)
	testing.expect_value(t, code_of(chain(COMMIT, PUSH)), Code.None)
	// Only in the second format, and only for a caller that can run it.
	for format in ([?]string{"noko-plan-1", "noko-local-v1"}) {
		source, _ := strings.replace(chain(COMMIT), "noko-plan-2", format, 1, context.temp_allocator)
		testing.expectf(t, code_of(source) != .None, "%s admitted a git node", format)
	}
	testing.expect_value(t, code_of(chain(COMMIT), {}), Code.Denied)

	source := chain(COMMIT, PUSH)
	plan, d := compile(transmute([]u8)source, nil, context.allocator)
	if !testing.expect_value(t, d.code, Code.None) {return}
	defer release(&plan)
	commit, known := git(&plan, 1)
	testing.expect(t, known && commit.op == .Commit && commit.input_as == .Json)
	testing.expect_value(t, commit.config, `{"allowCommit":true,"commitMessageTemplate":"m","committedFilesTemplate":["a"]}`)
	push, pushed := git(&plan, 2)
	testing.expect(t, pushed && push.op == .Push)
	_, literal := git(&plan, 0)
	testing.expect(t, !literal)
}

@(test)
git_config_is_exact :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	node :: proc(op, config: string, extra := "") -> string {
		return strings.concatenate({`"kind":"git","git":{"op":"`, op, `","config":`, config, extra, `}`}, context.temp_allocator)
	}
	COMMIT_CONFIG :: `{"allowCommit":true,"commitMessageTemplate":"m","committedFilesTemplate":"{{files}}"}`
	testing.expect_value(t, code_of(chain(node("noko/git-commit", COMMIT_CONFIG))), Code.None)
	testing.expect_value(t, code_of(chain(node("noko/git-commit", COMMIT_CONFIG, `,"inputAs":"text"`))), Code.None)
	bad := [?]string{
		`"kind":"git"`,
		node("noko/git-publish-branch", COMMIT_CONFIG),
		node("noko/git-commit", `[]`),
		node("noko/git-commit", COMMIT_CONFIG, `,"inputAs":"xml"`),
		node("noko/git-commit", COMMIT_CONFIG, `,"extra":1`),
		node("noko/git-commit", `{"commitMessageTemplate":"m","committedFilesTemplate":["a"]}`),
		node("noko/git-commit", `{"allowCommit":false,"commitMessageTemplate":"m","committedFilesTemplate":["a"]}`),
		node("noko/git-commit", `{"allowCommit":"true","commitMessageTemplate":"m","committedFilesTemplate":["a"]}`),
		node("noko/git-commit", `{"allowCommit":true,"committedFilesTemplate":["a"]}`),
		node("noko/git-commit", `{"allowCommit":true,"commitMessageTemplate":7,"committedFilesTemplate":["a"]}`),
		node("noko/git-commit", `{"allowCommit":true,"commitMessageTemplate":"m","committedFilesTemplate":[1]}`),
		node("noko/git-commit", `{"allowCommit":true,"commitMessageTemplate":"a {{x}}","committedFilesTemplate":["a"]}`),
		node("noko/git-commit", `{"allowCommit":true,"commitMessageTemplate":"m","committedFilesTemplate":["a"],"allowPush":true}`),
		node("noko/git-push", `{"allowPush":true}`),
		node("noko/git-push", `{"allowPush":true,"expectedCommitHashTemplate":"h","remote":"r"}`),
	}
	for source in bad {
		testing.expectf(t, code_of(chain(source)) != .None, "accepted: %s", source)
	}
}

@(test)
git_graph_rules :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// G2: a push step follows commit steps only.
	testing.expect_value(t, code_of(chain(PUSH)), Code.Role_Conflict)
	testing.expect_value(t, code_of(chain(PASS, PUSH)), Code.Role_Conflict)
	testing.expect_value(t, code_of(chain(COMMIT, PASS, PUSH)), Code.Role_Conflict)
	testing.expect_value(t, code_of(chain(COMMIT, PUSH, PUSH)), Code.Role_Conflict)
	entry := `{"format":"noko-plan-2","id":"t","entryStepId":"p","nodes":[{"id":"p",` + PUSH +
		`}],"steps":[{"id":"p","nodeId":"p"}],"transitions":[]}`
	testing.expect_value(t, code_of(entry), Code.Role_Conflict)
	// G1: never a fan-out worker. G3: a commit may join, a push may not.
	fan :: proc(worker, join: string) -> string {
		PLAN :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"w",WORKER},{"id":"j",JOIN}],"steps":[{"id":"s","nodeId":"s"},{"id":"w","nodeId":"w"},{"id":"j","nodeId":"j"}],"transitions":[{"fromStepId":"s","target":{"kind":"fanout","targetStepId":"w","joinStepId":"j","fanoutDecl":{"items":["[1]"],"concurrency":1}}}]}`
		a, _ := strings.replace(PLAN, "WORKER", worker, 1, context.temp_allocator)
		b, _ := strings.replace(a, "JOIN", join, 1, context.temp_allocator)
		return b
	}
	testing.expect_value(t, code_of(fan(PASS, PASS)), Code.None)
	testing.expect_value(t, code_of(fan(PASS, COMMIT)), Code.None)
	testing.expect_value(t, code_of(fan(COMMIT, PASS)), Code.Role_Conflict)
	testing.expect_value(t, code_of(fan(PASS, PUSH)), Code.Role_Conflict)
}
