#+test
package guides

import "core:strings"
import "core:testing"

@(test)
table_is_sorted_and_unique :: proc(t: ^testing.T) {
	testing.expect_value(t, count(), 53)
	previous := ""
	for i in 0 ..< count() {
		g, ok := at(i)
		testing.expect(t, ok)
		testing.expectf(t, previous < g.word, "%q is out of order or repeated", g.word)
		previous = g.word
		testing.expectf(t, len(g.word) > 0 && g.word[0] >= 'a' && g.word[0] <= 'z', "%q does not start with a letter", g.word)
		for c in transmute([]u8)g.word {
			testing.expectf(t, c >= 'a' && c <= 'z' || c == '-', "%q has another byte", g.word)
		}
		row, known := find(g.word)
		testing.expect(t, known)
		testing.expect_value(t, row.word, g.word)
		testing.expect_value(t, row.summary, g.summary)
		testing.expect_value(t, row.body, g.body)
	}
	_, below := at(-1)
	_, above := at(count())
	testing.expect(t, !below && !above)
}

@(test)
every_body_has_the_form :: proc(t: ^testing.T) {
	for i in 0 ..< count() {
		g, _ := at(i)
		title := strings.concatenate({"# noko ", g.word, "\n"}, context.temp_allocator)
		testing.expectf(t, strings.has_prefix(g.body, title), "%s: title", g.word)
		previous := 0
		for heading in ([]string{"\n## Commands\n", "\n## Examples\n", "\n## Notes\n"}) {
			testing.expectf(t, strings.count(g.body, heading) == 1, "%s: %q once", g.word, heading)
			at_byte := strings.index(g.body, heading)
			testing.expectf(t, at_byte > previous, "%s: %q out of order", g.word, heading)
			previous = at_byte
		}
		testing.expectf(t, strings.has_suffix(g.body, "\n") && !strings.has_suffix(g.body, "\n\n"), "%s: final line feed", g.word)
		testing.expectf(t, len(g.body) <= BODY_MAX, "%s: too long", g.word)
		line := 0
		for c in transmute([]u8)g.body {
			testing.expectf(t, c == '\n' || c >= 0x20 && c < 0x7f, "%s: byte %d", g.word, c)
			line = 0 if c == '\n' else line + 1
			testing.expectf(t, line <= 400, "%s: long line", g.word)
		}
		testing.expectf(t, len(g.summary) >= 10 && len(g.summary) <= 80, "%s: summary length", g.word)
		testing.expectf(t, strings.has_suffix(g.summary, "."), "%s: summary period", g.word)
		testing.expectf(t, !strings.contains(g.summary, ": "), "%s: summary would break the front matter", g.word)
	}
}

@(test)
bodies_name_no_machine_or_model :: proc(t: ^testing.T) {
	banned := [?]string{"/Users", "/Volumes", "~/Library", "claude-opus", "claude-sonnet", "gpt-", "gemini-3", "gemini-4"}
	for word in banned {
		testing.expectf(t, !strings.contains(ROOT.body, word), "root names %q", word)
		for i in 0 ..< count() {
			g, _ := at(i)
			testing.expectf(t, !strings.contains(g.body, word), "%s names %q", g.word, word)
		}
	}
}

@(private = "file")
expect_route :: proc(t: ^testing.T, args: []string, want: Request, word := "", loc := #caller_location) {
	r, g := route(args)
	testing.expect_value(t, r, want, loc = loc)
	testing.expect_value(t, g.word, word, loc = loc)
}

@(test)
help_words_route :: proc(t: ^testing.T) {
	expect_route(t, {}, .Pass)
	expect_route(t, {"help"}, .Root)
	expect_route(t, {"help", "--help"}, .Root)
	expect_route(t, {"help", "-h"}, .Root)
	expect_route(t, {"help", "help"}, .Root)
	expect_route(t, {"help", "model"}, .Command, "model")
	expect_route(t, {"help", "nosuch"}, .Unknown)
	expect_route(t, {"help", ""}, .Unknown)
	expect_route(t, {"help", "Model"}, .Unknown)
	expect_route(t, {"help", "workflow", "run"}, .Usage)
	expect_route(t, {"model", "list"}, .Pass)
}

@(test)
skill_is_exact :: proc(t: ^testing.T) {
	expect_route(t, {"--skill"}, .Root)
	expect_route(t, {"model", "--skill"}, .Command, "model")
	expect_route(t, {"nosuch", "--skill"}, .Pass)
	expect_route(t, {"--skill", "model"}, .Pass)
	expect_route(t, {"send", "text", "--skill"}, .Pass)
	expect_route(t, {"workflow", "show", "--skill"}, .Pass)
	expect_route(t, {"model", "--skill", "x"}, .Pass)
}

// The front matter of this guide, counted by hand: "---\n" 4, "name: noko-x\n" 13,
// "description: Sum.\n" 18, "---\n" 4, "\n" 1, "# noko x\n" 9, together 49 bytes.
@(private = "file")
SAMPLE :: Guide{"x", "Sum.", "# noko x\n"}

@(test)
render_writes_front_matter :: proc(t: ^testing.T) {
	storage: [128]u8
	text, ok := render(SAMPLE, storage[:])
	testing.expect(t, ok)
	testing.expect_value(t, text, "---\nname: noko-x\ndescription: Sum.\n---\n\n# noko x\n")
}

@(test)
render_refuses_one_byte_short :: proc(t: ^testing.T) {
	storage: [49]u8
	text, ok := render(SAMPLE, storage[:])
	testing.expect(t, ok)
	testing.expect_value(t, len(text), 49)
	text, ok = render(SAMPLE, storage[:48])
	testing.expect(t, !ok)
	testing.expect_value(t, text, "")

	buf: [RENDER_CAP]u8
	whole, whole_ok := render_root(buf[:])
	testing.expect(t, whole_ok)
	length := len(whole)
	exact, exact_ok := render_root(buf[:length])
	testing.expect(t, exact_ok)
	testing.expect_value(t, len(exact), length)
	short, short_ok := render_root(buf[:length - 1])
	testing.expect(t, !short_ok)
	testing.expect_value(t, short, "")
}

@(test)
root_lists_every_command_once_and_fits :: proc(t: ^testing.T) {
	buf: [RENDER_CAP]u8
	text, ok := render_root(buf[:])
	testing.expect(t, ok)
	testing.expect(t, strings.has_prefix(text, "---\nname: noko\n"))
	for i in 0 ..< count() {
		g, _ := at(i)
		line := strings.concatenate({"\n- `", g.word, "`: ", g.summary, "\n"}, context.temp_allocator)
		testing.expectf(t, strings.count(text, line) == 1, "%s is not listed once", g.word)
	}
	for i in 0 ..< count() {
		g, _ := at(i)
		one: [RENDER_CAP]u8
		_, fits := render(g, one[:])
		testing.expectf(t, fits, "%s does not fit", g.word)
	}
}
