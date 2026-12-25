// Running a write: one request, one upload, or the composite page path and
// publish. Each request is sent once; the first failure ends the command and
// says what is already in Notion.
package connector_notion

import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"
import transport "../transport"

// What a composite command did so far. The lists are comma separated JSON
// objects.
@(private)
Progress :: struct {
	changed:  bool, // a request changed the user's content
	page:     Id,
	url:      string, // borrowed from the plan's arena, holds no sent token
	created:  Sink,
	uploaded: Sink,
	failed:   Sink,
	requests: int,
	blocks:   int,
}

@(private)
progress_destroy :: proc(p: ^Progress) {
	sink_destroy(&p.created)
	sink_destroy(&p.uploaded)
	sink_destroy(&p.failed)
	p^ = {}
}

@(private)
mark_changed :: proc(p: ^Progress) {
	when MUTANT != "partial_hidden" {
		p.changed = true
	}
}

// The outcome of a failed command: once something changed it is partial.
@(private)
settle :: proc(f: Fault, p: ^Progress) -> Fault {
	f := f
	if f.status == .Ok {return f}
	switch {
	case p.changed:
		f.outcome = .Partial
		f.retryable = false
		f.retry_after = -1
	case f.outcome == .None:
		f.outcome = .Not_Sent
		f.retryable = retryable_of(&f)
	}
	return f
}

// Appends text as a JSON string with every sent token replaced. Without memory
// out fails and gets none of text.
@(private)
quote_clean :: proc(s: ^Session, out: ^Sink, text: string) {
	clean: Sink
	defer sink_destroy(&clean)
	list: [MAX_TOKENS]string
	if !redacted(&clean, text, held_tokens(s, &list)) {
		out.failed = true
		return
	}
	quote(out, sink_text(&clean))
}

// The object of ensurePagePath and publishPage, for success and for incomplete.
// The ids in p stay as Notion gave them, for later requests; only what is
// written here is cleaned.
@(private)
put_progress :: proc(out: ^Sink, s: ^Session, plan: ^Write_Plan, p: ^Progress, done: bool) {
	number: [24]u8
	if plan.op.kind == .Page_Path {
		put(out, `{"createdPages":[`, sink_text(&p.created), "]")
		if done {
			put(out, `,"id":`)
			quote_clean(s, out, id_text(&p.page))
		}
		put(out, "}")
		return
	}
	put(out, `{"appendRequests":`, strconv.write_int(number[:], i64(p.requests), 10))
	put(out, `,"blocks":`, strconv.write_int(number[:], i64(p.blocks), 10))
	put(out, `,"createdPages":[`, sink_text(&p.created), `],"failedUploads":[`, sink_text(&p.failed), `],"pageId":`)
	if p.page.n > 0 {
		quote_clean(s, out, id_text(&p.page))
	} else {
		put(out, "null")
	}
	put(out, `,"parentId":`)
	if plan.parent != "" {
		quote(out, plan.parent)
	} else {
		put(out, "null")
	}
	put(out, `,"uploadedFiles":[`, sink_text(&p.uploaded), `],"url":`)
	quote(out, p.url)
	put(out, "}")
}

@(private)
lost_answer :: proc(st: Status) -> Fault {
	f := fault_of(st)
	f.outcome = .Unknown
	return f
}

@(private)
direct_write :: proc(s: ^Session, p: ^Write_Plan, out: ^Sink) -> Fault {
	resp, f := call(s, {http = p.op.http, path = p.path, body = mem.byte_slice(raw_data(p.body), len(p.body))})
	defer transport.response_destroy(&resp)
	if f.status != .Ok {return f}
	if a := append_answer(out, resp.body); a.status != .Ok {return lost_answer(a.status)}
	return fault_of(.Ok)
}

@(private)
upload_only :: proc(s: ^Session, r: ^Request, p: ^Write_Plan, out: ^Sink) -> Fault {
	here := [1]string{"."}
	dirs := r.dirs_n > 0 ? r.dirs[:r.dirs_n] : here[:]
	files: Files
	if !files_open(&files, dirs) {return bad_argument("allow-files")}
	defer files_close(&files)
	up: Uploaded
	defer uploaded_destroy(&up)
	f := upload_file(s, &files, p.file, true, &up)
	if f.status != .Ok {return f}
	put_uploaded(s, out, &up)
	// The upload is there, so a failure to print it must not read as "not sent".
	return out.failed ? lost_answer(.Memory) : fault_of(.Ok)
}

// Failures that end the command; the others only mark one attachment.
@(private)
ends_publish :: proc(st: Status) -> bool {
	#partial switch st {
	case .Cancelled, .Memory, .Not_Signed_In, .Token_Refused, .Write_Not_Allowed, .Store_Failed, .Unsupported:
		return true
	}
	return false
}

// All uploads end before a page is created. Then the blocks are built again with
// the ids, and the two upload lists are written.
@(private)
upload_attachments :: proc(s: ^Session, r: ^Request, p: ^Write_Plan, progress: ^Progress) -> Fault {
	if len(p.tree.attachments) == 0 {return fault_of(.Ok)}
	files: Files
	if r.dirs_n > 0 && !files_open(&files, r.dirs[:r.dirs_n]) {return bad_argument("allow-files")}
	defer files_close(&files)
	for &a in p.tree.attachments {
		if r.dirs_n == 0 {
			a.fault = fault_of(.Files_Not_Allowed)
			continue
		}
		if stopped(s.env) {return fault_of(.Cancelled)}
		up: Uploaded
		defer uploaded_destroy(&up)
		f := upload_file(s, &files, {path = a.path}, false, &up)
		if f.status == .Ok {
			a.id, a.done = up.id, true
			continue
		}
		if ends_publish(f.status) {
			// An upload that no page uses changes nothing of the user's.
			if f.outcome == .Unknown {
				f.outcome = .Not_Sent
				f.retryable = retryable_of(&f)
			}
			return f
		}
		a.fault = f
	}
	if f := tree_build(&p.tree, p.children, true, mem.dynamic_arena_allocator(&p.arena)); f.status != .Ok {return f}
	for &a in p.tree.attachments {
		list := a.done ? &progress.uploaded : &progress.failed
		if len(list.b.buf) > 0 {put(list, ",")}
		if a.done {
			put(list, `{"id":`)
			quote_clean(s, list, id_text(&a.id))
		} else {
			_, code := exit_of(a.fault.status)
			put(list, `{"code":"`, code, `","error":"`, a.fault.status == .Files_Not_Allowed ? DISABLED_TEXT : UPLOAD_FAILED_TEXT, `"`)
		}
		put(list, `,"path":`)
		quote(list, a.path)
		put(list, "}")
	}
	return fault_of(progress.uploaded.failed || progress.failed.failed ? .Memory : .Ok)
}

// Creates a page below parent with title. last keeps the address for the output.
@(private)
create_page :: proc(s: ^Session, p: ^Write_Plan, parent: ^Id, title: string, progress: ^Progress, last: bool) -> Fault {
	body: Sink
	defer sink_destroy(&body)
	put(&body, `{"parent":{"page_id":`)
	quote(&body, id_text(parent))
	put(&body, `},"properties":{"title":{"title":[{"text":{"content":`)
	quote(&body, title)
	put(&body, `}}],"type":"title"}}}`)
	if body.failed {return fault_of(.Memory)}
	text := sink_text(&body)
	resp, f := call(s, {http = .Post, path = "pages", body = mem.byte_slice(raw_data(text), len(text))})
	defer transport.response_destroy(&resp)
	if f.status != .Ok {return f}
	mark_changed(progress)
	created, st := receive_page(s, p, resp.body, title, progress, last)
	if st != .Ok {return lost_answer(st)}
	parent^ = created
	return fault_of(.Ok)
}

// Records the page that Notion's answer body says it made. created is the id as
// given, for later requests. What progress keeps for the output is cleaned of
// every sent token here, while the answer is at hand: a later sign-in never
// leaves an earlier token in it.
@(private)
receive_page :: proc(s: ^Session, p: ^Write_Plan, body: []u8, title: string, progress: ^Progress, last: bool) -> (created: Id, status: Status) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	page, st := parse_answer(body, mem.dynamic_arena_allocator(&arena))
	if st != .Ok {return {}, st}
	found, _ := page["id"].(json.String)
	id: Id
	if !id_set(&id, found) {return {}, .Bad_Response}
	list: [MAX_TOKENS]string
	held := held_tokens(s, &list)
	clean_id: Sink
	defer sink_destroy(&clean_id)
	if !redacted(&clean_id, id_text(&id), held) {return {}, .Memory}
	mark := len(progress.created.b.buf)
	if mark > 0 {put(&progress.created, ",")}
	put(&progress.created, `{"id":`)
	quote(&progress.created, sink_text(&clean_id))
	put(&progress.created, `,"title":`)
	quote(&progress.created, title)
	put(&progress.created, "}")
	if progress.created.failed {
		// A failed put may keep part of itself: only whole entries are reported.
		resize(&progress.created.b.buf, mark)
		return {}, .Memory
	}
	if last {
		if url, has := page["url"].(json.String); has {
			clean: Sink // owned by the plan's arena
			clean.b.buf.allocator = mem.dynamic_arena_allocator(&p.arena)
			if !redacted(&clean, url, held) {return {}, .Memory}
			progress.url = sink_text(&clean)
		}
	}
	return id, .Ok
}

// Finds or creates the pages of the titles below the plan's parent. For publish
// the last title is the page itself, which is always new. progress.page ends as
// the last page.
@(private)
page_path :: proc(s: ^Session, p: ^Write_Plan, progress: ^Progress) -> Fault {
	parent: Id
	if !id_set(&parent, p.parent) {return bad_argument("parentId")}
	made := false
	for title, i in p.titles {
		last := p.op.kind == .Publish && i == len(p.titles) - 1
		// Below a page that was just made nothing can exist.
		if !made && !last {
			id, found, f := look_for_child(s, id_text(&parent), title)
			if f.status != .Ok {return f}
			if found {
				parent = id
				continue
			}
		}
		if f := create_page(s, p, &parent, title, progress, last); f.status != .Ok {return f}
		made = true
	}
	progress.page = parent
	return fault_of(.Ok)
}

// Whether the ids of this block or of a block sent with it are needed later.
@(private)
pending :: proc(b: ^Block) -> bool {
	if len(b.children) > b.keep {return true}
	for &c in b.children[:b.keep] {
		if pending(&c) {return true}
	}
	return false
}

// Takes the id of one of Notion's blocks for list[i]. Its kind must be ours;
// only an append answer (typed false) may leave it out. An id that an earlier
// block of the list has is refused.
@(private)
take_id :: proc(item: json.Value, list: []Block, i: int, typed: bool) -> bool {
	object, is_object := item.(json.Object)
	if !is_object {return false}
	if raw, present := object["type"]; present {
		kind, is_text := raw.(json.String)
		if !is_text || kind != list[i].kind {return false}
	} else if typed {
		return false
	}
	id, _ := object["id"].(json.String)
	if !id_set(&list[i].id, id) {return false}
	for &earlier in list[:i] {
		if uuid_same(id_text(&earlier.id), id) {return false}
	}
	return true
}

// One page of the children of up, from place at. at moves past what was taken.
// Nothing was appended to up yet, so the list is exactly the blocks that were
// sent with it: a short list, a further entry or a further page is refused.
@(private)
read_ids :: proc(body: []u8, up: ^Block, at: ^int) -> (next: string, st: Status) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	page, parsed := parse_answer(body, mem.dynamic_arena_allocator(&arena))
	if parsed != .Ok {return "", parsed}
	results, is_array := page["results"].(json.Array)
	more, is_bool := page["has_more"].(json.Boolean)
	if !is_array || !is_bool || len(results) > up.keep - at^ {return "", .Bad_Response}
	for item in results {
		if !take_id(item, up.children[:up.keep], at^, true) {return "", .Bad_Response}
		at^ += 1
	}
	if at^ >= up.keep {return "", bool(more) ? .Bad_Response : .Ok}
	cursor, has_cursor := page["next_cursor"].(json.String)
	// The list ended early: somebody changed the page meanwhile.
	if !bool(more) || !has_cursor || cursor == "" {return "", .Bad_Response}
	copied, err := strings.clone(cursor)
	if err != nil {return "", .Memory}
	return copied, .Ok
}

// Notion's id of a block that was sent with its parent: the parent's children
// are listed once, and all of those sent with it get their ids.
@(private)
resolve :: proc(s: ^Session, b: ^Block) -> Fault {
	if b.id.n > 0 {return fault_of(.Ok)}
	up := b.up
	if up == nil {return fault_of(.Bad_Response)}
	if f := resolve(s, up); f.status != .Ok {return f}
	pager: transport.Pager
	transport.pager_open(&pager, MAX_PAGES, u64(MAX_PAGES) * MAX_BODY)
	defer transport.pager_close(&pager)
	cursor: string // owned
	defer delete(cursor)
	at := 0
	for {
		if stopped(s.env) {return fault_of(.Cancelled)}
		path: Sink
		defer sink_destroy(&path)
		put(&path, "blocks/", id_text(&up.id), "/children?page_size=100")
		if cursor != "" {
			put(&path, "&start_cursor=")
			encode_query(&path, cursor)
		}
		if path.failed {return fault_of(.Memory)}
		resp, f := call(s, {http = .Get, path = sink_text(&path)})
		defer transport.response_destroy(&resp)
		if f.status != .Ok {return f}
		next, st := read_ids(resp.body, up, &at)
		if st != .Ok {return fault_of(st)}
		delete(cursor)
		cursor = next
		if at >= up.keep {break}
		switch transport.pager_advance(&pager, cursor, u64(len(resp.body))) {
		case .More:
		case .Limit:  return fault_of(.Scan_Limit)
		case .Memory: return fault_of(.Memory)
		case .Cycle, .Done:
			return fault_of(.Bad_Response)
		}
	}
	return fault_of(b.id.n > 0 ? .Ok : .Bad_Response)
}

// Reads the ids of the appended blocks when a later request needs them.
@(private)
appended :: proc(body: []u8, list: []Block) -> Status {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	answer, st := parse_answer(body, mem.dynamic_arena_allocator(&arena))
	if st != .Ok {return st}
	needed := false
	for &b in list {
		if pending(&b) {needed = true}
	}
	if !needed {return .Ok}
	results, is_array := answer["results"].(json.Array)
	if !is_array || len(results) != len(list) {return .Bad_Response}
	for _, i in list {
		if !take_id(results[i], list, i, false) {return .Bad_Response}
	}
	return .Ok
}

// The jobs of the tree, in order, each cut into requests.
@(private)
append_jobs :: proc(s: ^Session, p: ^Write_Plan, progress: ^Progress) -> Fault {
	rendered: Sink
	defer sink_destroy(&rendered)
	for i := 0; i < len(p.tree.jobs); i += 1 {
		job := p.tree.jobs[i]
		parent := id_text(&progress.page)
		if job.parent != nil {
			if f := resolve(s, job.parent); f.status != .Ok {return f}
			parent = id_text(&job.parent.id)
			// The blocks sent with the parent get their ids from its list before
			// this run makes that list longer. One listing names them all.
			for &c in job.parent.children[:job.parent.keep] {
				if !pending(&c) {continue}
				if f := resolve(s, &c); f.status != .Ok {return f}
				break
			}
		}
		path: Sink
		defer sink_destroy(&path)
		put(&path, "blocks/", parent, "/children")
		if path.failed {return fault_of(.Memory)}
		rest := job.list
		for len(rest) > 0 {
			n := take(rest)
			clear(&rendered.b.buf)
			rendered.failed = false
			put_append(&rendered, rest[:n])
			if rendered.failed {return fault_of(.Memory)}
			text := sink_text(&rendered)
			resp, f := call(s, {http = .Patch, path = sink_text(&path), body = mem.byte_slice(raw_data(text), len(text))})
			defer transport.response_destroy(&resp)
			if f.status != .Ok {return f}
			mark_changed(progress)
			progress.requests += 1
			progress.blocks += n
			if st := appended(resp.body, rest[:n]); st != .Ok {return lost_answer(st)}
			rest = rest[n:]
		}
	}
	return fault_of(.Ok)
}

@(private)
composite :: proc(s: ^Session, r: ^Request, p: ^Write_Plan, progress: ^Progress) -> Fault {
	if p.op.kind == .Page_Path {return page_path(s, p, progress)}
	if f := upload_attachments(s, r, p, progress); f.status != .Ok {return f}
	if p.page != "" {
		if !id_set(&progress.page, p.page) {return bad_argument("pageId")}
	} else if f := page_path(s, p, progress); f.status != .Ok {
		return f
	}
	return append_jobs(s, p, progress)
}

// Runs one planned write and appends its value only. A broken composite leaves
// what is in Notion in s.partial.
@(private)
run_write :: proc(s: ^Session, r: ^Request, p: ^Write_Plan, out: ^Sink) -> Fault {
	progress: Progress
	defer progress_destroy(&progress)
	env := s.env
	if env.store == nil || !env.store.open {return settle(fault_of(.Not_Signed_In), &progress)}
	// Before any file or request, so that a read-only account sends nothing.
	if _, _, f := permitted(env, s.account); f.status != .Ok {return settle(f, &progress)}
	switch p.op.kind {
	case .Direct:
		return settle(direct_write(s, p, out), &progress)
	case .Upload:
		return settle(upload_only(s, r, p, out), &progress)
	case .Page_Path, .Publish:
		f := settle(composite(s, r, p, &progress), &progress)
		if f.status == .Ok {
			put_progress(out, s, p, &progress, true)
			if out.failed {return settle(lost_answer(.Memory), &progress)}
		} else if progress.changed {
			put_progress(&s.partial, s, p, &progress, false)
		}
		return f
	}
	return settle(fault_of(.Usage), &progress)
}
