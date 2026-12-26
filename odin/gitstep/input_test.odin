#+test
package gitstep

import "core:slice"
import "core:strings"
import "core:testing"

@(test)
paths_and_messages :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for good in ([?]string{"a", "src/parse.c", "a b/c d", ".gitignore", "x/.github/y", "ünïcode"}) {
		testing.expectf(t, path_ok(good), "refused: %q", good)
	}
	for bad in ([?]string{"", "/a", ":a", "a//b", "a/", "./a", "a/.", "../a", "a/..", ".git", ".GIT/x", "a/.Git/b",
		"a\nb", "a\rb", "a\x00b", "\xff"}) {
		testing.expectf(t, !path_ok(bad), "accepted: %q", bad)
	}
	testing.expect(t, path_ok(strings.repeat("a", 1023, context.temp_allocator)))
	testing.expect(t, !path_ok(strings.repeat("a", 1024, context.temp_allocator)))

	text, ok := message_trim("  \n Fix it \t\n")
	testing.expect(t, ok && text == "Fix it")
	_, ok = message_trim(" \n ")
	testing.expect(t, !ok)
	_, ok = message_trim("a\x00b")
	testing.expect(t, !ok)
	_, ok = message_trim(strings.repeat("m", 4096, context.temp_allocator))
	testing.expect(t, ok)
	_, ok = message_trim(strings.repeat("m", 4097, context.temp_allocator))
	testing.expect(t, !ok)

	for good in ([?]string{"refs/heads/main", "refs/heads/a/b-c_1"}) {
		testing.expectf(t, branch_ok(good), "refused: %q", good)
	}
	for bad in ([?]string{"refs/heads/", "main", "refs/tags/x", "refs/heads/a..b", "refs/heads/a b", "refs/heads/.a",
		"refs/heads/a.lock", "refs/heads/a.", "refs/heads/a//b", "refs/heads/a@{0}", "refs/heads/a^", "refs/heads/a*"}) {
		testing.expectf(t, !branch_ok(bad), "accepted: %q", bad)
	}
}

@(test)
templates_give_message_files_and_hash :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := context.temp_allocator
	config := `{"allowCommit":true,"commitMessageTemplate":"{{message}}","committedFilesTemplate":"{{files}}"}`
	got, reason := commit_input(config, `{"message":"  Fix the parser ","files":["src/z.c","src/a.c"]}`, .Json, {}, a)
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, got.message, "Fix the parser")
	testing.expect(t, slice.equal(got.files, []string{"src/a.c", "src/z.c"}))
	// A literal array and a literal message need no input member.
	literal := `{"allowCommit":true,"commitMessageTemplate":"m","committedFilesTemplate":["b","a"]}`
	got, reason = commit_input(literal, `{}`, .Json, {}, a)
	testing.expect_value(t, reason, Reason.None)
	testing.expect(t, got.message == "m" && slice.equal(got.files, []string{"a", "b"}))
	// With a text input the whole text is one template value.
	whole := `{"allowCommit":true,"commitMessageTemplate":"{{input}}","committedFilesTemplate":["a"]}`
	got, reason = commit_input(whole, "From text\n", .Text, {}, a)
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, got.message, "From text")

	Row :: struct {input: string, want: Reason}
	rows := [?]Row{
		{`{"message":"m"}`, .Input},
		{`not json`, .Input},
		{`{"message":7,"files":["a"]}`, .Message},
		{`{"message":" ","files":["a"]}`, .Message},
		{`{"message":"m","files":"a"}`, .Files},
		{`{"message":"m","files":[]}`, .Files},
		{`{"message":"m","files":[1]}`, .Files},
		{`{"message":"m","files":["../a"]}`, .Files},
		{`{"message":"m","files":["a","a"]}`, .Files},
		{`{"message":"m","files":["a","A"]}`, .Files},
	}
	for row in rows {
		_, got_reason := commit_input(config, row.input, .Json, {}, a)
		testing.expectf(t, got_reason == row.want, "%s gave %v", row.input, got_reason)
	}

	push := `{"allowPush":true,"expectedCommitHashTemplate":"{{git.commitHash}}"}`
	hash := "0123456789abcdef0123456789abcdef01234567"
	oid, preason := push_input(push, `{"git":{"commitHash":"0123456789abcdef0123456789abcdef01234567"}}`, .Json, {}, a)
	testing.expect_value(t, preason, Reason.None)
	testing.expect_value(t, oid_text(&oid), hash)
	for bad in ([?]string{`{"git":{"commitHash":"0123"}}`, `{"git":{"commitHash":7}}`,
		`{"git":{"commitHash":"0123456789ABCDEF0123456789ABCDEF01234567"}}`}) {
		_, r := push_input(push, bad, .Json, {}, a)
		testing.expectf(t, r == .Expected_Commit, "%s gave %v", bad, r)
	}
}
