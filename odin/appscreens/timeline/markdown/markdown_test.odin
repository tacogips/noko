#+test
package timeline_markdown

import "core:testing"
import "core:unicode/utf8"

@(test)
block_rows :: proc(t: ^testing.T) {
	cases := [?]struct {source, shown: string, block: Block, indent: u8}{
		{"# Summary", "Summary", .Heading, 0},
		{"###\t日本語", "日本語", .Heading, 0},
		{"####### literal", "####### literal", .Plain, 0},
		{"#literal", "#literal", .Plain, 0},
		{"Plain e\u0301 日本語", "Plain e\u0301 日本語", .Plain, 0},
		{"", "", .Plain, 0},
		{"  - row", "row", .List, 2},
		{"    23) ordered", "ordered", .List, 4},
		{"2026.12", "2026.12", .Plain, 0},
		{"> cited", "cited", .Quote, 0},
		{">compare", ">compare", .Plain, 0},
	}
	fence: Fence
	buf: [128]u8
	for c in cases {
		text, style, emit := scan(&fence, c.source, buf[:])
		testing.expect(t, emit)
		testing.expect_value(t, text, c.shown)
		testing.expect_value(t, style.block, c.block)
		testing.expect_value(t, style.indent, c.indent)
	}
	_, ordered, _ := scan(&fence, "    23) ordered", buf[:])
	marker := ordered.marker
	testing.expect_value(t, string(marker[:ordered.marker_n]), "23)")
	_, bullet, _ := scan(&fence, "  - unordered", buf[:])
	testing.expect(t, bullet.bullet)
}

@(test)
literal_fences :: proc(t: ^testing.T) {
	fence: Fence
	buf: [128]u8
	_, _, emit := scan(&fence, "  ````odin", buf[:])
	testing.expect(t, !emit)
	for line in ([?]string{"", "    [日本](file:///tmp/example)", "~~~", "```", "```` trailing", "> # *"}) {
		text, style, show := scan(&fence, line, buf[:])
		testing.expect(t, show)
		testing.expect_value(t, text, line)
		testing.expect_value(t, style.block, Block.Code)
	}
	_, _, closes := scan(&fence, "`````\t ", buf[:])
	testing.expect(t, !closes && fence.count == 0)
	text, style, plain := scan(&fence, "``` bad `", buf[:])
	testing.expect(t, plain && style.block == .Plain)
	testing.expect_value(t, text, "``` bad `")
	_, _, tilde := scan(&fence, "~~~", buf[:])
	testing.expect(t, !tilde)
	_, last, shown := scan(&fence, "    final", buf[:])
	testing.expect(t, shown && last.block == .Code)
}

@(test)
inert_inline :: proc(t: ^testing.T) {
	cases := [?]struct {source, shown: string}{
		{"[link](https://invalid.example/) ![画像](file:///tmp/example) [run](javascript:test)", "link 画像 run"},
		{"before [日本e\u0301](dest) after", "before 日本e\u0301 after"},
		{"<script>x</script> <img src=x>", "<script>x</script> <img src=x>"},
		{"[unfinished](dest", "[unfinished](dest"},
		{"[outer [inner](same)](dest)", "[outer [inner](same)](dest)"},
		{"[bad](a(b)c) [good](ok)", "[bad](a(b)c) good"},
		{"[space](a b) [](empty) [empty]()", "[space](a b) [](empty) [empty]()"},
		{"\\[escaped](dest) `[literal](dest)`", "\\[escaped](dest) `[literal](dest)`"},
	}
	dst: [128]u8
	for c in cases {
		fence: Fence
		text, style, show := scan(&fence, c.source, dst[:])
		testing.expect(t, show && style.block == .Plain && utf8.valid_string(text))
		testing.expect_value(t, text, c.shown)
	}
}

@(test)
bounded_progress :: proc(t: ^testing.T) {
	// Unmatched opening brackets used to be a repeated suffix scan in
	// candidate-based scanners. Exercise the complete result-sized line.
	input, ierr := make([]u8, 65_536)
	if !testing.expect_value(t, ierr, nil) {return}
	defer delete(input)
	dst, derr := make([]u8, len(input))
	if !testing.expect_value(t, derr, nil) {return}
	defer delete(dst)
	for &b in input {b = '['}
	fence: Fence
	_, _, too_short := scan(&fence, string(input), dst[:len(dst) - 1])
	testing.expect(t, !too_short && fence.count == 0)
	text, style, show := scan(&fence, string(input), dst)
	testing.expect(t, show && style.block == .Plain && text == string(input))
}
