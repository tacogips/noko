#+build darwin
package knowledgecli

// Execution of the ordinary `noko knowledge` forms over the private owner root.
// One store snapshot pins each command: scopes come from it, writes are bound
// to its version and reads recheck that version before any output. Each verb
// fills the output and returns an empty string, or returns a fixed error name.

import kn "../knowledge"
import store "../knowledge/store"
import engine "../searchindex/engine"
import hako "../../vendor/hako/search"
import profile "profile"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"

@(private)
Session :: struct {
	req:     ^Legacy_Request,
	st:      ^store.Store,
	state:   ^kn.State,
	roots:   ^profile.Roots,
	streams: Streams,
	a:       mem.Allocator,
}

@(private)
legacy_fail :: proc(streams: Streams, name: string, code: int) -> int {
	line: [128]u8
	text := fmt.bprintf(line[:], "noko knowledge: error: %s\n", name)
	_ = write_all(streams.err_fd, bytes_of(text))
	return code
}

// Protection is reported as such: the owner can already see the note.
@(private)
reason_text :: proc(r: kn.Reason) -> string {
	if r == .Protected {return "protected"}
	return store_outcome(r).name
}

@(private)
profile_text :: proc(f: profile.Failure) -> string {
	switch f {
	case .None: return ""
	case .No_Home: return "no-home"
	case .Unsafe: return "unsafe-store"
	case .Incompatible: return "incompatible-store"
	case .IO: return "io-error"
	case .Memory: return "out-of-memory"
	}
	return "internal"
}

@(private)
index_text :: proc(f: engine.Failure) -> string {
	switch f {
	case .None: return ""
	case .Invalid: return "invalid-input"
	case .Busy: return "busy"
	case .Missing: return "search-missing"
	case .Corrupt: return "search-corrupt"
	case .Inaccessible: return "search-unsafe"
	case .Stale: return "search-stale"
	case .Refused: return "search-refused"
	case .Interrupted: return "search-interrupted"
	case .Allocation: return "out-of-memory"
	case .Too_Large: return "too-large"
	case .Engine: return "search-engine"
	case .Uncertain: return "search-uncertain"
	}
	return "internal"
}

// Every exact scope the pinned snapshot holds. The strings borrow the state.
@(private)
owner_scopes :: proc(state: ^kn.State, a: mem.Allocator) -> (out: [dynamic]kn.Scope, ok: bool) {
	out = make([dynamic]kn.Scope, a)
	for &n in state.notes {
		topic: Maybe(string)
		if n.has_topic {topic = n.topic}
		known := false
		for x in out {
			if x.library == n.library && x.notebook == n.notebook && topic_equal(x.topic, topic) {
				known = true
				break
			}
		}
		if known {continue}
		if _, err := append(&out, kn.Scope{n.library, n.notebook, topic}); err != nil {
			delete(out)
			return nil, false
		}
	}
	return out, true
}

@(private)
steady_state :: proc(s: ^Session) -> string {
	now, why := store.snapshot(s.st, s.a)
	if why != .None {return reason_text(why)}
	same := now.version == s.state.version
	kn.state_release(&now)
	return "" if same else "stale-version"
}

// Absolute form of a --file path. The reader then refuses links, dot segments
// and anything but one regular file.
@(private)
input_path :: proc(file: string, a: mem.Allocator) -> (string, bool) {
	if strings.has_prefix(file, "/") {return strings.clone(file, a), true}
	buf: [MAX_PATH + 1]u8
	cwd := posix.getcwd(raw_data(buf[:]), c.size_t(len(buf)))
	if cwd == nil {return "", false}
	rest := file
	for strings.has_prefix(rest, "./") {rest = rest[2:]}
	return strings.concatenate({string(cwd), "/", rest}, a), true
}

// The one bounded body source of a write, released by the caller.
@(private)
body_bytes :: proc(s: ^Session) -> (data: []u8, name: string) {
	t: Transfer
	if .Stdin in s.req.seen {
		data, t = read_stdin(s.streams.in_fd, kn.MAX_MARKDOWN, s.a)
	} else {
		path, ok := input_path(s.req.file, s.a)
		if !ok {return nil, transfer_outcome(.Unsafe).name}
		defer delete(path, s.a)
		data, t = read_file(path, kn.MAX_MARKDOWN, s.a)
	}
	if t != .None {return nil, transfer_outcome(t).name}
	return data, ""
}

@(private)
markdown_bytes :: proc(s: ^Session) -> (data: []u8, name: string) {
	data, name = body_bytes(s)
	if name == "" && !kn.utf8_clean(string(data), kn.MAX_MARKDOWN) {
		delete(data, s.a)
		return nil, transfer_outcome(.Not_Text).name
	}
	return data, name
}

// Metadata of one note the owner may read, released by the caller.
@(private)
owner_note :: proc(s: ^Session, operand: string) -> (m: kn.Summary, name: string) {
	id, ok := parse_id(operand)
	if !ok {return {}, "invalid-id"}
	scopes, sok := owner_scopes(s.state, s.a)
	if !sok {return {}, "out-of-memory"}
	defer delete(scopes)
	found, why := kn.detail(s.state, user_grant({.Read}, scopes[:]), kn.Note_ID(id), s.a)
	// An empty store grants no scope, which is the same as an absent note.
	if why != .None {return {}, reason_text(why)}
	return found, ""
}

@(private)
immutable_note :: proc(m: ^kn.Summary) -> bool {
	return m.read_only || m.category != .Knowledge
}

// The body at the displayed revision, its attachments verified.
@(private)
note_body :: proc(s: ^Session, grant: kn.Grant, m: ^kn.Summary) -> (body: string, name: string) {
	text, why := kn.read_markdown(s.state, grant, m.id, m.revision, s.a)
	if why != .None {return "", reason_text(why)}
	if vr := store.verify(s.st, s.state, m.id, s.a); vr != .None {
		kn.drop(text, s.a)
		return "", reason_text(vr)
	}
	return text, ""
}

@(private)
do_add :: proc(s: ^Session, o: ^Out) -> string {
	req := s.req
	data, name := markdown_bytes(s)
	if name != "" {return name}
	defer delete(data, s.a)
	id, ok := kn.next_note_id(s.state)
	if !ok {return "counter-overflow"}
	topic: Maybe(string)
	prefixed := ""
	defer kn.drop(prefixed, s.a)
	if t, has := req.topic.?; has {
		prefixed = strings.concatenate({TOPIC_PREFIX, t}, s.a)
		if len(prefixed) == 0 {return "out-of-memory"}
		topic = prefixed
	}
	prepared, why := kn.markdown_prepare(string(data), s.a)
	if why != .None {return reason_text(why)}
	defer kn.drop(prepared, s.a)
	scopes := [1]kn.Scope{{req.library, req.notebook, topic}}
	create := kn.Create{id, req.library, req.notebook, topic, .Knowledge, req.tags[:req.tag_count], string(data), 0}
	res := store.apply(s.st, s.state.version, user_grant({.Create}, scopes[:]), create, s.a)
	if res.reason != .None {return reason_text(res.reason)}
	put_summary_line(o, u64(res.id), kn.derive_title(prepared))
	return ""
}

@(private)
do_update :: proc(s: ^Session, o: ^Out) -> string {
	m, name := owner_note(s, s.req.operands[0])
	if name != "" {return name}
	defer kn.summary_release(&m, s.a)
	if immutable_note(&m) || m.provenance == .System {return "protected"}
	if m.revision != s.req.revision {return "stale-revision"}
	data, input := markdown_bytes(s)
	if input != "" {return input}
	defer delete(data, s.a)
	prepared, why := kn.markdown_prepare(string(data), s.a)
	if why != .None {return reason_text(why)}
	defer kn.drop(prepared, s.a)
	topic: Maybe(string)
	if m.has_topic {topic = m.topic}
	scopes := [1]kn.Scope{{m.library, m.notebook, topic}}
	edit := kn.Edit{m.id, s.req.revision, topic, m.tags, string(data)}
	res := store.apply(s.st, s.state.version, user_grant({.Read, .Edit}, scopes[:]), edit, s.a)
	if res.reason != .None {return reason_text(res.reason)}
	put_summary_line(o, u64(res.id), kn.derive_title(prepared))
	return ""
}

@(private)
do_show_note :: proc(s: ^Session, o: ^Out) -> string {
	m, name := owner_note(s, s.req.operands[0])
	if name != "" {return name}
	defer kn.summary_release(&m, s.a)
	scopes, ok := owner_scopes(s.state, s.a)
	if !ok {return "out-of-memory"}
	defer delete(scopes)
	body, failed := note_body(s, user_grant({.Read, .Read_Content}, scopes[:]), &m)
	if failed != "" {return failed}
	defer kn.drop(body, s.a)
	if s.req.output == .Json {
		put_note_json(o, &m, body)
	} else {
		put_summary_line(o, u64(m.id), m.title)
		put(o, body)
	}
	put(o, "\n")
	return steady_state(s)
}

@(private)
selected :: proc(req: ^Legacy_Request, n: ^kn.Note) -> bool {
	if .Library in req.seen && n.library != req.library {return false}
	if .Notebook in req.seen && n.notebook != req.notebook {return false}
	if t, has := req.topic.?; has {
		if !n.has_topic || !strings.has_prefix(n.topic, TOPIC_PREFIX) || n.topic[len(TOPIC_PREFIX):] != t {return false}
	}
	if category, has := req.category.?; has && n.category != category {return false}
	return true
}

@(private)
do_list_notes :: proc(s: ^Session, o: ^Out) -> string {
	scopes, ok := owner_scopes(s.state, s.a)
	if !ok {return "out-of-memory"}
	defer delete(scopes)
	grant := user_grant({.Read, .Read_Content}, scopes[:])
	json := s.req.output == .Json
	if json {put(o, `{"notes":[`)}
	count := 0
	// The snapshot is ordered by identifier.
	for &n in s.state.notes {
		if !selected(s.req, &n) {continue}
		m, why := kn.detail(s.state, grant, n.id, s.a)
		if why != .None {return reason_text(why)}
		defer kn.summary_release(&m, s.a)
		if json {
			body, failed := note_body(s, grant, &m)
			if failed != "" {return failed}
			defer kn.drop(body, s.a)
			if count > 0 {put(o, ",")}
			put_note_json(o, &m, body)
		} else {
			put_summary_line(o, u64(m.id), m.title)
		}
		count += 1
	}
	if json {put(o, "]}\n")}
	return steady_state(s)
}

@(private)
do_link_notes :: proc(s: ^Session) -> string {
	src, name := owner_note(s, s.req.operands[0])
	if name != "" {return name}
	defer kn.summary_release(&src, s.a)
	dst, other := owner_note(s, s.req.operands[1])
	if other != "" {return other}
	defer kn.summary_release(&dst, s.a)
	if immutable_note(&src) || immutable_note(&dst) {return "protected"}
	if src.id == dst.id {return "self-link"}
	src_topic, dst_topic: Maybe(string)
	if src.has_topic {src_topic = src.topic}
	if dst.has_topic {dst_topic = dst.topic}
	scopes := [2]kn.Scope{{src.library, src.notebook, src_topic}, {dst.library, dst.notebook, dst_topic}}
	link := kn.Link{src.id, src.revision, dst.id, dst.revision, .Link}
	res := store.apply(s.st, s.state.version, user_grant({.Read, .Link}, scopes[:]), link, s.a)
	if res.reason != .None {return reason_text(res.reason)}
	return ""
}

@(private)
do_attach_file :: proc(s: ^Session, o: ^Out) -> string {
	m, name := owner_note(s, s.req.operands[0])
	if name != "" {return name}
	defer kn.summary_release(&m, s.a)
	if immutable_note(&m) || m.provenance == .System {return "protected"}
	data, input := body_bytes(s)
	if input != "" {return input}
	defer delete(data, s.a)
	topic: Maybe(string)
	if m.has_topic {topic = m.topic}
	scopes := [1]kn.Scope{{m.library, m.notebook, topic}}
	res := store.attach(s.st, s.state.version, user_grant({.Read, .Attach}, scopes[:]), m.id, m.revision, s.req.media_type, data, s.a)
	if res.reason != .None {return reason_text(res.reason)}
	hex := kn.content_hex(kn.content_id_of(data))
	put(o, string(hex[:]))
	put(o, "\n")
	return ""
}

// ---- search -----------------------------------------------------------------

@(private)
source_unmoved :: proc(data: rawptr) -> bool {
	return steady_state((^Session)(data)) == ""
}

when MUTANT == "fail_before_rename" {
	// Seeded publication fault for the real process gate.
	@(private)
	publication_fault :: proc(data: rawptr, p: engine.Phase) -> bool {
		return p == .Before_Rename
	}
}

@(private)
class_selected :: proc(tags: []kn.Tag, class: Maybe(string)) -> bool {
	want, has := class.?
	if !has {return true}
	for t in tags {
		if tag_class_name(t) == want {return true}
	}
	return false
}

@(private)
hit_before :: proc(x, y: hako.Hit) -> bool {
	if x.score != y.score {return x.score > y.score}
	return x.record.key.id < y.record.key.id
}

// Keys the request may rank: filtered before any scoring or limit. Each must be
// held by the pinned generation with its exact current content.
@(private)
eligible_keys :: proc(s: ^Session, p: ^Projection, reader: ^engine.Reader, keys: ^[dynamic]string) -> string {
	for d in p.docs {
		fp, found := engine.reader_lookup(reader, d.key)
		if !found || fp != engine.fingerprint(d.title, d.body) {return "search-stale"}
	}
	at := 0
	for &n in s.state.notes {
		// The owner projection holds every live note in identifier order.
		if at >= len(p.docs) {return "search-stale"}
		key := p.docs[at].key
		at += 1
		if !selected(s.req, &n) || !class_selected(n.tags, s.req.class) {continue}
		if _, err := append(keys, key); err != nil {return "out-of-memory"}
	}
	return ""
}

@(private)
put_hits :: proc(o: ^Out, hits: []hako.Hit, json: bool) {
	if json {put(o, `{"results":[`)}
	for h, i in hits {
		buf: [64]u8
		score := fmt.bprintf(buf[:], "%v", h.score)
		if json {
			if i > 0 {put(o, ",")}
			put(o, `{"id":`)
			put_json_string(o, h.record.key.id)
			put(o, `,"score":`)
			put(o, score)
			put(o, "}")
		} else {
			put(o, h.record.key.id)
			put(o, " ")
			put(o, score)
			put(o, "\n")
		}
	}
	if json {put(o, "]}\n")}
}

@(private)
do_search :: proc(s: ^Session, o: ^Out) -> string {
	context.allocator = s.a
	scopes, ok := owner_scopes(s.state, s.a)
	if !ok {return "out-of-memory"}
	defer delete(scopes)
	projection, pok := project_notes(s.state, user_grant({.Read, .Read_Content}, scopes[:]), s.a)
	if !pok {return "out-of-memory"}
	defer projection_release(&projection)

	// Sync on search: there is no other index writer.
	dir := engine.Dir{s.roots.index_fd, s.roots.index_path}
	target := index_target(s.state, &projection, s.roots.identity)
	hooks := engine.Hooks{data = s, recheck = source_unmoved}
	when MUTANT == "fail_before_rename" {
		hooks.fail = publication_fault
	}
	if _, f := refresh_index(dir, &target, &hooks, s.a); f != .None {return index_text(f)}

	reader, rf := engine.open_reader(dir, s.a)
	if rf != .None {return index_text(rf)}
	defer engine.reader_close(reader)
	if engine.reader_identity(reader) != s.roots.identity || engine.reader_info(reader).vector != target.vector {return "search-stale"}

	keys := make([dynamic]string, s.a)
	defer delete(keys)
	if name := eligible_keys(s, &projection, reader, &keys); name != "" {return name}

	json := s.req.output == .Json
	if len(keys) == 0 {
		put_hits(o, nil, json)
		return steady_state(s)
	}
	subset, sf := engine.reader_subset(reader, .Word, keys[:])
	if sf != .None {return index_text(sf)}
	defer hako.close(subset)
	// Every eligible key is ranked, then ties are ordered by key and limited.
	query := hako.Query{scope = engine.SCOPE, kind = .Document, text = s.req.operands[0], relaxed = false, limit = len(keys)}
	hits, herr := hako.query(subset, query)
	if herr != .None {return index_text(engine.engine_failure(herr))}
	defer hako.free_hits(hits)
	slice.sort_by(hits, hit_before)
	if vf := engine.reader_verify(reader); vf != .None {return index_text(vf)}
	put_hits(o, hits[:min(len(hits), s.req.limit)], json)
	return steady_state(s)
}

run_legacy :: proc(argv: []string, streams: Streams, a: mem.Allocator) -> int {
	req, why := parse_legacy(argv)
	if why != .None {return legacy_fail(streams, usage_outcome(why).name, EXIT_USAGE)}
	roots, pf := profile.open_roots(a)
	if pf != .None {return legacy_fail(streams, profile_text(pf), EXIT_FAIL)}
	defer profile.close(&roots)
	st, opened := store.open(roots.store_fd, a)
	if opened != .None {return legacy_fail(streams, reason_text(opened), EXIT_FAIL)}
	defer store.close(st)
	state, loaded := store.snapshot(st, a)
	if loaded != .None {return legacy_fail(streams, reason_text(loaded), EXIT_FAIL)}
	defer kn.state_release(&state)

	s := Session{&req, st, &state, &roots, streams, a}
	o := out_make(a)
	defer out_free(&o)
	name := ""
	switch req.verb {
	case .Add: name = do_add(&s, &o)
	case .Show: name = do_show_note(&s, &o)
	case .List: name = do_list_notes(&s, &o)
	case .Search: name = do_search(&s, &o)
	case .Link: name = do_link_notes(&s)
	case .Attach: name = do_attach_file(&s, &o)
	case .Update: name = do_update(&s, &o)
	}
	if name != "" {return legacy_fail(streams, name, EXIT_FAIL)}
	if o.failed {return legacy_fail(streams, "out-of-memory", EXIT_FAIL)}
	if !write_all(streams.out_fd, o.buf[:]) {return legacy_fail(streams, "output-failed", EXIT_FAIL)}
	return EXIT_OK
}

// Read-only local-user note inspection. The callback borrows already scrubbed
// text for one call. Returning false aborts the page. No index is opened.
Inspect_Note :: struct {
	id: kn.Note_ID,
	revision: u64,
	title, body: string,
}

Inspect_Note_Read :: proc(user: rawptr, note: Inspect_Note) -> bool
Inspect_Note_Status :: enum u8 {Failed, Ready, Unconfigured, Refused, Removed, Busy}
Inspect_Notes_Result :: struct {
	status: Inspect_Note_Status,
	device, inode: u64,
	next: kn.Note_ID,
}

inspect_notes :: proc(home: string, id, after: kn.Note_ID, revision, device, inode: u64, user: rawptr, emit: Inspect_Note_Read, a: mem.Allocator) -> Inspect_Notes_Result {
	if emit == nil {return {}}
	fd, absent, ok := profile.open_notes_read(home)
	if absent {return {status = .Unconfigured}}
	if !ok {return {status = .Refused}}
	facts: posix.stat_t
	stat_ok := posix.fstat(posix.FD(fd), &facts) == .OK
	if !stat_ok || (device != 0 || inode != 0) && (device != u64(u32(facts.st_dev)) || inode != u64(facts.st_ino)) {
		if posix.close(posix.FD(fd)) != .OK {return {}}
		return {status = .Removed}
	}
	st, opened := store.open(fd, a)
	closed := posix.close(posix.FD(fd)) == .OK
	if opened != .None {return {status = .Refused}}
	result: Inspect_Notes_Result
	if closed {
		result = inspect_note_snapshot(st, id, after, revision, user, emit, a)
	}
	if !store.close_checked(st) {return {}}
	if result.status == .Ready {
		again, missing, reopened := profile.open_notes_read(home)
		if !reopened || missing {return {status = .Removed}}
		next: posix.stat_t
		same := posix.fstat(posix.FD(again), &next) == .OK && next.st_dev == facts.st_dev && next.st_ino == facts.st_ino
		if posix.close(posix.FD(again)) != .OK {return {}}
		if !same {return {status = .Removed}}
		result.device, result.inode = u64(u32(facts.st_dev)), u64(facts.st_ino)
	}
	return result
}

@(private)
inspect_note_snapshot :: proc(st: ^store.Store, id, after: kn.Note_ID, revision: u64, user: rawptr, emit: Inspect_Note_Read, a: mem.Allocator) -> Inspect_Notes_Result {
	state, loaded := store.snapshot(st, a)
	if loaded != .None {return {status = .Busy if loaded == .Busy else .Refused}}
	defer kn.state_release(&state)
	scopes, ok := owner_scopes(&state, a)
	if !ok {return {}}
	defer delete(scopes)
	grant := user_grant({.List, .Read, .Read_Content}, scopes[:])
	s := Session{st = st, state = &state, a = a}
	next: kn.Note_ID
	if id == 0 {
		rows, why := kn.list(&state, grant, {}, after, min(kn.MAX_PAGE, 98), a)
		if why != .None {return {status = .Refused}}
		defer kn.page_release(&rows, a)
		next = rows.next
		for &r in rows.rows {
			if !inspect_note_emit(user, emit, &r, "", a) {return {}}
		}
	} else {
		row, why := kn.detail(&state, grant, id, a)
		if why != .None {return {status = .Removed if why == .Missing else .Refused}}
		defer kn.summary_release(&row, a)
		if row.revision != revision {return {status = .Removed}}
		body, failed := note_body(&s, grant, &row)
		if failed != "" {return {status = .Refused}}
		defer {
			if len(body) > 0 {mem.zero_explicit(raw_data(body), len(body))}
			kn.drop(body, a)
		}
		if !inspect_note_emit(user, emit, &row, body, a) {return {}}
	}
	if steady_state(&s) != "" {return {status = .Removed}}
	return {status = .Ready, next = next}
}

@(private)
inspect_note_emit :: proc(user: rawptr, emit: Inspect_Note_Read, row: ^kn.Summary, body: string, a: mem.Allocator) -> bool {
	title, content := out_make(a), out_make(a)
	defer out_free(&title)
	defer {
		if len(content.buf) > 0 {mem.zero_explicit(raw_data(content.buf[:]), len(content.buf))}
		out_free(&content)
	}
	put_quoted(&title, row.title, false)
	rest := body
	for rest != "" && !content.failed {
		end := strings.index_byte(rest, '\n')
		if end < 0 {
			put_quoted(&content, rest, false)
			break
		}
		put_quoted(&content, rest[:end], false)
		put_byte(&content, '\n')
		rest = rest[end + 1:]
	}
	if title.failed || content.failed {return false}
	return emit(user, {row.id, row.revision, string(title.buf[:]), string(content.buf[:])})
}
