// The two reads that need more than one request: a child page by its title (also
// used for the page path of a write) and the bytes of a Notion-hosted file block.
package connector_notion

import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"
import transport "../transport"

@(private)
MAX_RESULTS :: 100

// What one listed child says about the title that is looked for.
@(private)
Child :: enum u8 {
	Other,   // certainly not that page: another type, another title, or gone
	Wanted,
	Unclear, // it could be that page, so the listing cannot prove a miss
}

@(private = "file")
child_of :: proc(item: json.Value, title: string) -> (block: json.Object, is: Child) {
	object, is_block := item.(json.Object)
	if !is_block {return nil, .Unclear}
	kind, has_kind := object["type"].(json.String)
	if !has_kind {return nil, .Unclear}
	if kind != "child_page" {return nil, .Other}
	gone := false
	for key in ([?]string{"archived", "in_trash"}) {
		raw, present := object[key]
		if !present {continue}
		flag, is_flag := raw.(json.Boolean)
		if !is_flag {return nil, .Unclear}
		gone = gone || bool(flag)
	}
	if gone {return nil, .Other}
	child, _ := object["child_page"].(json.Object)
	text, titled := child["title"].(json.String)
	if !titled {return nil, .Unclear}
	return object, text == title ? .Wanted : .Other
}

// The continuation of a listing that will be followed, copied out of the page's
// arena: 1 to MAX_CURSOR bytes, so that neither the copy nor the next address
// grows with what an answer says. The caller owns next.
@(private)
followed_cursor :: proc(page: json.Object, allocator := context.allocator) -> (next: string, st: Status) {
	cursor, has_cursor := page["next_cursor"].(json.String)
	if !has_cursor {return "", .Bad_Response}
	return followed_cursor_text(cursor, allocator)
}

@(private)
followed_cursor_text :: proc(cursor: string, allocator := context.allocator) -> (string, Status) {
	if len(cursor) == 0 || len(cursor) > MAX_CURSOR {return "", .Bad_Response}
	copied, err := strings.clone(cursor, allocator)
	if err != nil {return "", .Memory}
	return copied, .Ok
}

// The address of one page of the children of id. cursor "" is the first page.
@(private)
put_children_path :: proc(path: ^Sink, id, cursor: string) {
	put(path, "blocks/", id, "/children?page_size=100")
	if cursor != "" {
		put(path, "&start_cursor=")
		encode_query(path, cursor)
	}
}

// What follows one read page: another request, or why there is none.
@(private)
listing_advance :: proc(pager: ^transport.Pager, cursor: string, bytes: int) -> Fault {
	switch transport.pager_advance(pager, cursor, u64(bytes)) {
	case .More:
	case .Limit:  return fault_of(.Scan_Limit)
	case .Memory: return fault_of(.Memory)
	case .Cycle, .Done:
		return fault_of(.Bad_Response)
	}
	return fault_of(.Ok)
}

// The next cursor of one page of children. id is set, and done, when the page
// holds a child page with that title. A page without it that has an unreadable
// entry is Bad_Response: a write must not take it for a miss.
@(private)
scan_children :: proc(title: string, body: []u8, id: ^Id) -> (next: string, done: bool, st: Status) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	page, parsed := parse_answer(body, mem.dynamic_arena_allocator(&arena))
	if parsed != .Ok {return "", false, parsed}
	results, is_array := page["results"].(json.Array)
	more, is_bool := page["has_more"].(json.Boolean)
	if !is_array || !is_bool || len(results) > MAX_RESULTS {return "", false, .Bad_Response}
	unclear := false
	for item in results {
		block, is := child_of(item, title)
		switch is {
		case .Other:
		case .Unclear:
			unclear = true
		case .Wanted:
			found, has_id := block["id"].(json.String)
			if !has_id || !id_set(id, found) {return "", false, .Bad_Response}
			return "", true, .Ok
		}
	}
	if unclear {return "", false, .Bad_Response}
	if !bool(more) {return "", true, .Ok}
	// The arena ends with this procedure.
	next, st = followed_cursor(page)
	return next, false, st
}

// The child page of parent with exactly that title.
@(private)
look_for_child :: proc(s: ^Session, parent, title: string) -> (id: Id, found: bool, f: Fault) {
	pager: transport.Pager
	transport.pager_open(&pager, MAX_PAGES, u64(MAX_PAGES) * MAX_BODY)
	defer transport.pager_close(&pager)
	cursor: string // owned
	defer delete(cursor)
	for {
		if stopped(s.env) {return {}, false, fault_of(.Cancelled)}
		path: Sink
		defer sink_destroy(&path)
		follow := cursor
		when MUTANT == "cursor_dropped" {
			follow = ""
		}
		put_children_path(&path, parent, follow)
		if path.failed {return {}, false, fault_of(.Memory)}
		resp, cf := call(s, {http = .Get, path = sink_text(&path)})
		defer transport.response_destroy(&resp)
		if cf.status != .Ok {return {}, false, cf}
		next, done, st := scan_children(title, resp.body, &id)
		if st != .Ok {return {}, false, fault_of(st)}
		if done {return id, id.n > 0, fault_of(.Ok)}
		delete(cursor)
		cursor = next
		if a := listing_advance(&pager, cursor, len(resp.body)); a.status != .Ok {return {}, false, a}
	}
}

@(private)
find_child :: proc(s: ^Session, p: ^Plan, out: ^Sink) -> Fault {
	id, found, f := look_for_child(s, p.id, p.title)
	if f.status != .Ok {return f}
	if found {
		put(out, `{"found":true,"id":`)
		quote(out, id_text(&id))
		put(out, "}")
	} else {
		put(out, `{"found":false,"id":null}`)
	}
	return fault_of(out.failed ? .Memory : .Ok)
}

// Only a Notion-hosted file address: https, one of two buckets, no user, no
// fragment and no path that another reader could take apart differently.
trusted_file_url :: proc(url: string) -> bool {
	if !strings.has_prefix(url, "https://") {return false}
	for i in 0 ..< len(url) {
		c := url[i]
		if c < 0x21 || c > 0x7e || c == '#' || c == '\\' {return false}
	}
	rest := url[len("https://"):]
	slash := strings.index_byte(rest, '/')
	if slash < 0 {return false}
	authority := strings.trim_suffix(rest[:slash], ":443")
	shared := authority == "s3.us-west-2.amazonaws.com"
	if !shared && authority != "prod-files-secure.s3.us-west-2.amazonaws.com" {return false}
	path := rest[slash:]
	if query := strings.index_byte(path, '?'); query >= 0 {path = path[:query]}
	if strings.contains(path, "..") {return false}
	for i in 0 ..< len(path) - 2 {
		if path[i] != '%' {continue}
		high, low := path[i + 1], path[i + 2] | 0x20
		if (high == '2' && (low == 'f' || low == 'e')) || (high == '5' && low == 'c') {return false}
	}
	return !shared || strings.has_prefix(path, "/secure.notion-static.com/")
}

// The type of an image by its first bytes, "" when unknown.
image_type :: proc(data: []u8) -> string {
	text := string(data)
	switch {
	case strings.has_prefix(text, "\x89PNG\r\n\x1a\n"):
		return "image/png"
	case strings.has_prefix(text, "\xff\xd8\xff"):
		return "image/jpeg"
	case strings.has_prefix(text, "GIF87a"), strings.has_prefix(text, "GIF89a"):
		return "image/gif"
	case len(text) >= 12 && text[:4] == "RIFF" && text[8:12] == "WEBP":
		return "image/webp"
	}
	return ""
}

// The address of the file of exactly the requested block. Borrowed from arena.
@(private)
file_address :: proc(p: ^Plan, body: []u8, allocator: mem.Allocator) -> (string, Status) {
	block, st := parse_answer(body, allocator)
	if st != .Ok {return "", st}
	object, _ := block["object"].(json.String)
	kind, _ := block["type"].(json.String)
	id, _ := block["id"].(json.String)
	wanted := p.op.kind == .Download_Image ? "image" : "file"
	same := uuid_same(id, p.id)
	when MUTANT == "block_unchecked" {
		same = true
	}
	if object != "block" || kind != wanted || !same {return "", .Not_A_File}
	node, _ := block[wanted].(json.Object)
	source, _ := node["type"].(json.String)
	if source != "file" {return "", .External_File}
	file, _ := node["file"].(json.Object)
	url, has_url := file["url"].(json.String)
	if !has_url || !trusted_file_url(url) {return "", .Download_Failed}
	return url, .Ok
}

// The file request carries no credential.
@(private)
fetch_file :: proc(env: ^Env, url: string) -> (transport.Response, Fault) {
	resp, failure := transport.perform(env.client, {
		method = .GET,
		url = url,
		headers = {{"User-Agent", USER_AGENT}},
		limits = read_limits(MAX_FILE),
		cancel = env.cancel,
	})
	f := fault_of(.Ok)
	if failure.code != .None {
		f = classify(failure.code, failure.status, failure.retry_after, "", nil, nil, 0)
		// The address came from Notion, so a refused one is no mistake of the user.
		if f.status == .Invalid_Argument {f = fault_of(.Download_Failed)}
		// An answer that was not a 2xx is a failed download, whatever it was.
		if failure.status != 0 && (failure.status < 200 || failure.status >= 300) && f.status != .Cancelled && f.status != .Memory {
			f = fault_of(.Download_Failed)
			f.http_status = failure.status
		}
	} else if resp.status < 200 || resp.status >= 300 || len(resp.body) == 0 {
		f = fault_of(.Download_Failed)
		f.http_status = resp.status
	}
	return resp, f
}

@(private)
download_block :: proc(s: ^Session, p: ^Plan, out: ^Sink) -> Fault {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	url: string // borrowed from arena
	{
		resp, f := call(s, {http = .Get, path = p.path})
		defer transport.response_destroy(&resp)
		if f.status != .Ok {return f}
		st: Status
		url, st = file_address(p, resp.body, mem.dynamic_arena_allocator(&arena))
		if st != .Ok {return fault_of(st)}
	}
	file, f := fetch_file(s.env, url)
	defer transport.response_destroy(&file)
	if f.status != .Ok {return f}
	content := ""
	if p.op.kind == .Download_Image {
		content = image_type(file.body)
		if content == "" {return fault_of(.Not_A_File)}
	}
	encoded, err := base64.encode(file.body)
	if err != nil {return fault_of(.Memory)}
	defer delete(encoded)
	digest: [32]u8
	hash.hash_bytes_to_buffer(.SHA256, file.body, digest[:])
	hex: [64]u8
	for b, i in digest {
		hex[2 * i], hex[2 * i + 1] = HEX_LOWER[b >> 4], HEX_LOWER[b & 15]
	}
	if aerr := reserve(&out.b.buf, len(out.b.buf) + len(encoded) + 1024); aerr != nil {return fault_of(.Memory)}
	number: [24]u8
	put(out, `{"blockId":`)
	quote(out, p.id)
	put(out, `,"byteCount":`, strconv.write_int(number[:], i64(len(file.body)), 10))
	if content != "" {put(out, `,"contentType":"`, content, `"`)}
	put(out, `,"dataBase64":"`, encoded, `","sha256":"`, string(hex[:]), `"}`)
	return fault_of(out.failed ? .Memory : .Ok)
}
