#+test
package pkgregistry

import "core:strings"
import "core:testing"

@(test)
github_addresses_follow_the_literal_grammar :: proc(t: ^testing.T) {
	plain, ok := parse_github("https://github.com/owner/repo")
	testing.expect(t, ok)
	testing.expect_value(t, plain, Github_Source{owner = "owner", repository = "repo"})
	long, long_ok := parse_github("https://github.com/owner/repo.git/tree/main/pkg/sub")
	testing.expect(t, long_ok)
	testing.expect_value(t, long, Github_Source{"owner", "repo", "main", "pkg/sub"})

	// The first ten are the Rust strict_url_grammar list.
	bad := []string {
		"http://github.com/o/r",
		"https://user@github.com/o/r",
		"https://github.com:443/o/r",
		"https://github.com/o/r?x",
		"https://github.com/o/r#x",
		"https://github.com/o/r/tree/main",
		"https://github.com/o/r/tree/main/../x",
		"https://github.com/o/r/tree/main/a%2fb",
		"https://github.com/o//r",
		"https://github.com/o/.git",
		"https://github.com/o/r/",
		"https://github.com/o/r/tree/main/a/.GIT",
		"git@github.com:o/r",
		"https://gitlab.com/o/r",
	}
	for url in bad {
		_, accepted := parse_github(url)
		testing.expectf(t, !accepted, "accepted %s", url)
	}

	longest := strings.repeat("a", 120, context.temp_allocator)
	_, fits := parse_github(strings.concatenate({"https://github.com/o/", longest}, context.temp_allocator))
	testing.expect(t, fits)
	_, over := parse_github(strings.concatenate({"https://github.com/o/", longest, "a"}, context.temp_allocator))
	testing.expect(t, !over)
}

@(test)
github_references_and_revisions_are_canonical :: proc(t: ^testing.T) {
	rows := [][2]string {
		{"https://github.com/o/r", "https://github.com/o/r.git"},
		{"https://github.com/o/r.git", "https://github.com/o/r.git"},
		{"https://github.com/owner/repo/tree/main/pkg/sub", "https://github.com/owner/repo.git/tree/main/pkg/sub"},
	}
	for row in rows {
		source, ok := parse_github(row[0])
		testing.expect(t, ok)
		reference := github_reference(source, context.temp_allocator)
		testing.expect_value(t, reference, row[1])
		again, again_ok := parse_github(reference)
		testing.expect(t, again_ok)
		testing.expect_value(t, again, source)
	}

	testing.expect(t, valid_revision(strings.repeat("a", 40, context.temp_allocator)))
	testing.expect(t, valid_revision(strings.repeat("b", 64, context.temp_allocator)))
	testing.expect(t, !valid_revision(strings.repeat("a", 41, context.temp_allocator)))
	testing.expect(t, !valid_revision(strings.repeat("a", 39, context.temp_allocator)))
	testing.expect(t, !valid_revision(""))
	testing.expect(t, !valid_revision(strings.repeat("A", 64, context.temp_allocator)))
}
