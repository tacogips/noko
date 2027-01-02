#+test
package connector_web

import "base:runtime"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
page :: proc(t: ^testing.T, input: string, arena: ^virtual.Arena, chars := 200_000, loc := #caller_location) -> Extract {
	e, st := html_to_text(input, "https://page.web.test/", chars, virtual.arena_allocator(arena))
	testing.expect_value(t, st, Status.Ok, loc)
	return e
}

@(private = "file")
maybe :: proc(m: Maybe(string)) -> string {
	s, ok := m.?
	return ok ? s : "<nil>"
}

@(test)
url_admission :: proc(t: ^testing.T) {
	Row :: struct {
		raw, want: string,
		st:        Status,
	}
	long := strings.concatenate({"https://h.test/", strings.repeat("a", 4096, context.temp_allocator)}, context.temp_allocator)
	for row in ([]Row {
		{"https://h.test", "https://h.test/", .Ok},
		{"HTTP://H.Test:80/a?b#c", "https://h.test/a?b", .Ok},
		{"https://h.test:443?x", "https://h.test/?x", .Ok},
		{"https://h.test/\u00e9%zz%41", "https://h.test/%C3%A9%25zz%41", .Ok},
		{"file:///etc/passwd", "", .Refused_Url},
		{"ftp://h.test/", "", .Refused_Url},
		{"https:h.test", "", .Refused_Url},
		{"https://u@h.test/", "", .Refused_Url},
		{"https://h.test:8443/", "", .Refused_Url},
		{"http://h.test:443/", "", .Refused_Url},
		{"https://h.test:80/", "", .Refused_Url},
		{"https://h .test/", "", .Refused_Url},
		{"https://h.test\\a", "", .Refused_Url},
		{"https://h.test/\x7f", "", .Refused_Url},
		{"https://-h.test/", "", .Refused_Url},
		{"https://h-.test/", "", .Refused_Url},
		{"https://h..test/", "", .Refused_Url},
		{"https://h_a.test/", "", .Refused_Url},
		{"https://\u65e5.test/", "", .Refused_Url},
		{long, "", .Refused_Url},
		{"https://127.0.0.1/", "", .Host_Refused},
		{"https://[::1]/", "", .Host_Refused},
		{"https://2130706433/", "", .Host_Refused},
		{"https://0x7f000001/", "", .Host_Refused},
		{"https://127.1/", "", .Host_Refused},
		{"https://h.0X1f/", "", .Host_Refused},
	}) {
		got, st := admit_url(row.raw, context.temp_allocator)
		testing.expectf(t, st == row.st && got == row.want, "%q: got %q %v", row.raw, got, st)
	}
	free_all(context.temp_allocator)
}

@(test)
url_join :: proc(t: ^testing.T) {
	base := "https://h.test/a/b?q"
	for row in ([][2]string {
		{"c", "https://h.test/a/c"},
		{"../c", "https://h.test/c"},
		{"?x", "https://h.test/a/b?x"},
		{"//o.test/z", "https://o.test/z"},
		{"../../../c", "https://h.test/c"},
		{"", "https://h.test/a/b?q"},
		{"#f", "https://h.test/a/b?q"},
		{".", "https://h.test/a/"},
		{"./d/./e/..", "https://h.test/a/d/"},
		{" \tne\nxt.html ", "https://h.test/a/next.html"},
		{"a b", "https://h.test/a/a%20b"},
		{"HTTP://o.test", "http://o.test/"},
		{"/x?y#z", "https://h.test/x?y"},
	}) {
		got, ok := join_url(base, row[0], context.temp_allocator)
		testing.expectf(t, ok && got == row[1], "%q: got %q %v", row[0], got, ok)
	}
	for bad in ([]string{"javascript:x", "mailto:x", "ftp://o.test/", "https:c", "//u@o.test/", "//", "a\x01", "a\\b"}) {
		_, ok := join_url(base, bad, context.temp_allocator)
		testing.expectf(t, !ok, "%q was joined", bad)
	}
	_, long := join_url(base, strings.repeat("a", 4090, context.temp_allocator), context.temp_allocator)
	testing.expect(t, !long)
	free_all(context.temp_allocator)
}

@(test)
charset_choice :: proc(t: ^testing.T) {
	Row :: struct {
		body, content_type, charset, source: string,
	}
	for row in ([]Row {
		{"\xef\xbb\xbfa", "text/html; charset=shift_jis", "utf-8", "bom"},
		{"\xff\xfea\x00", "", "utf-16le", "bom"},
		{"\xfe\xff\x00a", "", "utf-16be", "bom"},
		{"<meta charset=euc-jp>", "text/html; charset=\"Shift_JIS\"", "shift_jis", "header"},
		{"a", "text/html; x=y; Charset=UTF8", "utf-8", "header"},
		{"<meta charset=\"sjis\">", "text/html", "shift_jis", "meta"},
		{"<meta http-equiv=content-type content=\"text/html; charset=EUC-JP\">", "text/html", "euc-jp", "meta"},
		{"<meta charset=utf-16>", "text/html; charset=nonsense", "utf-8", "meta"},
		{"<!-- <meta charset=sjis> -->a", "text/html", "utf-8", "default"},
		{"<?xml version=\"1.0\" encoding=\"EUC-JP\"?><a/>", "application/xml", "euc-jp", "meta"},
		{"<meta charset=sjis>", "text/plain", "utf-8", "default"},
		{"caf\xe9", "text/html; charset=utf-16le", "windows-1252", "default"},
		{"a", "", "utf-8", "default"},
	}) {
		text, charset, source, st := decode_body(transmute([]u8)row.body, row.content_type, context.temp_allocator)
		testing.expectf(t, st == .Ok && charset == row.charset && source == row.source, "%q %q: %v %q %q %q", row.body, row.content_type, st, charset, source, text)
	}
	free_all(context.temp_allocator)
}

@(test)
charset_decode :: proc(t: ^testing.T) {
	Row :: struct {
		body, label, want: string,
	}
	for row in ([]Row {
		{"\x93\xfa\x96\x7b\x8c\xea", "shift_jis", "\u65e5\u672c\u8a9e"},
		{"\xc6\xfc\xcb\xdc\xb8\xec", "euc-jp", "\u65e5\u672c\u8a9e"},
		{"\x1b$BF|K\\8l\x1b(B", "iso-2022-jp", "\u65e5\u672c\u8a9e"},
		{"\x81\x60\\", "shift_jis", "\uff5e\\"},
		{"\x93\xfa\x81", "shift_jis", "\u65e5\ufffd"},
		{"a\xff b", "euc-jp", "a\ufffd b"},
		{"a\x80\x93\x9f\xe9", "windows-1252", "a\u20ac\u201c\u0178\u00e9"},
		{"a\xffb\xe6\x97", "utf-8", "a\ufffdb\ufffd\ufffd"},
		{"\xb0\xa1", "euc-kr", "\uac00"},
		{"\xc0\xc1", "koi8-r", "\u044e\u0430"},
		{"\xfe\xff\x65\xe5", "", "\u65e5"},
		{"\xff\xfe\xe5\x65\x41", "", "\u65e5\ufffd"},
	}) {
		content_type := row.label == "" ? "" : strings.concatenate({"text/plain; charset=", row.label}, context.temp_allocator)
		text, _, _, st := decode_body(transmute([]u8)row.body, content_type, context.temp_allocator)
		testing.expectf(t, st == .Ok && text == row.want, "%q %s: %v %q", row.body, row.label, st, text)
	}
	decode_releases_what_it_allocates(t)
	free_all(context.temp_allocator)
}

// Records every allocation, so that a release with another size or of an unknown
// pointer is counted. Refuses every request after the first `limit`.
@(private = "file")
Sized :: struct {
	inner: runtime.Allocator,
	ptrs:  [16]rawptr,
	sizes: [16]int,
	live:  int,
	wrong: int,
	seen:  int,
	limit: int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Sized)(data) // lifetime: the test's, which outlives every use of the allocator
	at := -1
	for i in 0 ..< s.live {
		if old_memory != nil && s.ptrs[i] == old_memory {at = i}
	}
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.seen += 1
		if s.seen > s.limit {return nil, .Out_Of_Memory}
	}
	got, err := s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {return got, err}
	#partial switch mode {
	case .Free:
		if old_memory == nil {break}
		if at < 0 {
			s.wrong += 1
			break
		}
		if s.sizes[at] != old_size {s.wrong += 1}
		s.live -= 1
		s.ptrs[at], s.sizes[at] = s.ptrs[s.live], s.sizes[s.live]
	case .Alloc, .Alloc_Non_Zeroed:
		if len(got) == 0 {break}
		if s.live == len(s.ptrs) {
			s.wrong += 1
			break
		}
		s.ptrs[s.live], s.sizes[s.live] = raw_data(got), size
		s.live += 1
	case .Resize, .Resize_Non_Zeroed:
		if at < 0 || s.sizes[at] != old_size {
			s.wrong += 1
			break
		}
		s.ptrs[at], s.sizes[at] = raw_data(got), size
	}
	return got, err
}

// Scratch comes from context.allocator and the text from the given allocator; each
// sees every byte it gave released, with the size it gave.
@(private = "file")
decode_releases_what_it_allocates :: proc(t: ^testing.T) {
	euros := strings.repeat("\x80", 100, context.temp_allocator)
	Row :: struct {
		body, content_type, want: string,
	}
	for row in ([]Row {
		{"a", "text/plain; charset=windows-1252", "a"},
		{"\x93\xfa", "text/plain; charset=shift_jis", "\u65e5"},
		{"", "text/plain", ""},
		{"\x01\x02", "text/plain; charset=shift_jis", ""}, // every character is filtered
		{"abc", "text/plain", "abc"},
		{euros, "text/plain; charset=windows-1252", strings.repeat("\u20ac", 100, context.temp_allocator)},
	}) {
		body := strings.clone(row.body, context.temp_allocator)
		// Refusing the first, the second and no allocation of each side.
		for scratch_limit in ([]int{0, 1, max(int)}) {
			for result_limit in ([]int{0, max(int)}) {
				scratch := Sized{inner = context.allocator, limit = scratch_limit}
				result := Sized{inner = context.allocator, limit = result_limit}
				into := runtime.Allocator{sized_proc, &result}
				text: string
				st: Status
				{
					context.allocator = runtime.Allocator{sized_proc, &scratch}
					text, _, _, st = decode_body(transmute([]u8)body, row.content_type, into)
				}
				testing.expectf(t, scratch.live == 0 && scratch.wrong == 0, "%q %d/%d: %d scratch live, %d wrong", row.content_type, scratch_limit, result_limit, scratch.live, scratch.wrong)
				refused := scratch.seen > scratch_limit || result.seen > result_limit
				testing.expectf(t, st == (refused ? Status.Memory : .Ok), "%q %d/%d: %v", row.content_type, scratch_limit, result_limit, st)
				testing.expect_value(t, text, "" if refused else row.want)
				testing.expect_value(t, result.live, 1 if len(text) > 0 else 0)
				delete(text, into)
				testing.expectf(t, result.live == 0 && result.wrong == 0, "%q: %d result live, %d wrong", row.content_type, result.live, result.wrong)
				testing.expect_value(t, body, row.body)
			}
		}
	}
}

@(test)
text_is_clean :: proc(t: ^testing.T) {
	dirty := "a\x00\x01\t\r\nb\rc\x1b\x7f\u0085\u009f\u202a\u202e\u2066\u2069\U000e0041\U000e007fd\u00e9\u2065"
	got, st := clean_text(dirty, context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, got, "a\t\nb\ncd\u00e9\u2065")

	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	e := page(t, "<title>t&#x202E;x&#1;</title><p>a&#x202E;b&#xE0041;c&#1;d&#13;&#10;e <a href=\"/&#x202e;x\">l</a></p>", &arena)
	testing.expect_value(t, maybe(e.title), "tx")
	for r in e.text {testing.expectf(t, allowed_rune(r), "rune %x in %q", r, e.text)}
	testing.expect(t, strings.has_prefix(e.text, "abcd e [l]("))
	free_all(context.temp_allocator)
}

@(private = "file")
FIXTURE :: `<!doctype html><html><head><title>Fixture &amp; title</title>
<meta property="article:published_time" content="2026-01-02T03:04:05Z">
<link rel="canonical" href="/canon"><style>.x{color:red}</style></head>
<body><script>var s = "</p>SCRIPT_TEXT";</script>
<h1>Top   heading</h1><p>First <b>para</b>graph with <a href="/a?x=1&amp;y=2">a link</a>.</p>
<h2>List</h2><ul><li>one<li>two<ul><li>inner</ul></li></ul><ol start="3"><li>three</li><li>four</li></ol>
<table><tr><th>K</th><th>V</th></tr><tr><td>a|b</td><td>1 <br> 2</td></tr></table>
<pre><code>if a &lt; b {
  go()
}</code></pre>
<p>Use <code>x = 1</code>.</p><blockquote><p>quoted</p></blockquote>
<p style="display:none">HIDDEN_TEXT</p><noscript>NOSCRIPT_TEXT</noscript></body></html>`

@(private = "file")
FIXTURE_TEXT :: "# Top heading\n\nFirst paragraph with [a link](https://page.web.test/a?x=1&y=2).\n\n## List\n\n- one\n- two\n  - inner\n\n3. three\n4. four\n\n| K | V |\n| --- | --- |\n| a\\|b | 1 2 |\n\n```\nif a < b {\n  go()\n}\n```\n\nUse `x = 1`.\n\n> quoted"

@(test)
html_fixture :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	e := page(t, FIXTURE, &arena)
	testing.expect_value(t, e.text, FIXTURE_TEXT)
	testing.expect_value(t, maybe(e.title), "Fixture & title")
	testing.expect_value(t, maybe(e.published_at), "2026-01-02T03:04:05Z")
	testing.expect_value(t, maybe(e.canonical), "https://page.web.test/canon")
	testing.expect_value(t, len(e.links), 1)
	testing.expect(t, !e.truncated)
}

@(test)
html_broken :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	for row in ([][2]string {
		{"a < b <= c <3 </ d", "a < b <= c <3 </ d"},
		{"a<!-->b<!--x-->c<!unfinished", "abc"},
		{"a<!-- never closed <p>b", "a"},
		{"a<p title='x>y'>b", "a\n\nb"},
		{"a<p title=\"never>b", "a"},
		{"a<p", "a"},
		{"<p>a</div></ul></table></li></pre></code></a></blockquote></h1>b", "a\nb"},
		{"<a href=x href=y>t</a>", "[t](https://page.web.test/x)"},
		{"<a href='javascript:alert(1)'>t</a> <a>u</a>", "t u"},
		{"<a href=x></a>y", "y"},
		{"<a href=/x><div>card</div></a>after", "[card](https://page.web.test/x)\nafter"},
		{"&amp &amp; &nosuch; &#x41;&#0;", "& & &nosuch; A\ufffd"},
		{"<a href='/x?a=1&copy=2'>q</a>", "[q](https://page.web.test/x?a=1&copy=2)"},
		{"<h2>a<p>b</h2>c", "## a b\n\nc"},
		{"<ul><li>a</ul></ul><li>b", "- a\n\n- b"},
		{"<img alt=' a  pic '><img alt='  '><img>", "[image: a pic]"},
		{"a<br>b<br><br><br>c<hr>d", "a\nb\n\nc\n\n---\n\nd"},
		{"<blockquote><p>a</p><p>b</p></blockquote>", "> a\n>\n> b"},
		{"<pre>\n\nx\n</pre>", "```\n\nx\n```"},
		{"<ul><li>a<p>b</ul>", "- a\n\n  b"},
		{"<base href='https://o.test/d/'><a href=e>f</a>", "[f](https://o.test/d/e)"},
	}) {
		e := page(t, row[0], &arena)
		testing.expectf(t, e.text == row[1], "%q: got %q", row[0], e.text)
		testing.expect(t, e.work <= 16 * len(row[0]) + 4096)
	}
}

@(test)
html_hidden :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	for row in ([][2]string {
		{"a<script>X</script>b<style>X</style>c<!--X-->d", "abcd"},
		{"a<SCRIPT type=x>X</p></ScRiPt >b", "ab"},
		{"a<script>X", "a"},
		{"a<iframe>X</iframe><noembed>X</noembed><noframes>X</noframes><xmp>X</xmp><textarea>X</textarea>b", "ab"},
		{"a<svg><svg/><title>X</title><svg>X</svg>X</svg>b", "ab"},
		{"a<svg/>b", "ab"},
		{"a<noscript>X</noscript><template>X</template><select><option>X</select><object>X</object>b", "ab"},
		{"a<div hidden><div>X</div><p>X</p></div>b", "ab"},
		{"a<span aria-hidden=TRUE>X</span><span aria-hidden=false>b</span>", "ab"},
		{"a<i style='color: red; Display : None'>X</i><i style=\"visibility:hidden\">X</i>b", "ab"},
		{"<p hidden>X<p>a", "a"},
		{"<p hidden>X<div>a</div>", "a"},
		{"a<div hidden>X<p>X", "a"},
		{"a<br hidden><img hidden alt=X><input hidden>b", "ab"},
		{"<a href=/y hidden>X</a>a", "a"},
	}) {
		e := page(t, row[0], &arena)
		testing.expectf(t, e.text == row[1], "%q: got %q", row[0], e.text)
		testing.expect_value(t, len(e.links), 0)
	}
	title := page(t, "<svg><title>X</title></svg><title>a</title><title>b</title>", &arena)
	testing.expect_value(t, maybe(title.title), "a")
}

@(test)
html_regions :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	long := "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890"
	short := "01234567890123456789012345678901234567890123456789"
	join :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}
	for row in ([][2]string {
		{join("<nav>menu</nav><main><div></div>", long, "</main><footer>f</footer>"), long},
		{join("<nav>menu</nav><main>", short, "</main>"), join("menu\n\n", short)},
		{join("<main>", long, long, "</main><article>", long, "</article>"), long},
		{join("<div role=main><div>", long, "</div>tail</div>after"), join(long, "\ntail")},
		{join("<article>", short, short, "</article><article>", long, long, "</article>"), join(long, long)},
		{join("menu<main>", long), long},
	}) {
		e := page(t, row[0], &arena)
		testing.expectf(t, e.text == row[1], "%q: got %q", row[0], e.text)
	}
	free_all(context.temp_allocator)
}

@(test)
html_tables :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	for row in ([][2]string {
		{"<table><tr><td></td><td>b</td></tr></table>", "|  | b |"},
		{"<table><td><div>a</div><p>b</p></td></table>", "| a b |"},
		{"<table><tr><th>h<tr><td>a<td>b</table>x", "| h |\n| --- |\n| a | b |\n\nx"},
		{"<table><tr><td><h1>T</h1></td></tr><tr><td>b</td></tr></table>", "# T\n\nb"},
		{"<table><tr><td><table><tr><td>a</td><td>b</td></tr></table></td></tr><tr><td>c</td></tr></table>", "| a | b |\n\nc"},
		{"<table><tr><td><ul><li>a</ul></td></tr></table>", "- a"},
		{"<table></table><td>a</td></tr>", "a"},
	}) {
		e := page(t, row[0], &arena)
		testing.expectf(t, e.text == row[1], "%q: got %q", row[0], e.text)
	}
}

@(test)
html_limits :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	whole := page(t, "<p>\u65e5\u672c\u8a9e</p>", &arena, 3)
	testing.expect_value(t, whole.text, "\u65e5\u672c\u8a9e")
	testing.expect(t, !whole.truncated)
	short := page(t, "<p>\u65e5\u672c\u8a9e</p>", &arena, 2)
	testing.expect_value(t, short.text, "\u65e5\u672c")
	testing.expect(t, short.truncated)

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for i in 0 ..< 51 {
		strings.write_string(&b, "<a href=/")
		strings.write_int(&b, i)
		strings.write_string(&b, ">x</a><a href=/0>y</a>")
		if i == 49 {
			e := page(t, strings.to_string(b), &arena)
			testing.expect_value(t, len(e.links), 50)
			testing.expect(t, !e.truncated)
		}
	}
	over := page(t, strings.to_string(b), &arena)
	testing.expect_value(t, len(over.links), 50)
	testing.expect(t, over.truncated)

	strings.builder_reset(&b)
	for _ in 0 ..< 400_001 {strings.write_string(&b, "<i>")}
	tags := page(t, strings.concatenate({strings.to_string(b), "late"}, context.temp_allocator), &arena)
	testing.expect_value(t, tags.text, "")
	testing.expect(t, tags.truncated)

	strings.builder_reset(&b)
	for _ in 0 ..< 3 * 1024 * 1024 {strings.write_byte(&b, 'a')}
	big := page(t, strings.to_string(b), &arena, 10)
	testing.expect(t, big.truncated && len(big.text) == 10)

	strings.builder_reset(&b)
	for _ in 0 ..< 100_000 {strings.write_string(&b, "<div><ul><li><blockquote><table><tr><td><a role=main>")}
	deep := strings.to_string(b)
	e := page(t, deep, &arena)
	testing.expect(t, e.work <= 16 * len(deep) + 4096)
	free_all(context.temp_allocator)
}

@(private = "file")
feed :: proc(t: ^testing.T, input: string, o: Options, arena: ^virtual.Arena) -> (Result, Status) {
	r: Result
	st := read_feed(input, "https://page.web.test/f/x.xml", "now", o, &r, virtual.arena_allocator(arena))
	return r, st
}

@(private = "file")
RSS :: `<?xml version="1.0"?><rss version="2.0"><channel><title>C</title><atom:link href="https://page.web.test/self"/>
<item><title>Old &amp; one</title><link>/one</link><pubDate>Fri, 02 Jan 2026 12:04:05 +0900</pubDate><description>&lt;p&gt;first &lt;b&gt;text&lt;/b&gt;&lt;/p&gt;</description></item>
<item><title>Undated</title><link>two</link><description>d</description></item>
<item><title>New</title><link>https://o.test/three</link><dc:date>2026-03-01T00:00:00Z</dc:date><description>short</description><content:encoded><![CDATA[<h1>Full</h1>]]></content:encoded></item>
<item><title>Old again</title><link>/one</link><pubDate>Thu, 01 Jan 2026 00:00:00 GMT</pubDate></item>
<item><title>No link</title></item><item><title>Bad link</title><link>javascript:x</link></item></channel></rss>`

@(private = "file")
ATOM :: `<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>A</title><link rel="self" href="/no"/><link rel="alternate" href="/yes"/>
<updated>2026-02-01T00:00:00+01:00</updated><content type="xhtml"><div>one<p>two <b>three</b></p></div></content></entry>
<entry><title>B</title><link rel="related" href="/rel"/><summary>s &amp;lt; t</summary></entry></feed>`

@(test)
feed_formats :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	r, st := feed(t, RSS, default_options(), &arena)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, len(r.records), 3)
	testing.expect(t, !r.truncated)
	if len(r.records) == 3 {
		a, b, c := r.records[0], r.records[1], r.records[2]
		testing.expect_value(t, a.url, "https://o.test/three")
		testing.expect_value(t, a.text, "# Full")
		testing.expect_value(t, a.content_scope, "feed-content")
		testing.expect_value(t, maybe(a.published_at), "2026-03-01T00:00:00Z")
		testing.expect_value(t, b.url, "https://page.web.test/one")
		testing.expect_value(t, b.identity, b.url)
		testing.expect_value(t, b.title, "Old & one")
		testing.expect_value(t, b.text, "first text")
		testing.expect_value(t, b.content_scope, "feed-excerpt")
		testing.expect_value(t, maybe(b.published_at), "2026-01-02T03:04:05Z")
		testing.expect_value(t, b.fetched_at, "now")
		testing.expect_value(t, c.url, "https://page.web.test/f/two")
		testing.expect_value(t, maybe(c.published_at), "<nil>")
	}
	o := default_options()
	o.since = time.unix(1767323045, 0) // 2026-01-02T03:04:05Z
	o.until = time.unix(1772323200, 0) // 2026-03-01T00:00:00Z
	window, _ := feed(t, RSS, o, &arena)
	testing.expect_value(t, len(window.records), 1)
	testing.expect(t, !window.truncated)
	o = default_options()
	o.limit = 2
	limited, _ := feed(t, RSS, o, &arena)
	testing.expect(t, len(limited.records) == 2 && limited.truncated)
	o = default_options()
	o.max_chars = 8
	chars, _ := feed(t, RSS, o, &arena)
	testing.expect(t, chars.truncated)
	if len(chars.records) == 3 {
		testing.expect_value(t, chars.records[0].text, "# Full")
		testing.expect_value(t, chars.records[1].text, "fi")
		testing.expect_value(t, chars.records[2].text, "")
	}

	atom, ast := feed(t, ATOM, default_options(), &arena)
	testing.expect_value(t, ast, Status.Ok)
	testing.expect_value(t, len(atom.records), 2)
	if len(atom.records) == 2 {
		testing.expect_value(t, atom.records[0].url, "https://page.web.test/yes")
		testing.expect_value(t, atom.records[0].text, "one two three")
		testing.expect_value(t, maybe(atom.records[0].published_at), "2026-01-31T23:00:00Z")
		testing.expect_value(t, atom.records[1].url, "https://page.web.test/rel")
		testing.expect_value(t, atom.records[1].text, "s < t")
	}
	rdf, rst := feed(t, `<rdf:RDF xmlns:rdf="r"><channel/><item><title>R</title><link>/r</link></item></rdf:RDF>`, default_options(), &arena)
	testing.expect(t, rst == .Ok && len(rdf.records) == 1)
}

@(test)
feed_refused :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	for bad in ([]string {
		`<!DOCTYPE rss><rss/>`,
		`<!DOCTYPE rss [<!ENTITY x SYSTEM "file:///etc/passwd">]><rss><channel><item><link>&x;</link></item></channel></rss>`,
		`<!DOCTYPE rss SYSTEM "https://page.web.test/x.dtd"><rss><channel/></rss>`,
		`<rss>&foo;</rss>`,
		`<rss><channel></rss>`,
		`<rss`,
		``,
		`<html><body/></html>`,
	}) {
		_, st := feed(t, bad, default_options(), &arena)
		testing.expectf(t, st == .Invalid_Feed, "%q: %v", bad, st)
	}
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "<rss>")
	for _ in 0 ..< 200_000 {strings.write_string(&b, "<a/>")}
	strings.write_string(&b, "</rss>")
	_, st := feed(t, strings.to_string(b), default_options(), &arena)
	testing.expect_value(t, st, Status.Too_Large)

	strings.builder_reset(&b)
	strings.write_string(&b, "<rss><channel><item><link>/d</link><description>")
	for _ in 0 ..< 100 {strings.write_string(&b, "<a>")}
	strings.write_string(&b, "deep")
	for _ in 0 ..< 100 {strings.write_string(&b, "</a>")}
	strings.write_string(&b, "</description></item></channel></rss>")
	deep, dst := feed(t, strings.to_string(b), default_options(), &arena)
	testing.expect(t, dst == .Ok && deep.truncated)

	strings.builder_reset(&b)
	strings.write_string(&b, "<rss><channel>")
	for i in 0 ..< 1001 {
		strings.write_string(&b, "<item><link>/")
		strings.write_int(&b, i)
		strings.write_string(&b, "</link></item>")
	}
	strings.write_string(&b, "</channel></rss>")
	o := default_options()
	o.limit = 200
	many, mst := feed(t, strings.to_string(b), o, &arena)
	testing.expect(t, mst == .Ok && len(many.records) == 200 && many.truncated)
}

@(test)
dates :: proc(t: ^testing.T) {
	for row in ([][2]string {
		{"Fri, 02 Jan 2026 12:04:05 +0900", "2026-01-02T03:04:05Z"},
		{"2 Jan 26 03:04 GMT", "2026-01-02T03:04:00Z"},
		{"02 Jan 99 03:04:05 EST", "1999-01-02T08:04:05Z"},
		{"Fri, 02 Jan 2026 03:04:05 PDT", "2026-01-02T10:04:05Z"},
		{"2026-01-02T03:04:05Z", "2026-01-02T03:04:05Z"},
		{"2026-01-02 03:04:05.123-02:30", "2026-01-02T05:34:05Z"},
		{"2024-02-29t00:00:00z", "2024-02-29T00:00:00Z"},
		{"1969-12-31T23:59:59Z", "1969-12-31T23:59:59Z"},
	}) {
		v, ok := parse_date(row[0])
		testing.expectf(t, ok, "%q refused", row[0])
		testing.expect_value(t, format_time(v, context.temp_allocator), row[1])
	}
	for bad in ([]string {
		"", "2026-01-02", "2026-02-29T00:00:00Z", "2026-13-01T00:00:00Z", "2026-01-02T24:00:00Z", "2026-01-02T03:04:05",
		"2026-01-02T03:04:05+0900", "2026-01-02T03:04:05.Z", "02 Jan 2026 03:04:05 XYZ", "02 Foo 2026 03:04:05 GMT",
		"32 Jan 2026 03:04:05 GMT", "02 Jan 126 03:04:05 GMT", "yesterday", "0000-01-01T00:00:00Z",
	}) {
		_, ok := parse_date(bad)
		testing.expectf(t, !ok, "%q accepted", bad)
	}
	free_all(context.temp_allocator)
}

// gzip of "a" repeated, made here so that no binary fixture is needed: one
// stored block, then the CRC and the length.
@(private = "file")
gzip_of :: proc(n: int, allocator := context.temp_allocator) -> []u8 {
	data := make([]u8, n, allocator)
	for &c in data {c = 'a'}
	crc := ~u32(0)
	for c in data {
		crc ~= u32(c)
		for _ in 0 ..< 8 {crc = (crc >> 1) ~ (0xedb88320 & (~(crc & 1) + 1))}
	}
	crc = ~crc
	out := make([dynamic]u8, allocator)
	append(&out, 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff)
	append(&out, 1, u8(n), u8(n >> 8), ~u8(n), ~u8(n >> 8))
	append(&out, ..data)
	for i in 0 ..< 4 {append(&out, u8(crc >> uint(8 * i)))}
	for i in 0 ..< 4 {append(&out, u8(u32(n) >> uint(8 * i)))}
	return out[:]
}

@(test)
gzip_bounds :: proc(t: ^testing.T) {
	data := gzip_of(1000)
	out, st := inflate(data, 1000)
	testing.expect(t, st == .Ok && len(out) == 1000 && out[999] == 'a')
	delete(out)
	_, over := inflate(data, 999)
	testing.expect_value(t, over, Status.Too_Large)
	data[len(data) - 8] ~= 1
	_, crc := inflate(data, 1000)
	testing.expect_value(t, crc, Status.Encoding)
	_, cut_short := inflate(data[:len(data) / 2], 1000)
	testing.expect_value(t, cut_short, Status.Encoding)
	_, other := inflate(transmute([]u8)string("plain"), 1000)
	testing.expect_value(t, other, Status.Encoding)
	free_all(context.temp_allocator)
}

@(test)
arguments :: proc(t: ^testing.T) {
	c, ok := parse_arguments({"fetch", "u", "--text", "--max-chars", "1", "--max-bytes", "8000000", "--timeout", "120", "--redirects", "0"})
	testing.expect(t, ok && c.url == "u" && c.text && !c.options.feed_only)
	testing.expect_value(t, c.options.max_chars, 1)
	testing.expect_value(t, c.options.max_bytes, 8_000_000)
	testing.expect_value(t, c.options.timeout, 120 * time.Second)
	testing.expect_value(t, c.options.redirects, 0)
	f, fok := parse_arguments({"feed", "--limit", "200", "u", "--since", "2026-01-01T00:00:00Z", "--until", "2026-01-02T00:00:00Z"})
	testing.expect(t, fok && f.options.feed_only && f.options.limit == 200)
	d, dok := parse_arguments({"fetch", "u"})
	testing.expect(t, dok && d.options.max_bytes == 2_000_000 && d.options.max_chars == 20_000 && d.options.redirects == 10 &&
		d.options.timeout == 20 * time.Second)
	for action in ([]string{"collect", "read", "stop"}) {
		x, accepted := parse_arguments({action, "https://page.web.test/news/", "--key", "test_key-1"})
		testing.expect(t, accepted && x.action != .None && x.key == "test_key-1")
	}
	collection_allocation_failures(t)
	strategy_allocation_failures(t)
	h, hok := parse_arguments({"--help"})
	testing.expect(t, hok && h.help)
	for bad in ([][]string {
		{}, {"fetch"}, {"feed"}, {"collect"}, {"read", "https://x.test/", "--key", "../x"},
		{"stop", "https://x.test/", "--key", "UPPER"}, {"collect", "https://x.test/", "--key", "a", "--key", "b"}, {"get", "u"}, {"fetch", "u", "v"}, {"fetch", "u", "--nope"}, {"fetch", "u", "--text", "--text"},
		{"fetch", "u", "--text", "--raw"}, {"feed", "u", "--raw"}, {"fetch", "u", "--limit", "1"},
		{"fetch", "u", "--since", "2026-01-01T00:00:00Z"}, {"fetch", "u", "--max-chars"}, {"fetch", "u", "--max-chars", "0"},
		{"fetch", "u", "--max-chars", "200001"}, {"fetch", "u", "--max-bytes", "8000001"}, {"fetch", "u", "--timeout", "0"},
		{"fetch", "u", "--timeout", "121"}, {"fetch", "u", "--redirects", "11"}, {"fetch", "u", "--redirects", "-1"},
		{"feed", "u", "--limit", "201"}, {"feed", "u", "--since", "x"},
		{"feed", "u", "--since", "2026-01-02T00:00:00Z", "--until", "2026-01-02T00:00:00Z"}, {"--help", "x"},
	}) {
		_, good := parse_arguments(bad)
		testing.expectf(t, !good, "%v accepted", bad)
	}
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	testing.expect_value(t, run(nil, {"fetch"}, &out), 2)
	testing.expect_value(t, strings.to_string(out), "{\"ok\":false,\"status\":\"usage\"}\n")
	strings.builder_reset(&out)
	render_failure(&out, .Http_Status, 404)
	testing.expect_value(t, strings.to_string(out), "{\"ok\":false,\"status\":\"http_status\",\"http_status\":404}\n")
	free_all(context.temp_allocator)
}
