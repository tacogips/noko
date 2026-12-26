#+test
package documentcli

import "base:runtime"
import "core:strings"
import "core:testing"
import anydoc "../anydoc"
import catalog "../connectors/catalog"
import operator "../operator"

Script_Item :: struct {
	failure:  anydoc.Failure,
	format:   anydoc.Format,
	bytes:    u64,
	markdown: string,
	truncated: bool,
}

// Counts every door to the filesystem and process, and records both channels.
Fake :: struct {
	opens, checks, runs, closes, outs, errs: int,
	open_fail:   Root_Failure,
	child_fail:  Root_Failure,
	reject:      anydoc.Reject,
	host_failure: Run_Failure, // returned with the batch
	close_fail:  bool, // the release of the grant reports a failure
	charged:     u64, // output units the run reports as used
	write_ok:    bool,
	script:      []Script_Item,
	reason:      anydoc.Reason,
	seen_req:    anydoc.Request,
	seen_names:  [dynamic]string,
	out, err:    [dynamic]u8,
	open_roots:  int, // opened and not yet closed
}

fake_host :: proc(fk: ^Fake) -> Host {
	return Host {
		ctx = fk,
		open_root = proc(ctx: rawptr, root: string) -> (i32, Root_Failure) {
			f := (^Fake)(ctx)
			f.opens += 1
			if f.open_fail != .None {return -1, f.open_fail}
			f.open_roots += 1
			return 7, .None
		},
		check_children = proc(ctx: rawptr, fd: i32, names: []string) -> Root_Failure {
			f := (^Fake)(ctx)
			f.checks += 1
			return f.child_fail
		},
		run = proc(ctx: rawptr, req: ^anydoc.Request, fd: i32, allocator: runtime.Allocator) -> (anydoc.Batch, anydoc.Reject, Run_Failure) {
			f := (^Fake)(ctx)
			f.runs += 1
			f.seen_req = req^
			for n in req.names {append(&f.seen_names, n)}
			if f.reject != .None {return {}, f.reject, .None}
			arena := 0
			for it in f.script {arena += len(it.markdown)}
			b, made := anydoc.batch_make(len(req.names), arena, allocator)
			if !made {return {}, .Allocation, .None}
			off := 0
			for it, i in f.script {
				copy(b.arena[off:], it.markdown)
				b.items[i] = anydoc.Item{format = it.format, failure = it.failure, input_bytes = it.bytes, markdown = b.arena[off:off + len(it.markdown)], truncated = it.truncated}
				off += len(it.markdown)
				if it.failure == .None {b.succeeded += 1} else {b.failed += 1}
			}
			b.completed = len(f.script)
			b.reason = f.reason
			b.budget.output = f.charged
			return b, .None, f.host_failure
		},
		close = proc(ctx: rawptr, fd: i32) -> bool {
			f := (^Fake)(ctx)
			f.closes += 1
			f.open_roots -= 1
			return !f.close_fail
		},
		write_out = proc(ctx: rawptr, data: []u8) -> bool {
			f := (^Fake)(ctx)
			f.outs += 1
			if !f.write_ok {return false}
			append(&f.out, ..data)
			return true
		},
		write_err = proc(ctx: rawptr, text: string) {
			f := (^Fake)(ctx)
			f.errs += 1
			append(&f.err, ..transmute([]u8)text)
		},
	}
}

new_fake :: proc() -> Fake {
	return Fake{write_ok = true, reason = .Complete, seen_names = make([dynamic]string, context.temp_allocator), out = make([dynamic]u8, context.temp_allocator), err = make([dynamic]u8, context.temp_allocator)}
}

OK_ARGS := []string{"convert", "--authorize-read", "--directory", "/private/d", "--file", "a.csv"}

argv :: proc(verb: string, rest: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, verb)
	append(&out, ..rest)
	return out[:]
}

// A failure is reported at the caller's line: tests/documentcli/check.py maps it there.
untouched :: proc(t: ^testing.T, f: Fake, what: string, loc := #caller_location) {
	testing.expectf(t, f.opens == 0 && f.checks == 0 && f.runs == 0 && f.closes == 0, "%s touched the host: %d %d %d %d", what, f.opens, f.checks, f.runs, f.closes, loc = loc)
	testing.expectf(t, f.outs == 0 && len(f.out) == 0, "%s wrote stdout", what, loc = loc)
}

@(test)
syntax_errors_touch_nothing :: proc(t: ^testing.T) {
	cases := [][]string {
		{},
		{"detect"},
		{"unknown", "--authorize-read"},
		{"-x"},
		{"convert", "--authorize-read", "--file", "a"},
		{"convert", "--authorize-read", "--directory", "/d", "--file"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "--authorize-read"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "-a"},
		{"convert", "--authorize-read", "--directory", "/d", "--file=a"},
		{"convert", "--authorize-read", "--directory=/d", "--file", "a"},
		{"convert", "--authorize-read", "--authorize-read", "--directory", "/d", "--file", "a"},
		{"convert", "--authorize-read", "--directory", "/d", "--directory", "/e", "--file", "a"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "extra"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--policy", "later"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--output", "text"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--max-input-kib", "0"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--max-input-kib", "01"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--max-input-kib", "+1"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--max-input-kib", "1x"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--max-input-kib", "18446744073709551616"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--converter", "x"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--shell"},
		{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--url", "http://x"},
		{"convert", "--help", "--authorize-read"},
		{"convert", "--authorize-read", "--help"},
		{"--help", "convert"},
		{"-h", "-h"},
		{"detect", "-help"},
	}
	for c in cases {
		f := new_fake()
		code := execute(c, fake_host(&f))
		testing.expectf(t, code == 2, "%v exited %d", c, code)
		untouched(t, f, "syntax error")
		testing.expectf(t, string(f.err[:]) == "noko: document: usage: syntax\n", "%v stderr %q", c, string(f.err[:]))
	}
	// 65 argument slots cannot be exceeded.
	many := make([dynamic]string, context.temp_allocator)
	append(&many, "convert", "--authorize-read", "--directory", "/d")
	for _ in 0 ..< MAX_ARGS + 1 {append(&many, "--file", "x")}
	f := new_fake()
	testing.expect_value(t, execute(many[:], fake_host(&f)), 2)
	untouched(t, f, "capacity")
}

@(test)
catalog_refusals_touch_nothing :: proc(t: ^testing.T) {
	Case :: struct {
		args: []string,
		code: string,
	}
	cases := []Case {
		{{"convert", "--directory", "/d", "--file", "a"}, "noko: document: refused: no_grant\n"},
		{{"detect", "--directory", "/d", "--file", "a"}, "noko: document: refused: no_grant\n"},
		{{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--policy", "stop", "--policy", "continue"}, "noko: document: refused: duplicate_field\n"},
		{{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--output", "json", "--output", "json"}, "noko: document: refused: duplicate_field\n"},
		{{"detect", "--authorize-read", "--directory", "/d", "--file", "a", "--max-output-kib", "1"}, "noko: document: refused: wrong_operation\n"},
		{{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--max-input-kib", "250001"}, "noko: document: refused: bad_value\n"},
		{{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--max-output-kib", "7813"}, "noko: document: refused: bad_value\n"},
		{{"convert", "--authorize-read", "--directory", "/d", "--file", "a/b"}, "noko: document: refused: rejected: bad_name\n"},
		{{"convert", "--authorize-read", "--directory", "/d", "--file", "a", "--file", "a"}, "noko: document: refused: rejected: duplicate_name\n"},
		{{"convert", "--authorize-read", "--directory", "/d", "--file", "ok", "--file", ".."}, "noko: document: refused: rejected: bad_name\n"},
		{{"convert", "--authorize-read", "--directory", "relative", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/a/", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/a//b", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/a/./b", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/a/../b", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/a:b", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/a\\b", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/a\x01", "--file", "a"}, "noko: document: refused: bad_directory\n"},
		{{"convert", "--authorize-read", "--directory", "/\xff", "--file", "a"}, "noko: document: refused: bad_directory\n"},
	}
	for c in cases {
		f := new_fake()
		code := execute(c.args, fake_host(&f))
		testing.expectf(t, code == 2, "%v exited %d", c.args, code)
		untouched(t, f, "refusal")
		testing.expectf(t, string(f.err[:]) == c.code, "%v stderr %q", c.args, string(f.err[:]))
	}
	// Batch length: empty, 10 pass, 11 and 51 are refused before any effect.
	for n in ([]int{10, 11, 51}) {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, "detect", "--authorize-read", "--directory", "/d")
		for i in 0 ..< n {
			append(&args, "--file", strings.concatenate({"f", string([]u8{u8('a' + i / 26), u8('a' + i % 26)})}, context.temp_allocator))
		}
		f := new_fake()
		code := execute(args[:], fake_host(&f))
		if n == 10 {
			testing.expect_value(t, f.runs, 1)
			testing.expect_value(t, len(f.seen_names), 10)
		} else {
			testing.expect_value(t, code, 2)
			untouched(t, f, "batch length")
		}
	}
	// Refusals never reach the process environment in the other direction either.
	f := new_fake()
	_ = execute(OK_ARGS, fake_host(&f))
	testing.expect_value(t, f.opens, 1)
}

@(private = "file")
rep :: proc(s: string, n: int) -> string {
	return strings.repeat(s, n, context.temp_allocator)
}

@(test)
root_spelling :: proc(t: ^testing.T) {
	good := []string{"/a", "/private/tmp/x y", "/Volumes/日本語/dir", "/a.b/c-d_e"}
	for s in good {testing.expectf(t, root_ok(s), "%q", s)}
	long_ok := strings.concatenate({"/", rep("a", 200), "/", rep("b", 200), "/", rep("c", 200), "/", rep("d", 200), "/", rep("e", 200)}, context.temp_allocator)
	testing.expect(t, len(long_ok) > 1000 && len(long_ok) <= MAX_ROOT_BYTES && root_ok(long_ok))
	too_long := strings.concatenate({long_ok, "/", rep("f", 30)}, context.temp_allocator)
	testing.expect(t, len(too_long) > MAX_ROOT_BYTES && !root_ok(too_long))
	bad := []string{"", "/", "a", "relative/x", "//", "/a/", "/a//b", "/./a", "/a/.", "/a/..", "/..", "/a:b", "/a\\b", "/a\tb", "/a\x7fb", "/a\x00b", "/\xc3\x28", "~/x", "/a\u0085b", rep("/a", 600)}
	for s in bad {testing.expectf(t, !root_ok(s), "%q", s)}
	// Exactly 1023 bytes passes, 1024 does not.
	edge := strings.concatenate({"/", rep("a", 255), "/", rep("a", 255), "/", rep("a", 255), "/", rep("a", 254)}, context.temp_allocator)
	testing.expect_value(t, len(edge), 1023)
	testing.expect(t, root_ok(edge))
	testing.expect(t, !root_ok(strings.concatenate({edge, "a"}, context.temp_allocator)))
}

@(test)
decimal_is_canonical :: proc(t: ^testing.T) {
	good := []struct {s: string, v: u64}{{"1", 1}, {"9", 9}, {"10", 10}, {"250000", 250000}, {"18446744073709551615", max(u64)}}
	for g in good {
		v, ok := decimal(g.s)
		testing.expectf(t, ok && v == g.v, "%q", g.s)
	}
	for s in ([]string{"", "0", "00", "01", "-1", "+1", " 1", "1 ", "1.0", "1e3", "０", "0x1", "18446744073709551616", "99999999999999999999"}) {
		_, ok := decimal(s)
		testing.expectf(t, !ok, "%q accepted", s)
	}
}

@(test)
dispatch_passes_the_admitted_request :: proc(t: ^testing.T) {
	f := new_fake()
	f.script = []Script_Item{{format = .Csv, bytes = 12, markdown = "| a |"}}
	code := execute(argv("convert", "--authorize-read", "--directory", "/d", "--policy", "continue", "--max-input-kib", "3", "--max-output-kib", "5", "--file", "a.csv", "--file", "日本.rtf"), fake_host(&f))
	testing.expect_value(t, code, 0)
	testing.expect_value(t, f.opens, 1)
	testing.expect_value(t, f.checks, 1)
	testing.expect_value(t, f.runs, 1)
	testing.expect_value(t, f.closes, 1)
	testing.expect_value(t, f.open_roots, 0)
	testing.expect_value(t, f.seen_req.operation, anydoc.Operation.Convert)
	testing.expect_value(t, f.seen_req.policy, anydoc.Policy.Continue)
	testing.expect_value(t, f.seen_req.limits.input_bytes, u64(3 * 1024))
	testing.expect_value(t, f.seen_req.limits.markdown_bytes, u64(5 * 1024))
	testing.expect_value(t, f.seen_req.overrides, anydoc.Overrides{})
	testing.expect_value(t, len(f.seen_names), 2)
	testing.expect_value(t, f.seen_names[0], "a.csv")
	testing.expect_value(t, f.seen_names[1], "日本.rtf")
	testing.expect_value(t, f.errs, 0)
}

@(test)
exact_json_and_exit_codes :: proc(t: ^testing.T) {
	// Detect, Continue: one success, one failure.
	f := new_fake()
	f.script = []Script_Item{{format = .Csv, bytes = 12}, {failure = .Malformed}}
	code := execute(argv("detect", "--authorize-read", "--directory", "/d", "--policy", "continue", "--file", "a.csv", "--file", "b.rtf"), fake_host(&f))
	testing.expect_value(t, code, 1)
	want := `{"id":"noko.document.detect","version":1,"result":"classification","reason":"complete","completed":2,"succeeded":1,"failed":1,"usage":{"input":0,"output":0,"work":0,"reads":0,"pages":0},"items":[{"index":0,"format":"csv","input_bytes":12},{"index":1,"failure":"malformed"}]}` + "\n"
	testing.expect_value(t, string(f.out[:]), want)
	testing.expect_value(t, f.errs, 0)
	testing.expect_value(t, f.open_roots, 0)

	// Convert: escaped, bounded, marked untrusted; Unicode preserved.
	f = new_fake()
	f.script = []Script_Item{{format = .Text, bytes = 9, markdown = "a\"b\\c\n\t\x01\x7f日本"}, {format = .Csv, bytes = 3, markdown = "", truncated = true}}
	code = execute(argv("convert", "--authorize-read", "--directory", "/d", "--file", "a.txt", "--file", "b.csv"), fake_host(&f))
	testing.expect_value(t, code, 0)
	want = `{"id":"noko.document.convert","version":1,"result":"markdown","reason":"complete","completed":2,"succeeded":2,"failed":0,"usage":{"input":0,"output":0,"work":0,"reads":0,"pages":0},"items":[{"index":0,"format":"text","input_bytes":9,"untrusted":true,"truncated":false,"markdown":"a\"b\\c\n\t\u0001\u007f日本"},{"index":1,"format":"csv","input_bytes":3,"untrusted":true,"truncated":true,"markdown":""}]}` + "\n"
	testing.expect_value(t, string(f.out[:]), want)

	// Cancelled: output still written, exit 130, even with a failure inside.
	f = new_fake()
	f.reason = .Cancelled
	f.script = []Script_Item{{failure = .Io}}
	code = execute(argv("convert", "--authorize-read", "--directory", "/d", "--file", "a", "--file", "b"), fake_host(&f))
	testing.expect_value(t, code, 130)
	testing.expect(t, strings.contains(string(f.out[:]), `"reason":"cancelled"`))
	testing.expect_value(t, f.errs, 0)

	// Stopped prefix only, exit 1.
	f = new_fake()
	f.reason = .Stopped
	f.script = []Script_Item{{failure = .Unsupported}}
	code = execute(argv("convert", "--authorize-read", "--directory", "/d", "--file", "a", "--file", "b"), fake_host(&f))
	testing.expect_value(t, code, 1)
	testing.expect(t, strings.contains(string(f.out[:]), `"completed":1`) && !strings.contains(string(f.out[:]), `"index":1`))
}

@(test)
failures_use_only_fixed_codes_and_close_everything :: proc(t: ^testing.T) {
	// Root failures: no run, nothing on stdout, fixed stderr.
	for rf in ([]Root_Failure{.Open, .Alias, .Not_Local, .Acl, .Indeterminate}) {
		f := new_fake()
		f.open_fail = rf
		code := execute(OK_ARGS, fake_host(&f))
		testing.expect_value(t, code, 1)
		testing.expect_value(t, f.runs, 0)
		testing.expect_value(t, f.outs, 0)
		testing.expect(t, strings.has_prefix(string(f.err[:]), "noko: document: root: "))
		testing.expect(t, !strings.contains(string(f.err[:]), "/private"))
		testing.expect_value(t, f.open_roots, 0)
	}
	f := new_fake()
	f.child_fail = .Alias
	testing.expect_value(t, execute(OK_ARGS, fake_host(&f)), 1)
	testing.expect_value(t, f.runs, 0)
	testing.expect_value(t, f.closes, 1)
	testing.expect_value(t, string(f.err[:]), "noko: document: root: alias\n")
	// A host failure after the run is no refusal: the batch is released (the test
	// allocator checks), nothing reaches stdout and the code is fixed.
	f = new_fake()
	f.host_failure = .Diagnostics
	f.script = []Script_Item{{format = .Csv, bytes = 1, markdown = "SECRET-BODY"}}
	testing.expect_value(t, execute(OK_ARGS, fake_host(&f)), 1)
	testing.expect_value(t, f.outs, 0)
	testing.expect_value(t, len(f.out), 0)
	testing.expect_value(t, f.open_roots, 0)
	testing.expect_value(t, string(f.err[:]), "noko: document: host: diagnostics\n")
	// Run rejection and allocation failure.
	f = new_fake()
	f.reject = .Allocation
	testing.expect_value(t, execute(OK_ARGS, fake_host(&f)), 1)
	testing.expect_value(t, string(f.err[:]), "noko: document: alloc: allocation\n")
	testing.expect_value(t, f.open_roots, 0)
	f = new_fake()
	f.reject = .Bad_Directory
	testing.expect_value(t, execute(OK_ARGS, fake_host(&f)), 1)
	testing.expect_value(t, string(f.err[:]), "noko: document: root: bad_directory\n")
	// Output failure beats cancellation and leaks nothing (the test allocator checks).
	f = new_fake()
	f.write_ok = false
	f.reason = .Cancelled
	f.script = []Script_Item{{format = .Csv, bytes = 1, markdown = "x"}}
	testing.expect_value(t, execute(OK_ARGS, fake_host(&f)), 1)
	testing.expect_value(t, string(f.err[:]), "noko: document: output: write\n")
	testing.expect_value(t, f.open_roots, 0)
	// Converted content never reaches stderr.
	f = new_fake()
	f.write_ok = false
	f.script = []Script_Item{{format = .Csv, bytes = 1, markdown = "SECRET-BODY"}}
	_ = execute(OK_ARGS, fake_host(&f))
	testing.expect(t, !strings.contains(string(f.err[:]), "SECRET"))
}

// A grant that does not close publishes nothing by itself and never replaces an
// earlier failure. The test allocator checks that every batch is released.
@(test)
a_failed_grant_release_publishes_nothing :: proc(t: ^testing.T) {
	Case :: struct {
		close_fail:   bool,
		child_fail:   Root_Failure,
		host_failure: Run_Failure,
		reject:       anydoc.Reject,
		code, runs:   int,
		err:          string,
	}
	for c, k in ([]Case {
		{false, .None, .None, .None, 0, 1, ""},
		{true, .None, .None, .None, 1, 1, "noko: document: host: release\n"},
		{true, .Acl, .None, .None, 1, 0, "noko: document: root: acl\n"},
		{true, .None, .Diagnostics, .None, 1, 1, "noko: document: host: diagnostics\n"},
		{true, .None, .Signal, .None, 1, 1, "noko: document: host: signal\n"},
		{true, .None, .None, .Allocation, 1, 1, "noko: document: alloc: allocation\n"},
		{true, .None, .None, .Bad_Directory, 1, 1, "noko: document: root: bad_directory\n"},
		{true, .None, .None, .Bad_Name, 2, 1, "noko: document: refused: rejected: bad_name\n"},
	}) {
		f := new_fake()
		f.close_fail, f.child_fail, f.host_failure, f.reject = c.close_fail, c.child_fail, c.host_failure, c.reject
		f.script = []Script_Item{{format = .Csv, bytes = 1, markdown = "SECRET-BODY"}}
		code := execute(OK_ARGS, fake_host(&f))
		testing.expectf(t, code == c.code, "case %d exited %d", k, code)
		testing.expectf(t, f.runs == c.runs && f.closes == 1 && f.open_roots == 0, "case %d: %d runs %d closes", k, f.runs, f.closes)
		testing.expectf(t, string(f.err[:]) == c.err, "case %d stderr %q", k, string(f.err[:]))
		testing.expectf(t, (len(f.out) > 0) == (c.code == 0) && f.outs == (1 if c.code == 0 else 0), "case %d stdout %d bytes", k, len(f.out))
	}
}

@(test)
invalid_utf8_from_a_converter_is_never_published :: proc(t: ^testing.T) {
	f := new_fake()
	f.script = []Script_Item{{format = .Text, bytes = 2, markdown = "\xff\xfe"}}
	testing.expect_value(t, execute(OK_ARGS, fake_host(&f)), 1)
	testing.expect_value(t, f.outs, 0)
	testing.expect_value(t, string(f.err[:]), "noko: document: output: render\n")
}

@(test)
json_size_holds_the_worst_case :: proc(t: ^testing.T) {
	// Every byte a control character: six output bytes each.
	n := 1000
	b, ok := anydoc.batch_make(1, n, context.allocator)
	testing.expect(t, ok)
	defer anydoc.batch_release(&b)
	for &c in b.arena {c = 0x01}
	b.items[0] = anydoc.Item{format = .Text, markdown = b.arena[:n]}
	b.completed, b.succeeded, b.reason = 1, 1, .Complete
	plan := catalog.Plan{id = catalog.ID_CONVERT, version = 1, op = .Convert, result = .Markdown}
	size, sized := json_size(plan, b)
	testing.expect(t, sized)
	testing.expect_value(t, size, 64 * 1024 + 6 * n)
	storage := make([]u8, size, context.temp_allocator)
	out, rok := render_json(plan, b, storage)
	testing.expect(t, rok && len(out) >= 6 * n)
	testing.expect(t, len(out) <= len(storage))
	// One byte too little publishes nothing.
	short, sok := render_json(plan, b, storage[:len(out) - 1])
	testing.expect(t, !sok && len(short) == 0)
}

// U+0001, U+001F and DEL, written twice: the second render reads the same digits.
@(test)
control_escapes_hold_across_renders :: proc(t: ^testing.T) {
	for _ in 0 ..< 2 {
		storage: [32]u8
		w := Buf_Writer{buf = storage[:], ok = true}
		put_string(&w, "\x01\x1f\x7f")
		testing.expect(t, w.ok)
		testing.expect_value(t, string(storage[:w.n]), `"\u0001\u001f\u007f"`)
	}
}

// Records the sizes asked for and given back.
@(private = "file")
Sizes :: struct {
	inner:     runtime.Allocator,
	asked:     [8]int,
	freed:     [8]int,
	asks:      int,
	frees:     int,
}

@(private = "file")
sizes_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Sizes)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size > 0 && s.asks < len(s.asked) {
			s.asked[s.asks] = size
			s.asks += 1
		}
	case .Free:
		if old != nil && s.frees < len(s.freed) {
			s.freed[s.frees] = old_size
			s.frees += 1
		}
	}
	return s.inner.procedure(s.inner.data, mode, size, alignment, old, old_size, loc)
}

// The JSON buffer, the last request of a run, follows what the items publish: never
// the configured ceilings, and never what a failed item was charged.
@(test)
json_buffer_follows_the_published_markdown :: proc(t: ^testing.T) {
	Case :: struct {
		args:     []string,
		script:   []Script_Item,
		reason:   anydoc.Reason,
		charged:  u64,
		size:     int,
		code:     int,
		contains: string,
	}
	SLACK :: 64 * 1024
	detect := make([dynamic]string, context.temp_allocator)
	append(&detect, "detect", "--authorize-read", "--directory", "/d", "--policy", "continue")
	seen := make([dynamic]Script_Item, context.temp_allocator)
	for name in ([]string{"a", "b", "c", "d", "e", "f", "g", "h"}) {
		append(&detect, "--file", name)
		append(&seen, Script_Item{format = .Csv, bytes = 1})
	}
	two := argv("convert", "--authorize-read", "--directory", "/d", "--file", "a", "--file", "b")
	controls := strings.repeat("\x01", 1000, context.temp_allocator)
	cases := [?]Case {
		{detect[:], seen[:], .Complete, 0, SLACK, 0, `"completed":8`},
		// Stopped after one failed item that had been charged.
		{two, {{failure = .Limit}}, .Stopped, 1_000_000, SLACK, 1, `"items":[{"index":0,"failure":"limit"}]}`},
		{two, {{format = .Text, bytes = 2, markdown = "hi"}}, .Cancelled, 2, SLACK + 12, 130, `"markdown":"hi"}]}`},
		{two, {{format = .Text, bytes = 2, markdown = "hi"}, {failure = .Malformed, markdown = "rolled back"}}, .Complete, 13, SLACK + 12, 1, `{"index":1,"failure":"malformed"}]}`},
		{two, {{format = .Text, bytes = 1000, markdown = controls}, {format = .Text, bytes = 1, markdown = "y"}}, .Complete, 1001, SLACK + 6 * 1001, 0, ""},
	}
	// The last row is compared whole below.
	cases[4].contains = strings.concatenate({strings.repeat(`\u0001`, 1000, context.temp_allocator), `"},{"index":1,"format":"text","input_bytes":1,"untrusted":true,"truncated":false,"markdown":"y"}]}`, "\n"}, context.temp_allocator)
	for c, k in cases {
		f := new_fake()
		f.script, f.reason, f.charged = c.script, c.reason, c.charged
		sizes := Sizes{inner = context.allocator}
		code := execute(c.args, fake_host(&f), runtime.Allocator{procedure = sizes_proc, data = &sizes})
		testing.expectf(t, code == c.code, "case %d exited %d", k, code)
		testing.expectf(t, sizes.asks > 0 && sizes.asked[max(sizes.asks - 1, 0)] == c.size, "case %d asked %v", k, sizes.asked)
		given_back := false
		for n in sizes.freed[:sizes.frees] {
			given_back ||= n == c.size
		}
		testing.expectf(t, given_back, "case %d freed %v", k, sizes.freed)
		testing.expectf(t, strings.contains(string(f.out[:]), c.contains), "case %d: %d bytes", k, len(f.out))
		testing.expectf(t, strings.has_prefix(string(f.out[:]), `{"id":"noko.document.`) && strings.has_suffix(string(f.out[:]), "]}\n"), "case %d framing", k)
	}

	// The whole result of one tiny conversion.
	f := new_fake()
	f.script = []Script_Item{{format = .Text, bytes = 2, markdown = "hi"}}
	testing.expect_value(t, execute(argv("convert", "--authorize-read", "--directory", "/d", "--file", "a"), fake_host(&f)), 0)
	want := `{"id":"noko.document.convert","version":1,"result":"markdown","reason":"complete","completed":1,"succeeded":1,"failed":0,"usage":{"input":0,"output":0,"work":0,"reads":0,"pages":0},"items":[{"index":0,"format":"text","input_bytes":2,"untrusted":true,"truncated":false,"markdown":"hi"}]}` + "\n"
	testing.expect_value(t, string(f.out[:]), want)
}

@(test)
help_reads_nothing_and_is_deterministic :: proc(t: ^testing.T) {
	for args in ([][]string{{"--help"}, {"-h"}, {"detect", "--help"}, {"detect", "-h"}, {"convert", "--help"}, {"convert", "-h"}}) {
		f := new_fake()
		testing.expect_value(t, execute(args, fake_host(&f)), 0)
		testing.expectf(t, f.opens + f.checks + f.runs + f.closes == 0, "%v touched the host", args)
		testing.expect_value(t, f.errs, 0)
		testing.expect_value(t, f.outs, 1)
		g := new_fake()
		_ = execute(args, fake_host(&g))
		testing.expect_value(t, string(f.out[:]), string(g.out[:]))
		text := string(f.out[:])
		testing.expect(t, strings.contains(text, "exclusive custody") && strings.contains(text, "untrusted"))
		testing.expect(t, !strings.contains(text, "/Users") && !strings.contains(text, "/Volumes"))
	}
	// Nested help shows the same projection as the root index.
	for i in 0 ..< catalog.count() {
		d, _ := catalog.at(i)
		block: [4096]u8
		want, _ := operator.render_operation(d.id, block[:])
		f := new_fake()
		_ = execute([]string{d.verb, "--help"}, fake_host(&f))
		testing.expect(t, strings.contains(string(f.out[:]), string(want)))
		root := new_fake()
		_ = execute([]string{"--help"}, fake_host(&root))
		testing.expect(t, strings.contains(string(root.out[:]), string(want)))
	}
	// A failing stdout makes help fail with a fixed code.
	f := new_fake()
	f.write_ok = false
	testing.expect_value(t, execute([]string{"--help"}, fake_host(&f)), 1)
	testing.expect_value(t, string(f.err[:]), "noko: document: output: write\n")
}

// Fails the Nth allocation (zero based) and every later one; frees always succeed.
Failing :: struct {
	inner: runtime.Allocator,
	seen:  int,
	at:    int,
}

failing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if s.seen >= s.at {return nil, .Out_Of_Memory}
		s.seen += 1
	}
	return s.inner.procedure(s.inner.data, mode, size, alignment, old, old_size, loc)
}

@(test)
allocation_failure_at_every_point_is_closed_and_balanced :: proc(t: ^testing.T) {
	// The fake run takes two allocations (items, arena); the JSON buffer is the third.
	for at in 0 ..< 3 {
		f := new_fake()
		f.script = []Script_Item{{format = .Csv, bytes = 1, markdown = "x"}}
		fa := Failing{inner = context.allocator, at = at}
		code := execute(OK_ARGS, fake_host(&f), runtime.Allocator{procedure = failing_proc, data = &fa})
		testing.expectf(t, code == 1, "failure at %d exited %d", at, code)
		testing.expectf(t, string(f.err[:]) == "noko: document: alloc: allocation\n", "failure at %d: %q", at, string(f.err[:]))
		testing.expect_value(t, f.outs, 0)
		testing.expect_value(t, f.open_roots, 0)
	}
}
