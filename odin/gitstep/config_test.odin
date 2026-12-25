#+test
package gitstep

import "core:strings"
import "core:testing"

@(private = "file")
BASE :: "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n" +
	"\tignorecase = true\n\tprecomposeunicode = true\n" +
	"[remote \"origin\"]\n\turl = git@github.com:o/r.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n" +
	"[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n" +
	"[user]\n\tname = A Person\n\temail = a@example.test\n"

@(private = "file")
admit :: proc(text: string, into: ^Repo_Config, worktree := false) -> Reason {
	bytes, _ := strings.clone(text, context.temp_allocator)
	return config_admit(transmute([]u8)bytes, worktree, into, context.temp_allocator)
}

@(test)
repository_config_is_a_closed_list :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	c: Repo_Config
	testing.expect_value(t, admit(BASE, &c), Reason.None)
	testing.expect(t, c.filemode && !c.sha256 && !c.worktree_config)
	testing.expect_value(t, c.name, "A Person")
	testing.expect_value(t, c.email, "a@example.test")
	up, reason := upstream(&c, "refs/heads/main")
	testing.expect_value(t, reason, Reason.None)
	testing.expect(t, up.remote == "origin" && up.merge == "refs/heads/main" && up.url == "git@github.com:o/r.git")
	testing.expect(t, !has_push_url(&c, "origin"))
	_, reason = upstream(&c, "refs/heads/other")
	testing.expect_value(t, reason, Reason.No_Upstream)

	s: Repo_Config
	testing.expect_value(t, admit("[core]\n\trepositoryformatversion = 1\n\tfilemode = false\n[extensions]\n\tobjectformat = sha256\n\tworktreeconfig = true\n", &s), Reason.None)
	testing.expect(t, s.sha256 && !s.filemode && s.worktree_config)

	// One refused line per key class.
	bad := [?]string{
		"[include]\n\tpath = x\n",
		"[filter \"x\"]\n\tclean = y\n",
		"[core]\n\thooksPath = h\n",
		"[core]\n\tsshCommand = s\n",
		"[core]\n\tworktree = /elsewhere\n",
		"[credential]\n\thelper = x\n",
		"[alias]\n\tco = checkout\n",
		"[url \"a\"]\n\tinsteadOf = b\n",
		"[user]\n\tname = a\\b\n",
		"[user]\n\tname = a # c\n",
		"[user]\n\tname = \"a\"\n",
		"[core]\n\tbare = true\n",
		"[core]\n\tbare\n",
		"[core]\n\trepositoryformatversion = 2\n",
		"[extensions]\n\trefstorage = reftable\n",
		"[extensions]\n\tworktreeconfig = true\n\tworktreeconfig = true\n",
		"[extensions]\n\tpartialclone = origin\n",
		"[core] bare = false\n",
		"[branch.main]\n\tremote = o\n",
		"name = x\n",
		"[user]\n\tname = caf\xc3\xa9\n",
		"[user]\r\n\tname = a\r\n",
	}
	for text in bad {
		into: Repo_Config
		got := admit(text, &into)
		testing.expectf(t, got == .Repository_Config, "%q gave %v", text, got)
	}
	// The worktree file takes no extensions.
	w: Repo_Config
	testing.expect_value(t, admit(BASE, &w), Reason.None)
	testing.expect_value(t, admit("[extensions]\n\tobjectformat = sha1\n", &w, true), Reason.Repository_Config)
	testing.expect_value(t, admit(strings.repeat("#", MAX_CONFIG + 1, context.temp_allocator), &w, true), Reason.Repository_Config)

	// Two push URLs or two URLs are ambiguous; one push URL wins over the URL.
	two: Repo_Config
	testing.expect_value(t, admit(BASE + "[remote \"origin\"]\n\tpushurl = git@example.test:p\n", &two), Reason.None)
	up, reason = upstream(&two, "refs/heads/main")
	testing.expect(t, reason == .None && up.url == "git@example.test:p" && has_push_url(&two, "origin"))
	many: Repo_Config
	testing.expect_value(t, admit(BASE + "[remote \"origin\"]\n\turl = git@example.test:q\n", &many), Reason.None)
	_, reason = upstream(&many, "refs/heads/main")
	testing.expect_value(t, reason, Reason.No_Upstream)
}

@(test)
identity_rules :: proc(t: ^testing.T) {
	testing.expect(t, identity_ok("A Person", "a@example.test"))
	testing.expect(t, identity_ok("O'Brien", "o@b"))
	for name in ([?]string{"", " x", "x ", "a<b", "a>b", ".x", "x.", ",x", "x;", "\"x", "x'", "a\x01"}) {
		testing.expectf(t, !identity_ok(name, "a@b"), "name %q", name)
	}
	for email in ([?]string{"", "a b@c", "<a@b", "a@b>", "a\n@b"}) {
		testing.expectf(t, !identity_ok("A", email), "email %q", email)
	}
}
