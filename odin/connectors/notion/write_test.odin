#+test
package connector_notion

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import transport "../transport"

@(private = "file")
ID :: "00000000-0000-4000-8000-000000000001"

@(private = "file")
planned :: proc(t: ^testing.T, name, input, path, body: string, loc := #caller_location) {
	op, found := write_find(name)
	testing.expect(t, found, name, loc = loc)
	p: Write_Plan
	defer write_close(&p)
	f := write_open(&p, op, input)
	testing.expect_value(t, f.status, Status.Ok, loc = loc)
	testing.expect_value(t, p.path, path, loc = loc)
	testing.expect_value(t, p.body, body, loc = loc)
}

@(test)
write_plans :: proc(t: ^testing.T) {
	planned(t, "createPage", `{"properties":{}}`, "pages", `{"properties":{}}`)
	planned(t, "createPage", "", "pages", `{}`)
	planned(t, "updatePage", `{"a":100000000000000000000,"pageId":"` + ID + `","b":[]}`, "pages/" + ID, `{"a":100000000000000000000,"b":[]}`)
	planned(t, "archivePage", `{"pageId":"` + ID + `"}`, "pages/" + ID, `{"in_trash":true}`)
	planned(t, "restorePage", `{"pageId":"` + ID + `"}`, "pages/" + ID, `{"in_trash":false}`)
	planned(t, "appendBlocks", `{"blockId":"` + ID + `","children":[]}`, "blocks/" + ID + "/children", `{"children":[]}`)
	planned(t, "updateBlock", `{"paragraph":{},"blockId":"` + ID + `"}`, "blocks/" + ID, `{"paragraph":{}}`)
	planned(t, "deleteBlock", `{"blockId":"` + ID + `"}`, "blocks/" + ID, "")
	planned(t, "updateMarkdown", `{"pageId":"` + ID + `","type":"x"}`, "pages/" + ID + "/markdown", `{"type":"x"}`)
	planned(t, "createFileUpload", `{"mode":"single_part"}`, "file_uploads", `{"mode":"single_part"}`)
	planned(t, "createAttachmentUpload", `{}`, "file_uploads", `{}`)
}

@(private = "file")
refused :: proc(t: ^testing.T, name, input, argument: string, loc := #caller_location) {
	op, found := write_find(name)
	testing.expect(t, found, name, loc = loc)
	p: Write_Plan
	defer write_close(&p)
	f := write_open(&p, op, input)
	testing.expect_value(t, f.status, Status.Invalid_Argument, loc = loc)
	testing.expect_value(t, f.argument, argument, loc = loc)
	testing.expect(t, !p.open, loc = loc)
}

@(private = "file")
accepted :: proc(t: ^testing.T, name, input: string, loc := #caller_location) {
	op, _ := write_find(name)
	p: Write_Plan
	defer write_close(&p)
	testing.expect_value(t, write_open(&p, op, input).status, Status.Ok, loc = loc)
}

// {"parentId":ID,"path":[n copies of a title]}
@(private = "file")
ensure :: proc(n: int, title := "t") -> string {
	parts := make([]string, n, context.temp_allocator)
	for &p in parts {p = strings.concatenate({`"`, title, `"`}, context.temp_allocator)}
	return strings.concatenate({`{"parentId":"`, ID, `","path":[`, strings.join(parts, ",", context.temp_allocator), `]}`}, context.temp_allocator)
}

@(test)
write_refusals :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	refused(t, "updatePage", `{}`, "pageId")
	refused(t, "updatePage", `{"pageId":1}`, "pageId")
	refused(t, "updatePage", `{"pageId":"x"}`, "pageId")
	refused(t, "updatePage", `{"pageId":null}`, "pageId")
	refused(t, "updatePage", `{"pageId":"` + ID + `","pageId":"` + ID + `"}`, "input")
	refused(t, "archivePage", `{"pageId":"` + ID + `","x":1}`, "argument")
	refused(t, "deleteBlock", `{"blockId":"` + ID + `","x":1}`, "argument")
	refused(t, "publishPage", `{"children":[],"parentId":"` + ID + `","title":"T","position":{}}`, "argument")
	refused(t, "publishPage", `{"children":[],"pageId":"` + ID + `","title":"T"}`, "argument")
	refused(t, "publishPage", `{"children":[],"parentId":"` + ID + `"}`, "title")
	refused(t, "publishPage", `{"children":[],"parentId":"` + ID + `","title":""}`, "title")
	refused(t, "publishPage", `{"children":{},"pageId":"` + ID + `"}`, "children")
	refused(t, "publishPage", `{"pageId":"` + ID + `"}`, "children")
	ten := strings.repeat(`"t",`, 9, context.temp_allocator)
	with_path := strings.concatenate({`{"children":[],"parentId":"`, ID, `","title":"T","path":[`, ten, `"t"]}`}, context.temp_allocator)
	refused(t, "publishPage", with_path, "path")
	accepted(t, "publishPage", `{"children":[],"pageId":"` + ID + `","title":"","parentId":""}`)
	refused(t, "ensurePagePath", ensure(0), "path")
	refused(t, "ensurePagePath", ensure(11), "path")
	accepted(t, "ensurePagePath", ensure(1))
	accepted(t, "ensurePagePath", ensure(9))
	accepted(t, "ensurePagePath", ensure(10))
	// Notion counts UTF-16 units: an emoji is two.
	accepted(t, "ensurePagePath", ensure(1, strings.repeat("a", 2000, context.temp_allocator)))
	refused(t, "ensurePagePath", ensure(1, strings.repeat("a", 2001, context.temp_allocator)), "path")
	accepted(t, "ensurePagePath", ensure(1, strings.repeat("\U0001F600", 1000, context.temp_allocator)))
	refused(t, "ensurePagePath", ensure(1, strings.repeat("\U0001F600", 1001, context.temp_allocator)), "path")
	refused(t, "uploadLocalFile", `{"path":"a","kind":"video"}`, "kind")
	refused(t, "uploadLocalFile", `{"path":"a","contentType":"a b"}`, "contentType")
	refused(t, "uploadLocalFile", `{"path":"a","filename":"a/b"}`, "filename")
	refused(t, "uploadLocalFile", `{"path":"a","filename":"a\"b"}`, "filename")
	long := strings.concatenate({`{"path":"a","filename":"`, strings.repeat("f", 201, context.temp_allocator), `"}`}, context.temp_allocator)
	refused(t, "uploadLocalFile", long, "filename")
	refused(t, "uploadLocalFile", `{"path":"a/"}`, "filename")
	refused(t, "uploadLocalFile", `{"path":""}`, "path")
	refused(t, "uploadLocalFile", `{"path":"a","caption":[]}`, "argument")
	refused(t, "createPage", strings.repeat(" ", 500_001, context.temp_allocator), "input")
	refused(t, "publishPage", strings.repeat(" ", 4 * 1024 * 1024 + 1, context.temp_allocator), "input")
}

// A listed block on the way to a later write must hold the text that was sent:
// as decoded runs, however they are cut, beside what is no text.
@(private = "file")
listed_text :: proc(t: ^testing.T) {
	SENT :: `"rich_text":[{"text":{"content":"Al\u00e9 \"a\""},"type":"text"},{"mention":{},"type":"mention"},{"text":{"content":"z"}}]`
	MENTION :: `{"type":"mention","mention":{},"plain_text":"who"}`
	Z :: `{"type":"text","text":{"content":"z","link":null},"href":null}`
	rows := []struct {
		rich: string,
		want: Status,
	} {
		{`[{"type":"text","text":{"content":"Al\u00e9 \"a\""}},` + MENTION + `,` + Z + `]`, .Ok},
		{`[{"text":{"content":"A"}},{"text":{"content":""}},{"text":{"content":"lé \"a\""},"annotations":{}},` + MENTION + `,` + Z + `]`, .Ok},
		{`[{"text":{"content":"Alé \"b\""}},` + MENTION + `,` + Z + `]`, .Bad_Response},
		{`[{"text":{"content":"Alé \"a\""}},` + MENTION + `]`, .Bad_Response},
		{`[{"text":{"content":"Alé \"a\""}},` + MENTION + `,` + Z + `,` + Z + `]`, .Bad_Response},
		{`[{"text":{"content":"Alé \"a\"z"}},` + MENTION + `]`, .Bad_Response},
		{`[{"text":{"content":"Alé \"a\""}},` + Z + `]`, .Bad_Response},
		{`[{"type":"text","text":{"content":5}},` + MENTION + `,` + Z + `]`, .Bad_Response},
		{`[1]`, .Bad_Response},
		{`5`, .Bad_Response},
	}
	b := Block{kind = "toggle", rich = SENT}
	for row, i in rows {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		allocator := mem.dynamic_arena_allocator(&arena)
		body := strings.concatenate({`{"toggle":{"rich_text":`, row.rich, `}}`}, allocator)
		item, st := parse_answer(transmute([]u8)body, allocator)
		testing.expect_value(t, st, Status.Ok)
		testing.expectf(t, same_text(item, &b, allocator) == row.want, "row %d", i)
	}
	// A block sent without the list is not compared; one sent with it must show it.
	bare := Block{kind = "toggle"}
	testing.expect_value(t, same_text(json.Object(nil), &bare, context.temp_allocator), Status.Ok)
	testing.expect_value(t, same_text(json.Object(nil), &b, context.temp_allocator), Status.Bad_Response)
}

@(test)
text_cuts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	listed_text(t)
	for row in ([]struct {
		raw:  string,
		want: int,
	} {
		{"abc", 2},
		{"\U0001F600x", 4},
		{"a\U0001F600", 1},
		{`\ud83d\ude00x`, 12},
		{`a\ud83d\ude00`, 1},
		{`\n\nx`, 4},
		{`\ud83dab`, 7},
		{"\\u00e9\u65e5x", 9},
		{"", 0},
	}) {
		testing.expectf(t, cut_units(row.raw, 2) == row.want, "%q: %d, want %d", row.raw, cut_units(row.raw, 2), row.want)
	}
}

// Builds the tree of one children array. The caller closes the plan.
@(private = "file")
built :: proc(t: ^testing.T, p: ^Write_Plan, children: string, loc := #caller_location) -> bool {
	op, _ := write_find("publishPage")
	input := strings.concatenate({`{"pageId":"`, ID, `","children":`, children, `}`}, context.temp_allocator)
	f := write_open(p, op, input)
	testing.expect_value(t, f.status, Status.Ok, loc = loc)
	testing.expect_value(t, f.detail, "", loc = loc)
	return f.status == .Ok
}

@(private = "file")
rendered :: proc(b: ^Block) -> string {
	out: Sink
	out.b.buf.allocator = context.temp_allocator
	put_block(&out, b)
	return sink_text(&out)
}

@(private = "file")
object_of :: proc(t: ^testing.T, text: string, loc := #caller_location) -> json.Object {
	value, err := json.parse(mem.byte_slice(raw_data(text), len(text)), .JSON, true, context.temp_allocator)
	testing.expect(t, err == .None, "not JSON", loc = loc)
	object, _ := value.(json.Object)
	return object
}

@(private = "file")
parts_of :: proc(t: ^testing.T, b: ^Block, loc := #caller_location) -> json.Array {
	object := object_of(t, rendered(b), loc)
	body, _ := object["paragraph"].(json.Object)
	parts, ok := body["rich_text"].(json.Array)
	testing.expect(t, ok, "no rich_text", loc = loc)
	return parts
}

@(test)
normalized_blocks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	members_around_rich_text(t)
	long := strings.repeat("x", 200_001, context.temp_allocator)
	{
		p: Write_Plan
		defer write_close(&p)
		children := strings.concatenate({`[{"paragraph":{"rich_text":[{"text":{"content":"`, long, `"}}],"children":[{"paragraph":{"rich_text":[]}}]}}]`}, context.temp_allocator)
		if !built(t, &p, children) {return}
		testing.expect_value(t, len(p.tree.roots), 2)
		testing.expect_value(t, len(p.tree.roots[0].children), 1)
		testing.expect_value(t, len(p.tree.roots[1].children), 0)
		testing.expect_value(t, len(parts_of(t, &p.tree.roots[0])), 100)
		testing.expect_value(t, len(parts_of(t, &p.tree.roots[1])), 1)
		first := object_of(t, rendered(&p.tree.roots[0]))
		kind, _ := first["type"].(json.String)
		testing.expect_value(t, kind, "paragraph")
		testing.expect(t, strings.contains(rendered(&p.tree.roots[0]), `"rich_text":[]`), "the empty text of the child stays")
	}
	{
		p: Write_Plan
		defer write_close(&p)
		children := strings.concatenate({`[{"paragraph":{"rich_text":[{"annotations":{"bold":true},"text":{"content":"`, long[:4001], `","link":{"url":"https://x"}},"type":"text"}]}}]`}, context.temp_allocator)
		if !built(t, &p, children) {return}
		parts := parts_of(t, &p.tree.roots[0])
		testing.expect_value(t, len(parts), 3)
		lengths := [3]int{2000, 2000, 1}
		for part, i in parts {
			object, _ := part.(json.Object)
			text, _ := object["text"].(json.Object)
			content, _ := text["content"].(json.String)
			link, _ := text["link"].(json.Object)
			url, _ := link["url"].(json.String)
			testing.expect_value(t, len(content), lengths[i % 3])
			testing.expect_value(t, url, "https://x")
		}
	}
}

@(private = "file")
rejected :: proc(t: ^testing.T, children, detail: string, loc := #caller_location) {
	op, _ := write_find("publishPage")
	input := strings.concatenate({`{"pageId":"`, ID, `","children":`, children, `}`}, context.temp_allocator)
	p: Write_Plan
	defer write_close(&p)
	f := write_open(&p, op, input)
	testing.expect_value(t, f.status, Status.Invalid_Argument, loc = loc)
	testing.expect_value(t, f.argument, "children", loc = loc)
	testing.expect_value(t, f.detail, detail, loc = loc)
}

@(test)
refused_blocks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	BLOCK :: "a block must be an object with a type"
	CONTENT :: "a block has no content under its type"
	ARRAYS :: "children and rich_text must be arrays"
	TWICE_NAME :: "a name occurs twice in a block"
	LOCAL :: "local_file needs a path and stands in a file block"
	rejected(t, `[1]`, BLOCK)
	rejected(t, `[{"a":{},"b":{}}]`, BLOCK)
	rejected(t, `[{"type":1,"a":{}}]`, BLOCK)
	rejected(t, `[{"type":"paragraph"}]`, CONTENT)
	rejected(t, `[{"type":"paragraph","paragraph":1}]`, CONTENT)
	rejected(t, `[{"paragraph":{"children":{}}}]`, ARRAYS)
	rejected(t, `[{"paragraph":{"rich_text":"x"}}]`, ARRAYS)
	rejected(t, `[{"type":"a","type":"a","a":{}}]`, TWICE_NAME)
	rejected(t, `[{"type":"a","a":{},"a":{}}]`, TWICE_NAME)
	rejected(t, `[{"paragraph":{"children":[],"children":[]}}]`, TWICE_NAME)
	rejected(t, `[{"image":{"local_file":{}}}]`, LOCAL)
	rejected(t, `[{"image":{"local_file":{"path":""}}}]`, LOCAL)
	rejected(t, `[{"image":{"local_file":"a"}}]`, LOCAL)
	rejected(t, `[{"paragraph":{"rich_text":[{"local_file":{"path":"a"}}]}}]`, LOCAL)

	files := make([]string, 1001, context.temp_allocator)
	digits := "0123456789"
	for &row, i in files {
		name := [4]u8{digits[i / 1000], digits[i / 100 % 10], digits[i / 10 % 10], digits[i % 10]}
		row = strings.concatenate({`{"image":{"local_file":{"path":"`, strings.clone(string(name[:]), context.temp_allocator), `"}}}`}, context.temp_allocator)
	}
	rejected(t, strings.concatenate({"[", strings.join(files, ",", context.temp_allocator), "]"}, context.temp_allocator), "more than 1000 different files")
	big := strings.repeat("a", MAX_BYTES, context.temp_allocator)
	rejected(t, strings.concatenate({`[{"paragraph":{"x":"`, big, `"}}]`}, context.temp_allocator), "a block is larger than Notion accepts")
	rejected(t, `[{"column_list":{"children":[{"column":{"children":[{"table":{"children":[{"table_row":{}}]}}]}},{"column":{"children":[{"table":{"children":[{"table_row":{}}]}}]}}]}}]`,
		"a table or columns are nested too deeply")

	p: Write_Plan
	defer write_close(&p)
	built(t, &p, `[{"paragraph":{"rich_text":[{"text":{"content":"say \"local_file\": here"}}]}}]`)
}

// n copies of item, as a JSON array.
@(private = "file")
array_of :: proc(item: string, n: int) -> string {
	parts := make([]string, n, context.temp_allocator)
	for &p in parts {p = item}
	return strings.concatenate({"[", strings.join(parts, ",", context.temp_allocator), "]"}, context.temp_allocator)
}

@(private = "file")
with_children :: proc(kind, children: string) -> string {
	return strings.concatenate({`{"`, kind, `":{"children":`, children, `}}`}, context.temp_allocator)
}

@(private = "file")
LEAF :: `{"paragraph":{}}`

@(test)
cut_lists :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	planning_is_linear(t)
	{
		p: Write_Plan
		defer write_close(&p)
		if !built(t, &p, strings.concatenate({"[", with_children("paragraph", array_of(LEAF, 101)), "]"}, context.temp_allocator)) {return}
		testing.expect_value(t, p.tree.roots[0].keep, 100)
		testing.expect_value(t, len(p.tree.jobs), 2)
		testing.expect_value(t, len(p.tree.jobs[1].list), 1)
	}
	{
		p: Write_Plan
		defer write_close(&p)
		if !built(t, &p, strings.concatenate({"[", with_children("table", array_of(`{"table_row":{"cells":[]}}`, 250)), "]"}, context.temp_allocator)) {return}
		testing.expect_value(t, p.tree.roots[0].keep, 100)
		testing.expect_value(t, len(p.tree.jobs), 2)
		rows := p.tree.jobs[1].list
		testing.expect_value(t, len(rows), 150)
		testing.expect_value(t, take(rows), 100)
		testing.expect_value(t, take(rows[100:]), 50)
	}
	{
		p: Write_Plan
		defer write_close(&p)
		if !built(t, &p, array_of(with_children("paragraph", array_of(LEAF, 100)), 10)) {return}
		testing.expect_value(t, take(p.tree.roots), 9)
		testing.expect_value(t, take(p.tree.roots[9:]), 1)
	}
	{
		p: Write_Plan
		defer write_close(&p)
		children := array_of(with_children("paragraph", array_of(LEAF, 100)), 9)
		if !built(t, &p, strings.concatenate({"[", with_children("paragraph", children), "]"}, context.temp_allocator)) {return}
		root := &p.tree.roots[0]
		testing.expect_value(t, root.keep, 9)
		testing.expect_value(t, root.nested, 900)
		testing.expect_value(t, root.children[7].keep, 100)
		testing.expect_value(t, root.children[8].keep, 91)
		testing.expect_value(t, len(p.tree.jobs), 2)
		testing.expect_value(t, len(p.tree.jobs[1].list), 9)
	}
}

@(test)
cut_depth :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	table := with_children("table", `[{"table_row":{}}]`)
	{
		p: Write_Plan
		defer write_close(&p)
		deep := with_children("paragraph", strings.concatenate({"[", with_children("paragraph", strings.concatenate({"[", with_children("paragraph", `[{"paragraph":{}}]`), "]"}, context.temp_allocator)), "]"}, context.temp_allocator))
		if !built(t, &p, strings.concatenate({"[", deep, "]"}, context.temp_allocator)) {return}
		third := &p.tree.roots[0].children[0].children[0]
		testing.expect_value(t, third.keep, 0)
		testing.expect_value(t, len(p.tree.jobs), 2)
		testing.expect(t, p.tree.jobs[1].parent == third)
	}
	{
		p: Write_Plan
		defer write_close(&p)
		inner := strings.concatenate({"[", LEAF, ",", table, ",", LEAF, "]"}, context.temp_allocator)
		list := with_children("bulleted_list_item", strings.concatenate({"[", with_children("toggle", inner), "]"}, context.temp_allocator))
		if !built(t, &p, strings.concatenate({"[", list, "]"}, context.temp_allocator)) {return}
		toggle := &p.tree.roots[0].children[0]
		testing.expect_value(t, toggle.keep, 1)
		testing.expect_value(t, len(p.tree.jobs), 2)
		testing.expect_value(t, len(p.tree.jobs[1].list), 2)
		testing.expect_value(t, p.tree.jobs[1].list[0].keep, 1)
	}
	{
		column := with_children("column", strings.concatenate({"[", LEAF, ",", table, "]"}, context.temp_allocator))
		p: Write_Plan
		defer write_close(&p)
		if !built(t, &p, strings.concatenate({"[", with_children("column_list", array_of(column, 2)), "]"}, context.temp_allocator)) {return}
		testing.expect_value(t, p.tree.roots[0].keep, 2)
		testing.expect_value(t, p.tree.roots[0].children[0].keep, 1)
		testing.expect_value(t, p.tree.roots[0].children[1].keep, 1)
		testing.expect_value(t, len(p.tree.jobs), 3)
		bare := with_children("column", strings.concatenate({"[", table, "]"}, context.temp_allocator))
		rejected(t, strings.concatenate({"[", with_children("column_list", array_of(bare, 2)), "]"}, context.temp_allocator),
			"a table or columns are nested too deeply")
	}
	{
		column := with_children("column", strings.concatenate({"[", LEAF, "]"}, context.temp_allocator))
		columns := with_children("column_list", array_of(column, 2))
		p: Write_Plan
		defer write_close(&p)
		if !built(t, &p, strings.concatenate({"[", with_children("toggle", strings.concatenate({"[", columns, "]"}, context.temp_allocator)), "]"}, context.temp_allocator)) {return}
		testing.expect_value(t, p.tree.roots[0].keep, 0)
		testing.expect_value(t, len(p.tree.jobs), 2)
		testing.expect_value(t, p.tree.jobs[1].list[0].keep, 2)
	}
}

@(private = "file")
sized :: proc(t: ^testing.T, list: []Block, loc := #caller_location) {
	n := take(list)
	sizes := 0
	for b in list[:n] {sizes += b.size}
	out: Sink
	out.b.buf.allocator = context.temp_allocator
	put_append(&out, list[:n])
	testing.expect(t, !out.failed, loc = loc)
	testing.expect_value(t, len(sink_text(&out)), 15 + sizes + (n - 1), loc = loc)
	object := object_of(t, sink_text(&out), loc)
	children, ok := object["children"].(json.Array)
	testing.expect(t, ok && len(children) == n, "not the blocks", loc = loc)
}

@(test)
append_sizes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	rich_text_sizes(t)
	for children in ([]string {
		`[{"paragraph":{}}]`,
		`[{"paragraph":{}},{"type":"divider","divider":{},"object":"block"}]`,
		`[{"paragraph":{"children":[{"paragraph":{"x":1,"children":[{"paragraph":{}}]}},{"paragraph":{}}]}}]`,
		`[{"column_list":{"children":[{"column":{"children":[{"paragraph":{"y":"\u00e9"}}]}},{"column":{"children":[{"paragraph":{}}]}}]}},{"paragraph":{}}]`,
	}) {
		p: Write_Plan
		defer write_close(&p)
		if built(t, &p, children) {sized(t, p.tree.roots)}
	}
	// {"type":"paragraph","paragraph":{"x":"..." is 39 bytes around the text, and
	// the block two more.
	text := strings.repeat("a", 399_486 - 41, context.temp_allocator)
	{
		p: Write_Plan
		defer write_close(&p)
		children := strings.concatenate({`[{"paragraph":{"x":"`, text, `"}}]`}, context.temp_allocator)
		if built(t, &p, children) {
			testing.expect_value(t, p.tree.roots[0].size, 399_486)
			sized(t, p.tree.roots)
		}
	}
	more := strings.concatenate({`[{"paragraph":{"x":"a`, text, `"}}]`}, context.temp_allocator)
	rejected(t, more, "a block is larger than Notion accepts")
}

// The answer of a page that was just made, echoing a sent token in its address,
// with an id that is token shaped and was sent too. No later scrub runs here.
@(private = "file")
receipt_is_cleaned :: proc(t: ^testing.T) {
	ADDRESS_TOKEN :: "ntn_canary_receipt_0123456789"
	ID_TOKEN :: "abcdefabcdefabcdefabcdefabcdefab"
	BODY :: `{"object":"page","id":"` + ID_TOKEN + `","url":"https://www.notion.so/` + ADDRESS_TOKEN + `"}`
	s: Session
	defer session_destroy(&s)
	for token in ([?]string{ADDRESS_TOKEN, ID_TOKEN}) {
		testing.expect(t, hold_token(&s, token) == .Ok, "a token was not held")
	}
	{
		p: Write_Plan
		mem.dynamic_arena_init(&p.arena, context.allocator, context.allocator)
		p.open = true
		defer write_close(&p)
		progress: Progress
		defer progress_destroy(&progress)
		created, st := receive_page(&s, &p, transmute([]u8)string(BODY), "T", &progress, true)
		testing.expect(t, st == .Ok, "the answer was refused")
		testing.expect(t, id_text(&created) == ID_TOKEN, "the request id changed")
		testing.expect(t, progress.url == "https://www.notion.so/[redacted]", "the kept address is not clean")
		testing.expect(t, sink_text(&progress.created) == `{"id":"[redacted]","title":"T"}`, "the kept id is not clean")
	}
	{ // no memory for the kept address: a fault, and no address at all
		countdown := Countdown{backing = context.allocator}
		p: Write_Plan
		// lifetime: countdown outlives the plan, which is closed first.
		mem.dynamic_arena_init(&p.arena, {countdown_proc, &countdown}, {countdown_proc, &countdown})
		p.open = true
		defer write_close(&p)
		progress: Progress
		defer progress_destroy(&progress)
		_, st := receive_page(&s, &p, transmute([]u8)string(BODY), "T", &progress, true)
		testing.expect(t, countdown.refused && st == .Memory, "the lack of memory was not reported")
		testing.expect(t, progress.url == "", "an address was kept")
	}
}

// An allocator that refuses the fail_at-th allocation and every later one, and
// notes any block that is released or moved while it still holds secret.
@(private = "file")
Watch :: struct {
	backing:       mem.Allocator,
	secret:        string,
	fail_at:       int, // 0 never refuses
	count:         int,
	refused, left: bool,
}

@(private = "file")
watch_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	w := (^Watch)(data) // lifetime: the Watch of the test
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		w.count += 1
		if w.fail_at > 0 && w.count >= w.fail_at {
			w.refused = true
			return nil, .Out_Of_Memory
		}
	}
	if old_memory != nil && (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed) {
		if strings.contains(string(([^]u8)(old_memory)[:old_size]), w.secret) {w.left = true}
	}
	return w.backing.procedure(w.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The kept answer of a standalone upload holds no sent token in any spelling, an
// attachment keeps none at all, and both refuse another upload's id.
@(private = "file")
upload_answer_is_cleaned :: proc(t: ^testing.T) {
	TOKEN :: "ntn_canary_upload_0123456789"
	// The second member spells the first letter of the token as an escape.
	BODY :: `{"id":"` + ID + `", "status":"uploaded", "a":"` + TOKEN + `", "b":"\u006etn_canary_upload_0123456789"}`
	WANT :: `{"id":"` + ID + `","status":"uploaded","a":"[redacted]","b":"[redacted]"}`
	OTHER :: "00000000-0000-4000-8000-000000000002"
	s: Session
	defer session_destroy(&s)
	testing.expect(t, hold_token(&s, TOKEN) == .Ok, "the token was not held")
	for keep in ([?]bool{true, false}) {
		id: Id
		testing.expect(t, id_set(&id, OTHER))
		watch := Watch{backing = context.allocator, secret = TOKEN}
		answer: Sink
		// lifetime: watch outlives answer, which is destroyed in this iteration.
		answer.b.buf.allocator = {watch_proc, &watch}
		defer sink_destroy(&answer)
		got := uploaded_answer(&s, transmute([]u8)string(BODY), &id, keep, &answer)
		testing.expect_value(t, got, Status.Bad_Response)
		testing.expect_value(t, len(sink_text(&answer)), 0)
		testing.expect_value(t, watch.count, 0)
	}
	{
		id: Id
		testing.expect(t, id_set(&id, ID))
		watch := Watch{backing = context.allocator, secret = TOKEN}
		answer: Sink
		// lifetime: watch outlives answer, which is destroyed in this block.
		answer.b.buf.allocator = {watch_proc, &watch}
		defer sink_destroy(&answer)
		testing.expect_value(t, uploaded_answer(&s, transmute([]u8)string(BODY), &id, false, &answer), Status.Ok)
		testing.expect_value(t, watch.count, 0)
		testing.expect_value(t, len(sink_text(&answer)), 0)
	}
	finished := false
	for fail_at in 1 ..< 64 {
		id: Id
		testing.expect(t, id_set(&id, ID))
		watch := Watch{backing = context.allocator, secret = TOKEN, fail_at = fail_at}
		answer: Sink
		// lifetime: watch outlives answer, which is destroyed in this iteration.
		answer.b.buf.allocator = {watch_proc, &watch}
		got := uploaded_answer(&s, transmute([]u8)string(BODY), &id, true, &answer)
		if watch.refused {
			testing.expect_value(t, got, Status.Memory)
			testing.expect_value(t, len(sink_text(&answer)), 0)
		} else {
			testing.expect_value(t, got, Status.Ok)
			testing.expect_value(t, sink_text(&answer), WANT)
		}
		sink_destroy(&answer)
		testing.expect(t, !watch.left, "a released block still held the token")
		if !watch.refused {
			finished = true
			break
		}
	}
	testing.expect(t, finished, "the answer was never built")
}

// Refuses the fail_at-th allocation only, so that later rendering succeeds.
@(private = "file")
Single :: struct {
	backing:        mem.Allocator,
	count, fail_at: int,
	refused:        bool,
}

@(private = "file")
single_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	o := (^Single)(data) // lifetime: the Single of the test
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		o.count += 1
		if o.count == o.fail_at {
			o.refused = true
			return nil, .Out_Of_Memory
		}
	}
	return o.backing.procedure(o.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Each growth of the list of made pages fails once, on the first and on the
// second entry: what is reported stays JSON with exactly the whole entries.
@(private = "file")
a_receipt_is_recorded_whole_or_not_at_all :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	FIRST :: `{"id":"` + ID + `"}`
	OTHER :: "00000000-0000-4000-8000-000000000002"
	SECOND :: `{"id":"` + OTHER + `"}`
	first_title := strings.repeat("f", 300, context.temp_allocator)
	second_title := strings.repeat("s", 900, context.temp_allocator)
	one := strings.concatenate({`{"id":"`, ID, `","title":"`, first_title, `"}`}, context.temp_allocator)
	two := strings.concatenate({`{"id":"`, OTHER, `","title":"`, second_title, `"}`}, context.temp_allocator)
	s: Session
	defer session_destroy(&s)
	p: Write_Plan
	p.op, _ = write_find("ensurePagePath")
	for on_second in ([?]bool{false, true}) {
		refusals := 0
		finished := false
		for nth in 1 ..< 32 {
			memory := Single{backing = context.allocator}
			progress: Progress
			// lifetime: memory outlives progress, destroyed in this iteration.
			progress.created.b.buf.allocator = {single_proc, &memory}
			defer progress_destroy(&progress)
			if on_second {
				_, made := receive_page(&s, &p, transmute([]u8)string(FIRST), first_title, &progress, false)
				testing.expect_value(t, made, Status.Ok)
			}
			memory.fail_at = memory.count + nth
			body, title := string(FIRST), first_title
			if on_second {body, title = SECOND, second_title}
			_, st := receive_page(&s, &p, transmute([]u8)body, title, &progress, false)
			memory.fail_at = 0
			want: string
			if memory.refused {
				refusals += 1
				testing.expect_value(t, st, Status.Memory)
				want = on_second ? strings.concatenate({`{"createdPages":[`, one, `]}`}, context.temp_allocator) : `{"createdPages":[]}`
			} else {
				testing.expect_value(t, st, Status.Ok)
				entries := on_second ? strings.concatenate({one, ",", two}, context.temp_allocator) : one
				want = strings.concatenate({`{"createdPages":[`, entries, `]}`}, context.temp_allocator)
			}
			out: Sink
			defer sink_destroy(&out)
			put_progress(&out, &s, &p, &progress, false)
			testing.expect_value(t, sink_text(&out), want)
			_ = object_of(t, sink_text(&out))
			if !memory.refused {
				finished = true
				break
			}
		}
		testing.expect(t, finished && refusals > 0, "no growth was refused, or the entry was never made")
	}
}

@(test)
outcomes :: proc(t: ^testing.T) {
	receipt_is_cleaned(t)
	upload_answer_is_cleaned(t)
	a_receipt_is_recorded_whole_or_not_at_all(t)
	for row in ([]struct {
		code:     transport.Code,
		delivery: transport.Delivery,
		status:   int,
		want:     Outcome,
	} {
		{.None, .Not_Sent, 200, .None},
		{.None, .Not_Sent, 204, .None},
		{.None, .Not_Sent, 400, .Refused},
		{.None, .Not_Sent, 429, .Refused},
		{.None, .Not_Sent, 302, .Unknown},
		{.None, .Not_Sent, 500, .Unknown},
		{.Connect, .Not_Sent, 0, .Not_Sent},
		{.Io, .Unknown, 0, .Unknown},
		{.Too_Large, .Answered, 404, .Refused},
		{.Too_Large, .Answered, 200, .Unknown},
		{.Rate_Limited, .Answered, 429, .Refused},
		{.Rate_Limited, .Answered, 503, .Unknown},
	}) {
		testing.expect_value(t, outcome_of(row.code, row.delivery, row.status), row.want)
	}
	make_fault :: proc(status: Status, outcome: Outcome, http: int, code := "") -> Fault {
		f := Fault{status = status, outcome = outcome, http_status = http}
		f.code_n = copy(f.code[:], code)
		return f
	}
	for row in ([]struct {
		f:    Fault,
		want: bool,
	} {
		{make_fault(.Rate_Limited, .Refused, 429), true},
		{make_fault(.Refused, .Refused, 409), true},
		{make_fault(.Refused, .Refused, 400), false},
		{make_fault(.Refused, .Refused, 400, "rate_limited"), true},
		{make_fault(.Refused, .Refused, 400, "conflict_error"), true},
		{make_fault(.Network, .Not_Sent, 0), true},
		{make_fault(.Timed_Out, .Not_Sent, 0), true},
		{make_fault(.Memory, .Not_Sent, 0), false},
		{make_fault(.Network, .Unknown, 0), false},
		{make_fault(.Network, .Partial, 0), false},
		{make_fault(.Refused, .None, 409), false},
	}) {
		f := row.f
		testing.expect_value(t, retryable_of(&f), row.want)
	}
}

@(test)
write_words :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	parsed :: proc(line: string) -> (Request, bool) {
		return cli_parse(strings.fields(line, context.temp_allocator))
	}
	r, ok := parsed("--allow-files d uploadLocalFile {}")
	testing.expect(t, ok && r.verb == .Write && r.dirs_n == 1 && r.dirs[0] == "d")
	r, ok = parsed("--allow-files=d --account work publishPage -")
	testing.expect(t, ok && r.account == "work" && r.input == .Json && r.dirs[0] == "d")
	r, ok = parsed("--account work --allow-files d --allow-files e publishPage")
	testing.expect(t, ok && r.account == "work" && r.dirs_n == 2 && r.dirs[1] == "e")
	for line in ([]string{"auth login --allow-write", "auth login --allow-write --account a", "auth login --account a --allow-write"}) {
		r, ok = parsed(line)
		testing.expectf(t, ok && r.verb == .Login && r.write, "%q", line)
	}
	r, ok = parsed("auth login")
	testing.expect(t, ok && !r.write)
	eight := strings.repeat("--allow-files d ", 8, context.temp_allocator)
	r, ok = parsed(strings.concatenate({eight, "publishPage"}, context.temp_allocator))
	testing.expect(t, ok && r.dirs_n == 8)
	for line in ([]string {
		strings.concatenate({eight, "--allow-files d publishPage"}, context.temp_allocator),
		"auth logout --allow-write", "auth login --allow-write --allow-write", "auth accounts --allow-write",
		"--allow-files d page", "--allow-files d auth login", "--allow-files= publishPage", "--allow-files publishPage",
		"publishPage --allow-files d", "--allow-write createPage",
	}) {
		_, ok = parsed(line)
		testing.expectf(t, !ok, "accepted %q", line)
	}
	r, ok = parsed("createPage")
	testing.expect(t, ok && r.verb == .Write)
	r, ok = parsed("sendFileUpload")
	testing.expect(t, ok && r.verb == .Read)
	out: Sink
	defer sink_destroy(&out)
	code, done := cli_refuse(&r, &out)
	testing.expect(t, done && code == 2)
	testing.expect(t, strings.contains(sink_text(&out), "CAPABILITY_DENIED"))

	testing.expect(t, scope_held("read write", "write"))
	testing.expect(t, scope_held("write read", "write"))
	for scopes in ([]string{"read", "rewrite", "readwrite", "", "writer"}) {
		testing.expectf(t, !scope_held(scopes, "write"), "%q", scopes)
	}
}

@(test)
multipart_text :: proc(t: ^testing.T) {
	data: [1024 + 3 + 64]u8
	copy(data[1024:], "abc")
	body, ok := multipart_body(data[:], 1024, 64, "B", "f.png", "image/png")
	testing.expect(t, ok)
	testing.expect_value(t, string(body),
		"--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"f.png\"\r\nContent-Type: image/png\r\n\r\nabc\r\n--B--\r\n")
	name := strings.repeat("f", 200)
	defer delete(name)
	boundary: [36]u8
	new_boundary(&boundary)
	testing.expect_value(t, string(boundary[:4]), "noko")
	body, ok = multipart_body(data[:], 1024, 64, string(boundary[:]), name, name)
	testing.expect(t, ok)
	_, ok = multipart_body(data[:], 8, 64, "B", "f", "a/b")
	testing.expect(t, !ok, "a head that does not fit")
}

// Fails the nth allocation and every later one.
@(private)
Countdown :: struct {
	backing:   mem.Allocator,
	remaining: int,
	refused:   bool,
}

@(private)
countdown_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Countdown)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if c.remaining <= 0 {
			c.refused = true
			return nil, .Out_Of_Memory
		}
		c.remaining -= 1
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Each growth of the index of ids is refused once: the answer is .Memory, never
// a wrong one, and an id is one key in every spelling.
@(private = "file")
bound_ids_fail_cleanly :: proc(t: ^testing.T) {
	refusals := 0
	finished := false
	for n in 0 ..< 64 {
		countdown := Countdown{backing = context.allocator, remaining = n}
		bound: Bound
		// lifetime: countdown outlives bound, deleted in this iteration.
		bound.allocator = {countdown_proc, &countdown}
		defer delete(bound)
		st := Status.Ok
		for i in 0 ..< 200 {
			id := fmt.tprintf("00000000-0000-4000-9000-%012x", 0xabc000 + i)
			if st = bind(&bound, id); st != .Ok {break}
		}
		if countdown.refused {
			refusals += 1
			testing.expect_value(t, st, Status.Memory)
			continue
		}
		testing.expect_value(t, st, Status.Ok)
		testing.expect_value(t, len(bound), 200)
		testing.expect_value(t, bind(&bound, "00000000000040009000000000ABC000"), Status.Bad_Response)
		testing.expect_value(t, bind(&bound, "00000000-0000-4000-9000-000000aBc0c7"), Status.Bad_Response)
		testing.expect_value(t, len(bound), 200)
		finished = true
		break
	}
	testing.expect(t, finished && refusals > 1, "the index never grew under a refusal")
}

// A page that cannot be kept in the index, or is there already, is not listed as
// made.
@(private = "file")
a_page_is_bound_before_it_is_listed :: proc(t: ^testing.T) {
	BODY :: `{"object":"page","id":"` + ID + `"}`
	s: Session
	defer session_destroy(&s)
	p: Write_Plan
	{
		countdown := Countdown{backing = context.allocator}
		progress: Progress
		// lifetime: countdown outlives progress, destroyed at the end of this block.
		progress.bound.allocator = {countdown_proc, &countdown}
		defer progress_destroy(&progress)
		_, st := receive_page(&s, &p, transmute([]u8)string(BODY), "T", &progress, false)
		testing.expect(t, countdown.refused && st == .Memory, "the lack of memory was not reported")
		testing.expect_value(t, sink_text(&progress.created), "")
	}
	progress: Progress
	defer progress_destroy(&progress)
	testing.expect_value(t, bind(&progress.bound, "00000000000040008000000000000001"), Status.Ok)
	_, st := receive_page(&s, &p, transmute([]u8)string(BODY), "T", &progress, false)
	testing.expect_value(t, st, Status.Bad_Response)
	testing.expect_value(t, sink_text(&progress.created), "")
}

// An append answer that no later request needs keeps the ids it gives, no more
// than were sent, and reports the memory it could not get for them.
@(private = "file")
unneeded_ids_are_kept :: proc(t: ^testing.T) {
	TWO :: `{"results":[{"id":"` + ID + `"},{"id":"00000000-0000-4000-8000-000000000002"}]}`
	list := [1]Block{{kind = "paragraph"}}
	{
		countdown := Countdown{backing = context.allocator}
		bound: Bound
		// lifetime: countdown outlives bound, deleted at the end of this block.
		bound.allocator = {countdown_proc, &countdown}
		defer delete(bound)
		st := appended(transmute([]u8)string(TWO), list[:], &bound)
		testing.expect(t, countdown.refused && st == .Memory, "the lack of memory was not reported")
	}
	bound: Bound
	defer delete(bound)
	for body in ([?]string{`{"object":"list"}`, `{"results":{}}`, `{"results":[5]}`, `{"results":[{"id":"x"}]}`}) {
		testing.expect_value(t, appended(transmute([]u8)body, list[:], &bound), Status.Ok)
		testing.expect_value(t, len(bound), 0)
	}
	testing.expect_value(t, appended(transmute([]u8)string(TWO), list[:], &bound), Status.Ok)
	testing.expect_value(t, len(bound), 1)
	testing.expect_value(t, bind(&bound, "00000000000040008000000000000001"), Status.Bad_Response)
}

@(test)
write_memory_fails :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	checkpoint_allocation_failures(t)
	when ODIN_OS == .Darwin {checkpoint_store_failures(t)}
	bound_ids_fail_cleanly(t)
	a_page_is_bound_before_it_is_listed(t)
	unneeded_ids_are_kept(t)
	long := strings.repeat("x", 4001, context.temp_allocator)
	input := strings.concatenate({`{"parentId":"`, ID, `","title":"T","path":["a"],"children":[{"paragraph":{"rich_text":[{"text":{"content":"`, long,
		`"}}],"children":[{"paragraph":{"children":[{"paragraph":{"children":[{"paragraph":{}}]}}]}}]}},{"image":{"local_file":{"path":"a.png"}}}]}`}, context.temp_allocator)
	op, _ := write_find("publishPage")
	finished := false
	for n in 0 ..< 500 {
		countdown := Countdown{backing = context.allocator, remaining = n}
		p: Write_Plan
		f := write_open(&p, op, input, {countdown_proc, &countdown})
		if f.status == .Ok {
			testing.expect_value(t, len(p.tree.roots), 2)
			testing.expect_value(t, len(p.tree.attachments), 1)
			testing.expect_value(t, len(p.tree.jobs), 2)
		} else {
			testing.expect(t, countdown.refused)
			testing.expect(t, !p.open)
		}
		write_close(&p)
		if !countdown.refused {
			testing.expect_value(t, f.status, Status.Ok)
			finished = true
			break
		}
	}
	testing.expect(t, finished, "write_open never ran without a refusal")

	backing := context.allocator
	finished = false
	for n in 0 ..< 500 {
		countdown := Countdown{backing = backing, remaining = n}
		r := Request{verb = .Write, account = "default", operation = "publishPage", json = input}
		done: bool
		code: int
		{
			context.allocator = {countdown_proc, &countdown}
			out: Sink
			code, done = cli_check(&r, "", &out)
			sink_destroy(&out)
		}
		if !countdown.refused {
			testing.expect_value(t, done, false)
			testing.expect_value(t, code, 0)
			finished = true
			break
		}
	}
	testing.expect(t, finished, "cli_check never ran without a refusal")
}

// The argument of one paragraph whose rich text list is the given elements.
@(private = "file")
rich_block :: proc(members: ..string) -> string {
	return strings.concatenate({`[{"paragraph":{"rich_text":[`, strings.join(members, ",", context.temp_allocator), `]}}]`}, context.temp_allocator)
}

@(private = "file")
padded :: proc(before: string, pad: int, after: string) -> string {
	return strings.concatenate({before, strings.repeat("m", pad, context.temp_allocator), after}, context.temp_allocator)
}

@(private = "file")
rich_text_sizes :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	LARGE :: "a block is larger than Notion accepts"
	// {"type":"paragraph","paragraph":{"rich_text":[ ]}} is 49 bytes, so the
	// elements and their commas have 399_486 - 49 = 399_437.
	{ // one element, exactly
		p: Write_Plan
		defer write_close(&p)
		if built(t, &p, rich_block(padded(`{"x":"`, 399_429, `"}`))) {
			testing.expect_value(t, p.tree.roots[0].size, 399_486)
			sized(t, p.tree.roots)
		}
	}
	rejected(t, rich_block(padded(`{"x":"`, 399_430, `"}`)), LARGE)
	{ // two elements and the comma, exactly
		p: Write_Plan
		defer write_close(&p)
		if built(t, &p, rich_block(padded(`{"x":"`, 399_420, `"}`), `{"x":""}`)) {
			testing.expect_value(t, p.tree.roots[0].size, 399_486)
			sized(t, p.tree.roots)
		}
	}
	rejected(t, rich_block(padded(`{"x":"`, 399_421, `"}`), `{"x":""}`), LARGE)
	// A text of two parts copies the element's other members into both: each
	// part is 2030 bytes and the padding.
	content := strings.concatenate({`{"text":{"content":"`, strings.repeat("a", 4000, context.temp_allocator), `"},"x":"`}, context.temp_allocator)
	{
		p: Write_Plan
		defer write_close(&p)
		if built(t, &p, rich_block(padded(content, 197_688, `"}`))) {
			testing.expect_value(t, p.tree.roots[0].size, 399_486)
			sized(t, p.tree.roots)
		}
	}
	rejected(t, rich_block(padded(content, 197_689, `"}`)), LARGE)
	// The members beside the list are counted too.
	rejected(t, strings.concatenate({`[{"paragraph":{"a":1,"rich_text":[`, padded(`{"x":"`, 399_429, `"}`), `]}}]`}, context.temp_allocator), LARGE)
	rejected(t, strings.concatenate({`[{"paragraph":{"rich_text":[`, padded(`{"x":"`, 399_429, `"}`), `],"b":1}}]`}, context.temp_allocator), LARGE)
}

@(private = "file")
members_around_rich_text :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for pair in ([][2]string {
		{`{"paragraph":{}}`, `{"type":"paragraph","paragraph":{}}`},
		{`{"paragraph":{"a":1}}`, `{"type":"paragraph","paragraph":{"a":1}}`},
		{`{"paragraph":{"rich_text":[]}}`, `{"type":"paragraph","paragraph":{"rich_text":[]}}`},
		{`{"paragraph":{"a":1,"rich_text":[{}],"b":2}}`, `{"type":"paragraph","paragraph":{"a":1,"rich_text":[{}],"b":2}}`},
		{`{"paragraph":{"rich_text":[{}],"b":2}}`, `{"type":"paragraph","paragraph":{"rich_text":[{}],"b":2}}`},
	}) {
		p: Write_Plan
		defer write_close(&p)
		if !built(t, &p, strings.concatenate({"[", pair[0], "]"}, context.temp_allocator)) {continue}
		out: Sink
		out.b.buf.allocator = context.temp_allocator
		put_block(&out, &p.tree.roots[0])
		testing.expect_value(t, sink_text(&out), pair[1])
		sized(t, p.tree.roots)
	}
}

// The bytes asked of an allocator.
@(private = "file")
Counter :: struct {
	backing: mem.Allocator,
	bytes:   int,
}

@(private = "file")
counting_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := (^Counter)(data) // lifetime: the Counter of the test
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		c.bytes += size
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Planning takes memory in line with the input, not with the number of parts
// times the size of what stands beside them.
@(private = "file")
planning_is_linear :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	long := strings.repeat("a", 600_000, context.temp_allocator)
	wide := strings.repeat("m", 300_000, context.temp_allocator)
	// Refused: 300 parts would each copy the 300_000 bytes.
	{
		counter := Counter{backing = context.temp_allocator}
		children := strings.concatenate({`[{"paragraph":{"rich_text":[{"text":{"content":"`, long, `"},"x":"`, wide, `"}]}}]`}, context.temp_allocator)
		tree: Tree
		f := tree_build(&tree, children, false, mem.Allocator{counting_proc, &counter})
		testing.expect_value(t, f.status, Status.Invalid_Argument)
		testing.expect_value(t, f.detail, "a block is larger than Notion accepts")
		testing.expectf(t, counter.bytes < 2 * len(children), "%d bytes for %d", counter.bytes, len(children))
	}
	// Accepted: 20 blocks share the 100_000 bytes beside their lists.
	{
		counter := Counter{backing = context.temp_allocator}
		elements := array_of(`{}`, 2000)
		beside := strings.repeat("m", 100_000, context.temp_allocator)
		children := strings.concatenate({`[{"paragraph":{"x":"`, beside, `","rich_text":`, elements, `}}]`}, context.temp_allocator)
		tree: Tree
		f := tree_build(&tree, children, false, mem.Allocator{counting_proc, &counter})
		testing.expect_value(t, f.status, Status.Ok)
		testing.expect_value(t, len(tree.roots), 20)
		testing.expectf(t, counter.bytes < 16 * len(children), "%d bytes for %d", counter.bytes, len(children))
		for b in tree.roots {testing.expect(t, raw_data(b.head) == raw_data(tree.roots[0].head), "one head for all")}
		if len(tree.roots) > 0 {sized(t, tree.roots)}
	}
}

// A continuation that will be followed is 1 to 2,000 bytes, in both scans. The
// one that is not followed is refused before it is copied.
@(test)
followed_cursors_are_bounded :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for length in ([]int{1, 2000, 2001, 0}) {
		cursor := strings.repeat("c", length, context.temp_allocator)
		body := strings.concatenate({`{"results":[],"has_more":true,"next_cursor":"`, cursor, `"}`}, context.temp_allocator)
		fits := length >= 1 && length <= 2000

		id: Id
		next, done, st := scan_children("title", transmute([]u8)body, &id)
		testing.expectf(t, st == (fits ? Status.Ok : Status.Bad_Response) && !done, "find, %d bytes: %v", length, st)
		testing.expect(t, next == (fits ? cursor : ""))
		delete(next)

		list := [1]Block{{kind = "toggle"}}
		up := Block{children = list[:], keep = 1}
		at := 0
		bound: Bound
		defer delete(bound)
		next, st = read_ids(transmute([]u8)body, &up, &at, &bound)
		testing.expectf(t, st == (fits ? Status.Ok : Status.Bad_Response), "resolve, %d bytes: %v", length, st)
		testing.expect(t, next == (fits ? cursor : "") && at == 0)
		delete(next)
	}
}
