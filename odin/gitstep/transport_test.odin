#+test
package gitstep

import "core:strings"
import "core:testing"

@(test)
urls_and_helpers :: proc(t: ^testing.T) {
	Accept :: struct {url: string, transport: Transport, host: string}
	good := [?]Accept{
		{"ssh://git@host.example/p", .Ssh, "host.example"},
		{"ssh://host.example:22/p", .Ssh, "host.example"},
		{"ssh://git@[::1]:22/p", .Ssh, "[::1]"},
		{"git@github.com:o/r.git", .Ssh, "github.com"},
		{"https://github.com/o/r", .Https, "github.com"},
		{"https://host.example:8443/r", .Https, "host.example"},
	}
	for row in good {
		transport, host, reason := url_admit(row.url)
		testing.expectf(t, reason == .None && transport == row.transport && host == row.host, "%q: %v %q %v", row.url, transport, host, reason)
	}
	for bad in ([?]string{"", "/tmp/x", "../x", "file:///tmp/x", "http://h/p", "ext::sh -c x", "git://h/p",
		"https://u@h/p", "https://u:p@h/p", "ssh://u:p@h/p", "-oProxyCommand=x", "ssh://-oX/p", "git@-h:p",
		"user@host:-p", "ssh://host", "https://h/", "a:b", "ssh://h:x/p", "git@h:p q", "@h:p"}) {
		_, _, reason := url_admit(bad)
		testing.expectf(t, reason == .Remote_Url, "accepted: %q", bad)
	}

	testing.expect(t, helper_admit("osxkeychain", "host.example"))
	testing.expect(t, helper_admit("!/opt/homebrew/bin/gh auth git-credential", "github.com"))
	testing.expect(t, helper_admit("!/usr/local/bin/gh auth git-credential", "github.com"))
	testing.expect(t, !helper_admit("!/opt/homebrew/bin/gh auth git-credential", "host.example"))
	testing.expect(t, !helper_admit("!/opt/homebrew/bin/gh auth git-credential --x", "github.com"))
	testing.expect(t, !helper_admit("!sh -c x", "github.com"))
	testing.expect(t, !helper_admit("store", "github.com"))
}

@(private = "file")
listing :: proc(rows: [][3]string) -> []u8 {
	out := strings.builder_make(context.temp_allocator)
	for row in rows {
		for field in row {
			strings.write_string(&out, field)
			strings.write_byte(&out, 0)
		}
	}
	return out.buf[:]
}

@(test)
user_config_drops_repository_files :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := context.temp_allocator
	bytes := listing({
		{"global", "file:/home/u/.gitconfig", "credential.helper\nosxkeychain"},
		{"global", "file:/repo/inc", "credential.helper\n!evil"},
		{"global", "file:.git/inc", "credential.helper\n!evil"},
		{"local", "file:/repo/.git/config", "credential.helper\n!evil"},
		{"command", "command line:", "credential.helper\n!evil"},
		{"global", "file:/home/u/.gitconfig", "core.sshcommand\nevil"},
		{"system", "file:/etc/gitconfig", "http.sslcainfo\n/etc/ca"},
		{"unknown", "file:/opt/git/share/git-core/gitconfig", "credential.usehttppath"},
		{"unknown", "file:/elsewhere", "credential.helper\n!evil"},
		{"global", "file:/home/u/.gitconfig", "url.git@github.com:.insteadof\nhttps://github.com/"},
	})
	entries, reason := user_config(bytes, "/repo", "/opt/git/share/git-core/gitconfig", a)
	testing.expect_value(t, reason, Reason.None)
	want := [?]User_Entry{
		{"credential.helper", "osxkeychain"},
		{"http.sslcainfo", "/etc/ca"},
		{"credential.usehttppath", "true"},
		{"url.git@github.com:.insteadof", "https://github.com/"},
	}
	if !testing.expect_value(t, len(entries), len(want)) {return}
	for e, i in want {testing.expect_value(t, entries[i], e)}
	// Without a bundled file the scope "unknown" never counts.
	without, _ := user_config(bytes, "/repo", "", a)
	testing.expect_value(t, len(without), 3)
	// A listing that does not end its last field is refused.
	_, broken := user_config(bytes[:len(bytes) - 1], "/repo", "", a)
	testing.expect_value(t, broken, Reason.User_Config)

	// pushInsteadOf first and only without an explicit push URL; longest wins.
	rules := []User_Entry{
		{"url.ssh://a/.insteadof", "https://x/"},
		{"url.ssh://b/.insteadof", "https://x/deep/"},
		{"url.ssh://p/.pushinsteadof", "https://x/"},
	}
	url, _ := rewrite_url(rules, "https://x/deep/r", false, a)
	testing.expect_value(t, url, "ssh://p/deep/r")
	url, _ = rewrite_url(rules, "https://x/deep/r", true, a)
	testing.expect_value(t, url, "ssh://b/r")
	url, _ = rewrite_url(rules, "https://y/r", false, a)
	testing.expect_value(t, url, "https://y/r")

	// The written global file has no url section and quotes its values.
	file, frs := config_file({{"credential.helper", "osxkeychain"}, {"credential.https://h.username", `a"b`},
		{"url.ssh://a/.insteadof", "https://x/"}}, a)
	testing.expect_value(t, frs, Reason.None)
	testing.expect_value(t, string(file),
		"[credential]\n\thelper = \"osxkeychain\"\n[credential \"https://h\"]\n\tusername = \"a\\\"b\"\n")
}
