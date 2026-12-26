#+test
package pdfcli

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "core:sys/posix"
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
Below :: enum {
	None,
	Open, // the new directory cannot be opened
	Chmod,
}

// When another writer touches the staging area.
@(private = "file")
At :: enum {
	Never,
	Write, // the first write
	Close, // the close of the target
	Rename, // the publishing rename
	Stage_Sync, // the sync of a split stage
}

@(private = "file")
Tamper :: enum {
	Replace, // another entry takes the target's name
	Extra, // `member` is added to the stage
	Grow, // the target gets one byte longer
	Link, // the target gets a second name
}

// One entry, told apart by its index plus one, whatever its name becomes.
@(private = "file")
Fake_Node :: struct {
	dir:   bool,
	size:  int,
	links: u32,
}

@(private = "file")
Fake :: struct {
	pdf:          []u8,
	secret:       []u8,
	// When set, the password goes through the production transfer.
	transfer:     ^Transfer_Script,
	fail:         Fail,
	creates_ok:   int, // how many creations succeed before Fail.Create applies
	unlink_fails: bool,
	// When set, creations run the production logic over failing system calls.
	below:        Below,
	below_after:  int, // creations that succeed first
	below_unlink: bool, // the removal after a failed creation fails too
	removals:     int, // removals that logic tried
	outer:        int, // removals tried through `Fs`
	// Before a new directory fails to open, another entry takes its name.
	swap:         bool,
	swapped:      bool,
	made_name:    string, // the last directory the logic made
	made_id:      int,
	closed:       int,
	exists:       bool,
	collisions:   int,
	effects:      int, // calls to anything but the result and diagnostic streams
	counter:      u8,
	// EEXIST or another errno of the failed directory open, EIO when 0. With
	// `below_once` only the first creation goes through the failing calls.
	open_errno:   c.int,
	below_once:   bool,
	below_calls:  int,
	// Another writer. `member` is "" for the stage itself.
	at:           At,
	tamper:       Tamper,
	member:       string,
	stage_name:   string,
	original:     int, // the node the target named before
	planted:      int, // the node put there
	// Failing lookups.
	stat_fails:   bool,
	stats_ok:     int, // descriptor lookups that succeed first
	stat_at_fails: bool,
	entries_fails: bool,
	// The whole stage is listed and then its stream does not close.
	entries_close_fails: bool,
	pages:        [dynamic]int, // of each output judged
	close_fails:  i32, // the close of this descriptor fails, 0 for none
	parent_syncs: int,
	// When set, the stage listing is these names; `visits` counts those asked for.
	listing:      []string,
	visits:       int,
	// lifetime: names and log lines are in the temporary allocator
	names:        [dynamic]string,
	ids:          [dynamic]int, // ids[i] tells the entry at names[i] from any other
	nodes:        [dynamic]Fake_Node,
	fds:          [dynamic]string, // descriptor 100 + i names fds[i]; "." is the parent
	fd_ids:       [dynamic]int, // and holds this node, whatever its name becomes
	log:          [dynamic]string,
	out, err:     [dynamic]u8,
}

@(private = "file")
fake_destroy :: proc(s: ^Fake) {
	delete(s.names)
	delete(s.ids)
	delete(s.nodes)
	delete(s.fds)
	delete(s.fd_ids)
	delete(s.pages)
	delete(s.log)
	delete(s.out)
	delete(s.err)
}

@(private = "file")
fake_open :: proc(s: ^Fake, name: string) -> i32 {
	append(&s.fds, name)
	append(&s.fd_ids, fake_id(s, name))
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
			ordered_remove(&s.ids, i)
			return true
		}
	}
	return false
}

@(private = "file")
fake_insert :: proc(s: ^Fake, name: string, dir := false) -> int {
	append(&s.nodes, Fake_Node{dir = dir, links = 1})
	append(&s.names, name)
	append(&s.ids, len(s.nodes))
	return len(s.nodes)
}

// Renames an entry and what is beneath it. Open descriptors keep their node.
@(private = "file")
fake_move :: proc(s: ^Fake, from, to: string) {
	moved :: proc(name, from, to: string) -> string {
		if name == from {
			return strings.clone(to, context.temp_allocator)
		}
		if len(name) > len(from) && name[len(from)] == '/' && name[:len(from)] == from {
			return fmt.tprintf("%s%s", to, name[len(from):])
		}
		return name
	}
	for &n in s.names {
		n = moved(n, from, to)
	}
	for &n in s.fds {
		n = moved(n, from, to)
	}
}

@(private = "file")
fake_target :: proc(s: ^Fake) -> string {
	return s.stage_name if s.member == "" else fmt.tprintf("%s/%s", s.stage_name, s.member)
}

// The other writer, once.
@(private = "file")
fake_tamper :: proc(s: ^Fake) {
	s.at = .Never
	target := fake_target(s)
	if s.tamper == .Extra {
		s.planted = fake_insert(s, target)
		return
	}
	s.original = fake_id(s, target)
	if s.original == 0 {
		return
	}
	node := s.nodes[s.original - 1]
	switch s.tamper {
	case .Replace:
		fake_move(s, target, "moved-aside")
		s.planted = fake_insert(s, target, node.dir)
		s.nodes[s.planted - 1].size = node.size
	case .Grow:
		s.nodes[s.original - 1].size += 1
	case .Link:
		s.nodes[s.original - 1].links = 2
	case .Extra:
	}
}

// 0: no entry of that name.
@(private = "file")
fake_id :: proc(s: ^Fake, name: string) -> int {
	for n, i in s.names {
		if n == name {
			return s.ids[i]
		}
	}
	return 0
}

@(private = "file")
fake_add :: proc(s: ^Fake, what: string, dir: i32, name: string) -> (i32, pdfinspect.Fs_Err, bool) {
	s.effects += 1
	if s.collisions > 0 {
		s.collisions -= 1
		return -1, .Exists, false
	}
	if s.fail == .Create {
		if s.creates_ok == 0 {
			return -1, .Io, false
		}
		s.creates_ok -= 1
	}
	full := fake_name(s, dir, name)
	fake_insert(s, full, what == "mkdir")
	if s.fds[dir - 100] == "." {
		s.stage_name = full
	}
	append(&s.log, fmt.tprintf("%s %s", what, full))
	return fake_open(s, full), .None, false
}

// System calls over the fake's names, for failures below `Fs`. 5 is EIO and 17
// EEXIST. lifetime: `s` outlives the calls.
@(private = "file")
fake_calls :: proc(s: ^Fake) -> pdfinspect.Make_Calls {
	mkdir :: proc(user: rawptr, dir: c.int, name: cstring) -> c.int {
		s := (^Fake)(user)
		if s.collisions > 0 {
			s.collisions -= 1
			return 17
		}
		s.made_name = fake_name(s, i32(dir), strings.clone_from_cstring(name, context.temp_allocator))
		s.made_id = fake_insert(s, s.made_name, true)
		return 0
	}
	open :: proc(user: rawptr, dir: c.int, name: cstring, flags: c.int) -> (c.int, c.int) {
		s := (^Fake)(user)
		full := fake_name(s, i32(dir), strings.clone_from_cstring(name, context.temp_allocator))
		if flags & 0x0200 != 0 { // O_CREAT
			if s.collisions > 0 {
				s.collisions -= 1
				return -1, 17
			}
			fake_insert(s, full)
		} else if s.below == .Open {
			if s.swap {
				for &n in s.names {
					if n == full {
						n = "moved-aside"
						fake_insert(s, full, true)
						s.swapped = true
						break
					}
				}
			}
			return -1, s.open_errno if s.open_errno != 0 else 5
		}
		return c.int(fake_open(s, full)), 0
	}
	chmod :: proc(user: rawptr, fd: c.int, mode: u16) -> c.int {
		return 5 if (^Fake)(user).below == .Chmod else 0
	}
	named :: proc(user: rawptr, fd, dir: c.int, name: cstring) -> bool {
		return true
	}
	unlink :: proc(user: rawptr, dir: c.int, name: cstring, flags: c.int) -> c.int {
		s := (^Fake)(user)
		s.removals += 1
		if s.below_unlink || !fake_remove(s, fake_name(s, i32(dir), strings.clone_from_cstring(name, context.temp_allocator))) {
			return 5
		}
		return 0
	}
	close :: proc(user: rawptr, fd: c.int) {
		(^Fake)(user).closed += 1
	}
	return pdfinspect.Make_Calls{user = s, mkdir = mkdir, open = open, chmod = chmod, named = named, unlink = unlink, close = close}
}

@(private = "file")
f_exists :: proc(ctx: rawptr, dir: i32, name: string) -> (bool, pdfinspect.Fs_Err) {
	s := (^Fake)(ctx)
	s.effects += 1
	return s.exists, .None
}

@(private = "file")
f_create :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, pdfinspect.Fs_Err, bool) {
	s := (^Fake)(ctx)
	if s.below != .None {
		if s.below_after == 0 {
			return pdfinspect.create_file_with(fake_calls(s), dir, name)
		}
		s.below_after -= 1
	}
	return fake_add(s, "create", dir, name)
}

@(private = "file")
f_mkdir :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, pdfinspect.Fs_Err, bool) {
	s := (^Fake)(ctx)
	if s.below != .None && !(s.below_once && s.below_calls > 0) {
		if s.below_after == 0 {
			s.below_calls += 1
			return pdfinspect.make_dir_with(fake_calls(s), dir, name)
		}
		s.below_after -= 1
	}
	return fake_add(s, "mkdir", dir, name)
}

@(private = "file")
f_write :: proc(ctx: rawptr, fd: i32, data: []u8) -> (int, pdfinspect.Fs_Err) {
	s := (^Fake)(ctx)
	s.effects += 1
	if s.at == .Write {
		fake_tamper(s)
	}
	n := len(data)
	#partial switch s.fail {
	case .Write_Short:
		n = max(len(data) / 2, 1)
	case .Write_Zero:
		return 0, .None
	case .Write_Error:
		return 0, .Io
	}
	if id := s.fd_ids[fd - 100]; id != 0 {
		s.nodes[id - 1].size += n
	}
	return n, .None
}

@(private = "file")
f_close :: proc(ctx: rawptr, fd: i32) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	s.effects += 1
	s.closed += 1
	name := s.fds[fd - 100]
	append(&s.log, fmt.tprintf("close %s", name))
	if s.at == .Close && name == fake_target(s) {
		fake_tamper(s)
	}
	if s.fail == .Close && name != "." || fd == s.close_fails {
		return .Io
	}
	return .None
}

@(private = "file")
f_rename :: proc(ctx: rawptr, dir: i32, from, to: string) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	s.effects += 1
	append(&s.log, fmt.tprintf("rename %s", to))
	if s.at == .Rename {
		fake_tamper(s)
	}
	if s.fail == .Rename {
		return .Exists
	}
	fake_move(s, from, to)
	return .None
}

@(private = "file")
f_unlink :: proc(ctx: rawptr, dir: i32, name: string) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	s.effects += 1
	s.outer += 1
	if s.unlink_fails || !fake_remove(s, fake_name(s, dir, name)) {
		return .Io
	}
	return .None
}

// A directory with entries stays.
@(private = "file")
f_rmdir :: proc(ctx: rawptr, dir: i32, name: string) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	prefix := fmt.tprintf("%s/", fake_name(s, dir, name))
	for n in s.names {
		if strings.has_prefix(n, prefix) {
			return .Io
		}
	}
	return f_unlink(ctx, dir, name)
}

@(private = "file")
fake_info :: proc(s: ^Fake, id: int) -> pdfinspect.Stat_Info {
	node := s.nodes[id - 1]
	return pdfinspect.Stat_Info {
		kind = .Dir if node.dir else .Regular,
		dev = 1,
		ino = u64(id),
		size = u64(node.size),
		nlink = node.links,
		uid = 501,
		mode = 0o700 if node.dir else 0o600,
	}
}

@(private = "file")
f_stat :: proc(ctx: rawptr, fd: i32) -> (pdfinspect.Stat_Info, pdfinspect.Fs_Err) {
	s := (^Fake)(ctx)
	id := s.fd_ids[fd - 100]
	if s.stat_fails {
		if s.stats_ok == 0 {
			return {}, .Io
		}
		s.stats_ok -= 1
	}
	if id == 0 {
		return {}, .Io
	}
	return fake_info(s, id), .None
}

@(private = "file")
f_stat_at :: proc(ctx: rawptr, dir: i32, name: string) -> (pdfinspect.Stat_Info, pdfinspect.Fs_Err) {
	s := (^Fake)(ctx)
	if s.stat_at_fails {
		return {}, .Io
	}
	id := fake_id(s, fake_name(s, dir, name))
	if id == 0 {
		return {}, .Missing
	}
	return fake_info(s, id), .None
}

@(private = "file")
f_euid :: proc(ctx: rawptr) -> u32 {
	return 501
}

@(private = "file")
f_entries :: proc(ctx: rawptr, dir: i32, visit: pdfinspect.Visit, user: rawptr) -> pdfinspect.Fs_Err {
	s := (^Fake)(ctx)
	if s.entries_fails {
		return .Io
	}
	prefix := fmt.tprintf("%s/", s.fds[dir - 100])
	if !visit(user, ".") || !visit(user, "..") {
		return .Io
	}
	if s.listing != nil {
		for n in s.listing {
			s.visits += 1
			if !visit(user, n) {
				return .Io
			}
		}
		return .None
	}
	for n in s.names {
		if strings.has_prefix(n, prefix) && !visit(user, n[len(prefix):]) {
			return .Io
		}
	}
	return .Io if s.entries_close_fails else .None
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
	if parent {
		s.parent_syncs += 1
	}
	if s.at == .Stage_Sync && s.fds[fd - 100] == s.stage_name {
		fake_tamper(s)
	}
	if s.fail == .Sync && !parent || s.fail == .Parent_Sync && parent {
		return .Io
	}
	return .None
}

@(private = "file")
f_secret :: proc(ctx: rawptr, path: string, dst: []u8) -> (int, Secret_Status) {
	s := (^Fake)(ctx)
	s.effects += 1
	if s.transfer != nil {
		return stall_read_nonblocking(transfer_flags(s.transfer), stall_script_io(&s.transfer.stall), 3, dst)
	}
	n := copy(dst, s.secret)
	return n, .Too_Large if n == len(dst) else .Ok
}

@(private = "file")
f_agree :: proc(ctx: rawptr, bytes: []u8, pages: int, encrypted: bool) -> bool {
	s := (^Fake)(ctx)
	s.effects += 1
	append(&s.pages, pages)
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
			rmdir = f_rmdir,
			stat = f_stat,
			stat_at = f_stat_at,
			euid = f_euid,
			entries = f_entries,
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
test_write_partial_creation_is_reported :: proc(t: ^testing.T) {
	CLEAN :: "noko: error: writing the output failed\n"
	LEFT :: "noko: error: writing the output failed, a private staging file may remain\n"
	Case :: struct {
		below:  Below,
		after:  int,
		stuck:  bool,
		split:  bool,
		err:    string,
		remain: int,
		swap:   bool,
	}
	for c, k in ([]Case{
		{.Chmod, 0, false, false, CLEAN, 0, false},
		{.Chmod, 0, true, false, LEFT, 1, false},
		// A directory that never opened stays, removable or not.
		{.Open, 0, false, true, LEFT, 1, false},
		{.Open, 0, true, true, LEFT, 1, false},
		{.Open, 0, false, true, LEFT, 2, true},
		{.Open, 0, true, true, LEFT, 2, true},
		{.Chmod, 0, false, true, CLEAN, 0, false},
		{.Chmod, 0, true, true, LEFT, 1, false},
		// The stage and the first part are made; the second part is stuck.
		{.Chmod, 2, false, true, CLEAN, 0, false},
		{.Chmod, 2, true, true, LEFT, 2, false},
	}) {
		s := Fake{pdf = paged_pdf(3), below = c.below, below_after = c.after, below_unlink = c.stuck, swap = c.swap}
		defer fake_destroy(&s)
		args := []string{"split", "a.pdf", "--each-page", "--output-dir", "parts"} if c.split else []string{"optimize", "a.pdf", "--output", "out.pdf"}
		testing.expectf(t, run_fake(&s, args) == 7, "case %d", k)
		testing.expectf(t, string(s.err[:]) == c.err, "case %d: %s", k, string(s.err[:]))
		testing.expect_value(t, len(s.out), 0)
		testing.expectf(t, len(s.names) == c.remain, "case %d left %v", k, s.names[:])
		testing.expectf(t, s.closed == len(s.fds), "case %d closed %d of %d", k, s.closed, len(s.fds))
		// The stuck second part keeps the stage; the first part is still removed.
		if c.below == .Chmod && c.after == 2 && c.stuck && c.split {
			expect_names(t, &s, {".noko-pdf-0102030405060708", ".noko-pdf-0102030405060708/part-2.pdf"})
			testing.expect_value(t, fake_id(&s, ".noko-pdf-0102030405060708/part-1.pdf"), 0)
		}
		if c.below != .Open {
			continue
		}
		testing.expectf(t, s.removals == 0 && s.outer == 0, "case %d removed by name", k)
		for line in s.log {
			testing.expectf(t, !strings.has_prefix(line, "rename "), "case %d: %s", k, line)
		}
		testing.expect(t, s.made_id != 0)
		if c.swap {
			testing.expectf(t, s.swapped, "case %d: the swap happened", k)
			testing.expectf(t, fake_id(&s, "moved-aside") == s.made_id, "case %d: the original survives", k)
			put := fake_id(&s, s.made_name)
			testing.expectf(t, put != 0 && put != s.made_id, "case %d: the replacement survives", k)
		} else {
			testing.expectf(t, fake_id(&s, s.made_name) == s.made_id, "case %d: the stage stays", k)
		}
	}

	// A name that exists is never removed.
	for split in ([2]bool{false, true}) {
		s := Fake{pdf = paged_pdf(3), below = .Chmod, collisions = 8}
		defer fake_destroy(&s)
		args := []string{"split", "a.pdf", "--each-page", "--output-dir", "parts"} if split else []string{"optimize", "a.pdf", "--output", "out.pdf"}
		testing.expect_value(t, run_fake(&s, args), 7)
		testing.expect_value(t, string(s.err[:]), CLEAN)
		testing.expect_value(t, s.removals, 0)
		testing.expect_value(t, s.closed, len(s.fds))
	}
}

// Descriptor 100 is the output directory; 101 is the split stage, or the staged file.
@(test)
test_write_reports_a_failed_directory_close :: proc(t: ^testing.T) {
	UNCONFIRMED :: "noko: error: the output was published but could not be confirmed on disk\n"
	Case :: struct {
		split:  bool,
		handle: i32,
		fail:   Fail,
	}
	for c, k in ([]Case{{true, 101, .None}, {true, 100, .None}, {false, 100, .None}, {true, 101, .Parent_Sync}, {true, 0, .None}, {false, 0, .None}}) {
		s := Fake{pdf = paged_pdf(3), fail = c.fail, close_fails = c.handle}
		defer fake_destroy(&s)
		args := []string{"split", "a.pdf", "--each-page", "--output-dir", "parts"} if c.split else []string{"optimize", "a.pdf", "--output", "out.pdf"}
		code := run_fake(&s, args)
		testing.expectf(t, code == (0 if c.handle == 0 else 7), "case %d: %d", k, code)
		if c.handle == 0 {
			testing.expect_value(t, len(s.err), 0)
			testing.expectf(t, len(s.out) > 0, "case %d reported nothing", k)
		} else {
			testing.expectf(t, string(s.err[:]) == UNCONFIRMED, "case %d: %s", k, string(s.err[:]))
			testing.expectf(t, len(s.out) == 0, "case %d reported a result", k)
		}
		expect_names(t, &s, {"parts", "parts/part-1.pdf", "parts/part-2.pdf", "parts/part-3.pdf"} if c.split else {"out.pdf"})
		testing.expectf(t, s.parent_syncs == 1, "case %d: %d parent syncs", k, s.parent_syncs)
		testing.expectf(t, s.closed == len(s.fds), "case %d closed %d of %d", k, s.closed, len(s.fds))
		parents := 0
		for line in s.log {
			if line == "close ." {
				parents += 1
			}
		}
		testing.expectf(t, parents == 1, "case %d closed the parent %d times", k, parents)
		testing.expect_value(t, s.removals + s.outer, 0)
	}

	// Before a commit the earlier error stands.
	for handle in ([2]i32{100, 101}) {
		s := Fake{pdf = paged_pdf(3), fail = .Rename, close_fails = handle}
		defer fake_destroy(&s)
		testing.expect_value(t, run_fake(&s, {"split", "a.pdf", "--each-page", "--output-dir", "parts"}), 3)
		testing.expect_value(t, string(s.err[:]), "noko: error: the output already exists\n")
		testing.expect_value(t, s.parent_syncs, 0)
		testing.expect_value(t, s.closed, len(s.fds))
		expect_names(t, &s, nil)
	}
}

// A refused stage is not listed further: nothing after the bad name is asked for.
@(test)
test_write_stops_listing_a_rejected_split :: proc(t: ^testing.T) {
	Case :: struct {
		listing: []string,
		code:    int,
		visits:  int,
	}
	for c, k in ([]Case {
		{{"extra", "part-1.pdf", "part-2.pdf", "part-3.pdf"}, 7, 1},
		{{"part-1.pdf", "part-1.pdf", "part-2.pdf", "part-3.pdf"}, 7, 2},
		{{"part-4.pdf", "part-1.pdf", "part-2.pdf", "part-3.pdf"}, 7, 1},
		{{"part-1.pdf", "part-2.pdf", "part-3.pdf", "extra", "part-1.pdf"}, 7, 4},
		{{"part-3.pdf", "part-1.pdf", "part-2.pdf"}, 0, 3},
		{{"part-1.pdf", "part-3.pdf"}, 7, 2},
	}) {
		s := Fake{pdf = paged_pdf(3), listing = c.listing}
		defer fake_destroy(&s)
		code := run_fake(&s, {"split", "a.pdf", "--each-page", "--output-dir", "parts"})
		testing.expectf(t, code == c.code, "case %d: %d", k, code)
		testing.expectf(t, s.visits == c.visits, "case %d: %d visits", k, s.visits)
		testing.expectf(t, s.closed == len(s.fds), "case %d closed %d of %d", k, s.closed, len(s.fds))
		renamed := false
		for line in s.log {
			renamed ||= strings.has_prefix(line, "rename ")
		}
		testing.expectf(t, renamed == (c.code == 0), "case %d: renamed %v", k, renamed)
		if c.code != 0 {
			testing.expect_value(t, string(s.err[:]), "noko: error: writing the output failed\n")
			expect_names(t, &s, nil)
		}
	}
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

// An injected interface case: the split stage is made and its open reports
// EEXIST. A retry would succeed and hide the directory left behind.
@(test)
test_write_stops_after_a_partial_collision :: proc(t: ^testing.T) {
	s := Fake{pdf = paged_pdf(3), below = .Open, below_once = true, open_errno = 17}
	defer fake_destroy(&s)
	testing.expect_value(t, run_fake(&s, {"split", "a.pdf", "--each-page", "--output-dir", "parts"}), 7)
	testing.expect_value(t, string(s.err[:]), "noko: error: writing the output failed, a private staging file may remain\n")
	testing.expect_value(t, s.below_calls, 1)
	testing.expect_value(t, len(s.out), 0)
	testing.expect_value(t, s.removals + s.outer, 0)
	testing.expect_value(t, len(s.names), 1)
	testing.expect(t, fake_id(&s, s.made_name) == s.made_id)
	testing.expect_value(t, s.closed, len(s.fds))
	for line in s.log {
		testing.expect(t, !strings.has_prefix(line, "rename ") && !strings.has_prefix(line, "mkdir "), line)
	}
}

// Another writer changes the staging area before Seal or before the rollback.
// Nothing foreign is published or removed.
@(test)
test_write_publishes_and_removes_only_what_it_made :: proc(t: ^testing.T) {
	REFUSED :: "noko: error: writing the output failed\n"
	LEFT :: "noko: error: writing the output failed, a private staging file may remain\n"
	EXISTS :: "noko: error: the output already exists, a private staging file may remain\n"
	Case :: struct {
		split:  bool,
		at:     At,
		tamper: Tamper,
		member: string,
		fail:   Fail,
		code:   int,
		err:    string,
		remain: int,
	}
	for c, k in ([]Case {
		// A closed file, then one swapped before a rollback.
		{false, .Close, .Replace, "", .None, 7, LEFT, 2},
		{false, .Write, .Replace, "", .Write_Error, 7, LEFT, 2},
		{false, .Rename, .Replace, "", .Rename, 3, EXISTS, 2},
		// A part: the other parts go, the foreign one keeps the stage.
		{true, .Stage_Sync, .Replace, "part-2.pdf", .None, 7, LEFT, 3},
		// The directory: its parts go through the held descriptor.
		{true, .Stage_Sync, .Replace, "", .None, 7, LEFT, 2},
		{true, .Write, .Replace, "", .Write_Error, 7, LEFT, 2},
		{true, .Rename, .Replace, "", .Rename, 3, EXISTS, 2},
		// An extra entry in the stage.
		{true, .Stage_Sync, .Extra, "extra", .None, 7, LEFT, 2},
		{true, .Stage_Sync, .Extra, "part-4.pdf", .None, 7, LEFT, 2},
		// Still the created entries, but not as written: they are removed.
		{false, .Close, .Grow, "", .None, 7, REFUSED, 0},
		{false, .Close, .Link, "", .None, 7, REFUSED, 0},
		{true, .Stage_Sync, .Grow, "part-1.pdf", .None, 7, REFUSED, 0},
	}) {
		s := Fake{pdf = paged_pdf(3), at = c.at, tamper = c.tamper, member = c.member, fail = c.fail}
		defer fake_destroy(&s)
		args := []string{"split", "a.pdf", "--each-page", "--output-dir", "parts"} if c.split else []string{"optimize", "a.pdf", "--output", "out.pdf"}
		code := run_fake(&s, args)
		testing.expectf(t, code == c.code, "case %d: exit %d", k, code)
		testing.expectf(t, string(s.err[:]) == c.err, "case %d: %s", k, string(s.err[:]))
		testing.expectf(t, s.at == .Never, "case %d: the writer acted", k)
		testing.expect_value(t, len(s.out), 0)
		testing.expectf(t, len(s.names) == c.remain, "case %d left %v", k, s.names[:])
		testing.expectf(t, s.closed == len(s.fds), "case %d closed %d of %d", k, s.closed, len(s.fds))
		renames := 0
		for line in s.log {
			renames += int(strings.has_prefix(line, "rename "))
		}
		testing.expectf(t, renames == (1 if c.at == .Rename else 0), "case %d: %d renames", k, renames)
		if c.tamper == .Replace || c.tamper == .Extra {
			testing.expectf(t, s.planted != 0 && fake_id(&s, fake_target(&s)) == s.planted, "case %d: the foreign entry survives", k)
		}
		if c.tamper == .Replace {
			testing.expectf(t, fake_id(&s, "moved-aside") == s.original, "case %d: the moved one is not chased", k)
		}
	}
}

// A lookup that fails refuses the publication, and what cannot be told stays.
@(test)
test_write_failed_lookups_publish_nothing :: proc(t: ^testing.T) {
	REFUSED :: "noko: error: writing the output failed\n"
	LEFT :: "noko: error: writing the output failed, a private staging file may remain\n"
	Case :: struct {
		split, stat, stat_at, entries: bool,
		entries_close:                 bool,
		stats_ok:                      int,
		err:                           string,
		remain:                        int,
	}
	for c, k in ([]Case {
		{false, false, true, false, false, 0, LEFT, 1},
		{true, false, true, false, false, 0, LEFT, 4},
		{true, false, false, true, false, 0, REFUSED, 0},
		{true, false, false, false, true, 0, REFUSED, 0},
		// The stage, then the first part, has no identity.
		{false, true, false, false, false, 0, LEFT, 1},
		{true, true, false, false, false, 0, LEFT, 1},
		{true, true, false, false, false, 1, LEFT, 2},
	}) {
		s := Fake{pdf = paged_pdf(3), stat_fails = c.stat, stats_ok = c.stats_ok, stat_at_fails = c.stat_at, entries_fails = c.entries, entries_close_fails = c.entries_close}
		defer fake_destroy(&s)
		args := []string{"split", "a.pdf", "--each-page", "--output-dir", "parts"} if c.split else []string{"optimize", "a.pdf", "--output", "out.pdf"}
		testing.expectf(t, run_fake(&s, args) == 7, "case %d", k)
		testing.expectf(t, string(s.err[:]) == c.err, "case %d: %s", k, string(s.err[:]))
		testing.expect_value(t, len(s.out), 0)
		testing.expectf(t, len(s.names) == c.remain, "case %d left %v", k, s.names[:])
		testing.expectf(t, s.closed == len(s.fds), "case %d closed %d of %d", k, s.closed, len(s.fds))
		for line in s.log {
			testing.expectf(t, !strings.has_prefix(line, "rename "), "case %d: %s", k, line)
		}
	}
}

// Plans without emitting: what the planner holds for 1 and for 1,000 copies of
// a range that selects all 10,000 pages.
@(test)
test_write_split_plan_holds_one_part :: proc(t: ^testing.T) {
	pdf := paged_pdf(10_000)
	budget: pdfwrite.Budget
	sources: [1]pdfwrite.Source
	defer pdfwrite.source_close(&sources[0])
	if f := pdfwrite.source_open(&sources[0], pdf, false, nil, &budget, context.allocator); f != nil {
		testing.expectf(t, false, "open: %v", f)
		return
	}
	for copies in ([2]int{1, 1000}) {
		ranges := strings.repeat("1-;", copies, context.temp_allocator)
		d := write_decide({"split", "a.pdf", "--ranges", ranges[:len(ranges) - 1], "--output-dir", "d"})
		testing.expect_value(t, d.stop, Write_Stop.None)
		parts: Write_Parts
		defer {
			delete(parts.picks)
			delete(parts.ends)
			delete(parts.list)
		}
		testing.expect_value(t, write_plan_parts(d, sources[:], &parts).code, 0)
		testing.expect_value(t, len(parts.ends), copies)
		testing.expect_value(t, len(parts.picks), 0)
		testing.expect_value(t, cap(parts.picks), 10_000)
		testing.expect(t, cap(parts.list) <= 2 * 10_000 + 16)
		testing.expect(t, cap(parts.ends) <= 2 * copies + 8)
		for i in ([2]int{0, copies - 1}) {
			testing.expect_value(t, write_fill_part(d, &parts, i, 10_000).code, 0)
			testing.expect_value(t, len(parts.picks), 10_000)
			testing.expect_value(t, cap(parts.picks), 10_000)
			testing.expect_value(t, parts.picks[9_999].page, u32(9_999))
		}
	}
}

@(test)
test_write_split_ranges_keep_their_parts :: proc(t: ^testing.T) {
	s := Fake{pdf = paged_pdf(3)}
	defer fake_destroy(&s)
	testing.expect_value(t, run_fake(&s, {"split", "a.pdf", "--ranges", "2-3;1;1-", "--output-dir", "parts"}), 0)
	testing.expect_value(t, len(s.pages), 3)
	if len(s.pages) == 3 {
		testing.expect_value(t, s.pages[0], 2)
		testing.expect_value(t, s.pages[1], 1)
		testing.expect_value(t, s.pages[2], 3)
	}
	expect_names(t, &s, {"parts", "parts/part-1.pdf", "parts/part-2.pdf", "parts/part-3.pdf"})

	// A bad last range and a page named twice in one range: nothing is staged.
	for c in ([][2]string{{"1;2;9", "noko: error: a page is beyond the last page\n"}, {"1;2,2", "noko: error: a page is named more than once\n"}}) {
		bad := Fake{pdf = paged_pdf(3)}
		defer fake_destroy(&bad)
		testing.expect_value(t, run_fake(&bad, {"split", "a.pdf", "--ranges", c[0], "--output-dir", "parts"}), 2)
		testing.expect_value(t, string(bad.err[:]), c[1])
		testing.expect_value(t, len(bad.log), 0)
		expect_names(t, &bad, nil)
	}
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

// --- bounded transfers (stall_darwin.odin) --------------------------------------------------

// One scripted answer of a read, a write or a poll. `took` advances the clock.
@(private = "file")
Stall_Step :: struct {
	n:       int,
	err:     c.int,
	revents: c.short,
	took:    i64,
}

@(private = "file")
Stall_Script :: struct {
	moves, polls: []Stall_Step,
	move, poll:   int,
	clock:        i64,
	sent:         strings.Builder,
	source:       string,
}

// The last answer of a list repeats, so a script can stall for ever.
@(private = "file")
stall_next_step :: proc(list: []Stall_Step, at: ^int) -> Stall_Step {
	step := list[min(at^, len(list) - 1)]
	at^ += 1
	return step
}

@(private = "file")
stall_script_now :: proc(ctx: rawptr) -> i64 {
	return (^Stall_Script)(ctx).clock
}

@(private = "file")
stall_script_wait :: proc(ctx: rawptr, fd: c.int, events: c.short, timeout_ms: c.int) -> (c.short, c.int) {
	s := (^Stall_Script)(ctx)
	step := stall_next_step(s.polls, &s.poll)
	s.clock += step.took
	return step.revents, step.err
}

@(private = "file")
stall_script_write :: proc(ctx: rawptr, fd: c.int, data: string) -> (int, c.int) {
	s := (^Stall_Script)(ctx)
	step := stall_next_step(s.moves, &s.move)
	s.clock += step.took
	n := min(step.n, len(data))
	if n > 0 {
		strings.write_string(&s.sent, data[:n])
	}
	return n if step.err == 0 else -1, step.err
}

@(private = "file")
stall_script_read :: proc(ctx: rawptr, fd: c.int, dst: []u8) -> (int, c.int) {
	s := (^Stall_Script)(ctx)
	step := stall_next_step(s.moves, &s.move)
	s.clock += step.took
	n := copy(dst, s.source[:min(step.n, len(s.source))])
	s.source = s.source[n:]
	return n if step.err == 0 else -1, step.err
}

// Ten units without progress fail a transfer.
@(private = "file")
stall_script_io :: proc(s: ^Stall_Script) -> Stall_Io {
	return Stall_Io{ctx = s, limit = 10, now = stall_script_now, wait = stall_script_wait, read = stall_script_read, write = stall_script_write}
}

@(test)
test_stall_write_is_bounded_by_progress :: proc(t: ^testing.T) {
	{
		// Each move resets the deadline: 6 + 6 + 6 units pass in all, in parts.
		s := Stall_Script{moves = {{n = 2, took = 6}, {err = EINTR, took = 1}, {n = 2, took = 6}, {err = EAGAIN, took = 1}, {n = 2, took = 6}},
			polls = {{revents = POLLOUT}}, sent = strings.builder_make(context.temp_allocator)}
		testing.expect(t, stall_write(stall_script_io(&s), 1, "abcdef"))
		testing.expect_value(t, strings.to_string(s.sent), "abcdef")
	}
	for err in ([]c.int{EINTR, EAGAIN}) {
		// A transfer that never moves ends after ten units, whatever it is told.
		s := Stall_Script{moves = {{err = err, took = 1}}, polls = {{revents = POLLOUT, took = 1}},
			sent = strings.builder_make(context.temp_allocator)}
		testing.expect(t, !stall_write(stall_script_io(&s), 1, "abc"))
		testing.expect(t, s.move >= 5 && s.move <= 10)
	}
	for revents in ([]c.short{POLLERR, POLLHUP, POLLNVAL}) {
		s := Stall_Script{moves = {{err = EAGAIN}}, polls = {{revents = revents}}, sent = strings.builder_make(context.temp_allocator)}
		testing.expect(t, !stall_write(stall_script_io(&s), 1, "abc"))
		testing.expect_value(t, s.move, 1)
	}
	// Another error, a zero count and a failed poll end at once.
	for c_case in ([]Stall_Script{
			{moves = {{err = 32}}, polls = {{}}},
			{moves = {{n = 0}}, polls = {{}}},
			{moves = {{err = EAGAIN}}, polls = {{err = 12}}},
		}) {
		s := c_case
		testing.expect(t, !stall_write(stall_script_io(&s), 1, "abc"))
		testing.expect_value(t, s.move, 1)
	}
}

@(test)
test_stall_read_polls_first_and_drains_a_hangup :: proc(t: ^testing.T) {
	dst: [8]u8
	{
		s := Stall_Script{source = "pw\r\n", moves = {{n = 2}, {err = EINTR}, {n = 2}, {n = 0}},
			polls = {{err = EINTR}, {revents = POLLIN}, {revents = 0, took = 1}, {revents = POLLIN}, {revents = POLLHUP}}}
		n, st := stall_read(stall_script_io(&s), 3, dst[:])
		testing.expect_value(t, st, Secret_Status.Ok)
		testing.expect_value(t, string(dst[:n]), "pw\r\n")
	}
	{
		// Silent after a prefix: no read is made without readiness.
		s := Stall_Script{source = "pw", moves = {{n = 2}}, polls = {{revents = POLLIN}, {took = 3}}}
		n, st := stall_read(stall_script_io(&s), 3, dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, s.move, 1)
	}
	{
		// Spurious readiness does not move the deadline.
		s := Stall_Script{moves = {{err = EAGAIN, took = 2}}, polls = {{revents = POLLIN}}}
		_, st := stall_read(stall_script_io(&s), 3, dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
		testing.expect_value(t, s.move, 5)
	}
	for revents in ([]c.short{POLLERR, POLLNVAL}) {
		s := Stall_Script{moves = {{n = 1}}, polls = {{revents = revents}}}
		_, st := stall_read(stall_script_io(&s), 3, dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
		testing.expect_value(t, s.move, 0)
	}
	{
		s := Stall_Script{source = "123456789", moves = {{n = 9}}, polls = {{revents = POLLIN}}}
		n, st := stall_read(stall_script_io(&s), 3, dst[:])
		testing.expect_value(t, st, Secret_Status.Too_Large)
		testing.expect_value(t, n, 8)
	}
}

// Puts fd into the wanted mode and reads the flags back, keeping every other
// bit. False means no byte may move through fd.
@(private = "file")
pipe_mode :: proc(flags: Flag_Io, fd: c.int, nonblocking: bool) -> bool {
	held, got := stall_get_flags(flags, fd)
	if !got {
		return false
	}
	if nonblocking && held & O_NONBLOCK == 0 && !stall_set_flags(flags, fd, held | O_NONBLOCK) {
		return false
	}
	now, read_back := stall_get_flags(flags, fd)
	return read_back && (now & O_NONBLOCK != 0) == nonblocking
}

// Far more than a pipe holds: a writer that never reports a full pipe fails.
@(private = "file")
PIPE_FILL_CAP :: 1 << 22

// Makes fd non-blocking, then writes until it would block, first in pages and
// then in bytes. Nothing is written unless the mode is confirmed, and only
// EAGAIN means full.
@(private = "file")
pipe_fill :: proc(flags: Flag_Io, io: Stall_Io, fd: c.int) -> bool {
	if !pipe_mode(flags, fd, true) {
		return false
	}
	block: [4096]u8
	total := 0
	for size in ([2]int{len(block), 1}) {
		interrupted := 0
		for {
			n, err := io.write(io.ctx, fd, string(block[:size]))
			if n > 0 {
				total += n
				interrupted = 0
				if total > PIPE_FILL_CAP {
					return false
				}
				continue
			}
			if n < 0 && err == EINTR && interrupted < FLAG_TRIES {
				interrupted += 1
				continue
			}
			if n < 0 && err == EAGAIN {
				break
			}
			return false
		}
	}
	return true
}

// A set that reports success and changes nothing.
@(private = "file")
transfer_set_ignored :: proc(ctx: rawptr, fd: c.int, flags: c.int) -> c.int {
	return 0
}

// The guards of the real-pipe test, on scripts so that a broken one cannot hang.
@(test)
test_stall_pipe_setup_guards :: proc(t: ^testing.T) {
	full := []Stall_Step{{n = 4096}, {err = EINTR}, {err = EAGAIN}, {n = 1}, {err = EAGAIN}}
	{
		s := transfer_script(full)
		s.stall.sent = strings.builder_make(context.temp_allocator)
		testing.expect(t, pipe_fill(transfer_flags(&s), stall_script_io(&s.stall), 3))
		testing.expect_value(t, s.stall.move, 5)
		testing.expect_value(t, s.flags, NONBLOCKING_FLAGS)
	}
	{
		// A failed get.
		s := transfer_script(full)
		s.get_errs = {9}
		testing.expect(t, !pipe_fill(transfer_flags(&s), stall_script_io(&s.stall), 3))
		testing.expect(t, !pipe_mode(transfer_flags(&s), 3, false))
		testing.expect_value(t, s.sets, 0)
		testing.expect_value(t, s.stall.move, 0)
	}
	{
		// A failed set.
		s := transfer_script(full)
		s.set_errs = {9}
		testing.expect(t, !pipe_fill(transfer_flags(&s), stall_script_io(&s.stall), 3))
		testing.expect_value(t, s.stall.move, 0)
	}
	{
		// A successful set that reads back as blocking.
		s := transfer_script(full)
		flags := Flag_Io{ctx = &s, get = transfer_get, set = transfer_set_ignored}
		testing.expect(t, !pipe_fill(flags, stall_script_io(&s.stall), 3))
		testing.expect_value(t, s.stall.move, 0)
		testing.expect(t, pipe_mode(flags, 3, false))
	}
	// Another error, a zero count and endless interruptions are not a full pipe.
	for moves in ([][]Stall_Step{{{n = 4096}, {err = 32}}, {{n = 0}}, {{err = EINTR}}}) {
		s := transfer_script(moves)
		s.stall.sent = strings.builder_make(context.temp_allocator)
		testing.expect(t, !pipe_fill(transfer_flags(&s), stall_script_io(&s.stall), 3))
		testing.expect(t, s.stall.move <= FLAG_TRIES + 1)
	}
}

// Real pipes that are held open. A short limit stands in for STALL_LIMIT.
@(test)
test_stall_real_pipes :: proc(t: ^testing.T) {
	flags := Flag_Io{get = write_host_get_flags, set = write_host_set_flags}
	for nonblocking in ([2]bool{false, true}) {
		ends: [2]posix.FD
		if posix.pipe(&ends) != .OK {testing.expect(t, false, "pipe"); return}
		defer _ = posix.close(ends[0])
		defer _ = posix.close(ends[1])
		if !pipe_mode(flags, c.int(ends[0]), nonblocking) {testing.expect(t, false, "reader mode"); return}
		start := time.tick_now()
		io := stall_host(&start)
		io.limit = i64(200 * time.Millisecond)
		dst: [8]u8
		_, st := stall_read(io, c.int(ends[0]), dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
		if posix.write(ends[1], raw_data(string("pw")), 2) != 2 {testing.expect(t, false, "prefix"); return}
		_, st = stall_read(io, c.int(ends[0]), dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
	}
	// A full nonblocking pipe with a live reader that never reads.
	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK {testing.expect(t, false, "pipe"); return}
	defer _ = posix.close(ends[0])
	defer _ = posix.close(ends[1])
	// lifetime: start lives in this frame and every transfer is synchronous.
	start := time.tick_now()
	io := stall_host(&start)
	if !pipe_fill(flags, io, c.int(ends[1])) {testing.expect(t, false, "fill"); return}
	io.limit = i64(200 * time.Millisecond)
	testing.expect(t, !stall_write(io, c.int(ends[1]), "result\n"))
}

// A poll that uses up the time allows no further transfer; at 9 of 10 units it
// does. An interrupted poll is checked too, with and without a prior prefix.
@(test)
test_stall_no_transfer_after_the_deadline :: proc(t: ^testing.T) {
	whole := "abcdef"
	for took in ([]i64{9, 10, 11}) {
		for poll_err in ([]c.int{0, EINTR}) {
			for prefix in ([]int{0, 2}) {
				moves := []Stall_Step{{n = prefix}, {err = EAGAIN}, {n = 8}}
				s := Stall_Script{moves = moves[1 if prefix == 0 else 0:], polls = {{revents = POLLOUT if poll_err == 0 else 0, err = poll_err, took = took}},
					sent = strings.builder_make(context.temp_allocator)}
				ok := stall_write(stall_script_io(&s), 1, "abcdef")
				testing.expect_value(t, ok, took < 10)
				testing.expect_value(t, strings.to_string(s.sent), whole if took < 10 else whole[:prefix])
				testing.expect_value(t, s.move, len(s.moves) if took < 10 else len(s.moves) - 1)
			}
		}
		for revents in ([]c.short{POLLIN, POLLHUP}) {
			for prefix in ([]int{0, 1}) {
				for last in ([]int{1, 0}) {
					dst: [8]u8
					moves := []Stall_Step{{n = prefix}, {n = last}, {n = 0}}
					polls := []Stall_Step{{revents = POLLIN}, {revents = revents, took = took}, {revents = POLLIN}}
					s := Stall_Script{source = "pw", moves = moves[1 if prefix == 0 else 0:], polls = polls[1 if prefix == 0 else 0:]}
					n, st := stall_read(stall_script_io(&s), 3, dst[:])
					if took < 10 {
						testing.expect_value(t, st, Secret_Status.Ok)
						testing.expect_value(t, n, prefix + last)
					} else {
						testing.expect_value(t, st, Secret_Status.Read_Failed)
						testing.expect_value(t, n, 0)
						testing.expect_value(t, s.move, prefix)
					}
				}
			}
		}
	}
	dst: [8]u8
	s := Stall_Script{moves = {{n = 1}}, polls = {{err = EINTR, took = 10}}}
	_, st := stall_read(stall_script_io(&s), 3, dst[:])
	testing.expect_value(t, st, Secret_Status.Read_Failed)
	testing.expect_value(t, s.move, 0)
}

// Fails the transfer with errno 99 unless the flag guard is held around it.
@(private = "file")
guarded_write :: proc(ctx: rawptr, fd: c.int, data: string) -> (int, c.int) {
	if sync.mutex_try_lock(&stall_flags_guard) {
		sync.mutex_unlock(&stall_flags_guard)
		return -1, 99
	}
	return stall_script_write(ctx, fd, data)
}

@(private = "file")
guarded_read :: proc(ctx: rawptr, fd: c.int, dst: []u8) -> (int, c.int) {
	if sync.mutex_try_lock(&stall_flags_guard) {
		sync.mutex_unlock(&stall_flags_guard)
		return -1, 99
	}
	return stall_script_read(ctx, fd, dst)
}

// The guard is free after a transfer, whatever its result.
@(private = "file")
expect_guard_free :: proc(t: ^testing.T, loc := #caller_location) {
	free := sync.mutex_try_lock(&stall_flags_guard)
	testing.expect(t, free, loc = loc)
	if free {
		sync.mutex_unlock(&stall_flags_guard)
	}
}

@(private = "file")
transfer_write :: proc(s: ^Transfer_Script, data: string) -> bool {
	s.stall.sent = strings.builder_make(context.temp_allocator)
	io := stall_script_io(&s.stall)
	io.write = guarded_write
	return stall_write_nonblocking(transfer_flags(s), io, 3, data)
}

@(test)
test_stall_write_is_nonblocking_and_restores_the_flags :: proc(t: ^testing.T) {
	{
		// Partial and interrupted writes, interrupted fcntl calls.
		s := transfer_script({{err = EINTR}, {n = 2}, {err = EAGAIN}, {n = 4}})
		s.stall.polls = {{revents = POLLOUT}}
		s.get_errs = {EINTR, 0}
		s.set_errs = {EINTR, 0, EINTR, 0}
		testing.expect(t, transfer_write(&s, "abcdef"))
		testing.expect_value(t, strings.to_string(s.stall.sent), "abcdef")
		testing.expect_value(t, s.changed, 2)
		testing.expect_value(t, s.history[0], NONBLOCKING_FLAGS)
		testing.expect_value(t, s.history[1], BLOCKING_FLAGS)
		expect_guard_free(t)
	}
	// A broken pipe and a stalled one restore too.
	for moves in ([][]Stall_Step{{{err = 32}}, {{err = EAGAIN, took = 2}}}) {
		s := transfer_script(moves)
		s.stall.polls = {{revents = POLLOUT}}
		testing.expect(t, !transfer_write(&s, "abc"))
		testing.expect_value(t, s.flags, BLOCKING_FLAGS)
		testing.expect_value(t, s.changed, 2)
		expect_guard_free(t)
	}
	{
		// Already non-blocking: nothing is changed.
		s := transfer_script({{n = 3}})
		s.flags = NONBLOCKING_FLAGS
		testing.expect(t, transfer_write(&s, "abc"))
		testing.expect_value(t, s.sets, 0)
		testing.expect_value(t, s.flags, NONBLOCKING_FLAGS)
	}
	{
		// An empty write makes no call at all.
		s := transfer_script({{n = 0}})
		testing.expect(t, transfer_write(&s, ""))
		testing.expect_value(t, s.gets + s.sets + s.stall.move, 0)
	}
	// A denied read or change of the flags writes nothing.
	{
		s := transfer_script({{n = 3}})
		s.get_errs = {9}
		testing.expect(t, !transfer_write(&s, "abc"))
		testing.expect_value(t, s.sets + s.stall.move, 0)
		expect_guard_free(t)
	}
	for c_case in ([]struct {err: c.int, sets: int}{{EINTR, FLAG_TRIES}, {1, 1}}) {
		s := transfer_script({{n = 3}})
		errs := [1]c.int{c_case.err}
		s.set_errs = errs[:]
		testing.expect(t, !transfer_write(&s, "abc"))
		testing.expect_value(t, s.sets, c_case.sets)
		testing.expect_value(t, s.stall.move, 0)
		expect_guard_free(t)
	}
	{
		// A failed restore fails a write whose bytes all moved.
		s := transfer_script({{n = 3}})
		s.set_errs = {0, 9}
		testing.expect(t, !transfer_write(&s, "abc"))
		testing.expect_value(t, strings.to_string(s.stall.sent), "abc")
		expect_guard_free(t)
	}
	{
		// The read transfer holds the same guard.
		s := transfer_script({{n = 2}, {n = 0}})
		io := stall_script_io(&s.stall)
		io.read = guarded_read
		dst: [8]u8
		n, st := stall_read_nonblocking(transfer_flags(&s), io, 3, dst[:])
		testing.expect_value(t, st, Secret_Status.Ok)
		testing.expect_value(t, n, 2)
		expect_guard_free(t)
	}
}

// Fails with errno 99 instead of entering a write that could block for ever.
@(private = "file")
never_blocking_write :: proc(ctx: rawptr, fd: c.int, data: string) -> (int, c.int) {
	held, err := write_host_get_flags(nil, fd)
	if err != 0 || held & O_NONBLOCK == 0 {
		return -1, 99
	}
	return stall_host_write(ctx, fd, data)
}

// More than a pipe holds, so that the writer meets a full one.
@(private = "file")
LATE_BYTES :: 1_048_576

@(private = "file")
LATE_WAIT :: 30 * time.Second

// The source and the destination of the late reader, one byte longer to show an
// overrun.
@(private = "file")
Late_Buffers :: struct {
	src, dst:  []u8,
	allocator: mem.Allocator,
}

// Both buffers or neither. The source holds its modulo-251 pattern.
@(private = "file")
late_buffers :: proc(allocator: mem.Allocator) -> (b: Late_Buffers, ok: bool) {
	b.allocator = allocator
	src, src_err := make([]u8, LATE_BYTES, allocator)
	if src_err != nil || len(src) != LATE_BYTES {
		delete(src, allocator)
		return {}, false
	}
	dst, dst_err := make([]u8, LATE_BYTES + 1, allocator)
	if dst_err != nil || len(dst) != LATE_BYTES + 1 {
		delete(dst, allocator)
		delete(src, allocator)
		return {}, false
	}
	for &byte_value, k in src {
		byte_value = u8(k % 251)
	}
	b.src, b.dst = src, dst
	return b, true
}

@(private = "file")
late_release :: proc(b: Late_Buffers) {
	delete(b.src, b.allocator)
	delete(b.dst, b.allocator)
}

// The writer's side of the late reader and what the reader found.
@(private = "file")
Late_Reader :: struct {
	fd:      posix.FD,
	// lifetime: the test owns dst and this struct and joins the thread before
	// it reads the results or releases either.
	dst:     []u8,
	start:   sync.Sema, // the writer met backpressure, or the test gave up
	waits:   int,       // polls of the writer that found the pipe full
	got:     int,
	woken:   bool,      // start arrived in time
	eof:     bool,      // the read ended with end of file, not an error
}

// The host poll, which starts the reader on the first actual backpressure.
@(private = "file")
Late_Writer :: struct {
	// lifetime: both belong to the test and outlive the transfer.
	tick:   ^time.Tick,
	reader: ^Late_Reader,
}

@(private = "file")
late_now :: proc(ctx: rawptr) -> i64 {
	return stall_now((^Late_Writer)(ctx).tick)
}

@(private = "file")
late_wait :: proc(ctx: rawptr, fd: c.int, events: c.short, timeout_ms: c.int) -> (c.short, c.int) {
	w := (^Late_Writer)(ctx)
	if w.reader.waits == 0 {
		sync.sema_post(&w.reader.start)
	}
	w.reader.waits += 1
	return stall_wait(nil, fd, events, timeout_ms)
}

@(private = "file")
Late_Job :: struct {
	// lifetime: the test's, joined before it ends.
	reader: ^Late_Reader,
}

@(private = "file")
drain_late :: proc(job: Late_Job) {
	r := job.reader
	r.woken = sync.sema_wait_with_timeout(&r.start, LATE_WAIT)
	for r.got < len(r.dst) {
		left := r.dst[r.got:]
		n := posix.read(r.fd, raw_data(left), uint(len(left)))
		if n == 0 {
			r.eof = true
			break
		}
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			break
		}
		r.got += int(n)
	}
}

// A refused allocation leaves no block behind.
@(test)
test_stall_late_reader_buffers_are_all_or_nothing :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	for fail_at in 1 ..= 2 {
		refusing := Refused_Late{inner = mem.tracking_allocator(&track), fail_at = fail_at}
		_, ok := late_buffers(mem.Allocator{refused_late_proc, &refusing})
		testing.expectf(t, !ok, "refusal %d was accepted", fail_at)
		testing.expect_value(t, refusing.requests, fail_at)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	b, ok := late_buffers(mem.tracking_allocator(&track))
	if !testing.expect(t, ok, "buffers") {return}
	testing.expect_value(t, len(b.src), LATE_BYTES)
	testing.expect_value(t, len(b.dst), LATE_BYTES + 1)
	late_release(b)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Fails the fail_at-th allocation, counted from one.
@(private = "file")
Refused_Late :: struct {
	inner:             mem.Allocator,
	fail_at, requests: int,
}

@(private = "file")
refused_late_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Refused_Late)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		f.requests += 1
		if f.requests == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
is_blocking :: proc(fd: posix.FD) -> bool {
	held, err := write_host_get_flags(nil, c.int(fd))
	return err == 0 && held & O_NONBLOCK == 0
}

// Real blocking pipes: an idle reader that is held open, a duplicate of the
// writer, a resumed reader that gets the exact bytes, and a broken pipe.
@(test)
test_stall_real_blocking_writer :: proc(t: ^testing.T) {
	flags := Flag_Io{get = write_host_get_flags, set = write_host_set_flags}
	// lifetime: start lives in this frame and every transfer is synchronous.
	start := time.tick_now()
	io := stall_host(&start)
	io.write = never_blocking_write
	{
		ends: [2]posix.FD
		if posix.pipe(&ends) != .OK {testing.expect(t, false, "pipe"); return}
		defer _ = posix.close(ends[0])
		defer _ = posix.close(ends[1])
		alias := posix.dup(ends[1])
		if alias < 0 {testing.expect(t, false, "dup"); return}
		defer _ = posix.close(alias)
		if !pipe_fill(flags, io, c.int(ends[1])) {testing.expect(t, false, "fill"); return}
		held, _ := write_host_get_flags(nil, c.int(ends[1]))
		testing.expect_value(t, write_host_set_flags(nil, c.int(ends[1]), held &~ O_NONBLOCK), 0)
		testing.expect(t, is_blocking(ends[1]) && is_blocking(alias))
		stall := io
		stall.limit = i64(200 * time.Millisecond)
		for fd in ([2]posix.FD{ends[1], alias}) {
			testing.expect(t, !stall_write_nonblocking(flags, stall, c.int(fd), "result\n"))
			testing.expect(t, is_blocking(ends[1]) && is_blocking(alias))
		}
	}
	{
		// The buffers come first: nothing is opened or started without them.
		buffers, got_buffers := late_buffers(context.allocator)
		if !testing.expect(t, got_buffers, "buffers") {return}
		defer late_release(buffers)
		ends: [2]posix.FD
		if posix.pipe(&ends) != .OK {testing.expect(t, false, "pipe"); return}
		defer _ = posix.close(ends[0])
		reader := Late_Reader{fd = ends[0], dst = buffers.dst}
		// lifetime: reader and its dst outlive the thread, which is destroyed (joined) below.
		drain := thread.create_and_start_with_poly_data(Late_Job{&reader}, drain_late)
		if drain == nil {_ = posix.close(ends[1]); testing.expect(t, false, "thread"); return}
		// lifetime: tick, reader and writer live in this frame; the transfer is synchronous.
		tick := time.tick_now()
		writer := Late_Writer{tick = &tick, reader = &reader}
		late := Stall_Io{ctx = &writer, limit = STALL_LIMIT, now = late_now, wait = late_wait, write = never_blocking_write}
		wrote := stall_write_nonblocking(flags, late, c.int(ends[1]), string(buffers.src))
		restored := is_blocking(ends[1])
		sync.sema_post(&reader.start) // wakes the reader if the writer never waited
		closed := posix.close(ends[1]) // end of file for the reader
		thread.destroy(drain)
		testing.expect(t, wrote, "write")
		testing.expect(t, restored, "flags")
		testing.expect_value(t, closed, posix.result.OK)
		testing.expect(t, reader.waits > 0, "no backpressure")
		testing.expect(t, reader.woken && reader.eof, "the reader did not reach end of file")
		testing.expect_value(t, reader.got, LATE_BYTES)
		testing.expect(t, string(reader.dst[:reader.got]) == string(buffers.src), "bytes differ")
	}
	{
		ends: [2]posix.FD
		if posix.pipe(&ends) != .OK {testing.expect(t, false, "pipe"); return}
		defer _ = posix.close(ends[1])
		_ = posix.close(ends[0])
		ignore := Sigaction{handler = SIG_IGN}
		old: Sigaction
		if c_sigaction(SIGPIPE, &ignore, &old) != 0 {testing.expect(t, false, "sigaction"); return}
		defer _ = c_sigaction(SIGPIPE, &old, nil)
		testing.expect(t, !stall_write_nonblocking(flags, io, c.int(ends[1]), "result\n"))
		testing.expect(t, is_blocking(ends[1]))
	}
}

// Two writes on one open file description under two numbers. A is held inside its
// write until B has found the guard taken.
@(private = "file")
Overlap_Kind :: enum {
	Snapshot,
	Set,
	Data,
	Blocking_Data,
	Contended,
	Restore,
}

@(private = "file")
Overlap_Event :: struct {
	who:   int,
	kind:  Overlap_Kind,
	value: c.int, // the flags read, set or seen at a write
}

@(private = "file")
OVERLAP_WAIT :: 30 * time.Second

// Darwin errno of the failure scripted for A.
@(private = "file")
OVERLAP_EPIPE :: c.int(32)

@(private = "file")
Overlap_Run :: struct {
	fds:          [2]c.int, // the writer and its duplicate
	saved:        c.int,
	mu:           sync.Mutex, // the trace, independent of stall_flags_guard
	events:       [16]Overlap_Event,
	count:        int,        // may pass len(events); the extra events are dropped
	a_inside:     sync.Sema,
	a_go:         sync.Sema,
	// Written by A before a_inside, read after A is joined.
	views_ok:     bool,
	released:     bool,
	injected:     bool,
}

// One transfer: its number and descriptor. ok is read after the call ends.
@(private = "file")
Overlap_Call :: struct {
	// lifetime: the test's, joined before it ends.
	run:  ^Overlap_Run,
	who:  int,
	fd:   c.int,
	ok:   bool,
}

@(private = "file")
overlap_record :: proc(call: ^Overlap_Call, fd: c.int, kind: Overlap_Kind, value: c.int) {
	r := call.run
	sync.mutex_guard(&r.mu)
	if r.count < len(r.events) {
		// A descriptor other than the call's own shows as transfer 9.
		r.events[r.count] = {who = call.who if fd == call.fd else 9, kind = kind, value = value}
	}
	r.count += 1
}

@(private = "file")
overlap_get :: proc(ctx: rawptr, fd: c.int) -> (c.int, c.int) {
	held, err := write_host_get_flags(nil, fd)
	if err == 0 {
		overlap_record((^Overlap_Call)(ctx), fd, .Snapshot, held)
	}
	return held, err
}

@(private = "file")
overlap_set :: proc(ctx: rawptr, fd: c.int, value: c.int) -> c.int {
	call := (^Overlap_Call)(ctx)
	err := write_host_set_flags(nil, fd, value)
	if err == 0 {
		overlap_record(call, fd, .Set if value != call.run.saved else .Restore, value)
	}
	return err
}

// Scripted: no write syscall, so nothing here can block. A is held, then fails;
// B takes every byte.
@(private = "file")
overlap_write :: proc(ctx: rawptr, fd: c.int, data: string) -> (int, c.int) {
	call := (^Overlap_Call)(ctx)
	r := call.run
	held, err := write_host_get_flags(nil, fd)
	if err != 0 || held & O_NONBLOCK == 0 {
		overlap_record(call, fd, .Blocking_Data, held)
		return -1, 99
	}
	overlap_record(call, fd, .Data, held)
	if call.who != 0 {
		return len(data), 0
	}
	// Both numbers, read outside the recording wrappers.
	first, first_err := write_host_get_flags(nil, r.fds[0])
	second, second_err := write_host_get_flags(nil, r.fds[1])
	r.views_ok = first_err == 0 && second_err == 0 && first == r.saved | O_NONBLOCK && second == first
	sync.sema_post(&r.a_inside)
	r.released = sync.sema_wait_with_timeout(&r.a_go, OVERLAP_WAIT)
	r.injected = true
	return -1, OVERLAP_EPIPE
}

@(private = "file")
overlap_blocked :: proc(ctx: rawptr) {
	call := (^Overlap_Call)(ctx)
	overlap_record(call, call.fd, .Contended, 0)
	sync.sema_post(&call.run.a_go)
}

// Neither scripted answer asks for a poll or lets the clock run out.
@(private = "file")
overlap_now :: proc(ctx: rawptr) -> i64 {
	return 0
}

@(private = "file")
overlap_wait :: proc(ctx: rawptr, fd: c.int, events: c.short, timeout_ms: c.int) -> (c.short, c.int) {
	return 0, 99
}

@(private = "file")
Overlap_Job :: struct {
	// lifetime: the test's, joined before it ends.
	call: ^Overlap_Call,
}

@(private = "file")
overlap_transfer :: proc(job: Overlap_Job) {
	call := job.call
	flags := Flag_Io{ctx = call, get = overlap_get, set = overlap_set}
	io := Stall_Io{ctx = call, limit = 1, now = overlap_now, wait = overlap_wait, write = overlap_write, blocked = overlap_blocked}
	call.ok = stall_write_nonblocking(flags, io, call.fd, "result\n")
}

@(test)
test_stall_overlapping_writes_on_a_duplicate_keep_the_flags :: proc(t: ^testing.T) {
	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK {testing.expect(t, false, "pipe"); return}
	defer testing.expect(t, posix.close(ends[0]) == .OK, "close reader")
	defer testing.expect(t, posix.close(ends[1]) == .OK, "close writer")
	alias := posix.dup(ends[1])
	if alias < 0 {testing.expect(t, false, "dup"); return}
	defer testing.expect(t, posix.close(alias) == .OK, "close duplicate")
	saved, saved_err := write_host_get_flags(nil, c.int(ends[1]))
	saved_alias, alias_err := write_host_get_flags(nil, c.int(alias))
	if !testing.expect(t, saved_err == 0 && alias_err == 0 && saved == saved_alias && saved & O_NONBLOCK == 0, "setup flags") {return}

	run := Overlap_Run{fds = {c.int(ends[1]), c.int(alias)}, saved = saved}
	a := Overlap_Call{run = &run, who = 0, fd = c.int(ends[1])}
	b := Overlap_Call{run = &run, who = 1, fd = c.int(alias)}
	// lifetime: run and a live in this frame; the thread is destroyed (joined) below.
	worker := thread.create_and_start_with_poly_data(Overlap_Job{&a}, overlap_transfer)
	if !testing.expect(t, worker != nil, "thread") {return}
	inside := sync.sema_wait_with_timeout(&run.a_inside, OVERLAP_WAIT)
	if inside {
		overlap_transfer({&b})
	}
	sync.sema_post(&run.a_go) // releases A if B never found the guard taken
	thread.destroy(worker)

	testing.expect(t, inside && run.released, "A was not held and released")
	testing.expect(t, run.views_ok, "the two numbers disagree while A writes")
	testing.expect(t, run.injected, "A's failure was not injected")
	testing.expect(t, !a.ok, "A succeeded")
	testing.expect(t, b.ok, "B failed")
	changed := saved | O_NONBLOCK
	want := [?]Overlap_Event{
		{0, .Snapshot, saved},
		{0, .Set, changed},
		{0, .Data, changed},
		{1, .Contended, 0},
		{0, .Restore, saved},
		{1, .Snapshot, saved},
		{1, .Set, changed},
		{1, .Data, changed},
		{1, .Restore, saved},
	}
	if testing.expect_value(t, run.count, len(want)) {
		for event, k in want {
			testing.expectf(t, run.events[k] == event, "event %d: %v, want %v", k, run.events[k], event)
		}
	}
	after, after_err := write_host_get_flags(nil, c.int(ends[1]))
	after_alias, after_alias_err := write_host_get_flags(nil, c.int(alias))
	testing.expect(t, after_err == 0 && after_alias_err == 0)
	testing.expect_value(t, after, saved)
	testing.expect_value(t, after_alias, saved)
}

// Scripted descriptor flags beside a scripted transfer. An answer of 0 is
// success; the last answer of a list repeats.
@(private = "file")
Transfer_Script :: struct {
	stall:              Stall_Script,
	flags:              c.int,
	get_errs, set_errs: []c.int,
	gets, sets:         int,
	history:            [8]c.int, // the flags of each successful set
	changed:            int,
}

@(private = "file")
transfer_get :: proc(ctx: rawptr, fd: c.int) -> (c.int, c.int) {
	s := (^Transfer_Script)(ctx)
	err := s.get_errs[min(s.gets, len(s.get_errs) - 1)]
	s.gets += 1
	return -1 if err != 0 else s.flags, err
}

@(private = "file")
transfer_set :: proc(ctx: rawptr, fd: c.int, flags: c.int) -> c.int {
	s := (^Transfer_Script)(ctx)
	err := s.set_errs[min(s.sets, len(s.set_errs) - 1)]
	s.sets += 1
	if err == 0 {
		s.flags = flags
		if s.changed < len(s.history) {
			s.history[s.changed] = flags
		}
		s.changed += 1
	}
	return err
}

@(private = "file")
transfer_flags :: proc(s: ^Transfer_Script) -> Flag_Io {
	return Flag_Io{ctx = s, get = transfer_get, set = transfer_set}
}

// Read and write access, without and with O_NONBLOCK (0x4), plus O_APPEND
// (0x8) so that a restore of anything but the exact bits shows.
@(private = "file")
BLOCKING_FLAGS :: c.int(0x2 | 0x8)

@(private = "file")
NONBLOCKING_FLAGS :: c.int(0x2 | 0x4 | 0x8)

@(private = "file")
transfer_script :: proc(moves: []Stall_Step) -> Transfer_Script {
	@(static, rodata) ready := [1]Stall_Step{{revents = POLLIN}}
	@(static, rodata) fine := [1]c.int{0}
	return {stall = {source = "pw", moves = moves, polls = ready[:]}, flags = BLOCKING_FLAGS, get_errs = fine[:], set_errs = fine[:]}
}

@(private = "file")
transfer_run :: proc(s: ^Transfer_Script, dst: []u8) -> (int, Secret_Status) {
	return stall_read_nonblocking(transfer_flags(s), stall_script_io(&s.stall), 3, dst)
}

@(test)
test_stall_read_is_nonblocking_and_restores_the_flags :: proc(t: ^testing.T) {
	whole := []Stall_Step{{n = 2}, {n = 0}}
	dst: [8]u8
	{
		// A ready terminal that another reader drains: EAGAIN until the deadline.
		s := transfer_script({{err = EAGAIN, took = 2}})
		n, st := transfer_run(&s, dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, s.stall.move, 5)
		testing.expect_value(t, s.changed, 2)
		testing.expect_value(t, s.history[0], NONBLOCKING_FLAGS)
		testing.expect_value(t, s.history[1], BLOCKING_FLAGS)
	}
	{
		// Interrupted calls are retried.
		s := transfer_script(whole)
		s.get_errs = {EINTR, 0}
		s.set_errs = {EINTR, 0, EINTR, 0}
		n, st := transfer_run(&s, dst[:])
		testing.expect_value(t, st, Secret_Status.Ok)
		testing.expect_value(t, string(dst[:n]), "pw")
		testing.expect_value(t, s.gets, 2)
		testing.expect_value(t, s.sets, 4)
		testing.expect_value(t, s.flags, BLOCKING_FLAGS)
	}
	// A setup that fails, once or for ever, reads nothing.
	{
		s := transfer_script(whole)
		s.get_errs = {EINTR}
		_, st := transfer_run(&s, dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
		testing.expect_value(t, s.gets, FLAG_TRIES)
		testing.expect_value(t, s.sets, 0)
		testing.expect_value(t, s.stall.move, 0)
	}
	for c_case in ([]struct {err: c.int, sets: int}{{EINTR, FLAG_TRIES}, {9, 1}}) {
		s := transfer_script(whole)
		errs := [1]c.int{c_case.err}
		s.set_errs = errs[:]
		_, st := transfer_run(&s, dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
		testing.expect_value(t, s.sets, c_case.sets)
		testing.expect_value(t, s.stall.move, 0)
	}
	{
		// A restore that fails after end of file publishes no byte.
		s := transfer_script(whole)
		s.set_errs = {0, 9}
		dst = {}
		n, st := transfer_run(&s, dst[:])
		testing.expect_value(t, st, Secret_Status.Read_Failed)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, s.stall.move, 2)
		testing.expect_value(t, dst, [8]u8{})
	}
	{
		s := transfer_script(whole)
		s.flags = NONBLOCKING_FLAGS
		n, st := transfer_run(&s, dst[:])
		testing.expect_value(t, st, Secret_Status.Ok)
		testing.expect_value(t, n, 2)
		testing.expect_value(t, s.sets, 0)
		testing.expect_value(t, s.flags, NONBLOCKING_FLAGS)
	}
	{
		// The oversize result restores too.
		s := transfer_script({{n = 9}})
		s.stall.source = "123456789"
		_, st := transfer_run(&s, dst[:])
		testing.expect_value(t, st, Secret_Status.Too_Large)
		testing.expect_value(t, s.flags, BLOCKING_FLAGS)
	}
}

// A timeout and a failed restore end the command before any output is staged.
@(test)
test_write_password_transfer_failures_exit_7 :: proc(t: ^testing.T) {
	scripts := [2]Transfer_Script{
		transfer_script({{err = EAGAIN, took = 2}}),
		transfer_script({{n = 2}, {n = 0}}),
	}
	scripts[1].stall.source = "zq"
	scripts[1].set_errs = {0, 9}
	for &script in scripts {
		s := Fake{pdf = paged_pdf(1), transfer = &script}
		defer fake_destroy(&s)
		testing.expect_value(t, run_fake(&s, {"encrypt", "a", "--user-password-file", "p", "--output", "o"}), 7)
		testing.expect_value(t, string(s.err[:]), "noko: error: reading the password file failed\n")
		testing.expect_value(t, len(s.out), 0)
		testing.expect_value(t, len(s.log), 0)
		expect_names(t, &s, nil)
	}
}
