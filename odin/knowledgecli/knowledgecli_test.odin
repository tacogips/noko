#+test
#+build darwin
package knowledgecli

import kn "../knowledge"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// ---- parse ------------------------------------------------------------------

SCOPE_ARGS :: []string{"--store", "/s", "--library", "lib", "--notebook", "book", "--topicless"}

@(private)
cat :: proc(parts: ..[]string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for p in parts {append(&out, ..p)}
	return out[:]
}

@(private)
WRITE_ARGS :: proc(verb, id: string, version, revision: string, peer := "") -> []string {
	confirm := cat([]string{"--confirm", verb, "user", id, "lib", "book", "topicless", version, revision})
	if len(peer) > 0 {confirm = cat(confirm, []string{"PEER", peer})}
	return cat([]string{"--actor", "user", "--version", version, "--revision", revision}, confirm)
}

@(test)
parse_accepts_every_verb :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := [][]string {
		cat([]string{"list"}, SCOPE_ARGS, []string{"--limit", "100", "--after", "9", "--output", "json"}),
		cat([]string{"find"}, SCOPE_ARGS, []string{"--title", "東京 メモ"}),
		cat([]string{"show", "7"}, SCOPE_ARGS),
		cat([]string{"related", "7"}, SCOPE_ARGS),
		cat([]string{"export", "7"}, SCOPE_ARGS, []string{"--revision", "2", "--raw-stdout"}),
		cat([]string{"read-attachment", "7"}, SCOPE_ARGS, []string{"--revision", "2", "--digest", strings.repeat("ab", 32, context.temp_allocator), "--raw-stdout"}),
		cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin", "--tag", "person:Ada", "--tag", "x-y:z"}),
		cat([]string{"edit", "7"}, SCOPE_ARGS, WRITE_ARGS("edit", "7", "3", "2"), []string{"--file", "/n.md", "--clear-tags"}),
		cat([]string{"attach", "7"}, SCOPE_ARGS, WRITE_ARGS("attach", "7", "3", "2"), []string{"--media-type", "image/png", "--stdin"}),
		cat([]string{"link", "7", "8"}, SCOPE_ARGS, WRITE_ARGS("link", "7", "3", "2", "8"), []string{"--peer-revision", "1"}),
		cat([]string{"delete", "7"}, SCOPE_ARGS, WRITE_ARGS("delete", "7", "3", "2")),
	}
	for argv, i in cases {
		_, why := parse(argv)
		testing.expectf(t, why == .None, "case %d: %v", i, why)
	}
	req, why := parse(cases[0])
	testing.expect(t, why == .None && req.limit == 100 && req.after == 9 && req.output == .Json && req.topic == nil)
	req, why = parse(cat([]string{"list"}, []string{"--store", "/s", "--library", "l", "--notebook", "b", "--topic", "東京"}))
	testing.expect(t, why == .None && req.topic == "東京" && req.limit == DEFAULT_LIMIT)
}

@(test)
parse_maps_each_fixed_tag_class_name_and_keeps_custom_names :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	fixed := [kn.Tag_Class]string {
		.Topic    = "topic",
		.Category = "category",
		.Decision = "decision",
		.Person   = "person",
		.Event    = "event",
		.Custom   = "x-y",
	}
	for class in kn.Tag_Class {
		tag := strings.concatenate({fixed[class], ":v"}, context.temp_allocator)
		req, why := parse(cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin", "--tag", tag}))
		testing.expectf(t, why == .None && req.tag_count == 1, "%v: %v", class, why)
		testing.expect_value(t, req.tags[0].class, class)
		testing.expect_value(t, tag_class_name(req.tags[0]), fixed[class])
	}
}

@(test)
parse_refuses_bad_forms :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	long := strings.repeat("a", MAX_ARG + 1, context.temp_allocator)
	Case :: struct {
		argv: []string,
		want: Usage,
	}
	show := cat([]string{"show", "7"}, SCOPE_ARGS)
	cases := []Case {
		{{}, .Missing_Verb},
		{{"--help"}, .Help},
		{{"-h"}, .Help},
		{{"--help", "x"}, .Unknown_Verb},
		{{"list", "--help"}, .Unknown_Option},
		{{"bogus"}, .Unknown_Verb},
		{cat(show, []string{"--help"}), .Unknown_Option},
		{cat(show, []string{"--store", "/t"}), .Duplicate_Option},
		{cat(show, []string{"--topic", "x"}), .Conflicting_Option},
		{cat(show, []string{"--stdin"}), .Inapplicable_Option},
		{cat(show, []string{"--revision", "1"}), .Inapplicable_Option},
		{cat(show, []string{"8"}), .Extra_Operand},
		{cat([]string{"show"}, SCOPE_ARGS), .Missing_Operand},
		{cat([]string{"show", "07"}, SCOPE_ARGS), .Bad_Value},
		{cat([]string{"show", "0"}, SCOPE_ARGS), .Bad_Value},
		{cat([]string{"show", "-1"}, SCOPE_ARGS), .Bad_Value},
		{cat([]string{"show", "+1"}, SCOPE_ARGS), .Bad_Value},
		{cat([]string{"show", "18446744073709551616"}, SCOPE_ARGS), .Bad_Value},
		{cat([]string{"show", "18446744073709551615"}, SCOPE_ARGS), .None},
		{cat([]string{"show", "7"}, []string{"--store", "rel", "--library", "l", "--notebook", "b", "--topicless"}), .Bad_Value},
		{cat([]string{"show", "7"}, []string{"--store", "/s", "--library", "l", "--notebook", "b"}), .Missing_Option},
		{cat([]string{"show", "7"}, []string{"--library", "l", "--notebook", "b", "--topicless"}), .Missing_Option},
		{cat([]string{"show", "7"}, []string{"--store", "/s", "--library", "l", "--notebook", "b", "--topic", "owner:x"}), .Bad_Value},
		{cat([]string{"show", "7"}, []string{"--store", "/s", "--library", "l", "--notebook", "b", "--topic", "chat-log"}), .Bad_Value},
		{cat([]string{"show", "7"}, []string{"--store", "/s", "--library", "l", "--notebook", "b", "--topicless", "--output", "yaml"}), .Bad_Value},
		{cat([]string{"show", "7"}, SCOPE_ARGS, []string{long}), .Oversized},
		{cat([]string{"show", "7"}, SCOPE_ARGS, []string{"\xff"}), .Bad_Utf8},
		{cat([]string{"list"}, SCOPE_ARGS, []string{"--limit", "0"}), .Bad_Value},
		{cat([]string{"list"}, SCOPE_ARGS, []string{"--limit", "101"}), .Bad_Value},
		{cat([]string{"list"}, SCOPE_ARGS, []string{"--after", "0"}), .Bad_Value},
		{cat([]string{"find"}, SCOPE_ARGS, []string{"--title", "  "}), .Bad_Value},
		{cat([]string{"find"}, SCOPE_ARGS), .Missing_Option},
		{cat([]string{"export", "7"}, SCOPE_ARGS, []string{"--revision", "2"}), .Missing_Option},
		{cat([]string{"export", "7"}, SCOPE_ARGS, []string{"--revision", "0", "--raw-stdout"}), .Bad_Value},
		{cat([]string{"export", "7"}, SCOPE_ARGS, []string{"--revision", "2", "--raw-stdout", "--output", "json"}), .Inapplicable_Option},
		{cat([]string{"read-attachment", "7"}, SCOPE_ARGS, []string{"--revision", "2", "--raw-stdout", "--digest", "AB"}), .Bad_Value},
		{cat([]string{"read-attachment", "7"}, SCOPE_ARGS, []string{"--revision", "2", "--raw-stdout", "--digest", strings.repeat("AB", 32, context.temp_allocator)}), .Bad_Value},
		{cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0")), .Missing_Option},
		{cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin", "--file", "/n"}), .Conflicting_Option},
		{cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "1"), []string{"--stdin"}), .Bad_Value},
		{cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin", "--clear-tags"}), .Inapplicable_Option},
		{cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin", "--tag", "person:A", "--tag", "person:A"}), .Duplicate_Option},
		{cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin", "--tag", "category:Chat Log"}), .Bad_Value},
		{cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin", "--tag", "nocolon"}), .Bad_Value},
		{cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin", "--tag", "Bad Class:x"}), .Bad_Value},
		{cat([]string{"edit", "7"}, SCOPE_ARGS, WRITE_ARGS("edit", "7", "3", "2"), []string{"--stdin", "--clear-tags", "--tag", "person:A"}), .Conflicting_Option},
		{cat([]string{"edit", "7"}, SCOPE_ARGS, WRITE_ARGS("edit", "7", "3", "2"), []string{"--file", "relative.md"}), .Bad_Value},
		{cat([]string{"attach", "7"}, SCOPE_ARGS, WRITE_ARGS("attach", "7", "3", "2"), []string{"--stdin"}), .Missing_Option},
		{cat([]string{"attach", "7"}, SCOPE_ARGS, WRITE_ARGS("attach", "7", "3", "2"), []string{"--stdin", "--media-type", "png"}), .Bad_Value},
		{cat([]string{"link", "7", "7"}, SCOPE_ARGS, WRITE_ARGS("link", "7", "3", "2", "7"), []string{"--peer-revision", "1"}), .Bad_Value},
		{cat([]string{"link", "7", "8"}, SCOPE_ARGS, WRITE_ARGS("link", "7", "3", "2", "8")), .Missing_Option},
		{cat([]string{"link", "7"}, SCOPE_ARGS, WRITE_ARGS("link", "7", "3", "2", "8"), []string{"--peer-revision", "1"}), .Missing_Operand},
		{cat([]string{"delete", "7"}, SCOPE_ARGS, []string{"--actor", "user", "--version", "3", "--revision", "2"}), .Missing_Option},
		{cat([]string{"delete", "7"}, SCOPE_ARGS, []string{"--actor", "ai", "--version", "3", "--revision", "2", "--confirm", "delete", "user", "7", "lib", "book", "topicless", "3", "2"}), .Bad_Value},
		{cat([]string{"delete", "7"}, SCOPE_ARGS, []string{"--actor", "user", "--version", "3", "--revision", "2", "--confirm", "delete", "user", "7", "lib", "book", "topicless", "3"}), .Bad_Consent},
		{cat([]string{"delete", "7"}, SCOPE_ARGS, []string{"--actor", "user", "--version", "03", "--revision", "2"}), .Bad_Value},
		{cat([]string{"delete", "7"}, SCOPE_ARGS, []string{"--actor", "user", "--version", "3", "--revision", "2", "--confirm", "delete", "ai", "7", "lib", "book", "topicless", "3", "2"}), .Bad_Consent},
	}
	for c, i in cases {
		_, why := parse(c.argv)
		testing.expectf(t, why == c.want, "case %d: got %v want %v", i, why, c.want)
	}
}

// ---- admit ------------------------------------------------------------------

@(private)
good_delete :: proc() -> (Request, Facts) {
	argv := cat([]string{"delete", "7"}, SCOPE_ARGS, WRITE_ARGS("delete", "7", "3", "2"))
	req, _ := parse(argv)
	return req, Facts{version = 3, target = Entity{true, 2}}
}

@(test)
admit_accepts_exact_consent_and_only_then_reads_input :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, facts := good_delete()
	d := admit(req, facts)
	testing.expect(t, d.ok && d.why == .None && d.ops == kn.Operations{.Read, .Delete} && !d.read_input)
	argv := cat([]string{"edit", "7"}, SCOPE_ARGS, WRITE_ARGS("edit", "7", "3", "2"), []string{"--stdin"})
	edit, why := parse(argv)
	testing.expect_value(t, why, Usage.None)
	d = admit(edit, facts)
	testing.expect(t, d.ok && d.read_input && d.ops == kn.Operations{.Read, .Edit})
	for v in Verb {
		ops := required_ops(v)
		testing.expect(t, ops != {})
		testing.expect(t, ops <= kn.Operations{.List, .Read, .Read_Content, .Create, .Edit, .Delete, .Attach, .Link})
		if v != .List && v != .Find && v != .Create {testing.expect(t, .Read in ops)}
	}
}

@(test)
consent_mismatch_refuses_each_field :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	tails := [][]string {
		{"--confirm", "edit", "user", "7", "lib", "book", "topicless", "3", "2"}, // verb
		{"--confirm", "delete", "user", "6", "lib", "book", "topicless", "3", "2"}, // id
		{"--confirm", "delete", "user", "7", "other", "book", "topicless", "3", "2"}, // library
		{"--confirm", "delete", "user", "7", "lib", "other", "topicless", "3", "2"}, // notebook
		{"--confirm", "delete", "user", "7", "lib", "book", "topic", "x", "3", "2"}, // topic presence
		{"--confirm", "delete", "user", "7", "lib", "book", "topicless", "4", "2"}, // version
		{"--confirm", "delete", "user", "7", "lib", "book", "topicless", "3", "3"}, // revision
		{"--confirm", "delete", "user", "7", "lib", "book", "topicless", "3", "2", "PEER", "8"}, // stray peer
	}
	for tail, i in tails {
		argv := cat([]string{"delete", "7"}, SCOPE_ARGS, []string{"--actor", "user", "--version", "3", "--revision", "2"}, tail)
		req, why := parse(argv)
		testing.expectf(t, why == .None, "case %d parse %v", i, why)
		d := admit(req, Facts{version = 3, target = Entity{true, 2}})
		testing.expectf(t, !d.ok && d.why == .Consent_Mismatch && !d.read_input, "case %d: %v", i, d)
	}
	// A topic of the wrong text with the right presence is also a mismatch.
	argv := cat([]string{"delete", "7"}, []string{"--store", "/s", "--library", "lib", "--notebook", "book", "--topic", "a"}, []string{"--actor", "user", "--version", "3", "--revision", "2", "--confirm", "delete", "user", "7", "lib", "book", "topic", "b", "3", "2"})
	req, _ := parse(argv)
	testing.expect_value(t, admit(req, Facts{version = 3, target = Entity{true, 2}}).why, Why.Consent_Mismatch)
}

@(test)
stale_and_hidden_state_refuses :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	req, facts := good_delete()
	stale := facts
	stale.version = 4
	testing.expect_value(t, admit(req, stale).why, Why.Stale_Version)
	rev := facts
	rev.target.revision = 3
	testing.expect_value(t, admit(req, rev).why, Why.Stale_Revision)
	hidden := facts
	hidden.target = Entity{false, 2}
	testing.expect_value(t, admit(req, hidden).why, Why.Not_Found)
	// The hidden revision is not exposed: a hidden note refuses before revision.
	hidden.target.revision = 99
	testing.expect_value(t, admit(req, hidden).why, Why.Not_Found)
}

@(test)
link_checks_peer_visibility_before_revision :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	argv := cat([]string{"link", "7", "8"}, SCOPE_ARGS, WRITE_ARGS("link", "7", "3", "2", "8"), []string{"--peer-revision", "5"})
	req, why := parse(argv)
	testing.expect_value(t, why, Usage.None)
	f := Facts {
		version = 3,
		target  = Entity{true, 2},
		peer    = Entity{true, 5},
	}
	d := admit(req, f)
	testing.expect(t, d.ok && d.ops == kn.Operations{.Read, .Link})
	hidden := f
	hidden.peer = Entity{false, 0}
	testing.expect_value(t, admit(req, hidden).why, Why.Not_Found)
	stale := f
	stale.peer.revision = 6
	testing.expect_value(t, admit(req, stale).why, Why.Stale_Revision)
	// Consent with the wrong peer refuses before anything is observed.
	bad := cat([]string{"link", "7", "8"}, SCOPE_ARGS, WRITE_ARGS("link", "7", "3", "2", "9"), []string{"--peer-revision", "5"})
	req, _ = parse(bad)
	testing.expect_value(t, admit(req, f).why, Why.Consent_Mismatch)
}

@(test)
create_needs_a_free_id :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	argv := cat([]string{"create", "7"}, SCOPE_ARGS, WRITE_ARGS("create", "7", "0", "0"), []string{"--stdin"})
	req, _ := parse(argv)
	testing.expect_value(t, admit(req, Facts{version = 0, id_available = false}).why, Why.ID_Unavailable)
	d := admit(req, Facts{version = 0, id_available = true})
	testing.expect(t, d.ok && d.read_input && d.ops == kn.Operations{.Create})
	testing.expect_value(t, admit(req, Facts{version = 1, id_available = true}).why, Why.Stale_Version)
}

// ---- display ----------------------------------------------------------------

@(test)
display_escapes_controls_bidi_and_secrets :: proc(t: ^testing.T) {
	o := out_make(context.allocator)
	defer out_free(&o)
	put_quoted(&o, "a\x1b[31m\u202e\"\\x\u0085 sk-ABCDEFGH12 東京\n", false)
	text := string(o.buf[:])
	testing.expect(t, !o.failed)
	testing.expect_value(t, text, `"a\u{001b}[31m\u{202e}\"\\x\u{0085} [REDACTED] 東京\u{000a}"`)
	j := out_make(context.allocator)
	defer out_free(&j)
	put_quoted(&j, "t\x07\u202e\xff", true)
	testing.expect_value(t, string(j.buf[:]), `"t\u0007\u202e\ufffd"`)
	short := out_make(context.allocator)
	defer out_free(&short)
	put_quoted(&short, "sk-short", false)
	testing.expect_value(t, string(short.buf[:]), `"sk-short"`)
}

@(test)
numbers_are_decimal_strings_in_json :: proc(t: ^testing.T) {
	v := view_make(.Show, context.allocator)
	defer view_free(&v)
	add(&v, "version", u64(18446744073709551615))
	add(&v, "flag", true)
	o := out_make(context.allocator)
	defer out_free(&o)
	render_view(&o, &v, .Json)
	testing.expect_value(t, string(o.buf[:]), "{\"ok\":true,\"verb\":\"show\",\"version\":\"18446744073709551615\",\"flag\":true}\n")
}

// ---- end to end on real files -------------------------------------------------

@(private)
counter: int

@(private)
Run :: struct {
	code:   int,
	out:    string,
	err:    string,
	in_off: i64, // bytes of stdin consumed
}

@(private)
scratch_root :: proc() -> string {
	for name in ([]cstring{"TMPDIR", "RAVEN_RUN_DIR"}) {
		v := posix.getenv(name)
		if v == nil || len(string(v)) == 0 {continue}
		// The operator refuses links, so tests use the resolved directory.
		if resolved := posix.realpath(v, nil); resolved != nil {
			// The small libc result is left to process exit.
			return strings.clone(string(resolved), context.temp_allocator)
		}
		return string(v)
	}
	return ""
}

@(private)
make_dir :: proc(t: ^testing.T) -> string {
	root := scratch_root()
	testing.expect(t, len(root) > 0, "TMPDIR names the private scratch directory")
	counter += 1
	path := fmt.aprintf("%s/kcli.%d.%d", strings.trim_right(root, "/"), posix.getpid(), counter)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect(t, posix.mkdir(cpath, transmute(posix.mode_t)u16(0o700)) == .OK)
	return path
}

@(private)
open_new :: proc(path: string, data: string) -> i32 {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := i32(posix.open(cpath, {.CREAT, .EXCL, .RDWR, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd >= 0 && len(data) > 0 {_ = write_all(fd, transmute([]u8)data)}
	if fd >= 0 {posix.lseek(posix.FD(fd), 0, .SET)}
	return fd
}

@(private)
slurp :: proc(fd: i32) -> string {
	posix.lseek(posix.FD(fd), 0, .SET)
	buf: [dynamic]u8
	chunk: [4096]u8
	for {
		n := posix.read(posix.FD(fd), raw_data(chunk[:]), len(chunk))
		if n <= 0 {break}
		append(&buf, ..chunk[:n])
	}
	return string(buf[:])
}

@(private)
exec :: proc(t: ^testing.T, dir: string, argv: []string, stdin := "", a := context.allocator, hook: ^Source_Hook = nil) -> Run {
	counter += 1
	// Streams live beside the store, never inside it.
	in_fd := open_new(fmt.tprintf("%s.in.%d", dir, counter), stdin)
	out_fd := open_new(fmt.tprintf("%s.out.%d", dir, counter), "")
	err_fd := open_new(fmt.tprintf("%s.err.%d", dir, counter), "")
	testing.expect(t, in_fd >= 0 && out_fd >= 0 && err_fd >= 0)
	r: Run
	streams := Streams{in_fd, out_fd, err_fd}
	r.code = run_with_source_hook(argv, streams, a, hook) if hook != nil else run(argv, streams, a)
	r.in_off = i64(posix.lseek(posix.FD(in_fd), 0, .CUR))
	r.out = slurp(out_fd)
	r.err = slurp(err_fd)
	posix.close(posix.FD(in_fd))
	posix.close(posix.FD(out_fd))
	posix.close(posix.FD(err_fd))
	return r
}

@(private)
run_free :: proc(r: ^Run) {
	delete(r.out)
	delete(r.err)
}

@(private)
scoped :: proc(dir, topic: string, tail: ..string) -> []string {
	scope: []string
	if len(topic) > 0 {
		scope = []string{"--store", dir, "--library", "lib", "--notebook", "book", "--topic", topic}
	} else {
		scope = []string{"--store", dir, "--library", "lib", "--notebook", "book", "--topicless"}
	}
	return cat(scope, tail)
}

@(private)
consent :: proc(verb, id: string, topic: string, version, revision: u64, peer := "") -> []string {
	v := fmt.tprintf("%d", version)
	r := fmt.tprintf("%d", revision)
	where_ := []string{"topicless"}
	if len(topic) > 0 {where_ = []string{"topic", topic}}
	c := cat([]string{"--actor", "user", "--version", v, "--revision", r, "--confirm", verb, "user", id, "lib", "book"}, where_, []string{v, r})
	if len(peer) > 0 {c = cat(c, []string{"PEER", peer})}
	return c
}

@(private)
private_store :: proc(t: ^testing.T) -> string {
	return make_dir(t)
}

@(private)
image_of :: proc(dir: string) -> string {
	path := fmt.tprintf("%s/knowledge.img", dir)
	fd := i32(posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC}))
	if fd < 0 {return ""}
	defer posix.close(posix.FD(fd))
	return slurp(fd)
}

@(private)
same_image :: proc(dir, before: string) -> bool {
	now := image_of(dir)
	defer delete(now)
	return now == before
}

@(test)
full_note_lifecycle_on_real_files :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	// Empty store: list reports version zero so the first write can use it.
	r := exec(t, dir, cat([]string{"list"}, scoped(dir, "")))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, "version: 0\n") && strings.contains(r.out, "count: 0"))
	run_free(&r)
	// Create from stdin with a Japanese title and tags.
	md := "# 東京メモ\nline two\nline three sk-ABCDEFGH12345\n"
	r = exec(t, dir, cat([]string{"create", "7"}, scoped(dir, ""), consent("create", "7", "", 0, 0), []string{"--stdin", "--tag", "person:Ada", "--tag", "x-y:z"}), md)
	testing.expectf(t, r.code == 0, "create: %v %s", r.code, r.err)
	testing.expect(t, strings.contains(r.out, "version: 1\n") && strings.contains(r.out, "revision: 1\n") && strings.contains(r.out, "changed: true"))
	testing.expect_value(t, r.in_off, i64(len(md)))
	run_free(&r)
	// show: metadata, tags, no body.
	r = exec(t, dir, cat([]string{"show", "7"}, scoped(dir, "")))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, `title: "東京メモ"`) && strings.contains(r.out, "kind=\"tag\" class=\"person\" value=\"Ada\""))
	testing.expect(t, !strings.contains(r.out, "line two"))
	run_free(&r)
	// export is the stored (redacted) Markdown, byte for byte.
	r = exec(t, dir, cat([]string{"export", "7"}, scoped(dir, "", "--revision", "1", "--raw-stdout")))
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.out, "# 東京メモ\nline two\nline three [REDACTED]\n")
	testing.expect_value(t, r.err, "")
	run_free(&r)
	// find by title slug, Unicode included.
	r = exec(t, dir, cat([]string{"find"}, scoped(dir, "", "--title", "東京メモ", "--output", "json")))
	testing.expect_value(t, r.code, 0)
	testing.expect(t, strings.contains(r.out, `"id":"7"`) && strings.has_prefix(r.out, `{"ok":true,"verb":"find"`))
	run_free(&r)
	// edit keeps tags; --clear-tags empties them.
	r = exec(t, dir, cat([]string{"edit", "7"}, scoped(dir, ""), consent("edit", "7", "", 1, 1), []string{"--stdin"}), "# 東京メモ v2\n")
	testing.expectf(t, r.code == 0, "edit: %s", r.err)
	run_free(&r)
	r = exec(t, dir, cat([]string{"show", "7"}, scoped(dir, "")))
	testing.expect(t, strings.contains(r.out, "class=\"person\"") && strings.contains(r.out, "revision: 2\n"))
	run_free(&r)
	r = exec(t, dir, cat([]string{"edit", "7"}, scoped(dir, ""), consent("edit", "7", "", 2, 2), []string{"--stdin", "--clear-tags"}), "# 東京メモ v3\n")
	testing.expect_value(t, r.code, 0)
	run_free(&r)
	r = exec(t, dir, cat([]string{"show", "7"}, scoped(dir, "")))
	testing.expect(t, !strings.contains(r.out, "kind=\"tag\""))
	run_free(&r)
	// attach binary bytes, read them back unchanged.
	bin := "\x00\x01\xfe\xffbinary\r\n\x00"
	r = exec(t, dir, cat([]string{"attach", "7"}, scoped(dir, ""), consent("attach", "7", "", 3, 3), []string{"--media-type", "application/octet-stream", "--stdin"}), bin)
	testing.expectf(t, r.code == 0, "attach: %s", r.err)
	digest := ""
	if at := strings.index(r.out, "digest: \""); at >= 0 {digest = strings.clone(r.out[at + 9:at + 9 + 64], context.temp_allocator)}
	testing.expect_value(t, len(digest), 64)
	run_free(&r)
	r = exec(t, dir, cat([]string{"read-attachment", "7"}, scoped(dir, "", "--revision", "4", "--digest", digest, "--raw-stdout")))
	testing.expect_value(t, r.code, 0)
	testing.expect_value(t, r.out, bin)
	run_free(&r)
	// link, related, delete.
	r = exec(t, dir, cat([]string{"create", "8"}, scoped(dir, ""), consent("create", "8", "", 4, 0), []string{"--stdin"}), "# peer\n")
	testing.expect_value(t, r.code, 0)
	run_free(&r)
	r = exec(t, dir, cat([]string{"link", "7", "8"}, scoped(dir, "", "--peer-revision", "1"), consent("link", "7", "", 5, 4, "8")))
	testing.expectf(t, r.code == 0, "link: %s", r.err)
	run_free(&r)
	r = exec(t, dir, cat([]string{"related", "7"}, scoped(dir, "")))
	testing.expect(t, strings.contains(r.out, "dst=8 kind=\"link\""))
	run_free(&r)
	r = exec(t, dir, cat([]string{"delete", "7"}, scoped(dir, ""), consent("delete", "7", "", 6, 5)))
	testing.expectf(t, r.code == 0, "delete: %s", r.err)
	run_free(&r)
	r = exec(t, dir, cat([]string{"show", "7"}, scoped(dir, "")))
	testing.expect_value(t, r.code, 1)
	testing.expect(t, strings.contains(r.err, "error: not-found"))
	run_free(&r)
	// The retired ID is never reused.
	r = exec(t, dir, cat([]string{"create", "7"}, scoped(dir, ""), consent("create", "7", "", 7, 0), []string{"--stdin"}), "# again\n")
	testing.expect_value(t, r.code, 1)
	testing.expect(t, strings.contains(r.err, "id-unavailable"))
	testing.expect_value(t, r.in_off, i64(0))
	run_free(&r)
}

@(test)
refusals_leave_the_store_identical_and_stdin_unread :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	r := exec(t, dir, cat([]string{"create", "7"}, scoped(dir, ""), consent("create", "7", "", 0, 0), []string{"--stdin"}), "# one\n")
	testing.expect_value(t, r.code, 0)
	run_free(&r)
	before := image_of(dir)
	defer delete(before)
	payload := "# changed\n"
	// Stale version, stale revision, consent mismatch, missing note, bad UTF-8.
	Case :: struct {
		id:    string,
		tail:  []string,
		stdin: string,
		code:  int,
		want:  string,
		read:  bool,
	}
	mismatch := cat([]string{"--actor", "user", "--version", "1", "--revision", "1", "--confirm", "edit", "user", "7", "lib", "book", "topicless", "1", "2"})
	cases := []Case {
		{"7", consent("edit", "7", "", 2, 1), payload, 1, "stale-version", false},
		{"7", consent("edit", "7", "", 1, 2), payload, 1, "stale-revision", false},
		{"7", mismatch, payload, 2, "consent-mismatch", false},
		{"9", consent("edit", "9", "", 1, 1), payload, 1, "not-found", false},
		{"7", consent("edit", "7", "", 1, 1), "bad \xff utf8", 1, "input-not-text", true},
		{"7", consent("edit", "7", "", 1, 1), "nul \x00 byte", 1, "input-not-text", true},
	}
	for c, i in cases {
		r = exec(t, dir, cat([]string{"edit", c.id}, scoped(dir, ""), c.tail, []string{"--stdin"}), c.stdin)
		testing.expectf(t, r.code == c.code && strings.contains(r.err, c.want), "case %d: code %d err %s", i, r.code, r.err)
		testing.expectf(t, (r.in_off > 0) == c.read, "case %d: stdin consumption %d", i, r.in_off)
		testing.expectf(t, same_image(dir, before), "case %d changed the store", i)
		run_free(&r)
	}
}

@(test)
other_scopes_and_hidden_notes_look_absent :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	// Topic scope "東京" and topicless scope each hold one note.
	r := exec(t, dir, cat([]string{"create", "1"}, scoped(dir, "東京"), consent("create", "1", "東京", 0, 0), []string{"--stdin"}), "# in topic\n")
	testing.expect_value(t, r.code, 0)
	run_free(&r)
	r = exec(t, dir, cat([]string{"create", "2"}, scoped(dir, ""), consent("create", "2", "", 1, 0), []string{"--stdin"}), "# topicless\n")
	testing.expect_value(t, r.code, 0)
	run_free(&r)
	for probe in ([]string{"show", "related"}) {
		other := exec(t, dir, cat([]string{probe, "1"}, scoped(dir, "")))
		missing := exec(t, dir, cat([]string{probe, "99"}, scoped(dir, "")))
		testing.expect_value(t, other.code, 1)
		testing.expect_value(t, other.err, missing.err)
		testing.expect_value(t, other.out, missing.out)
		run_free(&other)
		run_free(&missing)
	}
	r = exec(t, dir, cat([]string{"list"}, scoped(dir, "")))
	testing.expect(t, strings.contains(r.out, "id=2") && !strings.contains(r.out, "id=1 "))
	run_free(&r)
	// A link whose peer lives in the other scope is not-found, the same as a
	// missing peer, and publishes nothing.
	before := image_of(dir)
	defer delete(before)
	r = exec(t, dir, cat([]string{"link", "2", "1"}, scoped(dir, "", "--peer-revision", "1"), consent("link", "2", "", 2, 1, "1")))
	hidden_err := strings.clone(r.err)
	defer delete(hidden_err)
	testing.expect_value(t, r.code, 1)
	run_free(&r)
	r = exec(t, dir, cat([]string{"link", "2", "9"}, scoped(dir, "", "--peer-revision", "1"), consent("link", "2", "", 2, 1, "9")))
	testing.expect_value(t, r.err, hidden_err)
	run_free(&r)
	testing.expect(t, same_image(dir, before))
	// Topic presence is literal: editing note 1 as topicless is not-found.
	r = exec(t, dir, cat([]string{"edit", "1"}, scoped(dir, ""), consent("edit", "1", "", 2, 1), []string{"--stdin"}), "# nope\n")
	testing.expect(t, r.code == 1 && strings.contains(r.err, "not-found") && r.in_off == 0)
	run_free(&r)
}

@(test)
paging_scans_past_other_rows_and_continues_from_visible_rows :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	version := u64(0)
	for id in 1 ..= 5 {
		topic := ""
		if id % 2 == 0 {topic = "東京"}
		ids := fmt.tprintf("%d", id)
		r := exec(t, dir, cat([]string{"create", ids}, scoped(dir, topic), consent("create", ids, topic, version, 0), []string{"--stdin"}), fmt.tprintf("# note %d\n", id))
		testing.expect_value(t, r.code, 0)
		run_free(&r)
		version += 1
	}
	r := exec(t, dir, cat([]string{"list"}, scoped(dir, "", "--limit", "2")))
	testing.expect(t, strings.contains(r.out, "id=1 ") && strings.contains(r.out, "id=3 ") && !strings.contains(r.out, "id=5 "))
	testing.expect(t, strings.contains(r.out, "next: 3\n"))
	run_free(&r)
	r = exec(t, dir, cat([]string{"list"}, scoped(dir, "", "--limit", "2", "--after", "3")))
	testing.expect(t, strings.contains(r.out, "id=5 ") && !strings.contains(r.out, "next:"))
	run_free(&r)
}

@(test)
closed_streams_fail_cleanly :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	// A closed output descriptor is a reported failure, not a crash.
	argv := cat([]string{"list"}, scoped(dir, ""))
	r := run(argv, Streams{-1, -1, -1}, context.allocator)
	testing.expect_value(t, r, 1)
}

@(test)
store_must_be_private_and_unlinked :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := make_dir(t)
	defer delete(dir)
	loose := fmt.tprintf("%s/loose", dir)
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(loose, context.temp_allocator), transmute(posix.mode_t)u16(0o755)) == .OK)
	testing.expect(t, posix.chmod(strings.clone_to_cstring(loose, context.temp_allocator), transmute(posix.mode_t)u16(0o755)) == .OK)
	r := exec(t, dir, cat([]string{"list"}, scoped(loose, "")))
	testing.expect_value(t, r.code, 1)
	testing.expect(t, strings.contains(r.err, "unsafe-store"))
	run_free(&r)
	link := fmt.tprintf("%s/link", dir)
	testing.expect(t, posix.symlink(strings.clone_to_cstring(dir, context.temp_allocator), strings.clone_to_cstring(link, context.temp_allocator)) == .OK)
	r = exec(t, dir, cat([]string{"list"}, scoped(link, "")))
	testing.expect_value(t, r.code, 1)
	testing.expect(t, strings.contains(r.err, "unsafe-store"))
	run_free(&r)
	dots := fmt.tprintf("%s/../%s", dir, "x")
	r = exec(t, dir, cat([]string{"list"}, scoped(dots, "")))
	testing.expect_value(t, r.code, 1)
	run_free(&r)
}

@(test)
input_files_must_be_regular_and_bounded :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	input := fmt.tprintf("%s/note.md", dir)
	fd := open_new(input, "# from a file\n")
	posix.close(posix.FD(fd))
	r := exec(t, dir, cat([]string{"create", "7"}, scoped(dir, "", "--file", input), consent("create", "7", "", 0, 0)))
	testing.expectf(t, r.code == 0, "file create: %s", r.err)
	run_free(&r)
	// Hard link, symlink and directory inputs are refused before mutation.
	hard := fmt.tprintf("%s/hard.md", dir)
	testing.expect(t, posix.link(strings.clone_to_cstring(input, context.temp_allocator), strings.clone_to_cstring(hard, context.temp_allocator)) == .OK)
	soft := fmt.tprintf("%s/soft.md", dir)
	testing.expect(t, posix.symlink(strings.clone_to_cstring(input, context.temp_allocator), strings.clone_to_cstring(soft, context.temp_allocator)) == .OK)
	before := image_of(dir)
	defer delete(before)
	for bad, i in ([]string{hard, soft, dir}) {
		r = exec(t, dir, cat([]string{"edit", "7"}, scoped(dir, "", "--file", bad), consent("edit", "7", "", 1, 1)))
		testing.expectf(t, r.code == 1 && strings.contains(r.err, "input-"), "case %d: %d %s", i, r.code, r.err)
		testing.expect(t, same_image(dir, before))
		run_free(&r)
	}
}

@(test)
oversized_stdin_is_refused_without_a_change :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	exact := strings.repeat("a", kn.MAX_MARKDOWN)
	defer delete(exact)
	r := exec(t, dir, cat([]string{"create", "1"}, scoped(dir, ""), consent("create", "1", "", 0, 0), []string{"--stdin"}), exact)
	testing.expectf(t, r.code == 0, "exact limit: %s", r.err)
	run_free(&r)
	over := strings.repeat("a", kn.MAX_MARKDOWN + 1)
	defer delete(over)
	before := image_of(dir)
	defer delete(before)
	r = exec(t, dir, cat([]string{"create", "2"}, scoped(dir, ""), consent("create", "2", "", 1, 0), []string{"--stdin"}), over)
	testing.expect(t, r.code == 1 && strings.contains(r.err, "input-too-large"))
	testing.expect(t, same_image(dir, before))
	run_free(&r)
}

// ---- memory -----------------------------------------------------------------

@(private)
Failing :: struct {
	inner:   mem.Allocator,
	seen:    int,
	fail_at: int,
}

@(private)
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.seen += 1
		if f.seen == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old, old_size, loc)
}

@(test)
every_allocation_failure_exits_cleanly_without_leaks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	version := u64(0)
	for id in 1 ..= 3 {
		ids := fmt.tprintf("%d", id)
		r := exec(t, dir, cat([]string{"create", ids}, scoped(dir, ""), consent("create", ids, "", version, 0), []string{"--stdin", "--tag", "person:Ada"}), fmt.tprintf("# 東京 %d\n", id))
		testing.expect_value(t, r.code, 0)
		run_free(&r)
		version += 1
	}
	r := exec(t, dir, cat([]string{"link", "1", "2"}, scoped(dir, "", "--peer-revision", "1"), consent("link", "1", "", version, 1, "2")))
	testing.expect_value(t, r.code, 0)
	run_free(&r)
	version += 1
	commands := [][]string {
		cat([]string{"list"}, scoped(dir, "", "--limit", "2", "--output", "json")),
		cat([]string{"find"}, scoped(dir, "", "--title", "東京 1")),
		cat([]string{"show", "1"}, scoped(dir, "")),
		cat([]string{"related", "1"}, scoped(dir, "")),
		cat([]string{"export", "3"}, scoped(dir, "", "--revision", "1", "--raw-stdout")),
	}
	for argv, ci in commands {
		finished := false
		for n in 1 ..= 4000 {
			f := Failing {
				inner   = context.allocator,
				fail_at = n,
			}
			a := mem.Allocator{failing_proc, &f}
			res := exec(t, dir, argv, "", a)
			ok := res.code == 0
			testing.expectf(t, res.code == 0 || res.code == 1, "command %d alloc %d: exit %d", ci, n, res.code)
			if !ok {testing.expectf(t, strings.contains(res.err, "error:") || strings.contains(res.err, `"ok":false`), "command %d alloc %d: silent failure", ci, n)}
			// Only the first output for a failure may carry a result; a failed
			// run never prints a partial success.
			if !ok {testing.expectf(t, len(res.out) == 0, "command %d alloc %d: partial output", ci, n)}
			run_free(&res)
			if f.seen < n {
				finished = true
				break
			}
		}
		testing.expectf(t, finished, "command %d never completed", ci)
	}
	_ = version
}

@(test)
failed_publication_is_reported_and_reconcilable :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := private_store(t)
	defer delete(dir)
	r := exec(t, dir, cat([]string{"create", "1"}, scoped(dir, ""), consent("create", "1", "", 0, 0), []string{"--stdin"}), "# one\n")
	testing.expect_value(t, r.code, 0)
	run_free(&r)
	before := image_of(dir)
	defer delete(before)
	// Fail before the atomic replacement: the old image stays and the write is
	// reported as a failure that is safe to repeat after a refresh.
	test_cut = 2
	r = exec(t, dir, cat([]string{"edit", "1"}, scoped(dir, ""), consent("edit", "1", "", 1, 1), []string{"--stdin"}), "# two\n")
	test_cut = 0
	testing.expect_value(t, r.code, 1)
	testing.expect(t, strings.contains(r.err, "io-error"))
	testing.expect(t, same_image(dir, before))
	run_free(&r)
	// Fail after the replacement: the write is durable but unconfirmed.
	test_cut = 5
	r = exec(t, dir, cat([]string{"edit", "1"}, scoped(dir, ""), consent("edit", "1", "", 1, 1), []string{"--stdin"}), "# three\n")
	test_cut = 0
	testing.expect_value(t, r.code, 1)
	testing.expect(t, strings.contains(r.err, "indeterminate") && strings.contains(r.err, "reopen"))
	run_free(&r)
	r = exec(t, dir, cat([]string{"show", "1"}, scoped(dir, "")))
	testing.expect(t, strings.contains(r.out, "revision: 2\n") && strings.contains(r.out, "version: 2\n"))
	run_free(&r)
	// Repeating the old consent now refuses as stale; nothing is duplicated.
	r = exec(t, dir, cat([]string{"edit", "1"}, scoped(dir, ""), consent("edit", "1", "", 1, 1), []string{"--stdin"}), "# three\n")
	testing.expect(t, r.code == 1 && strings.contains(r.err, "stale-version") && r.in_off == 0)
	run_free(&r)
}

@(test)
usage_output_follows_flag_syntax :: proc(t: ^testing.T) {
	testing.expect_value(t, usage_output({"list", "--output", "json"}), Output.Json)
	testing.expect_value(t, usage_output({"list", "--bogus", "--output", "json"}), Output.Json)
	testing.expect_value(t, usage_output({"list", "--output", "json", "--bogus"}), Output.Json)
	testing.expect_value(t, usage_output({"list", "--output", "json", "--output", "text"}), Output.Json)
	testing.expect_value(t, usage_output({"list", "--topic", "--output", "json"}), Output.Text)
	testing.expect_value(t, usage_output({"list", "--title", "--output", "json"}), Output.Text)
	testing.expect_value(t, usage_output({"list", "--output", "xml", "--limit", "1"}), Output.Text)
	testing.expect_value(t, usage_output({"list", "json"}), Output.Text)
	testing.expect_value(t, usage_output({}), Output.Text)
}
