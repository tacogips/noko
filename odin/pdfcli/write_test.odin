#+test
package pdfcli

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "../pdfinspect"
import "../pdfwrite"

// --- argument decisions --------------------------------------------------------------------

@(test)
test_write_decide_table :: proc(t: ^testing.T) {
	d := write_decide({"merge", "a", "b", "--output", "o"})
	testing.expect_value(t, d.stop, Write_Stop.None)
	testing.expect_value(t, d.count, 2)
	d = write_decide({"optimize", "--output", "o", "--", "-a.pdf"})
	testing.expect_value(t, d.stop, Write_Stop.None)
	testing.expect_value(t, d.files[0], "-a.pdf")
	d = write_decide({"rotate", "a", "--pages", "1", "--degrees", "-90", "--output", "o"})
	testing.expect_value(t, d.stop, Write_Stop.None)
	testing.expect_value(t, d.degrees, i32(-90))
	d = write_decide({"set-metadata", "a", "--clear-metadata", "--output", "o"})
	testing.expect_value(t, d.stop, Write_Stop.None)
	testing.expect_value(t, d.verb, Write_Verb.Clear_Metadata)
	testing.expect(t, d.clear)
	d = write_decide({"split", "a", "--ranges", "1-3;4-", "--output-dir", "d"})
	testing.expect_value(t, d.stop, Write_Stop.None)

	refused := [?]struct {
		args: []string,
		stop: Write_Stop,
	} {
		{{"merge", "a", "--output", "o"}, .File_Count},
		{{"merge", "a", "b"}, .Output_Required},
		{{"optimize", "a", "b", "--output", "o"}, .File_Count},
		{{"optimize", "--output", "o"}, .File_Required},
		{{"optimize", "-", "--output", "o"}, .File_Stdin},
		{{"optimize", "https://example.invalid/a.pdf", "--output", "o"}, .File_Url},
		{{"optimize", "a", "--output", "o/"}, .Output_Invalid},
		{{"optimize", "a", "--output", ".."}, .Output_Invalid},
		{{"optimize", "a", "--output", "o", "--output", "p"}, .Option_Repeated},
		{{"optimize", "a", "--pages", "1", "--output", "o"}, .Option_Unknown},
		{{"optimize", "a", "--force", "--output", "o"}, .Option_Unknown},
		{{"optimize", "a", "--output"}, .Option_Missing_Value},
		{{"optimize", "a", "--output", "--help"}, .Option_Missing_Value},
		{{"optimize", "a", "--help"}, .Help},
		{{"split", "a", "--output-dir", "d"}, .Selection_Required},
		{{"split", "a", "--output-dir", "d", "--each-page", "--ranges", "1"}, .Selection_Required},
		{{"split", "a", "--output-dir", "d", "--ranges", "1;;2"}, .List_Invalid},
		{{"split", "a", "--each-page"}, .Dir_Required},
		{{"extract-pages", "a", "--output", "o"}, .Pages_Required},
		{{"delete-pages", "a", "--pages", "0", "--output", "o"}, .List_Invalid},
		{{"reorder", "a", "--output", "o"}, .Order_Required},
		{{"rotate", "a", "--pages", "1", "--output", "o"}, .Degrees_Required},
		{{"rotate", "a", "--pages", "1", "--degrees", "45", "--output", "o"}, .Degrees_Invalid},
		{{"set-metadata", "a", "--output", "o"}, .Metadata_Required},
		{{"set-metadata", "a", "--title", "t", "--clear-metadata", "--output", "o"}, .Metadata_Conflict},
		{{"set-metadata", "a", "--title", "\xff", "--output", "o"}, .Text_Invalid},
		{{"encrypt", "a", "--output", "o"}, .Password_File_Required},
		{{"encrypt", "a", "--user-password-file", "p", "--algorithm", "rc4-128", "--output", "o"}, .Legacy_Algorithm},
		{{"encrypt", "a", "--user-password-file", "p", "--algorithm", "des", "--output", "o"}, .Algorithm_Invalid},
		{{"decrypt", "a"}, .Output_Required},
	}
	for c in refused {
		got := write_decide(c.args)
		testing.expectf(t, got.stop == c.stop, "%v: %v", c.args, got.stop)
	}
}

// --- fake host -----------------------------------------------------------------------------

@(private = "file")
Fail :: enum {
	None,
	Open_Dir,
	Create,
	Write_Short,
	Write_Zero,
	Write_Error,
	Sync,
	Close,
	Agree,
	Rename,
	Parent_Sync,
	Stdout,
}

@(private = "file")
Fake :: struct {
	pdf:          []u8,
	secret:       []u8,
	fail:         Fail,
	creates_ok:   int, // how many creations succeed before Fail.Create applies
	unlink_fails: bool,
	exists:       bool,
	collisions:   int,
	effects:      int, // calls to anything but the result and diagnostic streams
	counter:      u8,
	// lifetime: names and log lines are in the temporary allocator
	names:        [dynamic]string,
	fds:          [dynamic]string, // descriptor 100 + i names fds[i]; "." is the parent
	log:          [dynamic]string,
	out, err:     [dynamic]u8,
}

@(private = "file")
fake_destroy :: proc(s: ^Fake) {
	delete(s.names)
	delete(s.fds)
	delete(s.log)
	delete(s.out)
	delete(s.err)
}

@(private = "file")
fake_open :: proc(s: ^Fake, name: string) -> i32 {
	append(&s.fds, name)
	return i32(100 + len(s.fds) - 1)
}

@(private = "file")
fake_name :: proc(s: ^Fake, dir: i32, name: string) -> string {
	parent := s.fds[dir - 100]
	if parent == "." {
		return strings.clone(name, context.temp_allocator)
	}
	return fmt.tprintf("%s/%s", parent, name)
}

@(private = "file")
fake_remove :: proc(s: ^Fake, name: string) -> bool {
	for n, i in s.names {
		if n == name {
			ordered_remove(&s.names, i)
			return true
		}
	}
	return false
}

@(private = "file")
fake_add :: proc(s: ^Fake, what: string, dir: i32, name: string) -> (i32, pdfinspect.Fs_Err) {
	s.effects += 1
	if s.collisions > 0 {
		s.collisions -= 1
		return -1, .Exists
	}
	if s.fail == .Create {
		if s.creates_ok == 0 {
			return -1, .Io
		}
		s.creates_ok -= 1
	}
	full := fake_name(s, dir, name)
	append(&s.names, full)
	append(&s.log, fmt.tprintf("%s %s", what, full))
	return fake_open(s, full), .None
}

@(private = "file")
f_exists :: proc(ctx: rawptr, dir: i32, name: string) -> (bool, pdfinspect.Fs_Err) {
	s := (^Fake)(ctx)
	s.effects += 1
	return s.exists, .None
}

@(private = "file")
f_create :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, pdfinspect.Fs_Err) {
	return fake_add((^Fake)(ctx), "create", dir, name)
}

@(private = "file")
f_mkdir :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, pdfinspect.Fs_Err) {
	return fake_add((^Fake)(ctx), "mkdir", dir, name)
}

@(private = "file")
f_write :: proc(ctx: rawptr, fd: i32, data: []u8) -> (int, pdfinspect.Fs_Err) {
	s := (^Fake)(ctx)
	s.effects += 1
	#partial switch s.fail {
	case .Write_Short:
		return max(len(data) / 2, 1), .None
	case .Write_Zero:
		return 0, .None
	case .Write_Error:
		return 0, .Io
	}
	return len(data), .None
}

@(private = "file")
f_close :: proc(ctx: rawptr, fd: i32) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	s.effects += 1
	name := s.fds[fd - 100]
	append(&s.log, fmt.tprintf("close %s", name))
	if s.fail == .Close && name != "." {
		return .Io
	}
	return .None
}

@(private = "file")
f_rename :: proc(ctx: rawptr, dir: i32, from, to: string) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	s.effects += 1
	append(&s.log, fmt.tprintf("rename %s", to))
	if s.fail == .Rename {
		return .Exists
	}
	for &n in s.names {
		if n == from {
			n = strings.clone(to, context.temp_allocator)
		} else if len(n) > len(from) && n[len(from)] == '/' && n[:len(from)] == from {
			n = fmt.tprintf("%s%s", to, n[len(from):])
		}
	}
	return .None
}

@(private = "file")
f_unlink :: proc(ctx: rawptr, dir: i32, name: string) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	s.effects += 1
	if s.unlink_fails || !fake_remove(s, fake_name(s, dir, name)) {
		return .Io
	}
	return .None
}

@(private = "file")
f_open_dir :: proc(ctx: rawptr, path: string) -> (i32, pdfinspect.Fs_Err) {
	s := (^Fake)(ctx)
	s.effects += 1
	if s.fail == .Open_Dir {
		return -1, .Missing
	}
	return fake_open(s, "."), .None
}

@(private = "file")
f_sync :: proc(ctx: rawptr, fd: i32) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	s.effects += 1
	parent := s.fds[fd - 100] == "."
	if s.fail == .Sync && !parent || s.fail == .Parent_Sync && parent {
		return .Io
	}
	return .None
}

@(private = "file")
f_secret :: proc(ctx: rawptr, path: string, dst: []u8) -> (int, Secret_Status) {
	s := (^Fake)(ctx)
	s.effects += 1
	n := copy(dst, s.secret)
	return n, .Too_Large if n == len(dst) else .Ok
}

@(private = "file")
f_agree :: proc(ctx: rawptr, bytes: []u8, pages: int, encrypted: bool) -> bool {
	s := (^Fake)(ctx)
	s.effects += 1
	return s.fail != .Agree
}

@(private = "file")
f_random :: proc(ctx: rawptr, dst: []u8) {
	s := (^Fake)(ctx)
	for &b in dst {
		s.counter += 1
		b = s.counter
	}
}

@(private = "file")
f_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	s := (^Fake)(ctx)
	s.effects += 1
	buf, err := make([]u8, len(s.pdf) + 1, a)
	if err != nil {
		return Snapshot{status = .No_Memory}
	}
	copy(buf, s.pdf)
	return Snapshot{status = .Ok, bytes = buf[:len(s.pdf)], backing = buf}
}

@(private = "file")
f_stream :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	s := (^Fake)(ctx)
	if stream == .Err {
		append(&s.err, ..transmute([]u8)data)
		return true
	}
	if s.fail == .Stdout {
		return false
	}
	append(&s.out, ..transmute([]u8)data)
	return true
}

@(private = "file")
run_fake :: proc(s: ^Fake, args: []string) -> int {
	host := Write_Host {
		base = Host{ctx = s, snapshot = f_snapshot, write = f_stream},
		fs = pdfinspect.Fs {
			ctx = s,
			exists = f_exists,
			create = f_create,
			mkdir = f_mkdir,
			write = f_write,
			close = f_close,
			rename_excl = f_rename,
			unlink = f_unlink,
			rmdir = f_unlink,
		},
		open_dir = f_open_dir,
		sync = f_sync,
		secret = f_secret,
		agree = f_agree,
		random = f_random,
	}
	return execute_write(args, host, context.allocator)
}

// `pages` empty pages, in the temporary allocator.
@(private = "file")
paged_pdf :: proc(pages: int) -> []u8 {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "%PDF-1.7\n")
	offsets := make([]int, pages + 2, context.temp_allocator)
	offsets[0] = strings.builder_len(b)
	strings.write_string(&b, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n")
	offsets[1] = strings.builder_len(b)
	strings.write_string(&b, "2 0 obj\n<< /Type /Pages /Kids [")
	for i in 0 ..< pages {
		fmt.sbprintf(&b, "%d 0 R ", i + 3)
	}
	fmt.sbprintf(&b, "] /Count %d >>\nendobj\n", pages)
	for i in 0 ..< pages {
		offsets[i + 2] = strings.builder_len(b)
		fmt.sbprintf(&b, "%d 0 obj\n<< /Type /Page /Parent 2 0 R >>\nendobj\n", i + 3)
	}
	xref := strings.builder_len(b)
	fmt.sbprintf(&b, "xref\n0 %d\n0000000000 65535 f \n", pages + 3)
	for offset in offsets {
		fmt.sbprintf(&b, "%010d 00000 n \n", offset)
	}
	fmt.sbprintf(&b, "trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", pages + 3, xref)
	return b.buf[:]
}

@(private = "file")
expect_names :: proc(t: ^testing.T, s: ^Fake, want: []string, loc := #caller_location) {
	testing.expectf(t, len(s.names) == len(want), "names left: %v", s.names[:], loc = loc)
	if len(s.names) != len(want) {
		return
	}
	for name, i in want {
		testing.expect_value(t, s.names[i], name, loc = loc)
	}
}

@(test)
test_write_merge_publishes_one_file :: proc(t: ^testing.T) {
	s := Fake{pdf = paged_pdf(1)}
	defer fake_destroy(&s)
	testing.expect_value(t, run_fake(&s, {"merge", "a.pdf", "b.pdf", "--output", "out.pdf"}), 0)
	testing.expect_value(t, string(s.out[:]), "{\"schema\":\"noko.pdf.write/1\",\"operation\":\"merge\",\"result\":{\"warnings\":[]},\"outputs\":[\"out.pdf\"]}\n")
	testing.expect_value(t, len(s.err), 0)
	expect_names(t, &s, {"out.pdf"})
}

@(test)
test_write_split_holds_one_part_at_a_time :: proc(t: ^testing.T) {
	s := Fake{pdf = paged_pdf(3)}
	defer fake_destroy(&s)
	testing.expect_value(t, run_fake(&s, {"split", "a.pdf", "--each-page", "--output-dir", "parts"}), 0)
	testing.expect_value(t, string(s.out[:]), "{\"schema\":\"noko.pdf.write/1\",\"operation\":\"split\",\"result\":{\"warnings\":[]},\"outputs\":[\"parts/part-1.pdf\",\"parts/part-2.pdf\",\"parts/part-3.pdf\"]}\n")
	expect_names(t, &s, {"parts", "parts/part-1.pdf", "parts/part-2.pdf", "parts/part-3.pdf"})
	// The stage directory, then create and close in turn.
	want := []string{"mkdir ", "create ", "close ", "create ", "close ", "create ", "close "}
	testing.expect(t, len(s.log) >= len(want))
	if len(s.log) >= len(want) {
		for prefix, i in want {
			testing.expectf(t, strings.has_prefix(s.log[i], prefix), "step %d: %s", i, s.log[i])
		}
	}
}

@(test)
test_write_failures_leave_nothing_behind :: proc(t: ^testing.T) {
	Case :: struct {
		fail:  Fail,
		code:  int,
		err:   string,
		names: []string,
	}
	cases := []Case {
		{.Open_Dir, 3, "noko: error: the output directory is unusable\n", nil},
		{.Create, 7, "noko: error: writing the output failed\n", nil},
		{.Write_Zero, 7, "noko: error: writing the output failed\n", nil},
		{.Write_Error, 7, "noko: error: writing the output failed\n", nil},
		{.Sync, 7, "noko: error: writing the output failed\n", nil},
		{.Close, 7, "noko: error: writing the output failed\n", nil},
		{.Agree, 1, "noko: error: internal error (native-disagreement)\n", nil},
		{.Rename, 3, "noko: error: the output already exists\n", nil},
		{.Parent_Sync, 7, "noko: error: the output was published but could not be confirmed on disk\n", {"out.pdf"}},
		{.Stdout, 1, "noko: error: the output was published but the result could not be written\n", {"out.pdf"}},
	}
	for c in cases {
		s := Fake{pdf = paged_pdf(1), fail = c.fail}
		defer fake_destroy(&s)
		testing.expectf(t, run_fake(&s, {"optimize", "a.pdf", "--output", "out.pdf"}) == c.code, "%v", c.fail)
		testing.expect_value(t, string(s.err[:]), c.err)
		testing.expect_value(t, len(s.out), 0)
		expect_names(t, &s, c.names)
	}

	short := Fake{pdf = paged_pdf(1), fail = .Write_Short}
	defer fake_destroy(&short)
	testing.expect_value(t, run_fake(&short, {"optimize", "a.pdf", "--output", "out.pdf"}), 0)

	there := Fake{pdf = paged_pdf(1), exists = true}
	defer fake_destroy(&there)
	testing.expect_value(t, run_fake(&there, {"optimize", "a.pdf", "--output", "out.pdf"}), 3)
	testing.expect_value(t, string(there.err[:]), "noko: error: the output already exists\n")
	expect_names(t, &there, nil)

	// The second part fails: the first part and the stage directory go too.
	part := Fake{pdf = paged_pdf(3), fail = .Create, creates_ok = 2}
	defer fake_destroy(&part)
	testing.expect_value(t, run_fake(&part, {"split", "a.pdf", "--each-page", "--output-dir", "parts"}), 7)
	testing.expect_value(t, len(part.out), 0)
	expect_names(t, &part, nil)

	stuck := Fake{pdf = paged_pdf(1), fail = .Write_Error, unlink_fails = true}
	defer fake_destroy(&stuck)
	testing.expect_value(t, run_fake(&stuck, {"optimize", "a.pdf", "--output", "out.pdf"}), 7)
	testing.expect_value(t, string(stuck.err[:]), "noko: error: writing the output failed, a private staging file may remain\n")
	testing.expect_value(t, len(stuck.names), 1)
}

@(test)
test_write_stage_name_is_retried :: proc(t: ^testing.T) {
	twice := Fake{pdf = paged_pdf(1), collisions = 2}
	defer fake_destroy(&twice)
	testing.expect_value(t, run_fake(&twice, {"optimize", "a.pdf", "--output", "out.pdf"}), 0)
	expect_names(t, &twice, {"out.pdf"})
	always := Fake{pdf = paged_pdf(1), collisions = 8}
	defer fake_destroy(&always)
	testing.expect_value(t, run_fake(&always, {"optimize", "a.pdf", "--output", "out.pdf"}), 7)
	expect_names(t, &always, nil)
}

@(test)
test_write_usage_and_pages_stop_early :: proc(t: ^testing.T) {
	s := Fake{pdf = paged_pdf(2)}
	defer fake_destroy(&s)
	testing.expect_value(t, run_fake(&s, {"merge", "a", "b"}), 2)
	testing.expect_value(t, string(s.err[:]), "noko: usage: --output is required\nnoko: try 'noko pdf --help'\n")
	testing.expect_value(t, s.effects, 0)
	clear(&s.err)
	testing.expect_value(t, run_fake(&s, {"encrypt", "a", "--user-password-file", "p", "--algorithm", "rc4-128", "--output", "o"}), 4)
	testing.expect_value(t, s.effects, 0)
	testing.expect_value(t, run_fake(&s, {"decrypt", "--help"}), 0)
	testing.expect_value(t, string(s.out[:]), HELP_TEXT)
	testing.expect_value(t, s.effects, 0)

	Case :: struct {
		args: []string,
		err:  string,
	}
	for c in ([]Case {
			{{"extract-pages", "a", "--pages", "3", "--output", "o"}, "noko: error: a page is beyond the last page\n"},
			{{"extract-pages", "a", "--pages", "1,1", "--output", "o"}, "noko: error: a page is named more than once\n"},
			{{"delete-pages", "a", "--pages", "1-2", "--output", "o"}, "noko: error: no page would remain\n"},
			{{"reorder", "a", "--order", "2", "--output", "o"}, "noko: error: --order must name every page once\n"},
		}) {
		clear(&s.err)
		testing.expect_value(t, run_fake(&s, c.args), 2)
		testing.expect_value(t, string(s.err[:]), c.err)
		expect_names(t, &s, nil)
	}
}

@(test)
test_write_password_files :: proc(t: ^testing.T) {
	long := strings.repeat("p", 4097, context.temp_allocator)
	{
		s := Fake{pdf = paged_pdf(1), secret = transmute([]u8)long[:4096]}
		defer fake_destroy(&s)
		testing.expect_value(t, run_fake(&s, {"decrypt", "a", "--password-file", "p", "--output", "o"}), 0)
	}
	{
		s := Fake{pdf = paged_pdf(1), secret = transmute([]u8)long}
		defer fake_destroy(&s)
		testing.expect_value(t, run_fake(&s, {"decrypt", "a", "--password-file", "p", "--output", "o"}), 5)
		testing.expect_value(t, string(s.err[:]), "noko: error: the password file is larger than 4096 bytes\n")
		expect_names(t, &s, nil)
	}
	canary := "s3cret-canary\r\n"
	{
		s := Fake{pdf = paged_pdf(1), secret = transmute([]u8)canary}
		defer fake_destroy(&s)
		testing.expect_value(t, run_fake(&s, {"encrypt", "a", "--user-password-file", "p", "--output", "o"}), 0)
		testing.expect(t, !strings.contains(string(s.out[:]), "canary"))
		testing.expect_value(t, len(s.err), 0)
	}
	thirty_three := strings.repeat("a", 33, context.temp_allocator)
	for bad in ([]string{"", "\n", "p\xc3\xa4ss", "tab\there", thirty_three}) {
		s := Fake{pdf = paged_pdf(1), secret = transmute([]u8)bad}
		defer fake_destroy(&s)
		testing.expect_value(t, run_fake(&s, {"encrypt", "a", "--user-password-file", "p", "--algorithm", "aes-128", "--output", "o"}), 2)
		testing.expect(t, !strings.contains(string(s.err[:]), "there"))
		expect_names(t, &s, nil)
	}
	testing.expect_value(t, pdfwrite.MAX_INPUTS, 64)
}
