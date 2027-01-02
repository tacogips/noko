#+build darwin
package knowledgecli

import kn "../knowledge"
import store "../knowledge/store"
import "core:mem"

// Test seam: fail the nth publication boundary of the next write. Absent from
// every non-test build.
// Only read under ODIN_TEST; declared always so `odin check` of the test file
// resolves it.
test_cut: int

@(private)
Ctx :: struct {
	req:         ^Request,
	st:          ^store.Store,
	source_read: ^Source_Read,
	a:           mem.Allocator,
	streams:     Streams,
	scopes:      [1]kn.Scope,
	facts:       Facts,
	target:      kn.Summary,
	have_target: bool,
	peer:        kn.Summary,
	have_peer:   bool,
}

// The only grant this package mints: the local user over exact scopes.
@(private)
user_grant :: proc(ops: kn.Operations, scopes: []kn.Scope) -> kn.Grant {
	return kn.Grant{actor = .User, ops = ops, scopes = scopes, indexing = false}
}

@(private)
grant_for :: proc(c: ^Ctx, ops: kn.Operations) -> kn.Grant {
	c.scopes[0] = kn.Scope{c.req.library, c.req.notebook, c.req.topic}
	return user_grant(ops, c.scopes[:])
}

@(private)
topic_filter :: proc(r: ^Request) -> kn.Topic_Filter {
	if t, ok := r.topic.?; ok {return kn.Topic_Filter{kind = .Exact, topic = t}}
	return kn.Topic_Filter{kind = .Absent}
}

// Live User Knowledge notes that a user may change. Everything else is
// treated as absent.
@(private)
eligible :: proc(m: ^kn.Summary) -> bool {
	return m.category == .Knowledge && m.provenance == .User && !m.read_only
}

@(private)
emit_outcome :: proc(c: ^Ctx, oc: Outcome) -> int {
	o := out_make(c.a)
	defer out_free(&o)
	render_error(&o, oc, c.req.output)
	if o.failed {
		_ = write_all(c.streams.err_fd, bytes_of("noko knowledge: error: out-of-memory\n"))
	} else {
		_ = write_all(c.streams.err_fd, o.buf[:])
	}
	return oc.code
}

@(private)
fail_store :: proc(c: ^Ctx, r: kn.Reason) -> int {
	return emit_outcome(c, store_outcome(r))
}

@(private)
fail_why :: proc(c: ^Ctx, w: Why) -> int {
	return emit_outcome(c, why_outcome(w))
}

@(private)
output_failed :: proc(c: ^Ctx) -> int {
	return emit_outcome(c, Outcome{"output-failed", "the result was not delivered; inspect the store before repeating a write", EXIT_FAIL})
}

// Publish a rendered view to stdout, whole or not at all.
@(private)
emit_view :: proc(c: ^Ctx, v: ^View) -> int {
	return emit_labeled_view(c, v, verb_name(v.verb))
}

@(private)
emit_labeled_view :: proc(c: ^Ctx, v: ^View, label: string) -> int {
	if v.failed {return fail_store(c, .Out_Of_Memory)}
	o := out_make(c.a)
	defer out_free(&o)
	render_operation(&o, v, c.req.output, label)
	if o.failed {return fail_store(c, .Out_Of_Memory)}
	if c.source_read != nil {return source_disclose(c, o.buf[:])}
	if !write_all(c.streams.out_fd, o.buf[:]) {return output_failed(c)}
	return EXIT_OK
}

@(private)
version_of :: proc(c: ^Ctx) -> (v: u64, r: kn.Reason) {
	state, why := store.snapshot(c.st, c.a)
	if why != .None {return 0, why}
	v = state.version
	kn.state_release(&state)
	return v, .None
}

// Reads that span several store calls report only when the global version did
// not move across them.
@(private)
steady :: proc(c: ^Ctx, start: u64) -> kn.Reason {
	v, why := version_of(c)
	if why != .None {return why}
	if v != start {return .Stale_Version}
	return .None
}

// Eligible detail of one note, or none. Hidden, missing, deleted and
// ineligible notes are all simply absent.
@(private)
read_detail :: proc(c: ^Ctx, id: kn.Note_ID) -> (m: kn.Summary, have: bool, r: kn.Reason) {
	sum, why := store.detail(c.st, grant_for(c, {.Read}), id, c.a)
	#partial switch why {
	case .None:
	case .Missing, .Denied: return {}, false, .None
	case: return {}, false, why
	}
	if !eligible(&sum) {
		kn.summary_release(&sum, c.a)
		return {}, false, .None
	}
	return sum, true, .None
}

// Observe everything admit needs. The create preflight applies the real
// domain to a disposable snapshot with an empty body: nothing is persisted.
@(private)
gather :: proc(c: ^Ctx) -> kn.Reason {
	req := c.req
	state, why := store.snapshot(c.st, c.a)
	if why != .None {return why}
	defer kn.state_release(&state)
	c.facts.version = state.version
	if req.verb == .Create {
		probe := kn.Create {
			id                = req.id,
			library           = req.library,
			notebook          = req.notebook,
			topic             = req.topic,
			category          = .Knowledge,
			tags              = req.tags[:req.tag_count],
			markdown          = "",
			expected_revision = 0,
		}
		res := kn.apply(&state, state.version, grant_for(c, {.Create}), probe)
		#partial switch res.reason {
		case .None: c.facts.id_available = true
		case .Exists, .Tombstoned: c.facts.id_available = false
		case: return res.reason
		}
	}
	if has_target(req.verb) {
		c.target, c.have_target, why = read_detail(c, req.id)
		if why != .None {return why}
		if c.have_target {
			c.facts.target = Entity{true, c.target.revision}
			for b in c.target.bindings {
				if b.digest == req.digest {c.facts.has_digest = true}
			}
		}
	}
	if req.verb == .Link {
		c.peer, c.have_peer, why = read_detail(c, req.peer)
		if why != .None {return why}
		if c.have_peer {c.facts.peer = Entity{true, c.peer.revision}}
	}
	return .None
}

@(private)
release_ctx :: proc(c: ^Ctx) {
	if c.have_target {kn.summary_release(&c.target, c.a)}
	if c.have_peer {kn.summary_release(&c.peer, c.a)}
}

@(private)
topic_text :: proc(v: ^View, m: ^kn.Summary) {
	if m.has_topic {
		add(v, "topic", m.topic)
	} else {
		add(v, "topicless", true)
	}
}

@(private)
tag_class_name :: proc(t: kn.Tag) -> string {
	if t.class == .Custom {return t.custom}
	return TAG_CLASS_NAMES[t.class]
}

// One visible page scan shared by list and find. Pages stay alive until the
// caller releases them because rows borrow their strings.
@(private)
Scan :: struct {
	pages:   [dynamic]kn.Page,
	visible: [dynamic]^kn.Summary,
}

@(private)
scan_free :: proc(s: ^Scan, a: mem.Allocator) {
	for &p in s.pages {kn.page_release(&p, a)}
	delete(s.pages)
	delete(s.visible)
}

// Collect up to want visible rows after the cursor, or stop when match
// accepts one. The scan pages past excluded rows.
@(private)
scan :: proc(c: ^Ctx, s: ^Scan, want: int, slug: string) -> kn.Reason {
	req := c.req
	pages, pe := make([dynamic]kn.Page, c.a)
	s.pages = pages
	visible, ve := make([dynamic]^kn.Summary, c.a)
	s.visible = visible
	if pe != .None || ve != .None {return .Out_Of_Memory}
	// The category filter applies before pagination. Without it, and for
	// knowledge, only notes this user may change are listed.
	category := req.category.? or_else .Knowledge
	filter := kn.Filter {
		library  = req.library,
		notebook = req.notebook,
		category = category,
		topic    = topic_filter(req),
	}
	after := req.after
	for {
		page, why := store.list(c.st, grant_for(c, {.List}), filter, after, kn.MAX_PAGE, c.a)
		if why != .None {return why}
		if err := reserve(&s.pages, len(s.pages) + 1); err != nil {
			kn.page_release(&page, c.a)
			return .Out_Of_Memory
		}
		// The reserved capacity makes this append allocation-free.
		_, _ = append(&s.pages, page)
		page = {}
		stored := &s.pages[len(s.pages) - 1]
		for &row in stored.rows {
			if category == .Knowledge && !eligible(&row) {continue}
			if len(slug) > 0 && !kn.slug_matches(row.title, slug) {continue}
			if _, err := append(&s.visible, &row); err != nil {return .Out_Of_Memory}
			if len(s.visible) >= want {return .None}
		}
		if stored.next == 0 {return .None}
		after = stored.next
	}
}

@(private)
do_list :: proc(c: ^Ctx) -> int {
	req := c.req
	s: Scan
	defer scan_free(&s, c.a)
	if why := scan(c, &s, req.limit + 1, ""); why != .None {return fail_store(c, why)}
	if c.source_read == nil {
		if why := steady(c, c.facts.version); why != .None {return fail_store(c, why)}
	}
	v := view_make(.List, c.a)
	defer view_free(&v)
	v.rows_key = "notes"
	add(&v, "version", c.facts.version)
	shown := min(len(s.visible), req.limit)
	add(&v, "count", u64(shown))
	for i in 0 ..< shown {
		m := s.visible[i]
		row: Row
		row_add(&row, "id", u64(m.id))
		row_add(&row, "revision", m.revision)
		row_add(&row, "title", m.title)
		add_row(&v, row)
	}
	if len(s.visible) > req.limit {add(&v, "next", u64(s.visible[req.limit - 1].id))}
	return emit_view(c, &v)
}

@(private)
do_find :: proc(c: ^Ctx) -> int {
	req := c.req
	slug, ok := kn.slug_of(req.title, c.a)
	if !ok {return fail_store(c, .Out_Of_Memory)}
	defer kn.drop(slug, c.a)
	if len(slug) == 0 {return fail_store(c, .Invalid_Text)}
	s: Scan
	defer scan_free(&s, c.a)
	if why := scan(c, &s, 1, slug); why != .None {return fail_store(c, why)}
	if c.source_read == nil {
		if why := steady(c, c.facts.version); why != .None {return fail_store(c, why)}
	}
	if len(s.visible) == 0 {
		if c.source_read != nil {return source_disclose(c, nil, true)}
		return fail_why(c, .Not_Found)
	}
	m := s.visible[0]
	v := view_make(.Find, c.a)
	defer view_free(&v)
	add(&v, "version", c.facts.version)
	add(&v, "id", u64(m.id))
	add(&v, "revision", m.revision)
	add(&v, "title", m.title)
	return emit_view(c, &v)
}

@(private)
do_show :: proc(c: ^Ctx) -> int {
	if why := steady(c, c.facts.version); why != .None {return fail_store(c, why)}
	m := &c.target
	hexes, err := make([][64]u8, len(m.bindings), c.a)
	if err != .None {return fail_store(c, .Out_Of_Memory)}
	defer delete(hexes, c.a)
	v := view_make(.Show, c.a)
	defer view_free(&v)
	v.rows_key = "items"
	add(&v, "version", c.facts.version)
	add(&v, "id", u64(m.id))
	add(&v, "library", m.library)
	add(&v, "notebook", m.notebook)
	topic_text(&v, m)
	add(&v, "revision", m.revision)
	add(&v, "title", m.title)
	for t in m.tags {
		row: Row
		row_add(&row, "kind", "tag")
		row_add(&row, "class", tag_class_name(t))
		row_add(&row, "value", t.value)
		add_row(&v, row)
	}
	for b, i in m.bindings {
		hexes[i] = kn.content_hex(b.digest)
		row: Row
		row_add(&row, "kind", "attachment")
		row_add(&row, "digest", string(hexes[i][:]))
		row_add(&row, "length", b.length)
		row_add(&row, "media", b.media)
		add_row(&v, row)
	}
	return emit_view(c, &v)
}

@(private)
do_related :: proc(c: ^Ctx) -> int {
	req := c.req
	edges, why := store.outgoing(c.st, grant_for(c, {.Read}), req.id, c.a)
	if why != .None {return fail_store(c, why)}
	defer if len(edges) > 0 {delete(edges, c.a)}
	v := view_make(.Related, c.a)
	defer view_free(&v)
	v.rows_key = "edges"
	add(&v, "version", c.facts.version)
	add(&v, "id", u64(req.id))
	// Each destination is checked again by its own detail before inclusion.
	peers := make([dynamic]kn.Summary, c.a)
	defer {
		for &p in peers {kn.summary_release(&p, c.a)}
		delete(peers)
	}
	kinds := make([dynamic]kn.Edge_Kind, c.a)
	defer delete(kinds)
	for e in edges {
		m, have, rc := read_detail(c, e.dst)
		if rc != .None {return fail_store(c, rc)}
		if !have {continue}
		if _, err := append(&peers, m); err != nil {
			kn.summary_release(&m, c.a)
			return fail_store(c, .Out_Of_Memory)
		}
		if _, err := append(&kinds, e.kind); err != nil {return fail_store(c, .Out_Of_Memory)}
	}
	if moved := steady(c, c.facts.version); moved != .None {return fail_store(c, moved)}
	add(&v, "count", u64(len(peers)))
	for p, i in peers {
		row: Row
		row_add(&row, "dst", u64(p.id))
		row_add(&row, "kind", kinds[i] == .Link ? "link" : "derived-from")
		row_add(&row, "revision", p.revision)
		row_add(&row, "title", p.title)
		add_row(&v, row)
	}
	return emit_view(c, &v)
}

@(private)
raw_out :: proc(c: ^Ctx, data: []u8) -> int {
	if !write_all(c.streams.out_fd, data) {return output_failed(c)}
	return EXIT_OK
}

@(private)
do_export :: proc(c: ^Ctx) -> int {
	req := c.req
	text, why := store.read_markdown(c.st, grant_for(c, {.Read, .Read_Content}), req.id, req.revision, c.a)
	if why != .None {return fail_store(c, why)}
	defer kn.drop(text, c.a)
	if moved := steady(c, c.facts.version); moved != .None {return fail_store(c, moved)}
	return raw_out(c, transmute([]u8)text)
}

@(private)
do_read_attachment :: proc(c: ^Ctx) -> int {
	req := c.req
	att, why := store.read_attachment(c.st, grant_for(c, {.Read, .Read_Content}), req.id, req.revision, req.digest, c.a)
	if why != .None {return fail_store(c, why)}
	defer store.attachment_release(&att, c.a)
	if moved := steady(c, c.facts.version); moved != .None {return fail_store(c, moved)}
	return raw_out(c, att.bytes)
}

// Transfer a payload only after admission, then check what the store will
// check again under its lock.
@(private)
load_input :: proc(c: ^Ctx) -> (data: []u8, oc: Outcome, ok: bool) {
	req := c.req
	limit := kn.MAX_ATTACHMENT if req.verb == .Attach else kn.MAX_MARKDOWN
	t: Transfer
	switch req.input {
	case .File: data, t = read_file(req.file, limit, c.a)
	case .Stdin: data, t = read_stdin(c.streams.in_fd, limit, c.a)
	case .None: t = .Unsafe
	}
	if t != .None {return nil, transfer_outcome(t), false}
	if req.verb != .Attach && !kn.utf8_clean(string(data), kn.MAX_MARKDOWN) {
		if len(data) > 0 {delete(data, c.a)}
		return nil, transfer_outcome(.Not_Text), false
	}
	return data, {}, true
}

@(private)
receipt :: proc(c: ^Ctx, r: kn.Result) -> int {
	v := view_make(c.req.verb, c.a)
	defer view_free(&v)
	add(&v, "version", r.version)
	add(&v, "id", u64(r.id))
	add(&v, "revision", r.revision)
	add(&v, "changed", r.changed)
	if c.req.verb == .Link {add(&v, "peer", u64(c.req.peer))}
	return emit_view(c, &v)
}

@(private)
do_write :: proc(c: ^Ctx, d: Decision) -> int {
	req := c.req
	// The store may have moved while we looked; refuse before any payload.
	when MUTANT != "stale_version_skip" {
		if why := steady(c, req.version); why != .None {return fail_store(c, why)}
	}
	data: []u8
	if d.read_input {
		oc: Outcome
		ok: bool
		data, oc, ok = load_input(c)
		if !ok {return emit_outcome(c, oc)}
	}
	defer if len(data) > 0 {delete(data, c.a)}
	g := grant_for(c, d.ops)
	res: kn.Result
	switch req.verb {
	case .Create:
		res = store.apply(c.st, req.version, g, kn.Create{req.id, req.library, req.notebook, req.topic, .Knowledge, req.tags[:req.tag_count], string(data), 0}, c.a)
	case .Edit:
		tags := c.target.tags
		if req.clear_tags {
			tags = nil
		} else if req.tag_count > 0 {
			tags = req.tags[:req.tag_count]
		}
		topic: Maybe(string)
		if c.target.has_topic {topic = c.target.topic}
		res = store.apply(c.st, req.version, g, kn.Edit{req.id, req.revision, topic, tags, string(data)}, c.a)
	case .Delete:
		res = store.apply(c.st, req.version, g, kn.Delete{req.id, req.revision}, c.a)
	case .Link:
		res = store.apply(c.st, req.version, g, kn.Link{req.id, req.revision, req.peer, req.peer_revision, .Link}, c.a)
	case .Attach:
		res = store.attach(c.st, req.version, g, req.id, req.revision, req.media_type, data, c.a)
	case .Show, .Export, .List, .Find, .Read_Attachment, .Related: return fail_store(c, .Invalid)
	}
	if res.reason != .None {return fail_store(c, res.reason)}
	if req.verb == .Attach {
		digest := kn.content_id_of(data)
		hex := kn.content_hex(digest)
		v := view_make(.Attach, c.a)
		defer view_free(&v)
		add(&v, "version", res.version)
		add(&v, "id", u64(res.id))
		add(&v, "revision", res.revision)
		add(&v, "changed", res.changed)
		add(&v, "digest", string(hex[:]))
		add(&v, "length", u64(len(data)))
		add(&v, "media", req.media_type)
		return emit_view(c, &v)
	}
	return receipt(c, res)
}

@(private)
execute :: proc(req: ^Request, streams: Streams, a: mem.Allocator) -> int {
	c := Ctx {
		req     = req,
		a       = a,
		streams = streams,
	}
	if req.raw && is_terminal(streams.out_fd) {
		return emit_outcome(&c, Outcome{"usage-raw-terminal", "redirect stdout to a file or pipe", EXIT_USAGE})
	}
	fd, why := open_store_dir(req.store)
	if why != .None {return fail_store(&c, why)}
	st, orc := store.open(fd, a)
	close_fd(fd)
	if orc != .None {return fail_store(&c, orc)}
	defer store.close(st)
	when ODIN_TEST {
		st.cut = test_cut
	}
	c.st = st
	defer release_ctx(&c)
	if seen := gather(&c); seen != .None {return fail_store(&c, seen)}
	d := admit(req^, c.facts)
	if !d.ok {return fail_why(&c, d.why)}
	switch req.verb {
	case .List: return do_list(&c)
	case .Find: return do_find(&c)
	case .Show: return do_show(&c)
	case .Related: return do_related(&c)
	case .Export: return do_export(&c)
	case .Read_Attachment: return do_read_attachment(&c)
	case .Create, .Edit, .Attach, .Link, .Delete: return do_write(&c, d)
	}
	return EXIT_FAIL
}

// The only entry a process needs. argv is the arguments after the word
// "knowledge"; the streams are borrowed and never closed. Returns 0, 1 or 2.
run :: proc(argv: []string, streams: Streams, a: mem.Allocator) -> int {
	return run_impl(argv, streams, a, nil)
}

@(private)
run_impl :: proc(argv: []string, streams: Streams, a: mem.Allocator, hook: ^Source_Hook) -> int {
	if len(argv) > 0 && argv[0] == "source" {
		cmd, usage := parse_source(argv)
		if usage == .None {return execute_source(&cmd.req, &cmd, streams, a, hook)}
		return emit_usage(streams, a, usage, source_usage_output(argv))
	}
	// One grammar is chosen before anything is opened; a refusal never retries.
	if legacy_routed(argv) {return run_legacy(argv, streams, a)}
	req, usage := parse(argv)
	switch usage {
	case .None:
		if .Source in req.seen {return execute_source(&req, nil, streams, a, hook)}
		return execute(&req, streams, a)
	case .Help:
		if !write_all(streams.out_fd, bytes_of(HELP)) {
			_ = write_all(streams.err_fd, bytes_of("noko knowledge: error: output-failed\n"))
			return EXIT_FAIL
		}
		return EXIT_OK
	case .Missing_Verb, .Unknown_Verb, .Unknown_Option, .Duplicate_Option, .Missing_Option, .Inapplicable_Option, .Conflicting_Option, .Bad_Value, .Missing_Operand, .Extra_Operand, .Bad_Consent, .Oversized, .Bad_Utf8:
	}
	// Usage errors are rendered as JSON only when a well-formed --output json
	// is a real flag of the command line (see usage_output).
	return emit_usage(streams, a, usage, usage_output(argv))
}

@(private)
emit_usage :: proc(streams: Streams, a: mem.Allocator, usage: Usage, output: Output) -> int {
	o := out_make(a)
	defer out_free(&o)
	render_error(&o, usage_outcome(usage), output)
	if o.failed {
		_ = write_all(streams.err_fd, bytes_of("noko knowledge: error: out-of-memory\n"))
	} else {
		_ = write_all(streams.err_fd, o.buf[:])
	}
	return EXIT_USAGE
}
