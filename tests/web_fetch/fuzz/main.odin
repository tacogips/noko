// Bounded fuzzing of decode_body, html_to_text and read_feed. The seed is
// fixed and no clock enters a result, so a failure repeats. The properties are
// W6 (work), W7 (clean text), the character limit, no leak and determinism.
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import web "../../../odin/connectors/web"

SEED :: u64(20261225)
INPUTS :: 4000
MAX_INPUT :: 4096
MAX_CHARS :: 5000

FIXTURES := [?]string {
	`<!doctype html><html><head><title>T &amp; x</title><meta charset="shift_jis"><base href="https://o.test/d/"><link rel=canonical href=/c></head>`,
	`<body><h1>Top</h1><p>a <b>b</b> <a href="/a?x=1&amp;y=2">link</a></p><ul><li>one<ul><li>two</ul></ol><ol start=3><li>x</ol>`,
	`<table><tr><th>K</th><th>V</th></tr><tr><td>a|b</td><td><table><tr><td><h2>h</h2></td></tr></table></td></tr></table>`,
	`<pre><code>if a &lt; b {` + "\n}</code></pre><blockquote><p>q</p></blockquote><hr><img alt='pic'><br>",
	`<script type="application/ld+json">{"datePublished": "2026-01-02T03:04:05Z"}</script><style>x</style>`,
	`<div hidden><p>h</p></div><svg><svg/></svg><noscript>n</noscript><article><main role=main>m</main></article>`,
	`<?xml version="1.0" encoding="EUC-JP"?><rss version="2.0"><channel><item><title>t</title><link>/l</link>`,
	`<pubDate>Fri, 02 Jan 2026 12:04:05 +0900</pubDate><description><![CDATA[<p>d</p>]]></description></item></channel></rss>`,
	`<feed xmlns="http://www.w3.org/2005/Atom"><entry><link href="/e"/><updated>2026-01-02T03:04:05Z</updated><content type="xhtml"><div>c</div></content></entry></feed>`,
	"&amp; &copy2 &#x202e; &#0; & < > \r\n \x1b$B \x93\xfa \xc6\xfc \xff\xfe \u202e \U000e0041 <!-- <!x <? </ \" ' = ",
}

state := SEED

next :: proc(n: int) -> int {
	state ~= state << 13
	state ~= state >> 7
	state ~= state << 17
	return int(state % u64(max(n, 1)))
}

piece :: proc() -> string {
	f := FIXTURES[next(len(FIXTURES))]
	from := next(len(f))
	return f[from:from + next(len(f) - from) + 1]
}

// Changes, deletes, repeats and joins pieces of the fixtures.
generate :: proc(b: ^strings.Builder) {
	strings.builder_reset(b)
	// Half start from a whole document, so that the deeper readers are reached.
	switch next(6) {
	case 0: for f in FIXTURES[:6] {strings.write_string(b, f)}
	case 1: strings.write_string(b, FIXTURES[6]); strings.write_string(b, FIXTURES[7])
	case 2: strings.write_string(b, FIXTURES[8])
	}
	for _ in 0 ..< next(20) {
		switch next(5) {
		case 0:
			strings.write_string(b, piece())
		case 1:
			p := piece()
			for _ in 0 ..< next(40) + 1 {strings.write_string(b, p)}
		case 2:
			if len(b.buf) > 0 {b.buf[next(len(b.buf))] = u8(next(256))}
		case 3:
			if len(b.buf) > 0 {
				from := next(len(b.buf))
				remove_range(&b.buf, from, min(len(b.buf), from + next(64) + 1))
			}
		case 4:
			marks := "<>&\"'/=! \n"
			strings.write_byte(b, marks[next(len(marks))])
		}
	}
	if len(b.buf) > MAX_INPUT {resize(&b.buf, MAX_INPUT)}
}

fail :: proc(what: string, round: int, input: string) -> ! {
	fmt.eprintfln("fuzz: %s in input %d (%d bytes): %q", what, round, len(input), input[:min(len(input), 600)])
	os.exit(1)
}

// W7, written independently of the package.
clean :: proc(s: string) -> bool {
	if !utf8.valid_string(s) {return false}
	for r in s {
		if r != '\t' && r != '\n' && (r < 0x20 || (r >= 0x7f && r <= 0x9f) || (r >= 0x202a && r <= 0x202e) ||
		   (r >= 0x2066 && r <= 0x2069) || (r >= 0xe0000 && r <= 0xe007f)) {
			return false
		}
	}
	return true
}

// Everything the readers say about one input, as one string.
observe :: proc(round: int, input: string, out: ^strings.Builder, arena: ^virtual.Arena) {
	a := virtual.arena_allocator(arena)
	text, charset, source, st := web.decode_body(transmute([]u8)input, round % 3 == 0 ? "text/html; charset=shift_jis" : "text/html", a)
	fmt.sbprint(out, st, charset, source)
	if st != .Ok {return}
	if !clean(text) {fail("decoded text is not clean", round, input)}

	e, hst := web.html_to_text(text, "https://page.web.test/a/b", MAX_CHARS, a)
	fmt.sbprint(out, hst, e.truncated, e.work, e.text, e.links, e.title.? or_else "", e.published_at.? or_else "", e.canonical.? or_else "")
	if hst != .Ok {fail("extraction failed", round, input)}
	if e.work > 16 * len(text) + 4096 {fail("too much work", round, input)}
	if utf8.rune_count_in_string(e.text) > MAX_CHARS {fail("too many characters", round, input)}
	if !clean(e.text) || !clean(e.title.? or_else "") || !clean(e.description.? or_else "") {fail("text is not clean", round, input)}
	if len(e.links) > 50 {fail("too many links", round, input)}
	for l in e.links {
		if !clean(l) || len(l) > 4096 {fail("bad link", round, input)}
	}

	o := web.default_options()
	o.max_chars = MAX_CHARS
	r: web.Result
	fst := web.read_feed(text, "https://page.web.test/f", "now", o, &r, a)
	fmt.sbprint(out, fst, r.truncated)
	total := 0
	for x in r.records {
		fmt.sbprint(out, x.url, x.title, x.text, x.published_at.? or_else "")
		total += utf8.rune_count_in_string(x.text)
		if !clean(x.url) || !clean(x.title) || !clean(x.text) {fail("record is not clean", round, input)}
	}
	if total > MAX_CHARS || len(r.records) > o.limit {fail("too many records or characters", round, input)}
}

check :: proc(round: int, input: string, track: ^mem.Tracking_Allocator) {
	first := strings.builder_make(context.temp_allocator)
	second := strings.builder_make(context.temp_allocator)
	for out in ([]^strings.Builder{&first, &second}) {
		arena: virtual.Arena
		{
			context.allocator = mem.tracking_allocator(track)
			observe(round, input, out, &arena)
		}
		virtual.arena_destroy(&arena)
		if len(track.allocation_map) != 0 {fail("leak", round, input)}
		if len(track.bad_free_array) != 0 {fail("bad free", round, input)}
	}
	if strings.to_string(first) != strings.to_string(second) {fail("two runs differ", round, input)}
	free_all(context.temp_allocator)
}

repeated :: proc(part: string, size: int) -> string {
	b := strings.builder_make()
	for len(b.buf) + len(part) <= size {strings.write_string(&b, part)}
	return strings.to_string(b)
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	b := strings.builder_make()
	for round in 0 ..< INPUTS {
		generate(&b)
		check(round, strings.to_string(b), &track)
	}
	MIB :: 1024 * 1024
	attributes := strings.builder_make()
	strings.write_string(&attributes, "<a href=/x")
	for i in 0 ..< 100_000 {fmt.sbprintf(&attributes, " a%d=1", i)}
	strings.write_string(&attributes, ">t</a>")
	big := [?]string {
		repeated("<div>", MIB),
		repeated("<blockquote><ul><li>x", MIB),
		repeated("<table><tr><td>x", MIB),
		repeated("<!--", MIB),
		strings.to_string(attributes),
		repeated("<", MIB),
		repeated("&", MIB),
		strings.concatenate({repeated("<main>", 64 * 6), repeated("some text ", MIB)}),
	}
	for input, i in big {check(INPUTS + i, input, &track)}
	fmt.printfln("fuzz: %d inputs and %d large ones passed (seed %d)", INPUTS, len(big), SEED)
}
