#+test
package pdfcli

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../pdfinspect"

// --- argument decisions --------------------------------------------------------------------

@(test)
test_inspect_verbs_are_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, inspect_verb_of("validate"), Inspect_Verb.Validate)
	testing.expect_value(t, inspect_verb_of("attachments"), Inspect_Verb.Attachments)
	testing.expect_value(t, inspect_verb_of("images"), Inspect_Verb.Images)
	testing.expect_value(t, inspect_verb_of("extract-attachments"), Inspect_Verb.Extract_Attachments)
	testing.expect_value(t, inspect_verb_of("extract-images"), Inspect_Verb.Extract_Images)
	testing.expect_value(t, inspect_verb_of("Validate"), Inspect_Verb.None)
	testing.expect_value(t, inspect_verb_of("extract"), Inspect_Verb.None)
	testing.expect_value(t, inspect_verb_of("info"), Inspect_Verb.None)
}

@(test)
test_inspect_decide_table :: proc(t: ^testing.T) {
	d := inspect_decide({"validate", "a.pdf"})
	testing.expect_value(t, d.stop, Inspect_Stop.None)
	testing.expect_value(t, d.path, "a.pdf")
	d = inspect_decide({"validate", "--", "-weird.pdf"})
	testing.expect_value(t, d.stop, Inspect_Stop.None)
	testing.expect_value(t, d.path, "-weird.pdf")
	d = inspect_decide({"extract-images", "--output-dir", "/tmp/x", "a.pdf"})
	testing.expect_value(t, d.stop, Inspect_Stop.None)
	testing.expect_value(t, d.dir, "/tmp/x")
	d = inspect_decide({"extract-images", "--output-dir", "/tmp/x", "--", "--output-dir"})
	testing.expect_value(t, d.path, "--output-dir")
	testing.expect_value(t, d.stop, Inspect_Stop.None)

	refused := [?]struct {
		args: []string,
		stop: Inspect_Stop,
	} {
		{{"validate"}, .File_Required},
		{{"validate", "a", "b"}, .File_Arity},
		{{"validate", "--bogus", "a"}, .Option_Unknown},
		{{"validate", "--output-dir", "/x", "a"}, .Option_Unknown},
		{{"validate", "a", "--bogus"}, .Option_Unknown},
		{{"validate", ""}, .File_Invalid},
		{{"validate", "-"}, .File_Stdin},
		{{"validate", "https://example.invalid/a.pdf"}, .File_Url},
		{{"images", "--help"}, .Help},
		{{"images", "-h"}, .Help},
		{{"extract-images", "a.pdf"}, .Dir_Required},
		{{"extract-images", "--output-dir"}, .Option_Missing_Value},
		{{"extract-images", "--output-dir", "/x", "--output-dir", "/y", "a"}, .Option_Repeated},
		{{"extract-images", "a.pdf", "--output-dir", "/x"}, .Option_Misplaced},
		{{"extract-attachments", "--output-dir", "", "a.pdf"}, .File_Invalid},
	}
	for c in refused {
		got := inspect_decide(c.args)
		testing.expect_value(t, got.stop, c.stop)
	}
	long := strings.repeat("a", MAX_PATH_BYTES + 1, context.temp_allocator)
	testing.expect_value(t, inspect_decide({"validate", long}).stop, Inspect_Stop.File_Too_Long)
}

// --- scripted host -----------------------------------------------------------------------------

@(private = "file")
Script :: struct {
	bytes:     []u8,
	snap:      Snapshot_Status,
	agree:     bool,
	write_ok:  bool,
	out:       [dynamic]u8,
	err:       [dynamic]u8,
	out_calls: int,
	agrees:    int,
	fs:        pdfinspect.Fs,
	// The states the command reported.
	reports:   [4]pdfinspect.Pub_State,
	reported:  int,
	allocs:    ^Counting, // nil: context.allocator
	// Failures below `Fs`.
	remove_fails:             bool,
	mkdir_errno:              c.int,
	removals:                 int, // tried below `Fs` or through it
	// Before the new directory fails to open, another takes its name.
	swap, swapped:            bool,
	made, put:                posix.stat_t, // the stage made, the one put there
	opens, closes, renames:   int, // of `Fs`
}

@(private = "file")
s_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	s := (^Script)(ctx)
	if s.snap != .Ok {
		return Snapshot{status = s.snap}
	}
	buf, err := make([]u8, len(s.bytes) + 1, a)
	if err != nil {
		return Snapshot{status = .No_Memory}
	}
	copy(buf, s.bytes)
	return Snapshot{status = .Ok, bytes = buf[:len(s.bytes)], backing = buf}
}

@(private = "file")
s_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	s := (^Script)(ctx)
	if stream == .Err {
		append(&s.err, ..transmute([]u8)data)
		return true
	}
	s.out_calls += 1
	if !s.write_ok {
		return false
	}
	append(&s.out, ..transmute([]u8)data)
	return true
}

@(private = "file")
s_agree :: proc(ctx: rawptr, bytes: []u8, pages: int) -> bool {
	s := (^Script)(ctx)
	s.agrees += 1
	return s.agree
}

@(private = "file")
s_observe :: proc(ctx: rawptr, state: pdfinspect.Pub_State) {
	s := (^Script)(ctx)
	if s.reported < len(s.reports) {
		s.reports[s.reported] = state
	}
	s.reported += 1
}

@(private = "file")
run_script :: proc(s: ^Script, args: []string) -> int {
	host := Inspect_Host {
		base = Host{ctx = s, snapshot = s_snapshot, write = s_write},
		fs = s.fs,
		agree = s_agree,
		observe = s_observe,
	}
	a := context.allocator
	if s.allocs != nil {
		a = mem.Allocator{procedure = counting_proc, data = s.allocs}
	}
	return execute_inspect(args, host, a)
}

// One page, no resources. Offsets are computed from the text itself.
@(private = "file")
tiny_pdf :: proc(catalog := "") -> []u8 {
	return pdf_of({
		fmt.tprintf("<< /Type /Catalog /Pages 2 0 R %s >>", catalog),
		"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
		"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] >>",
	})
}

// The same page with one embedded file holding "hello".
@(private = "file")
attached_pdf :: proc() -> []u8 {
	return pdf_of({
		"<< /Type /Catalog /Pages 2 0 R /Names << /EmbeddedFiles << /Names [(k) 4 0 R] >> >> >>",
		"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
		"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] >>",
		"<< /Type /Filespec /F (a.txt) /EF << /F 5 0 R >> >>",
		"<< /Type /EmbeddedFile /Length 5 >>\nstream\nhello\nendstream",
	})
}

// Numbers the objects from 1.
@(private = "file")
pdf_of :: proc(objects: []string) -> []u8 {
	b := make([dynamic]u8, context.allocator)
	head := "%PDF-1.7\n"
	append(&b, ..transmute([]u8)head)
	offs := make([]int, len(objects), context.temp_allocator)
	for object, k in objects {
		offs[k] = len(b)
		text := fmt.tprintf("%d 0 obj\n%s\nendobj\n", k + 1, object)
		append(&b, ..transmute([]u8)text)
	}
	xref := len(b)
	table := fmt.tprintf("xref\n0 %d\n0000000000 65535 f \n", len(objects) + 1)
	append(&b, ..transmute([]u8)table)
	for off in offs {
		entry := fmt.tprintf("%010d 00000 n \n", off)
		append(&b, ..transmute([]u8)entry)
	}
	tail := fmt.tprintf("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", len(objects) + 1, xref)
	append(&b, ..transmute([]u8)tail)
	return b[:]
}

// Counts requests, fails the chosen one or the next one once armed.
@(private = "file")
Counting :: struct {
	inner:     mem.Allocator,
	n:         int,
	fail_at:   int,
	fail_next: bool,
}

@(private = "file")
counting_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	s := (^Counting)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.n += 1
		if s.fail_next || s.n == s.fail_at {
			s.fail_next = false
			return nil, .Out_Of_Memory
		}
	}
	return s.inner.procedure(s.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_execute_inspect_validate_reports_one_line :: proc(t: ^testing.T) {
	pdf := tiny_pdf()
	defer delete(pdf)
	s := Script{bytes = pdf, agree = true, write_ok = true}
	defer delete(s.out)
	defer delete(s.err)
	code := run_script(&s, {"validate", "x.pdf"})
	testing.expect_value(t, code, 0)
	testing.expect_value(t, string(s.out[:]), "{\"schema\":\"noko.pdf.validate/1\",\"valid\":true,\"findings\":[],\"pageCount\":1}\n")
	testing.expect_value(t, len(s.err), 0)
	testing.expect_value(t, s.agrees, 1)
	code = run_script(&s, {"images", "x.pdf"})
	testing.expect_value(t, code, 0)
	testing.expect(t, strings.has_suffix(string(s.out[:]), "{\"schema\":\"noko.pdf.images/1\",\"images\":[]}\n"))
}

@(test)
test_execute_inspect_native_disagreement_prints_nothing :: proc(t: ^testing.T) {
	pdf := tiny_pdf()
	defer delete(pdf)
	s := Script{bytes = pdf, agree = false, write_ok = true}
	defer delete(s.out)
	defer delete(s.err)
	testing.expect_value(t, run_script(&s, {"validate", "x.pdf"}), 4)
	testing.expect_value(t, len(s.out), 0)
	testing.expect_value(t, string(s.err[:]), "noko: error: the PDF is damaged (native-disagreement)\n")
}

@(test)
test_execute_inspect_refuses_before_native_open :: proc(t: ^testing.T) {
	bad := transmute([]u8)string("%PDF-1.7\nnot a document\n")
	s := Script{bytes = bad, agree = true, write_ok = true}
	defer delete(s.out)
	defer delete(s.err)
	testing.expect_value(t, run_script(&s, {"validate", "x.pdf"}), 4)
	testing.expect_value(t, s.agrees, 0)
	testing.expect_value(t, len(s.out), 0)
	testing.expect(t, strings.has_prefix(string(s.err[:]), "noko: error: the PDF is damaged ("))
}

@(test)
test_execute_inspect_maps_snapshot_and_usage_exits :: proc(t: ^testing.T) {
	cases := [?]struct {
		snap: Snapshot_Status,
		code: int,
	}{{.Open_Failed, 7}, {.Not_Regular, 3}, {.Empty, 4}, {.Too_Large, 5}, {.No_Memory, 1}, {.Read_Failed, 7}, {.Changed, 7}}
	for c in cases {
		sc := Script{snap = c.snap, agree = true, write_ok = true}
		testing.expect_value(t, run_script(&sc, {"validate", "x.pdf"}), c.code)
		testing.expect_value(t, len(sc.out), 0)
		delete(sc.out)
		delete(sc.err)
	}
	s := Script{agree = true, write_ok = true}
	defer delete(s.out)
	defer delete(s.err)
	testing.expect_value(t, run_script(&s, {"validate"}), 2)
	testing.expect_value(t, len(s.out), 0)
	testing.expect_value(t, run_script(&s, {"validate", "--help"}), 0)
	testing.expect_value(t, string(s.out[:]), HELP_TEXT)
}

@(test)
test_execute_inspect_failed_stdout_write_is_an_error :: proc(t: ^testing.T) {
	pdf := tiny_pdf()
	defer delete(pdf)
	s := Script{bytes = pdf, agree = true, write_ok = false}
	defer delete(s.out)
	defer delete(s.err)
	testing.expect_value(t, run_script(&s, {"validate", "x.pdf"}), 1)
	testing.expect_value(t, string(s.err[:]), "noko: error: writing the result failed\n")
}

@(test)
test_help_lists_the_inspection_verbs :: proc(t: ^testing.T) {
	for needle in ([?]string {
			"noko pdf validate FILE",
			"noko pdf attachments FILE",
			"noko pdf images FILE",
			"noko pdf extract-attachments --output-dir DIR FILE",
			"noko pdf extract-images --output-dir DIR FILE",
			"--output-dir DIR",
		}) {
		testing.expect(t, strings.contains(HELP_TEXT, needle), needle)
	}
}

// --- extraction through the command ------------------------------------------------------------

// A fresh 0700 directory as a resolved path, in the temporary allocator.
@(private = "file")
grant_dir :: proc(t: ^testing.T) -> string {
	base := "/tmp"
	if e := posix.getenv("TMPDIR"); e != nil {
		base = string(e)
	}
	template := fmt.tprintf("%s/pdfcli-extract.XXXXXX", base)
	buf := make([]u8, len(template) + 1, context.temp_allocator)
	copy(buf, template)
	made := posix.mkdtemp(raw_data(buf))
	resolved := make([]u8, 1100, context.temp_allocator)
	if made == nil || posix.realpath(made, raw_data(resolved)) == nil {
		testing.fail_now(t, "cannot create the fixture directory")
	}
	return strings.clone_from_cstring(cstring(raw_data(resolved)), context.temp_allocator)
}

@(private = "file")
present :: proc(root, name: string) -> bool {
	fs := pdfinspect.real_fs()
	fd, err := fs.open_root(nil, root)
	if err != .None {
		return false
	}
	defer fs.close(nil, fd)
	found, _ := fs.exists(nil, fd, name)
	return found
}

@(private = "file")
extract_script :: proc(pdf: []u8) -> Script {
	return Script{bytes = pdf, agree = true, write_ok = true, fs = pdfinspect.real_fs()}
}

@(private = "file")
script_destroy :: proc(s: ^Script) {
	delete(s.out)
	delete(s.err)
}

@(private = "file")
run_extraction :: proc(s: ^Script, root: string) -> int {
	return run_script(s, {"extract-attachments", "--output-dir", root, "x.pdf"})
}

@(test)
test_extraction_takes_exactly_one_report_step :: proc(t: ^testing.T) {
	pdf := attached_pdf()
	defer delete(pdf)
	LINE :: "{\"schema\":\"noko.pdf.extract-attachments/1\",\"files\":[{\"sourceIndex\":0,\"path\":\"attachments/attachment-0000.bin\",\"bytes\":5}]}\n"

	// Success, and the request count that reaches the rendered line.
	counting := Counting{inner = context.allocator}
	good := extract_script(pdf)
	defer script_destroy(&good)
	good.allocs = &counting
	root := grant_dir(t)
	testing.expect_value(t, run_extraction(&good, root), 0)
	testing.expect_value(t, string(good.out[:]), LINE)
	testing.expect_value(t, len(good.err), 0)
	testing.expect_value(t, good.reported, 1)
	testing.expect_value(t, good.reports[0].phase, pdfinspect.Pub_Phase.Reported)
	testing.expect_value(t, good.reports[0].err, pdfinspect.Pub_Err.None)
	testing.expect(t, good.reports[0].committed)
	testing.expect(t, present(root, "attachments"))

	// The last request is the line's exact copy.
	failing := Counting{inner = context.allocator, fail_at = counting.n}
	unrendered := extract_script(pdf)
	defer script_destroy(&unrendered)
	unrendered.allocs = &failing
	root = grant_dir(t)
	testing.expect_value(t, run_extraction(&unrendered, root), 1)
	testing.expect_value(t, len(unrendered.out), 0)
	testing.expect_value(t, string(unrendered.err[:]), "noko: error: the output was published but the result could not be reported\n")
	testing.expect_value(t, unrendered.reported, 1)
	testing.expect_value(t, unrendered.reports[0].phase, pdfinspect.Pub_Phase.Reported)
	testing.expect_value(t, unrendered.reports[0].err, pdfinspect.Pub_Err.Report_Failed)
	testing.expect(t, unrendered.reports[0].committed)
	testing.expect(t, present(root, "attachments"))

	unwritten := extract_script(pdf)
	defer script_destroy(&unwritten)
	unwritten.write_ok = false
	root = grant_dir(t)
	testing.expect_value(t, run_extraction(&unwritten, root), 1)
	testing.expect_value(t, len(unwritten.out), 0)
	testing.expect_value(t, string(unwritten.err[:]), "noko: error: the output was published but the result could not be written\n")
	testing.expect_value(t, unwritten.reported, 1)
	testing.expect_value(t, unwritten.reports[0].err, pdfinspect.Pub_Err.Report_Failed)
	testing.expect(t, present(root, "attachments"))

	// Read-only verbs and an empty inventory have nothing to report.
	plain := tiny_pdf()
	defer delete(plain)
	empty := extract_script(plain)
	defer script_destroy(&empty)
	testing.expect_value(t, run_script(&empty, {"validate", "x.pdf"}), 0)
	testing.expect_value(t, run_extraction(&empty, grant_dir(t)), 0)
	testing.expect_value(t, empty.reported, 0)
}

@(test)
test_a_dangling_reference_is_refused_before_the_native_reader :: proc(t: ^testing.T) {
	pdf := tiny_pdf("/Lang 9 0 R")
	defer delete(pdf)
	s := Script{bytes = pdf, agree = true, write_ok = true}
	defer script_destroy(&s)
	testing.expect_value(t, run_script(&s, {"validate", "x.pdf"}), 4)
	testing.expect_value(t, s.agrees, 0)
	testing.expect_value(t, len(s.out), 0)
	testing.expect_value(t, string(s.err[:]), "noko: error: the PDF is damaged (missing-reference)\n")
}

// The production creation logic over the real filesystem. The new directory
// never opens (EIO), after another one was optionally put under its name.
@(private = "file")
below_mkdir :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, pdfinspect.Fs_Err, bool) {
	mkdir :: proc(user: rawptr, dir: c.int, name: cstring) -> c.int {
		s := (^Script)(user)
		if s.mkdir_errno != 0 {
			return s.mkdir_errno
		}
		return 0 if posix.mkdirat(posix.FD(dir), name, {.IRUSR, .IWUSR, .IXUSR}) == .OK else 5
	}
	open :: proc(user: rawptr, dir: c.int, name: cstring, flags: c.int) -> (c.int, c.int) {
		s := (^Script)(user)
		at := posix.FD(dir)
		looked := posix.fstatat(at, name, &s.made, {.SYMLINK_NOFOLLOW}) == .OK
		if s.swap {
			s.swapped = looked &&
				posix.renameat(at, name, at, "moved-aside") == .OK &&
				posix.mkdirat(at, name, {.IRUSR, .IWUSR, .IXUSR}) == .OK &&
				posix.fstatat(at, name, &s.put, {.SYMLINK_NOFOLLOW}) == .OK
		}
		return -1, 5 // EIO
	}
	chmod :: proc(user: rawptr, fd: c.int, mode: u16) -> c.int {
		return 0
	}
	named :: proc(user: rawptr, fd, dir: c.int, name: cstring) -> bool {
		return false
	}
	// The replacement is empty, so a removal by name would take it.
	unlink :: proc(user: rawptr, dir: c.int, name: cstring, flags: c.int) -> c.int {
		s := (^Script)(user)
		s.removals += 1
		if s.remove_fails {
			return 5
		}
		return 0 if posix.unlinkat(posix.FD(dir), name, {.REMOVEDIR}) == .OK else 5
	}
	close :: proc(user: rawptr, fd: c.int) {
	}
	// lifetime: the script outlives the call.
	return pdfinspect.make_dir_with({user = ctx, mkdir = mkdir, open = open, chmod = chmod, named = named, unlink = unlink, close = close}, dir, name)
}

// The real operations, counted. lifetime: `s` outlives the returned table's use.
@(private = "file")
counted_fs :: proc(s: ^Script) -> pdfinspect.Fs {
	open_root :: proc(ctx: rawptr, path: string) -> (i32, pdfinspect.Fs_Err) {
		fs := pdfinspect.real_fs()
		fd, err := fs.open_root(nil, path)
		if err == .None {
			(^Script)(ctx).opens += 1
		}
		return fd, err
	}
	close :: proc(ctx: rawptr, fd: i32) -> pdfinspect.Fs_Err {
		(^Script)(ctx).closes += 1
		fs := pdfinspect.real_fs()
		return fs.close(nil, fd)
	}
	rename_excl :: proc(ctx: rawptr, dir: i32, from, to: string) -> pdfinspect.Fs_Err {
		(^Script)(ctx).renames += 1
		fs := pdfinspect.real_fs()
		return fs.rename_excl(nil, dir, from, to)
	}
	unlink :: proc(ctx: rawptr, dir: i32, name: string) -> pdfinspect.Fs_Err {
		(^Script)(ctx).removals += 1
		fs := pdfinspect.real_fs()
		return fs.unlink(nil, dir, name)
	}
	rmdir :: proc(ctx: rawptr, dir: i32, name: string) -> pdfinspect.Fs_Err {
		(^Script)(ctx).removals += 1
		fs := pdfinspect.real_fs()
		return fs.rmdir(nil, dir, name)
	}
	fs := pdfinspect.real_fs()
	fs.ctx = s // the other real operations ignore it
	fs.open_root = open_root
	fs.mkdir = below_mkdir
	fs.close = close
	fs.rename_excl = rename_excl
	fs.unlink = unlink
	fs.rmdir = rmdir
	return fs
}

// `name` under `root`, a link not followed, is the directory `want` describes.
@(private = "file")
same_dir :: proc(root, name: string, want: posix.stat_t) -> bool {
	st: posix.stat_t
	path := fmt.ctprintf("%s/%s", root, name)
	return posix.lstat(path, &st) == .OK && st.st_dev == want.st_dev && st.st_ino == want.st_ino && st.st_mode == want.st_mode
}

@(test)
test_extraction_warns_about_a_partial_stage :: proc(t: ^testing.T) {
	pdf := attached_pdf()
	defer delete(pdf)
	Case :: struct {
		mkdir_errno:  c.int,
		swap:         bool,
		remove_fails: bool,
	}
	for cs, k in ([]Case{
		{0, false, false},
		{0, false, true},
		{0, true, false},
		{0, true, true},
		{17, false, false}, // EEXIST: nothing was made
	}) {
		s := extract_script(pdf)
		defer script_destroy(&s)
		s.fs = counted_fs(&s)
		s.mkdir_errno = cs.mkdir_errno
		s.swap = cs.swap
		s.remove_fails = cs.remove_fails
		made := cs.mkdir_errno == 0
		root := grant_dir(t)
		testing.expectf(t, run_extraction(&s, root) == 7, "case %d", k)
		want := "noko: error: writing the output failed (filesystem), private staging files may remain\n" if made else "noko: error: writing the output failed (filesystem)\n"
		testing.expect_value(t, string(s.err[:]), want)
		testing.expect_value(t, len(s.out), 0)
		testing.expectf(t, s.removals == 0, "case %d removed by name", k)
		testing.expect_value(t, s.opens, 1) // the granted root
		testing.expect_value(t, s.closes, 1)
		testing.expect_value(t, s.renames, 0)
		testing.expect_value(t, s.reported, 0)
		testing.expect(t, !present(root, "attachments"))
		switch {
		case cs.swap:
			testing.expectf(t, s.swapped, "case %d: the swap happened", k)
			testing.expect(t, s.made.st_ino != s.put.st_ino)
			testing.expectf(t, same_dir(root, "moved-aside", s.made), "case %d: the original survives", k)
			testing.expectf(t, same_dir(root, ".pdfinspect-stage-00", s.put), "case %d: the replacement survives", k)
		case made:
			testing.expectf(t, same_dir(root, ".pdfinspect-stage-00", s.made), "case %d: the stage stays", k)
		case:
			testing.expect(t, !present(root, ".pdfinspect-stage-00"))
		}
	}
}

// Fails the request after the stage exists: the first decode.
@(private = "file")
arming_mkdir :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, pdfinspect.Fs_Err, bool) {
	s := (^Script)(ctx)
	fs := pdfinspect.real_fs()
	fd, err, residue := fs.mkdir(nil, dir, name)
	s.allocs.fail_next = err == .None
	return fd, err, residue
}

@(private = "file")
stuck_rmdir :: proc(ctx: rawptr, dir: i32, name: string) -> pdfinspect.Fs_Err {
	return .Io
}

@(test)
test_extraction_out_of_memory_reports_what_remains :: proc(t: ^testing.T) {
	pdf := attached_pdf()
	defer delete(pdf)
	counting := Counting{inner = context.allocator}
	s := extract_script(pdf)
	defer script_destroy(&s)
	s.allocs = &counting
	s.fs.ctx = &s
	s.fs.mkdir = arming_mkdir
	s.fs.rmdir = stuck_rmdir
	root := grant_dir(t)
	testing.expect_value(t, run_extraction(&s, root), 1)
	testing.expect_value(t, string(s.err[:]), "noko: error: out of memory, private staging files may remain\n")
	testing.expect_value(t, len(s.out), 0)
	testing.expect(t, present(root, ".pdfinspect-stage-00"))
	testing.expect(t, !present(root, "attachments"))
}
