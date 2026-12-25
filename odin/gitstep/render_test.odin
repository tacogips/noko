#+test
package gitstep

import "core:strings"
import "core:testing"

@(private = "file")
long :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(private = "file")
HASH :: "0123456789abcdef0123456789abcdef01234567"

@(test)
rendered_results_and_limits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dst: [512]u8
	files := []string{"a", "src/b\t.c"}
	n, ok := render_commit(dst[:], "refs/heads/main", HASH, "say \"hi\"\nnow\x01", files, false)
	testing.expect(t, ok)
	want := `{"git":{"branch":"refs/heads/main","commitHash":"` + HASH +
		`","commitMessage":"say \"hi\"\nnow\u0001","committedFiles":["a","src/b\t.c"],"operation":"commit","status":"committed"}}`
	testing.expect_value(t, string(dst[:n]), want)
	// The status of a repeated attempt is exactly eight bytes longer.
	again: [512]u8
	m, ok2 := render_commit(again[:], "refs/heads/main", HASH, "say \"hi\"\nnow\x01", files, true)
	testing.expect(t, ok2 && m == n + 8 && strings.has_suffix(string(again[:m]), `"already-committed"}}`))
	// A destination one byte too short is refused.
	_, short := render_commit(dst[:n - 1], "refs/heads/main", HASH, "say \"hi\"\nnow\x01", files, false)
	testing.expect(t, !short)

	branch, hash, read := commit_result(string(again[:m]), context.temp_allocator)
	testing.expect(t, read)
	testing.expect_value(t, branch, "refs/heads/main")
	testing.expect_value(t, oid_text(&hash), HASH)

	p, pok := render_push(dst[:], HASH, "origin", "refs/heads/main", false)
	testing.expect(t, pok)
	testing.expect_value(t, string(dst[:p]),
		`{"git":{"commitHash":"` + HASH + `","operation":"push","pushedBranch":"refs/heads/main","pushedRemote":"origin","status":"pushed"}}`)
	q, qok := render_push(dst[:], HASH, "origin", "refs/heads/main", true)
	testing.expect(t, qok && strings.has_suffix(string(dst[:q]), `"status":"already-pushed"}}`))
	// A push result is not a commit result.
	_, _, wrong := commit_result(string(dst[:q]), context.temp_allocator)
	testing.expect(t, !wrong)
}

@(test)
evidence_holds_fixed_words_only :: proc(t: ^testing.T) {
	dst: [256]u8
	n, ok := render_failure(dst[:], .Commit, .Staged)
	testing.expect(t, ok)
	testing.expect_value(t, string(dst[:n]), `{"status":"failed","op":"noko/git-commit","reason":"staged"}`)
	m, ok2 := render_failure(dst[:], .Commit, .Index_Not_Updated, long)
	testing.expect(t, ok2 && m <= MAX_EVIDENCE)
	testing.expect_value(t, string(dst[:m]),
		`{"status":"failed","op":"noko/git-commit","reason":"index_not_updated","commitHash":"` + long + `"}`)
	for r in Reason {
		k, fits := render_failure(dst[:], .Push, r, long)
		testing.expectf(t, fits && k <= MAX_EVIDENCE, "%v", r)
	}
}

// The expected digests were computed beforehand with Python's hashlib over
// "noko-git-step-1", the run id, both identity digests and the four ticket
// numbers.
@(test)
the_token_ignores_the_attempt :: proc(t: ^testing.T) {
	definition, policy: [32]u8
	for i in 0 ..< 32 {definition[i], policy[i] = 1, 2}
	first := token(7, definition, policy, 3, 1, 0, 0)
	testing.expect_value(t, string(first[:]), "09e8a1af25ed3a132e4c05c7604de914")
	// Another ticket of the same step has another token; the attempt number is
	// not an argument at all.
	other := token(7, definition, policy, 4, 1, 0, 0)
	testing.expect_value(t, string(other[:]), "243c8fc433bca92399265639ac9cb723")
}
