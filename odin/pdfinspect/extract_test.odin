#+test
#+build darwin
package pdfinspect

// Real filesystem tests. Every directory is created beneath TMPDIR, which
// the verification task points at its private run directory. Faults are
// injected by wrapping the production `Fs` table, the same boundary that
// `extract` uses.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

foreign import tlibc "system:c"

@(default_calling_convention = "c")
foreign tlibc {
	@(link_name = "getenv")
	t_getenv :: proc(name: cstring) -> cstring ---
	@(link_name = "mkdtemp")
	t_mkdtemp :: proc(template: [^]u8) -> [^]u8 ---
	@(link_name = "realpath")
	t_realpath :: proc(path: cstring, resolved: [^]u8) -> [^]u8 ---
}

// A fresh 0700 directory owned by this user, as a resolved absolute path.
@(private = "file")
make_root :: proc() -> string {
	base := "/tmp"
	if e := t_getenv("TMPDIR"); e != nil {
		base = string(e)
	}
	tmpl := fmt.tprintf("%s/pdfinspect-test.XXXXXX", base)
	buf := make([]u8, len(tmpl) + 1, context.temp_allocator)
	copy(buf, tmpl)
	if t_mkdtemp(raw_data(buf)) == nil {
		return ""
	}
	resolved := make([]u8, 1100, context.temp_allocator)
	if t_realpath(cstring(raw_data(buf)), raw_data(resolved)) == nil {
		return ""
	}
	return strings.clone_from_cstring(cstring(raw_data(resolved)), context.temp_allocator)
}

@(private = "file")
Count_Visit :: struct {
	total:  int,
	staged: int,
}

@(private = "file")
count_entry :: proc(user: rawptr, name: string) -> bool {
	c := (^Count_Visit)(user)
	if name == "." || name == ".." {
		return true
	}
	c.total += 1
	if strings.has_prefix(name, STAGE_PREFIX) {
		c.staged += 1
	}
	return true
}

@(private = "file")
entries_of :: proc(root: string, sub: string = "") -> (v: Count_Visit, ok: bool) {
	fs := real_fs()
	fd, err := fs.open_root(nil, root)
	if err != .None {
		return {}, false
	}
	defer fs.close(nil, fd)
	dir := fd
	if len(sub) > 0 {
		sfd, serr := fs.open_read(nil, fd, sub)
		if serr != .None {
			return {}, false
		}
		defer fs.close(nil, sfd)
		dir = sfd
		if e := fs.entries(nil, dir, count_entry, &v); e != .None {
			return {}, false
		}
		return v, true
	}
	if e := fs.entries(nil, dir, count_entry, &v); e != .None {
		return {}, false
	}
	return v, true
}

@(private = "file")
exists_in :: proc(root, name: string) -> bool {
	fs := real_fs()
	fd, err := fs.open_root(nil, root)
	if err != .None {
		return false
	}
	defer fs.close(nil, fd)
	found, _ := fs.exists(nil, fd, name)
	return found
}

// Reads one published file back: its bytes and permission bits.
@(private = "file")
read_back :: proc(root, dir, leaf: string) -> (data: string, mode: u32, ok: bool) {
	fs := real_fs()
	rfd, err := fs.open_root(nil, root)
	if err != .None {
		return
	}
	defer fs.close(nil, rfd)
	dfd, derr := fs.open_read(nil, rfd, dir)
	if derr != .None {
		return
	}
	defer fs.close(nil, dfd)
	ffd, ferr := fs.open_read(nil, dfd, leaf)
	if ferr != .None {
		return
	}
	defer fs.close(nil, ffd)
	info, serr := fs.stat(nil, ffd)
	if serr != .None || info.kind != .Regular || info.nlink != 1 {
		return
	}
	buf := make([]u8, 4096, context.temp_allocator)
	n, rerr := fs.read(nil, ffd, buf)
	if rerr != .None {
		return
	}
	return string(buf[:n]), info.mode, true
}

@(private = "file")
fixture :: proc(images, attachments: bool) -> Fx {
	o := basic_default()
	o.with_image = images
	o.with_att = attachments
	return build_basic(o)
}

@(private = "file")
run_extract :: proc(fs: Fs, root: string, kind: Extract_Kind, fx: Fx, b: ^Budget, a: mem.Allocator) -> Extract_Outcome {
	ins, f := inspect(fx.buf[:], b, a)
	if f.status != .Ok {
		return Extract_Outcome{err = .Damaged, failure = f}
	}
	defer release(&ins)
	return extract(fs, root, kind, fx.buf[:], ins, b, a)
}

// --- success and refusals ---------------------------------------------------------------------

@(test)
test_extract_attachment_is_published_atomically :: proc(t: ^testing.T) {
	root := make_root()
	testing.expect(t, len(root) > 0)
	fx := fixture(false, true)
	defer delete(fx.buf)
	b: Budget
	out := run_extract(real_fs(), root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.None)
	testing.expect(t, out.state.committed)
	testing.expect_value(t, out.files, 1)
	data, mode, ok := read_back(root, "attachments", "attachment-0000.bin")
	testing.expect(t, ok)
	testing.expect_value(t, data, "hello")
	testing.expect_value(t, mode, u32(0o600))
	v, _ := entries_of(root)
	testing.expect_value(t, v.total, 1) // only the new directory
	testing.expect_value(t, v.staged, 0)
	testing.expect_value(t, b.published, u64(5))
}

@(test)
test_extract_images_is_published :: proc(t: ^testing.T) {
	root := make_root()
	fx := fixture(true, false)
	defer delete(fx.buf)
	b: Budget
	out := run_extract(real_fs(), root, .Images, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.None)
	data, _, ok := read_back(root, "images", "image-0000.bin")
	testing.expect(t, ok)
	testing.expect_value(t, data, "\x01\x02\x03\x04")
}

@(test)
test_extract_empty_inventory_creates_nothing :: proc(t: ^testing.T) {
	root := make_root()
	fx := fixture(false, false)
	defer delete(fx.buf)
	b: Budget
	out := run_extract(real_fs(), root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.None)
	testing.expect_value(t, out.files, 0)
	v, _ := entries_of(root)
	testing.expect_value(t, v.total, 0)
}

@(test)
test_extract_refuses_existing_destination :: proc(t: ^testing.T) {
	root := make_root()
	fs := real_fs()
	rfd, _ := fs.open_root(nil, root)
	made, _, _ := fs.mkdir(nil, rfd, "attachments")
	fs.close(nil, made)
	fs.close(nil, rfd)
	fx := fixture(false, true)
	defer delete(fx.buf)
	b: Budget
	out := run_extract(fs, root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.Collision)
	v, _ := entries_of(root)
	testing.expect_value(t, v.total, 1)
	inner, _ := entries_of(root, "attachments")
	testing.expect_value(t, inner.total, 0) // the occupant is untouched
	testing.expect_value(t, b.published, u64(0))
}

@(test)
test_extract_refuses_unsafe_grants :: proc(t: ^testing.T) {
	fx := fixture(false, true)
	defer delete(fx.buf)
	fs := real_fs()
	b: Budget
	out := run_extract(fs, "relative/dir", .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.Denied)
	root := make_root()
	out = run_extract(fs, fmt.tprintf("%s/missing", root), .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.Denied)
	out = run_extract(fs, fmt.tprintf("%s/../x", root), .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.Denied)
	rfd, _ := fs.open_root(nil, root)
	testing.expect_value(t, fs_fchmod(i32(rfd), 0o755), i32(0))
	fs.close(nil, rfd)
	out = run_extract(fs, root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.Denied)
	v, _ := entries_of(root)
	testing.expect_value(t, v.total, 0)
}

@(test)
test_extract_budget_equality_and_one_over :: proc(t: ^testing.T) {
	fx := fixture(false, true)
	defer delete(fx.buf)
	root := make_root()
	b := Budget{published = MAX_PUBLISHED - 4}
	out := run_extract(real_fs(), root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.Limit)
	testing.expect_value(t, out.failure.limit, Limit.Published)
	v, _ := entries_of(root)
	testing.expect_value(t, v.total, 0)
	b = Budget{published = MAX_PUBLISHED - 5}
	out = run_extract(real_fs(), root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.None)
	testing.expect_value(t, b.published, u64(MAX_PUBLISHED))
}

// --- fault injection through the production effect table ---------------------------------------

@(private = "file")
Swap :: enum {
	None,
	Same_Bytes, // the staged file is replaced by another with the same content
	Fifo, // the staged file is replaced by a FIFO
	Stage, // the stage directory name is given to another directory
}

@(private = "file")
Stat_Fault :: enum {
	None,
	Stage,
	Created,
	Reopened,
}

@(private = "file")
Faults :: struct {
	short_write:       bool,
	fail_write:        bool,
	corrupt:           bool,
	truncate:          bool,
	extra:             bool,
	fail_reopen:       bool,
	fail_close:        bool,
	fail_verify_close: bool,
	fail_unlink:       bool,
	fail_rmdir:        bool,
	race:              bool,
	fail_listing:      bool, // the whole set is listed, then the stream does not close
	listing:           []string, // the stage lists as these names
	fail_stage_close:  bool, // the stage directory does not close
	fail_root_close:   bool, // the granted directory does not close
	cancel_at:         int, // 1 based poll that reports cancellation, 0 never
	swap:              Swap,
	fail_stat:         Stat_Fault,
}

@(private = "file")
Tfs :: struct {
	inner:                   Fs,
	f:                       Faults,
	root:                    string, // for the FIFO swap; borrowed
	polls:                   int,
	reads:                   int,
	extra_done:              bool,
	opened, closed:          int,
	mkdirs, rmdirs:          int,
	root_closes:             int,
	renames, visits:         int,
	stage_closes:            int,
	root_fd, stage_fd:       i32,
	created_fd, reopened_fd: i32,
	stage_buf:               [32]u8,
	stage_len:               int,
}

@(private = "file")
tfs_of :: proc(ctx: rawptr) -> ^Tfs {
	return (^Tfs)(ctx)
}

@(private = "file")
t_open_root :: proc(ctx: rawptr, path: string) -> (i32, Fs_Err) {
	t := tfs_of(ctx)
	fd, err := t.inner.open_root(t.inner.ctx, path)
	if err == .None {
		t.opened += 1
		t.root_fd = fd
	}
	return fd, err
}

@(private = "file")
t_mkdir :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, Fs_Err, bool) {
	t := tfs_of(ctx)
	t.mkdirs += 1
	fd, err, residue := t.inner.mkdir(t.inner.ctx, dir, name)
	if err == .None {
		t.opened += 1
		t.stage_fd = fd
		t.stage_len = copy(t.stage_buf[:], name)
	}
	return fd, err, residue
}

@(private = "file")
t_create :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, Fs_Err, bool) {
	t := tfs_of(ctx)
	fd, err, residue := t.inner.create(t.inner.ctx, dir, name)
	if err == .None {
		t.opened += 1
		t.created_fd = fd
	}
	return fd, err, residue
}

@(private = "file")
t_stat :: proc(ctx: rawptr, fd: i32) -> (Stat_Info, Fs_Err) {
	t := tfs_of(ctx)
	switch t.f.fail_stat {
	case .None:
	case .Stage:
		if fd == t.stage_fd {
			return {}, .Io
		}
	case .Created:
		if fd == t.created_fd {
			return {}, .Io
		}
	case .Reopened:
		if fd == t.reopened_fd {
			return {}, .Io
		}
	}
	return t.inner.stat(t.inner.ctx, fd)
}

// Puts another file with the same bytes under `name`. The new one exists
// before the old one goes, so it cannot get its identity.
@(private = "file")
swap_same_bytes :: proc(t: ^Tfs, dir: i32, name: string) {
	fd, err, _ := t.inner.create(t.inner.ctx, dir, "swap.tmp")
	if err != .None {
		return
	}
	hello := "hello"
	_, _ = t.inner.write(t.inner.ctx, fd, transmute([]u8)hello)
	_ = t.inner.close(t.inner.ctx, fd)
	_ = t.inner.unlink(t.inner.ctx, dir, name)
	_ = t.inner.rename_excl(t.inner.ctx, dir, "swap.tmp", name)
}

@(private = "file")
fifo_opens: int

// Refuses to open unless the flags cannot block or follow, so a lost flag
// fails the test instead of hanging it on the FIFO.
@(private = "file")
checked_open :: proc(dir: c.int, name: string, flags: c.int) -> (i32, Fs_Err) {
	if flags & O_NONBLOCK == 0 || flags & O_NOFOLLOW == 0 {
		return -1, .Unsupported
	}
	fd, err := open_at(dir, name, flags)
	if err == .None {
		fifo_opens += 1
	}
	return fd, err
}

@(private = "file")
t_write :: proc(ctx: rawptr, fd: i32, data: []u8) -> (int, Fs_Err) {
	t := tfs_of(ctx)
	if t.f.fail_write {
		return 0, .Io
	}
	if t.f.short_write && len(data) > 1 {
		return t.inner.write(t.inner.ctx, fd, data[:1])
	}
	return t.inner.write(t.inner.ctx, fd, data)
}

@(private = "file")
t_read :: proc(ctx: rawptr, fd: i32, buf: []u8) -> (int, Fs_Err) {
	t := tfs_of(ctx)
	n, err := t.inner.read(t.inner.ctx, fd, buf)
	t.reads += 1
	if t.f.corrupt && n > 0 && t.reads == 1 {
		buf[0] ~= 1 // same length, one wrong byte
	}
	if t.f.truncate && t.reads == 1 {
		return 0, .None
	}
	if t.f.extra && n == 0 && !t.extra_done {
		t.extra_done = true
		buf[0] = 'x'
		return 1, .None
	}
	return n, err
}

@(private = "file")
t_open_read :: proc(ctx: rawptr, dir: i32, name: string) -> (fd: i32, err: Fs_Err) {
	t := tfs_of(ctx)
	if t.f.fail_reopen {
		return -1, .Denied // what O_NOFOLLOW reports for a substituted link
	}
	#partial switch t.f.swap {
	case .Same_Bytes:
		swap_same_bytes(t, dir, name)
	case .Fifo:
		path := fmt.ctprintf("%s/%s/%s", t.root, string(t.stage_buf[:t.stage_len]), name)
		_ = t.inner.unlink(t.inner.ctx, dir, name)
		if posix.mkfifo(path, {.IRUSR, .IWUSR}) != .OK {
			return -1, .Io
		}
	}
	if t.f.swap == .Fifo {
		fd, err = real_open_read_with(checked_open, dir, name)
	} else {
		fd, err = t.inner.open_read(t.inner.ctx, dir, name)
	}
	if err == .None {
		t.opened += 1
		t.reopened_fd = fd
	}
	return
}

@(private = "file")
t_close :: proc(ctx: rawptr, fd: i32) -> Fs_Err {
	t := tfs_of(ctx)
	err := t.inner.close(t.inner.ctx, fd)
	t.closed += 1
	verifying := fd == t.reopened_fd
	// Both directories stay open while anything else is, so no other
	// descriptor has their number.
	is_root := fd == t.root_fd
	is_stage := fd == t.stage_fd
	t.root_closes += 1 if is_root else 0
	t.stage_closes += 1 if is_stage else 0
	// A closed number can be given out again.
	if fd == t.created_fd {
		t.created_fd = 0
	}
	if verifying {
		t.reopened_fd = 0
	}
	if t.f.fail_close || t.f.fail_verify_close && verifying || t.f.fail_root_close && is_root || t.f.fail_stage_close && is_stage {
		return .Io
	}
	return err
}

// After the set was listed, moves the stage away and puts a foreign directory
// holding one file under its name.
@(private = "file")
t_entries :: proc(ctx: rawptr, dir: i32, visit: Visit, user: rawptr) -> Fs_Err {
	t := tfs_of(ctx)
	if t.f.listing != nil {
		for name in t.f.listing {
			t.visits += 0 if name == "." || name == ".." else 1
			if !visit(user, name) {
				return .Io // what the real listing reports for a stopped visit
			}
		}
		return .None
	}
	err := t.inner.entries(t.inner.ctx, dir, visit, user)
	if t.f.fail_listing {
		return .Io
	}
	if t.f.swap == .Stage {
		name := string(t.stage_buf[:t.stage_len])
		_ = t.inner.rename_excl(t.inner.ctx, t.root_fd, name, "moved-aside")
		other, merr, _ := t.inner.mkdir(t.inner.ctx, t.root_fd, name)
		if merr == .None {
			fd, cerr, _ := t.inner.create(t.inner.ctx, other, "foreign")
			if cerr == .None {
				_ = t.inner.close(t.inner.ctx, fd)
			}
			_ = t.inner.close(t.inner.ctx, other)
		}
	}
	return err
}

@(private = "file")
t_unlink :: proc(ctx: rawptr, dir: i32, name: string) -> Fs_Err {
	t := tfs_of(ctx)
	if t.f.fail_unlink {
		return .Io
	}
	return t.inner.unlink(t.inner.ctx, dir, name)
}

@(private = "file")
t_rmdir :: proc(ctx: rawptr, dir: i32, name: string) -> Fs_Err {
	t := tfs_of(ctx)
	t.rmdirs += 1
	if t.f.fail_rmdir {
		return .Io
	}
	return t.inner.rmdir(t.inner.ctx, dir, name)
}

@(private = "file")
t_rename :: proc(ctx: rawptr, dir: i32, from, to: string) -> Fs_Err {
	t := tfs_of(ctx)
	t.renames += 1
	if t.f.race {
		fd, err, _ := t.inner.mkdir(t.inner.ctx, dir, to) // a competitor wins first
		if err == .None {
			_ = t.inner.close(t.inner.ctx, fd)
		}
	}
	return t.inner.rename_excl(t.inner.ctx, dir, from, to)
}

@(private = "file")
t_cancelled :: proc(ctx: rawptr) -> bool {
	t := tfs_of(ctx)
	t.polls += 1
	return t.f.cancel_at != 0 && t.polls >= t.f.cancel_at
}

@(private = "file")
wrap :: proc(t: ^Tfs) -> Fs {
	r := t.inner
	r.ctx = t
	r.open_root = t_open_root
	r.mkdir = t_mkdir
	r.create = t_create
	r.stat = t_stat
	r.entries = t_entries
	r.rmdir = t_rmdir
	r.write = t_write
	r.read = t_read
	r.open_read = t_open_read
	r.close = t_close
	r.unlink = t_unlink
	r.rename_excl = t_rename
	r.cancelled = t_cancelled
	return r
}

@(private = "file")
expect_unpublished :: proc(t: ^testing.T, root: string, out: Extract_Outcome, want: Extract_Error, loc := #caller_location) {
	testing.expect_value(t, out.err, want, loc)
	testing.expect_value(t, out.state.committed, false, loc) // nothing committed
	if want != .Collision { // a competitor's own directory is allowed to exist
		testing.expect_value(t, exists_in(root, "attachments"), false, loc) // no published batch
	}
}

@(test)
test_extract_short_writes_still_succeed :: proc(t: ^testing.T) {
	root := make_root()
	fx := fixture(false, true)
	defer delete(fx.buf)
	tf := Tfs{inner = real_fs(), f = Faults{short_write = true}}
	b: Budget
	out := run_extract(wrap(&tf), root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.None)
	data, _, _ := read_back(root, "attachments", "attachment-0000.bin")
	testing.expect_value(t, data, "hello")
}

@(test)
test_extract_faults_publish_nothing_and_clean_up :: proc(t: ^testing.T) {
	cases := [?]Faults {
		{fail_write = true},
		{corrupt = true},
		{truncate = true},
		{extra = true},
		{fail_reopen = true},
		{fail_close = true},
		{cancel_at = 3},
		{race = true},
		{fail_listing = true},
	}
	for f, k in cases {
		root := make_root()
		fx := fixture(false, true)
		tf := Tfs{inner = real_fs(), f = f}
		b: Budget
		out := run_extract(wrap(&tf), root, .Attachments, fx, &b, context.allocator)
		want := Extract_Error.Collision if f.race else Extract_Error.Io
		expect_unpublished(t, root, out, want)
		testing.expect(t, !out.residue, fmt.tprintf("case %d cleans its staging", k))
		testing.expect_value(t, b.published, u64(0))
		testing.expectf(t, tf.opened == tf.closed, "case %d handles", k)
		testing.expect(t, !out.state.may_rename)
		v, _ := entries_of(root)
		if f.race {
			testing.expect_value(t, v.total, 1) // only the competitor's directory
		} else {
			testing.expect_value(t, v.total, 0)
		}
		testing.expect_value(t, v.staged, 0)
		delete(fx.buf)
	}
}

@(test)
test_extract_reports_cleanup_failure :: proc(t: ^testing.T) {
	root := make_root()
	fx := fixture(false, true)
	defer delete(fx.buf)
	tf := Tfs{inner = real_fs(), f = Faults{corrupt = true, fail_unlink = true}}
	b: Budget
	out := run_extract(wrap(&tf), root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.Io)
	testing.expect(t, out.residue, "a failed cleanup is reported")
	testing.expect(t, !exists_in(root, "attachments"))
}

// --- what was created is what gets published or removed -----------------------------------------

@(test)
test_extract_never_commits_or_removes_a_replacement :: proc(t: ^testing.T) {
	for swap in ([]Swap{.Same_Bytes, .Fifo, .Stage}) {
		root := make_root()
		fx := fixture(false, true)
		defer delete(fx.buf)
		tf := Tfs{inner = real_fs(), root = root, f = Faults{swap = swap}}
		b: Budget
		opens := fifo_opens
		out := run_extract(wrap(&tf), root, .Attachments, fx, &b, context.allocator)
		testing.expect_value(t, out.err, Extract_Error.Io)
		testing.expect(t, !out.state.committed)
		testing.expectf(t, out.residue, "%v leaves what it cannot recognise", swap)
		testing.expect_value(t, b.published, u64(0))
		testing.expect_value(t, tf.opened, tf.closed)
		testing.expect(t, !exists_in(root, "attachments"))
		stage := string(tf.stage_buf[:tf.stage_len])
		inner, ok := entries_of(root, stage)
		testing.expect(t, ok)
		testing.expectf(t, inner.total == 1, "%v: the foreign entry is intact", swap)
		v, _ := entries_of(root)
		testing.expect_value(t, v.total, 2 if swap == .Stage else 1)
		if swap == .Same_Bytes {
			data, _, read := read_back(root, stage, "attachment-0000.bin")
			testing.expect(t, read)
			testing.expect_value(t, data, "hello")
		}
		testing.expect_value(t, fifo_opens - opens, 1 if swap == .Fifo else 0)
	}
}

@(test)
test_extract_stat_and_verification_close_failures :: proc(t: ^testing.T) {
	Case :: struct {
		faults:  Faults,
		residue: bool,
		left:    int, // stage directories left
	}
	for c, k in ([]Case{
		{{fail_stat = .Stage}, true, 1},
		{{fail_stat = .Created}, true, 1},
		{{fail_stat = .Reopened}, false, 0},
		{{fail_verify_close = true}, false, 0},
		{{fail_reopen = true}, false, 0},
	}) {
		root := make_root()
		fx := fixture(false, true)
		defer delete(fx.buf)
		tf := Tfs{inner = real_fs(), root = root, f = c.faults}
		b: Budget
		out := run_extract(wrap(&tf), root, .Attachments, fx, &b, context.allocator)
		testing.expect_value(t, out.err, Extract_Error.Io)
		testing.expect(t, !out.state.committed)
		testing.expectf(t, out.residue == c.residue, "case %d residue", k)
		testing.expect_value(t, b.published, u64(0))
		testing.expectf(t, tf.opened == tf.closed, "case %d handles", k)
		testing.expect(t, !exists_in(root, "attachments"))
		v, _ := entries_of(root)
		testing.expect_value(t, v.staged, c.left)
	}
}

@(test)
test_extract_keeps_the_commit_when_a_directory_does_not_close :: proc(t: ^testing.T) {
	Case :: struct {
		stage, root: bool,
		err:         Extract_Error,
	}
	for c, k in ([]Case{
		{false, false, .None},
		{true, false, .Io},
		{false, true, .Io},
		{true, true, .Io},
	}) {
		root := make_root()
		fx := fixture(false, true)
		defer delete(fx.buf)
		tf := Tfs{inner = real_fs(), root = root, f = Faults{fail_stage_close = c.stage, fail_root_close = c.root}}
		b: Budget
		out := run_extract(wrap(&tf), root, .Attachments, fx, &b, context.allocator)
		testing.expectf(t, out.err == c.err, "case %d: %v", k, out.err)
		testing.expect(t, out.state.committed)
		testing.expect(t, !out.residue)
		testing.expect_value(t, out.files, 1)
		testing.expect_value(t, b.published, u64(5))
		testing.expect_value(t, tf.stage_closes, 1)
		testing.expect_value(t, tf.root_closes, 1)
		testing.expect_value(t, tf.rmdirs, 0)
		testing.expect_value(t, tf.opened, tf.closed)
		data, _, read := read_back(root, "attachments", "attachment-0000.bin")
		testing.expect(t, read)
		testing.expect_value(t, data, "hello")
	}
}

// An earlier refusal stands, and an empty inventory has nothing published.
@(test)
test_extract_directory_close_failures_around_the_commit :: proc(t: ^testing.T) {
	root := make_root()
	fx := fixture(false, true)
	defer delete(fx.buf)
	tf := Tfs{inner = real_fs(), root = root, f = Faults{race = true, fail_stage_close = true, fail_root_close = true}}
	b: Budget
	out := run_extract(wrap(&tf), root, .Attachments, fx, &b, context.allocator)
	testing.expect_value(t, out.err, Extract_Error.Collision)
	testing.expect(t, !out.state.committed)
	testing.expect(t, !out.residue)
	testing.expect_value(t, tf.stage_closes, 1)
	testing.expect_value(t, tf.root_closes, 1)
	testing.expect_value(t, tf.opened, tf.closed)

	plain := fixture(false, false)
	defer delete(plain.buf)
	for fails in ([]bool{false, true}) {
		empty := Tfs{inner = real_fs(), f = Faults{fail_root_close = fails}}
		out = run_extract(wrap(&empty), make_root(), .Attachments, plain, &b, context.allocator)
		testing.expect_value(t, out.err, Extract_Error.Io if fails else Extract_Error.None)
		testing.expect(t, !out.state.committed)
		testing.expect_value(t, out.files, 0)
		testing.expect_value(t, empty.root_closes, 1)
		testing.expect_value(t, empty.opened, empty.closed)
	}
	testing.expect_value(t, b.published, u64(0))
}

// --- the inventory of the stage ----------------------------------------------------------------

// Feeds `names` until the visitor stops and returns how many it was given.
@(private = "file")
list_into :: proc(c: ^Entry_Check, names: []string) -> (visits: int) {
	for name in names {
		if name != "." && name != ".." {
			visits += 1
		}
		if !visit_entry(c, name) {
			break
		}
	}
	return
}

@(test)
test_a_complete_set_is_accepted_in_any_order :: proc(t: ^testing.T) {
	for images in ([]bool{false, true}) {
		prefix := "image" if images else "attachment"
		names: [MAX_FILES + 2]string
		names[0], names[1] = ".", ".."
		// 101 is coprime to 256, so every index appears exactly once.
		for k in 0 ..< MAX_FILES {
			names[k + 2] = fmt.tprintf("%s-%04d.bin", prefix, (k * 101 + 7) % MAX_FILES)
		}
		c := Entry_Check{expected = MAX_FILES, images = images}
		testing.expect_value(t, list_into(&c, names[:]), MAX_FILES)
		testing.expect(t, !c.bad)
		testing.expect_value(t, c.count, MAX_FILES)
		// One parse for each member and none for the dot entries: looking a name
		// up among generated candidates would cost 32,896 operations instead.
		testing.expect_value(t, c.parses, MAX_FILES)
	}
	testing.expect_value(t, leaf_index("attachment-0000.bin", false), 0)
	testing.expect_value(t, leaf_index("image-0255.bin", true), 255)
	leaf: [LEAF_BYTES]u8
	testing.expect_value(t, leaf_index(leaf_name(leaf[:], false, 255), false), 255)
}

@(test)
test_the_first_bad_member_stops_the_listing :: proc(t: ^testing.T) {
	A0 :: "attachment-0000.bin"
	A1 :: "attachment-0001.bin"
	A2 :: "attachment-0002.bin"
	long := strings.concatenate({A1, strings.repeat("x", 900, context.temp_allocator)}, context.temp_allocator)
	Case :: struct {
		names:        []string,
		expected:     int,
		visits, seen: int,
		bad:          bool,
	}
	for c, k in ([]Case{
		{{"image-0000.bin", A1, A2}, 3, 1, 0, true},
		{{A0, "attachment-001.bin", A2}, 3, 2, 1, true},
		{{A0, "attachment-00001.bin", A2}, 3, 2, 1, true},
		{{A0, "attachment-00a1.bin", A2}, 3, 2, 1, true},
		{{A0, "attachment-0001.BIN", A2}, 3, 2, 1, true},
		{{A0, "attachment-0003.bin", A2}, 3, 2, 1, true},
		{{"attachment-0256.bin", A0}, MAX_FILES, 1, 0, true},
		{{A0, A0, A1, A2}, 3, 2, 1, true},
		{{A2, A0, A1, long, A0}, 3, 4, 3, true},
		{{A0, A2}, 3, 2, 2, false}, // one is missing: only the count tells
	}) {
		check := Entry_Check{expected = c.expected}
		visits := list_into(&check, c.names)
		testing.expectf(t, visits == c.visits && visits <= c.expected + 1, "case %d: %d visits", k, visits)
		testing.expectf(t, check.parses == visits, "case %d: %d parses for %d visits", k, check.parses, visits)
		testing.expectf(t, check.bad == c.bad && check.count == c.seen, "case %d: %v %d", k, check.bad, check.count)
	}
}

// A refused set fails the Verify step: nothing is renamed and the stage is removed.
@(test)
test_extract_refuses_a_stage_with_a_bad_inventory :: proc(t: ^testing.T) {
	Case :: struct {
		listing: []string,
		visits:  int,
	}
	A0 :: "attachment-0000.bin"
	for c, k in ([]Case{
		{{"image-0000.bin", A0}, 1},
		{{A0, A0, A0}, 2},
		{{A0, "attachment-0001.bin", A0}, 2},
		{{".", ".."}, 0}, // the file is missing
	}) {
		root := make_root()
		fx := fixture(false, true)
		defer delete(fx.buf)
		tf := Tfs{inner = real_fs(), root = root, f = Faults{listing = c.listing}}
		b: Budget
		out := run_extract(wrap(&tf), root, .Attachments, fx, &b, context.allocator)
		testing.expectf(t, out.err == .Io, "case %d: %v", k, out.err)
		testing.expect_value(t, out.state.err, Pub_Err.Byte_Mismatch)
		testing.expect(t, !out.residue)
		testing.expectf(t, tf.visits == c.visits, "case %d: %d visits", k, tf.visits)
		testing.expect_value(t, tf.renames, 0)
		testing.expect_value(t, tf.opened, tf.closed)
		testing.expect_value(t, b.published, u64(0))
		v, _ := entries_of(root)
		testing.expect_value(t, v.total, 0)
	}
}

// --- the directory stream itself ----------------------------------------------------------------

@(private = "file")
Stream_Fake :: struct {
	names:        []string,
	next:         int,
	entry:        Native_Dirent,
	fail_dup:     bool,
	fail_open:    bool,
	bad_length:   bool, // the first entry claims more than its name holds
	read_errno:   c.int,
	fail_close:   bool,
	stream_close: int,
	direct_close: int,
	visited:      int,
	stop_at:      int, // 1 based visit that is refused, 0 never
}

@(private = "file")
stream_calls :: proc(s: ^Stream_Fake) -> Dir_Calls {
	dup :: proc(user: rawptr, fd: c.int) -> c.int {
		return -1 if (^Stream_Fake)(user).fail_dup else 200
	}
	open :: proc(user: rawptr, fd: c.int) -> rawptr {
		return nil if (^Stream_Fake)(user).fail_open else user
	}
	read :: proc(user: rawptr, dir: rawptr) -> (^Native_Dirent, c.int) {
		s := (^Stream_Fake)(user)
		if s.next >= len(s.names) {
			return nil, s.read_errno
		}
		n := copy(s.entry.name[:], s.names[s.next])
		s.entry.namlen = u16(len(s.entry.name) + 1) if s.bad_length else u16(n)
		s.next += 1
		return &s.entry, 0
	}
	closedir :: proc(user: rawptr, dir: rawptr) -> c.int {
		s := (^Stream_Fake)(user)
		s.stream_close += 1
		return -1 if s.fail_close else 0
	}
	close :: proc(user: rawptr, fd: c.int) {
		(^Stream_Fake)(user).direct_close += 1
	}
	return Dir_Calls{user = s, dup = dup, fdopendir = open, read = read, closedir = closedir, close = close}
}

@(private = "file")
stream_visit :: proc(user: rawptr, name: string) -> bool {
	s := (^Stream_Fake)(user)
	s.visited += 1
	return s.visited != s.stop_at
}

@(test)
test_listing_closes_its_stream_once_and_reports_a_failed_close :: proc(t: ^testing.T) {
	Case :: struct {
		fake:                  Stream_Fake,
		err:                   Fs_Err,
		streams, direct, seen: int,
	}
	names := []string{"a", "b"}
	for &c, k in ([]Case {
		{{names = names}, .None, 1, 0, 2},
		{{names = names, fail_close = true}, .Io, 1, 0, 2},
		{{names = names, bad_length = true}, .Io, 1, 0, 0},
		{{names = names, read_errno = 5}, .Io, 1, 0, 2},
		{{names = names, stop_at = 1}, .Io, 1, 0, 1},
		{{names = names, stop_at = 1, fail_close = true}, .Io, 1, 0, 1},
		{{names = names, fail_open = true}, .Io, 0, 1, 0},
		{{names = names, fail_dup = true}, .Io, 0, 0, 0},
	}) {
		got := entries_with(stream_calls(&c.fake), 3, stream_visit, &c.fake)
		testing.expectf(t, got == c.err, "case %d: %v", k, got)
		testing.expectf(t, c.fake.stream_close == c.streams && c.fake.direct_close == c.direct, "case %d closes", k)
		testing.expectf(t, c.fake.visited == c.seen, "case %d visits", k)
	}
}

// --- allocation failure -----------------------------------------------------------------------

@(private = "file")
Extract_Case :: struct {
	bytes:  []u8,
	ins:    ^Inspection,
	budget: Budget,
}

@(private = "file")
extract_once :: proc(user: rawptr, a: mem.Allocator) -> Run_Outcome {
	c := (^Extract_Case)(user)
	root := make_root()
	b := c.budget
	out := extract(real_fs(), root, .Attachments, c.bytes, c.ins^, &b, a)
	v, listed := entries_of(root)
	#partial switch out.err {
	case .None:
		return .Ok if exists_in(root, "attachments") else .Other
	case .No_Memory:
		clean := listed && v.total == 0 && !out.residue && !out.state.committed && b.published == 0
		return .No_Memory if clean else .Other
	}
	return .Other
}

@(private = "file")
compressed_attachment :: proc() -> Fx {
	o := basic_default()
	o.with_att = true
	o.att_flate = true
	return build_basic(o)
}

@(test)
test_extract_allocation_failures_publish_nothing :: proc(t: ^testing.T) {
	fx := compressed_attachment()
	defer delete(fx.buf)
	b0: Budget
	ins, f := inspect(fx.buf[:], &b0, context.allocator)
	testing.expect_value(t, f.status, Status.Ok)
	defer release(&ins)
	c := Extract_Case{bytes = fx.buf[:], ins = &ins, budget = b0}
	r := sweep(extract_once, &c)
	expect_swept(t, r)
	// The table, the growing decode buffer, its exact copy and the comparison.
	testing.expect(t, r.clean >= 4)
}

@(test)
test_extract_admits_its_tables_before_staging :: proc(t: ^testing.T) {
	fx := compressed_attachment()
	defer delete(fx.buf)
	b0: Budget
	ins, f := inspect(fx.buf[:], &b0, context.allocator)
	testing.expect_value(t, f.status, Status.Ok)
	defer release(&ins)
	// Request 1 is the table, request 2 the first decode.
	for fail_at in 1 ..= 2 {
		root := make_root()
		tf := Tfs{inner = real_fs(), root = root, f = Faults{fail_rmdir = true}}
		ta: Test_Alloc
		test_alloc_init(&ta, fail_at)
		defer test_alloc_destroy(&ta)
		b := b0
		out := extract(wrap(&tf), root, .Attachments, fx.buf[:], ins, &b, test_allocator(&ta))
		testing.expect(t, ta.fired)
		testing.expect_value(t, out.err, Extract_Error.No_Memory)
		testing.expect_value(t, out.residue, fail_at == 2)
		testing.expect_value(t, tf.mkdirs, 0 if fail_at == 1 else 1)
		testing.expect_value(t, tf.rmdirs, 0 if fail_at == 1 else 1)
		testing.expect_value(t, tf.opened, tf.closed)
		testing.expect_value(t, b.published, u64(0))
		testing.expect_value(t, len(ta.live), 0)
		v, _ := entries_of(root)
		testing.expect_value(t, v.staged, 0 if fail_at == 1 else 1)
	}
}
