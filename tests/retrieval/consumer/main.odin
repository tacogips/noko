// Independent public consumer of odin/retrieval. It imports only exported
// names, owns a private real workboard store per case and never reaches into
// retrieval internals. Expected results come from a brute-force reference over
// the text this program itself committed; the engine is never consulted for
// them. Usage: consumer <private scratch directory> [all|idle|load]
// idle and load exist so the verifier can measure resident growth in isolated
// processes. Metrics are printed as one RETRIEVAL_METRICS JSON line.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import rt "../../../odin/retrieval"
import wb "../../../odin/workboard"
import board "../../../odin/workboard/store"

root: string
cases: int
passes: int

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("retrieval consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

expect_failure :: proc(got, want: rt.Failure, name: string, loc := #caller_location) {
	if got != want {fmt.eprintln("got", got, "want", want)}
	check(got == want, name, loc)
}

T :: proc(s: string) -> wb.Topic_ID {
	t, ok := wb.topic_make(s)
	check(ok, "topic")
	return t
}

// --- real private directories ------------------------------------------------

fresh_dir :: proc(name: string) -> i32 {
	cases += 1
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	return fd
}

dir_path :: proc(name: string) -> string {
	return fmt.tprintf("%s/%s", root, name)
}

file_bytes :: proc(path: string) -> []u8 {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {})
	if fd < 0 {return nil}
	defer posix.close(fd)
	out := make([dynamic]u8, context.temp_allocator)
	chunk: [8192]u8
	for {
		n := posix.read(fd, &chunk[0], len(chunk))
		if n <= 0 {break}
		append(&out, ..chunk[:n])
	}
	return out[:]
}

entry_count :: proc(dir: i32) -> int {
	fd := i32(posix.openat(posix.FD(dir), ".", {.DIRECTORY, .CLOEXEC}))
	check(fd >= 0, "reopen dir")
	d := posix.fdopendir(posix.FD(fd))
	check(d != nil, "fdopendir")
	n := 0
	for {
		e := posix.readdir(d)
		if e == nil {break}
		name := string(cstring(&e.d_name[0]))
		if name != "." && name != ".." {n += 1}
	}
	posix.closedir(d)
	return n
}

// --- host: grant source and guard --------------------------------------------

Host :: struct {
	active:       bool,
	principal:    u64,
	epoch:        u64,
	topics:       [dynamic]wb.Topic_ID,
	tasks:        [dynamic]wb.Task_ID,
	comments:     [dynamic]wb.Comment_ID,
	reads:        int,
	fail_read:    bool,
	hook_at:      int, // run hook just before the nth grant read returns
	hook:         proc(h: ^Host),
	polls:        int,
	interrupt_at: int, // interrupted() reports true from the nth poll (0 = never)
	enters:       int,
	leaves:       int,
}

host_new :: proc(topics: ..wb.Topic_ID) -> ^Host {
	h := new(Host)
	h^ = Host{active = true, principal = 7, epoch = 1}
	for t in topics {append(&h.topics, t)}
	return h
}

host_free :: proc(h: ^Host) {
	delete(h.topics)
	delete(h.tasks)
	delete(h.comments)
	free(h)
}

bump :: proc(h: ^Host) {h.epoch += 1}
revoke :: proc(h: ^Host) {
	h.active = false
	h.epoch += 1
}
revoke_all_tasks :: proc(h: ^Host) {
	clear(&h.tasks)
	h.epoch += 1
}

host_read :: proc(data: rawptr, allocator: mem.Allocator) -> (rt.Grant, bool) {
	h := (^Host)(data)
	h.reads += 1
	if h.hook != nil && h.hook_at == h.reads {h.hook(h)}
	if h.fail_read {return {}, false}
	g := rt.Grant{allocator = allocator, active = h.active, principal = h.principal, epoch = h.epoch}
	topics, e1 := make([]wb.Topic_ID, len(h.topics), allocator)
	tasks, e2 := make([]wb.Task_ID, len(h.tasks), allocator)
	comments, e3 := make([]wb.Comment_ID, len(h.comments), allocator)
	if e1 != .None || e2 != .None || e3 != .None {
		delete(topics, allocator)
		delete(tasks, allocator)
		delete(comments, allocator)
		return {}, false
	}
	copy(topics, h.topics[:])
	copy(tasks, h.tasks[:])
	copy(comments, h.comments[:])
	g.topics, g.tasks, g.comments = topics, tasks, comments
	return g, true
}
host_enter :: proc(data: rawptr) {(^Host)(data).enters += 1}
host_leave :: proc(data: rawptr) {(^Host)(data).leaves += 1}
host_interrupted :: proc(data: rawptr) -> bool {
	h := (^Host)(data)
	h.polls += 1
	return h.interrupt_at > 0 && h.polls >= h.interrupt_at
}

source_of :: proc(h: ^Host) -> rt.Source {
	return rt.Source{data = h, read_grant = host_read, enter = host_enter, leave = host_leave, interrupted = host_interrupted}
}

// --- the corpus and its independent reference -----------------------------------

Item :: struct {
	is_comment: bool,
	id:         u64,
	topic:      wb.Topic_ID,
	text:       string, // title for tasks, body for comments
	eligible:   bool, // topic granted, task granted and, for comments, comment granted
	task_index: int, // owning item for comments
}

Env :: struct {
	dir:     i32,
	name:    string,
	store:   ^board.Store,
	host:    ^Host,
	version: u64,
	items:   [dynamic]Item,
}

env_open :: proc(name: string, topics: ..wb.Topic_ID) -> ^Env {
	e := new(Env)
	e.dir = fresh_dir(name)
	e.name = name
	s, why := board.open(e.dir)
	check(why == .None, "store open")
	e.store = s
	e.host = host_new(..topics)
	return e
}

env_free :: proc(e: ^Env) {
	if e.store != nil {board.close(e.store)}
	posix.close(posix.FD(e.dir))
	host_free(e.host)
	delete(e.items)
	free(e)
}

commit :: proc(e: ^Env, cmd: wb.Command) -> wb.Result {
	r := board.apply(e.store, e.version, cmd)
	check(r.reason == .None, "commit")
	if r.changed {e.version = r.version}
	return r
}

// Topic 'alpha' is granted. granted_task controls the explicit read grant.
add_task :: proc(e: ^Env, topic: string, title: string, granted_task: bool) -> int {
	t := T(topic)
	r := commit(e, wb.Create{topic = t, kind = .Task, title = title})
	if granted_task {
		append(&e.host.tasks, r.task)
		bump(e.host) // a changed permission set advances the epoch
	}
	granted_topic := slice.contains(e.host.topics[:], t)
	append(&e.items, Item{id = u64(r.task), topic = t, text = title, eligible = granted_topic && granted_task})
	return len(e.items) - 1
}

add_comment :: proc(e: ^Env, task_index: int, body: string, granted_comment: bool) -> int {
	parent := e.items[task_index]
	r := commit(e, wb.Add_Comment{task = wb.Task_ID(parent.id), body = body})
	if granted_comment {
		append(&e.host.comments, r.comment)
		bump(e.host)
	}
	append(&e.items, Item{is_comment = true, id = u64(r.comment), topic = parent.topic, text = body, eligible = parent.eligible && granted_comment, task_index = task_index})
	return len(e.items) - 1
}

VISIBLE := [?]string {
	"検索", "検索語の設計", "検", "全文検索エンジン", "café notes", "café notes", "foo OR bar", "say \"hello world\" now",
	"hello world", "world hello", "hello big world", "a.b-c!", "Hello World", "tie one", "tie two", "hello hello hello",
}

build_corpus :: proc(e: ^Env, decoys: bool) {
	for title in VISIBLE {add_task(e, "topic:alpha", title, true)}
	add_comment(e, 8, "検索 comment hello", true)
	add_comment(e, 6, "OR quotes \"x\" y", true)
	add_comment(e, 0, "tie one", true)
	if !decoys {return}
	// Decoys come after the visible rows so identifiers of visible rows stay fixed.
	denied := add_task(e, "topic:alpha", "検索 hello world denied", false)
	add_task(e, "topic:beta", "検索 hello foreign topic", true)
	add_task(e, "topic:beta", "検 hello hello hello hello", true)
	add_task(e, "topic:gamma", "検索語 hello cross scope", false)
	add_comment(e, 0, "検索 revoked comment hello", false)
	add_comment(e, denied, "検索 hello comment of denied task", true)
	add_comment(e, denied, "検 hello hello denied", false)
	foreign_task := add_task(e, "topic:beta", "hello beta", true)
	add_comment(e, foreign_task, "検索 hello foreign comment", true)
}

// Brute force: eligible items that satisfy the view and contain the query as raw text.
reference :: proc(e: ^Env, kinds: rt.Kinds, topic: Maybe(wb.Topic_ID), query: string) -> []string {
	keys := make([dynamic]string, context.temp_allocator)
	for it in e.items {
		if !it.eligible {continue}
		if it.is_comment && .Comment not_in kinds {continue}
		if !it.is_comment && .Task not_in kinds {continue}
		if sel, ok := topic.?; ok && sel != it.topic {continue}
		if strings.contains(it.text, query) {append(&keys, key_of(it.is_comment, it.id))}
	}
	slice.sort(keys[:])
	return keys[:]
}

key_of :: proc(is_comment: bool, id: u64) -> string {
	return fmt.tprintf("%c%020d", 'c' if is_comment else 't', id)
}

hit_key :: proc(h: rt.Hit) -> string {
	if h.kind == .Comment {return key_of(true, u64(h.comment))}
	return key_of(false, u64(h.task))
}

hit_keys :: proc(r: rt.Results) -> []string {
	out := make([]string, len(r.hits), context.temp_allocator)
	for h, i in r.hits {out[i] = hit_key(h)}
	return out
}

// --- measurements --------------------------------------------------------------

recall_num, recall_den, extras, corpus_rows: int
build_ns: i64
indexed_rows: int
payload_bytes, index_bytes: int

BOTH :: rt.Kinds{.Task, .Comment}

refresh_ok :: proc(s: ^rt.Session, view: rt.View) {
	expect_failure(rt.refresh(s, view), .None, "refresh")
}

// Search and release any hits; only the failure matters.
search_f :: proc(s: ^rt.Session, view: rt.View, text: string, limit: int) -> rt.Failure {
	res, f := rt.search(s, view, text, limit)
	rt.results_release(&res)
	return f
}

search_keys :: proc(s: ^rt.Session, view: rt.View, text: string, limit: int) -> (keys: []string, f: rt.Failure) {
	res, fail := rt.search(s, view, text, limit)
	if fail != .None {return nil, fail}
	defer rt.results_release(&res)
	for h, i in res.hits {
		check(h.rank == i + 1, "rank is one-based and dense")
		check(h.version != 0, "revision present")
		check(len(h.title) <= rt.DISPLAY_BYTES && len(h.snippet) <= rt.DISPLAY_BYTES, "bounded display")
	}
	return slice.clone(hit_keys(res), context.temp_allocator), .None
}

// --- cases ---------------------------------------------------------------------

LITERAL_QUERIES := [?]string {
	"検", "検索", "検索語", "検索語の", "é", "é", "foo OR bar", "OR", "\"hello world\"", "hello world", "world hello",
	"hello  world", "hello big", "a.b-c!", "!", ".", "Hello", "hello", "hello hello", "tie", "tie one", "\"", "x\" y", "zzzz", "cafe",
	" 検索 ", "of",
}

case_differential :: proc() {
	plain := env_open("diff-plain", T("topic:alpha"))
	defer env_free(plain)
	build_corpus(plain, false)
	decoy := env_open("diff-decoy", T("topic:alpha"))
	defer env_free(decoy)
	build_corpus(decoy, true)
	check(len(plain.items) <= 48 && len(decoy.items) <= 48, "bounded corpus")
	check(len(decoy.items) > len(plain.items), "decoys exist")
	corpus_rows = len(decoy.items)

	sp, f1 := rt.open(plain.store, source_of(plain.host))
	expect_failure(f1, .None, "open plain")
	defer rt.close(sp)
	sd, f2 := rt.open(decoy.store, source_of(decoy.host))
	expect_failure(f2, .None, "open decoy")
	defer rt.close(sd)

	view := rt.View{kinds = BOTH, mode = .Literal}
	start := time.tick_now()
	refresh_ok(sp, view)
	build_ns = time.duration_nanoseconds(time.tick_since(start))
	refresh_ok(sd, view)
	for it in plain.items {
		if it.eligible {
			indexed_rows += 1
			payload_bytes += len(it.text)
			index_bytes += rt.CODE_BYTES * utf8.rune_count_in_string(it.text)
		}
	}

	for q in LITERAL_QUERIES {
		trimmed := strings.trim_space(q)
		want := reference(plain, BOTH, nil, trimmed)
		full, f := search_keys(sp, view, q, 50)
		expect_failure(f, .None, "search plain")
		recall_den += len(want)
		for k in want {
			if slice.contains(full, k) {recall_num += 1}
		}
		for k in full {
			if !slice.contains(want, k) {extras += 1}
		}
		check(slice.equal(full, want), fmt.tprintf("literal order and ids for %q", q))
		one, f3 := search_keys(sp, view, q, 1)
		expect_failure(f3, .None, "search limit 1")
		check(len(one) == min(1, len(want)) && (len(one) == 0 || one[0] == want[0]), "limit 1 is a prefix")

		// Decoys leave ids, ranks, scores and display fields untouched.
		a, fa := rt.search(sp, view, q, 50)
		b, fb := rt.search(sd, view, q, 50)
		expect_failure(fa, .None, "plain again")
		expect_failure(fb, .None, "decoy search")
		check(len(a.hits) == len(b.hits), "decoy count")
		for i in 0 ..< min(len(a.hits), len(b.hits)) {
			x, y := a.hits[i], b.hits[i]
			check(x.kind == y.kind && x.task == y.task && x.comment == y.comment && x.rank == y.rank, "decoy identity")
			check(x.score == y.score && x.stage == y.stage && x.title == y.title && x.snippet == y.snippet, "decoy fields")
			check(x.stage == .Substring, "literal mode always uses the verified substring path")
		}
		rt.results_release(&a)
		rt.results_release(&b)
	}

	// Kind and topic selectors against the reference.
	for kinds in ([?]rt.Kinds{{.Task}, {.Comment}}) {
		v := rt.View{kinds = kinds, mode = .Literal}
		refresh_ok(sp, v)
		for q in ([?]string{"hello", "検索", "tie one"}) {
			got, f := search_keys(sp, v, q, 50)
			expect_failure(f, .None, "kind search")
			check(slice.equal(got, reference(plain, kinds, nil, q)), "kind selector")
		}
	}
	tv := rt.View{kinds = BOTH, topic = T("topic:alpha"), mode = .Literal}
	refresh_ok(sp, tv)
	got, tf := search_keys(sp, tv, "hello", 50)
	expect_failure(tf, .None, "topic search")
	check(slice.equal(got, reference(plain, BOTH, T("topic:alpha"), "hello")), "topic selector")
	refresh_ok(sd, tv)
	dgot, df := search_keys(sd, tv, "hello", 50)
	expect_failure(df, .None, "decoy topic search")
	check(slice.equal(dgot, got), "decoy topic invariance")

	// Word mode: native short Japanese queries, set equality with raw containment.
	wv := rt.View{kinds = BOTH, mode = .Word}
	refresh_ok(sp, wv)
	refresh_ok(sd, wv)
	for q in ([?]string{"検", "検索", "検索語"}) {
		want := reference(plain, BOTH, nil, q)
		a, fa := search_keys(sp, wv, q, 50)
		b, fb := search_keys(sd, wv, q, 50)
		expect_failure(fa, .None, "word search")
		expect_failure(fb, .None, "word decoy search")
		sorted_a := slice.clone(a, context.temp_allocator)
		slice.sort(sorted_a)
		check(slice.equal(sorted_a, want), fmt.tprintf("word-mode recall for %q", q))
		check(slice.equal(a, b), "word-mode decoy ids and order")
	}
	// Word ranking is index-wide BM25: decoys must not move any score.
	ra, _ := rt.search(sp, wv, "hello", 50)
	rb, _ := rt.search(sd, wv, "hello", 50)
	check(len(ra.hits) > 0 && len(ra.hits) == len(rb.hits), "word hello hits")
	for i in 0 ..< min(len(ra.hits), len(rb.hits)) {
		check(ra.hits[i].task == rb.hits[i].task && ra.hits[i].comment == rb.hits[i].comment, "word decoy order")
		check(ra.hits[i].score == rb.hits[i].score, "word decoy score")
	}
	rt.results_release(&ra)
	rt.results_release(&rb)

	// Warm latency over 100 calls on the literal index.
	refresh_ok(sp, view)
	samples: [100]i64
	for i in 0 ..< 100 {
		t0 := time.tick_now()
		res, f := rt.search(sp, view, "hello world", 10)
		samples[i] = time.duration_nanoseconds(time.tick_since(t0))
		expect_failure(f, .None, "timed search")
		rt.results_release(&res)
	}
	slice.sort(samples[:])
	p95_ns = samples[94]
}
p95_ns: i64

case_lifecycle :: proc() {
	e := env_open("life", T("topic:alpha"))
	defer env_free(e)
	build_corpus(e, true)
	s, f := rt.open(e.store, source_of(e.host))
	expect_failure(f, .None, "open")
	defer rt.close(s)
	view := rt.View{kinds = BOTH, mode = .Literal}

	// No published view yet, and invalid selectors, text and limits.
	f = search_f(s, view, "検索", 5)
	expect_failure(f, .Unavailable, "unpublished")
	expect_failure(rt.refresh(s, rt.View{}), .Invalid, "empty kinds")
	bad_topic := wb.Topic_ID{n = 3}
	expect_failure(rt.refresh(s, rt.View{kinds = BOTH, topic = bad_topic}), .Invalid, "noncanonical topic")
	refresh_ok(s, view)
	long := strings.repeat("x", 4097, context.temp_allocator)
	exact := strings.repeat("x", 4096, context.temp_allocator)
	for text in ([?]string{"", "   ", "a\x00b", "\xff\xfe", long}) {
		f = search_f(s, view, text, 5)
		expect_failure(f, .Invalid, "bad text")
	}
	f = search_f(s, view, exact, 5)
	expect_failure(f, .None, "4096 bytes is allowed")
	for lim in ([?]int{0, -1, 51, 1000}) {
		f = search_f(s, view, "検索", lim)
		expect_failure(f, .Invalid, "bad limit")
	}
	// Trimmed outer whitespace and preserved internal spelling.
	k1, _ := search_keys(s, view, "\t hello world \n", 50)
	check(slice.equal(k1, reference(e, BOTH, nil, "hello world")), "outer whitespace trimmed")

	// A committed write makes the published view stale; refresh republishes. No retry.
	snapshot_keys, _ := search_keys(s, view, "検索", 50)
	check(len(snapshot_keys) > 0, "baseline hits")
	idx := add_task(e, "topic:alpha", "検索 freshly committed", true)
	f = search_f(s, view, "検索", 50)
	expect_failure(f, .Stale, "stale after commit")
	f = search_f(s, view, "検索", 50)
	expect_failure(f, .Stale, "still stale without refresh")
	refresh_ok(s, view)
	k2, _ := search_keys(s, view, "検索", 50)
	check(slice.contains(k2, key_of(false, e.items[idx].id)), "new task found after refresh")

	// Retitle removes the old text from the replaced index.
	r := commit(e, wb.Retitle{id = wb.Task_ID(e.items[idx].id), title = "renamed entirely"})
	check(r.reason == .None, "retitle")
	e.items[idx].text = "renamed entirely"
	refresh_ok(s, view)
	k3, _ := search_keys(s, view, "freshly", 50)
	check(len(k3) == 0, "retired postings disappear")
	k4, _ := search_keys(s, view, "renamed", 50)
	check(len(k4) == 1, "new title found")

	// Grant changes advance the epoch: revoke, restore and permission edits make the view stale.
	bump(e.host)
	f = search_f(s, view, "検索", 50)
	expect_failure(f, .Stale, "epoch change")
	refresh_ok(s, view)
	revoke(e.host)
	f = search_f(s, view, "検索", 50)
	expect_failure(f, .Denied, "revoked principal")
	expect_failure(rt.refresh(s, view), .Denied, "refresh while revoked")
	e.host.active = true
	e.host.epoch += 1 // restore advances the epoch
	f = search_f(s, view, "検索", 50)
	expect_failure(f, .Stale, "restored grant is a new generation")
	refresh_ok(s, view)
	k5, f5 := search_keys(s, view, "検索", 50)
	expect_failure(f5, .None, "after restore")
	check(len(k5) > 0, "hits after restore")

	// Revocation during build: published view and watermark stay as they were.
	before, _ := search_keys(s, view, "hello", 50)
	e.host.reads = 0
	e.host.hook_at = 2 // the fresh read just before publication
	e.host.hook = bump
	expect_failure(rt.refresh(s, view), .Stale, "grant changed during build")
	e.host.hook = nil
	f = search_f(s, view, "hello", 50) // prior view must not be served on the new grant
	expect_failure(f, .Stale, "no mismatched prior view")
	refresh_ok(s, view)
	after, _ := search_keys(s, view, "hello", 50)
	check(slice.equal(before, after), "rebuild is deterministic")

	// Revocation and change at return, after the query ran.
	e.host.reads = 0
	e.host.hook_at = 2 // second read of search is the guarded one
	e.host.hook = revoke
	f = search_f(s, view, "hello", 50)
	expect_failure(f, .Denied, "revoked during return")
	e.host.hook = nil
	e.host.active = true
	e.host.epoch += 1
	refresh_ok(s, view)
	e.host.reads = 0
	e.host.hook_at = 2
	e.host.hook = bump
	f = search_f(s, view, "zzzz-nothing", 50) // empty results are guarded too
	expect_failure(f, .Stale, "empty result still guarded")
	e.host.hook = nil
	refresh_ok(s, view)

	// Interrupted build leaves live view and watermark untouched.
	e.host.polls, e.host.interrupt_at = 0, 3
	expect_failure(rt.refresh(s, view), .Interrupted, "interrupted build")
	e.host.interrupt_at = 0
	again, f6 := search_keys(s, view, "hello", 50)
	expect_failure(f6, .None, "view survives an interrupted refresh")
	check(slice.equal(again, before), "same results after interruption")
	rt.request_interrupt(s)
	refresh_ok(s, view) // a request made while idle does not poison the next attempt

	// Failing grant provider and source failures.
	e.host.fail_read = true
	expect_failure(rt.refresh(s, view), .Source, "grant read failure")
	f = search_f(s, view, "hello", 5)
	expect_failure(f, .Source, "search needs the provider")
	e.host.fail_read = false
	f = search_f(s, view, "hello", 5)
	expect_failure(f, .None, "provider recovered")

	// The guard is released on every path.
	check(e.host.enters == e.host.leaves, "guard balanced")
	// A different view is a different publication.
	f = search_f(s, rt.View{kinds = {.Task}, mode = .Literal}, "hello", 5)
	expect_failure(f, .Unavailable, "other view is unpublished")
}

case_readonly_and_missing_topic :: proc() {
	e := env_open("readonly", T("topic:alpha"))
	defer env_free(e)
	build_corpus(e, true)
	before := slice.clone(file_bytes(fmt.tprintf("%s/%s", dir_path("readonly"), board.IMAGE_NAME)), context.temp_allocator)
	entries_before := entry_count(e.dir)
	version_before := e.version
	check(len(before) > 0, "image exists")

	s, f := rt.open(e.store, source_of(e.host))
	expect_failure(f, .None, "open")
	defer rt.close(s)
	view := rt.View{kinds = BOTH, mode = .Literal}
	refresh_ok(s, view)
	f = search_f(s, view, "hello", 10)
	expect_failure(f, .None, "search")
	for topic in ([?]string{"topic:never-registered", "topic:beta"}) {
		v := rt.View{kinds = BOTH, topic = T(topic), mode = .Literal}
		refresh_ok(s, v)
		res, ff := rt.search(s, v, "hello", 10)
		expect_failure(ff, .None, "unknown topic is an empty success")
		check(len(res.hits) == 0, "unknown or ungranted topic leaks nothing")
		rt.results_release(&res)
	}
	snap, why := board.snapshot(e.store)
	check(why == .None, "snapshot")
	check(!wb.topic_registered(&snap, T("topic:never-registered")), "no topic registered by search")
	check(snap.version == version_before, "version unchanged")
	wb.state_release(&snap)
	after := file_bytes(fmt.tprintf("%s/%s", dir_path("readonly"), board.IMAGE_NAME))
	check(slice.equal(before, after), "board bytes unchanged")
	check(entry_count(e.dir) == entries_before, "no files created")
}

case_reopen :: proc() {
	e := env_open("reopen", T("topic:alpha"))
	defer env_free(e)
	build_corpus(e, true)
	view := rt.View{kinds = BOTH, mode = .Literal}

	s, _ := rt.open(e.store, source_of(e.host))
	refresh_ok(s, view)
	first, ff := rt.search(s, view, "検索", 50)
	expect_failure(ff, .None, "first search")
	rt.close(s) // results survive close
	check(len(first.hits) > 0, "hits before close")
	board.close(e.store)
	e.store = nil

	reopened, why := board.open(e.dir)
	check(why == .None, "reopen store")
	e.store = reopened
	s2, f2 := rt.open(e.store, source_of(e.host))
	expect_failure(f2, .None, "open after reopen")
	defer rt.close(s2)
	f := search_f(s2, view, "検索", 50)
	expect_failure(f, .Unavailable, "a reopened session starts empty")
	refresh_ok(s2, view)
	second, sf := rt.search(s2, view, "検索", 50)
	expect_failure(sf, .None, "second search")
	check(len(first.hits) == len(second.hits), "same count")
	for i in 0 ..< min(len(first.hits), len(second.hits)) {
		a, b := first.hits[i], second.hits[i]
		check(a.kind == b.kind && a.task == b.task && a.comment == b.comment && a.rank == b.rank, "same ids")
		check(a.version == b.version && a.score == b.score && a.title == b.title && a.snippet == b.snippet, "same fields")
	}
	rt.results_release(&first)
	rt.results_release(&second)
}

case_display_bounds :: proc() {
	e := env_open("bounds", T("topic:alpha"))
	defer env_free(e)
	long := make([dynamic]u8, context.temp_allocator)
	for _ in 0 ..< 1000 {append_string(&long, "検")} // 3000 bytes
	for _ in 0 ..< 10 {append(&long, 'N')}
	title := string(long[:])
	i := add_task(e, "topic:alpha", title, true)
	add_comment(e, i, "plain", true)
	s, _ := rt.open(e.store, source_of(e.host))
	defer rt.close(s)
	view := rt.View{kinds = BOTH, mode = .Literal}
	refresh_ok(s, view)
	res, f := rt.search(s, view, "NNNN", 5)
	expect_failure(f, .None, "search")
	defer rt.results_release(&res)
	check(len(res.hits) == 1, "one hit")
	if len(res.hits) == 1 {
		h := res.hits[0]
		check(len(h.title) == 200 * 3, "title is 200 scalars")
		check(strings.contains(h.snippet, "NNNN"), "snippet windows around the match")
		check(utf8.rune_count_in_string(h.snippet) <= rt.DISPLAY_SCALARS, "snippet bound")
		check(h.kind == .Task && h.stage == .Substring, "kind and stage")
	}
	// The distinct final scalar of the fitting match must remain in the snippet.
	left := strings.repeat("é検🦉á", 20, context.temp_allocator)
	needle := strings.concatenate({strings.repeat("q", 150, context.temp_allocator), "尾"}, context.temp_allocator)
	right := strings.repeat("🦉検éá", 50, context.temp_allocator)
	text := strings.concatenate({left, needle, right}, context.temp_allocator)
	_ = add_task(e, "topic:alpha", text, true)
	refresh_ok(s, view)
	long_hit, lf := rt.search(s, view, needle, 5)
	expect_failure(lf, .None, "interior fitting literal")
	defer rt.results_release(&long_hit)
	check(len(long_hit.hits) == 1, "unique interior hit")
	if len(long_hit.hits) == 1 {
		// Ten five-scalar blocks were before the old window. Drop one more
		// scalar to expose all 151 matched scalars with 49 scalars of context.
		context_text := strings.concatenate({"検🦉á", strings.repeat("é検🦉á", 9, context.temp_allocator)},
			context.temp_allocator)
		want := strings.concatenate({context_text, needle}, context.temp_allocator)
		check(long_hit.hits[0].snippet == want, "exact interior fitting literal window")
	}
}

// --- allocation failure sweep ---------------------------------------------------

Fail_State :: struct {
	parent:  mem.Allocator,
	count:   int,
	fail_at: int,
	hit:     bool,
}

fail_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	st := (^Fail_State)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		st.count += 1
		if st.fail_at > 0 && st.count == st.fail_at {
			st.hit = true
			return nil, .Out_Of_Memory
		}
	}
	return st.parent.procedure(st.parent.data, mode, size, alignment, old, old_size, loc)
}

case_allocation_failures :: proc() {
	e := env_open("alloc", T("topic:alpha"))
	defer env_free(e)
	a := add_task(e, "topic:alpha", "検索 one", true)
	add_task(e, "topic:alpha", "two", true)
	add_comment(e, a, "検索 comment", true)
	view := rt.View{kinds = BOTH, mode = .Literal}
	completed := false
	failures := 0
	for n in 1 ..= 4000 {
		st := Fail_State{parent = context.allocator, fail_at = n}
		allocator := mem.Allocator{procedure = fail_proc, data = &st}
		s, f := rt.open(e.store, source_of(e.host), allocator)
		if f == .None {
			f = rt.refresh(s, view)
			if f == .None {
				res, sf := rt.search(s, view, "検索", 10, allocator)
				if sf == .None {
					check(len(res.hits) == 2, "result under allocation pressure")
					rt.results_release(&res)
				} else {
					failures += 1
					check(sf == .Allocation || sf == .Engine || sf == .Source, "search failure kind")
				}
			} else {
				failures += 1
				check(f == .Allocation || f == .Engine || f == .Source, "refresh failure kind")
			}
			rt.close(s)
		} else {
			failures += 1
			check(f == .Allocation, "open failure kind")
		}
		if !st.hit {
			completed = true
			break
		}
	}
	check(completed, "sweep reached an unaffected run")
	check(failures > 10, "allocation failures were exercised")
}

case_idle_and_load :: proc(load: bool) {
	e := env_open("rss", T("topic:alpha"))
	defer env_free(e)
	build_corpus(e, true)
	if !load {return}
	s, _ := rt.open(e.store, source_of(e.host))
	defer rt.close(s)
	view := rt.View{kinds = BOTH, mode = .Literal}
	refresh_ok(s, view)
	res, f := rt.search(s, view, "hello", 10)
	expect_failure(f, .None, "load search")
	rt.results_release(&res)
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: consumer <private scratch directory> [all|idle|load]")
		os.exit(2)
	}
	root = os.args[1]
	mode := "all" if len(os.args) < 3 else os.args[2]
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	context.allocator = mem.tracking_allocator(&tracking)

	switch mode {
	case "idle": case_idle_and_load(false)
	case "load": case_idle_and_load(true)
	case "all":
		case_differential()
		case_lifecycle()
		case_readonly_and_missing_topic()
		case_reopen()
		case_display_bounds()
		case_allocation_failures()
	case:
		os.exit(2)
	}

	leaks, bad := len(tracking.allocation_map), len(tracking.bad_free_array)
	for _, leak in tracking.allocation_map {
		fmt.eprintln("leak", leak.size, "bytes at", leak.location)
	}
	check(leaks == 0 && bad == 0, "leaks or bad frees")
	if mode == "all" {
		fmt.printfln(
			"RETRIEVAL_METRICS {{\"corpus_rows\":%d,\"recall_num\":%d,\"recall_den\":%d,\"extras\":%d,\"indexed_rows\":%d,\"payload_bytes\":%d,\"encoded_index_bytes\":%d,\"build_ns\":%d,\"warm_p95_ns\":%d,\"peak_tracked_bytes\":%d}}",
			corpus_rows, recall_num, recall_den, extras, indexed_rows, payload_bytes, index_bytes, build_ns, p95_ns, tracking.peak_memory_allocated,
		)
		check(recall_den > 0 && recall_num == recall_den && extras == 0, "full recall and zero extras")
	}
	fmt.println("retrieval consumer ok cases", cases, "checks", passes)
}
