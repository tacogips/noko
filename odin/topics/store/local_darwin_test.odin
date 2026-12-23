#+build darwin
#+test
package topicstore

// The default store path: General seeding, refusals that publish nothing,
// publication cuts, allocation failures and a held lock. Every directory is a
// private one made below TMPDIR.

import tp ".."
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Private_Dir :: struct {
	path: cstring,
	fd:   i32,
}

@(private = "file")
private_dir :: proc(t: ^testing.T) -> (d: Private_Dir) {
	base := posix.getenv("TMPDIR")
	if base == nil {testing.fail_now(t, "TMPDIR is not set")}
	buf: [1024]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/topic-default.XXXXXX", string(base)))
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private store directory")}
	d.path = strings.clone_to_cstring(string(buf[:n]), context.temp_allocator)
	d.fd = i32(posix.open(d.path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if d.fd < 0 {testing.fail_now(t, "cannot open the private store directory")}
	return
}

@(private = "file")
drop_dir :: proc(d: Private_Dir) {
	_ = posix.unlinkat(posix.FD(d.fd), IMAGE_NAME, {})
	_ = posix.unlinkat(posix.FD(d.fd), STAGE_NAME, {})
	posix.close(posix.FD(d.fd))
	posix.rmdir(d.path)
}

@(private = "file")
exists :: proc(d: Private_Dir, name: cstring) -> bool {
	_, found, ok := named_meta(d.fd, name)
	return !ok || found
}

// The committed bytes, empty when there is no image.
@(private = "file")
committed :: proc(t: ^testing.T, d: Private_Dir) -> string {
	m, found, ok := named_meta(d.fd, IMAGE_NAME)
	testing.expect(t, ok)
	if !found {return ""}
	fd := i32(posix.openat(posix.FD(d.fd), IMAGE_NAME, {.NOFOLLOW, .CLOEXEC}))
	testing.expect(t, fd >= 0)
	if fd < 0 {return ""}
	defer posix.close(posix.FD(fd))
	buf := make([]u8, int(m.size), context.temp_allocator)
	testing.expect(t, read_all(fd, buf))
	return string(buf)
}

@(private = "file")
rows :: proc(t: ^testing.T, d: Private_Dir) -> int {
	data := committed(t, d)
	if data == "" {return 0}
	s, why := decode(transmute([]u8)data, context.allocator)
	testing.expect_value(t, why, tp.Reason.None)
	if why != .None {return -1}
	defer tp.state_free(s)
	return int(s.n_topics)
}

@(private = "file")
repository_op :: proc(t: ^testing.T, sync: tp.Sync_Request) -> tp.Create {
	root, ok := tp.root_make("/synthetic/repo")
	testing.expect(t, ok)
	return tp.Create{title = "work", repository = {kind = .Git_Repo, root = root, sync = sync}}
}

@(test)
default_store_refusals_publish_neither_the_edit_nor_general :: proc(t: ^testing.T) {
	d := private_dir(t)
	defer drop_dir(d)
	general := topic(tp.GENERAL_ID)
	work := topic("topic:work")
	testing.expect_value(t, apply_default(d.fd, BOT, work, tp.Set_Policy{}).reason, tp.Reason.Missing)
	testing.expect_value(t, apply_default(d.fd, BOT, general, tp.Set_Policy{}).reason, tp.Reason.Missing)
	testing.expect_value(t, apply_default(d.fd, BOT, general, tp.Create{title = "other"}).reason, tp.Reason.Duplicate)
	testing.expect_value(t, apply_default(d.fd, BOT, work, repository_op(t, .Remote_Ref)).reason, tp.Reason.Remote_Ref_Unsupported)
	testing.expect(t, !exists(d, IMAGE_NAME) && !exists(d, STAGE_NAME), "a refusal published")
}

@(test)
default_store_first_publication_is_whole_or_absent_at_every_cut :: proc(t: ^testing.T) {
	work := topic("topic:work")
	for cut in 1 ..= CUT_POINTS {
		d := private_dir(t)
		defer drop_dir(d)
		op := repository_op(t, .Omitted)
		r := apply_default(d.fd, BOT, work, op, context.allocator, Options{cut = cut})
		if cut <= 4 {
			testing.expect_value(t, r.reason, tp.Reason.IO)
			testing.expect(t, !exists(d, IMAGE_NAME) && !exists(d, STAGE_NAME), "a prepublish cut left a file")
			testing.expect_value(t, apply_default(d.fd, BOT, work, op).reason, tp.Reason.None)
		} else {
			testing.expect_value(t, r.reason, tp.Reason.Indeterminate)
			testing.expect_value(t, apply_default(d.fd, BOT, work, op).reason, tp.Reason.Duplicate)
		}
		testing.expect_value(t, rows(t, d), 2)

		seeded := private_dir(t)
		defer drop_dir(seeded)
		why := seed_default(seeded.fd, BOT, context.allocator, Options{cut = cut})
		testing.expect_value(t, why, cut <= 4 ? tp.Reason.IO : tp.Reason.Indeterminate)
		testing.expect_value(t, rows(t, seeded), cut <= 4 ? 0 : 1)
		testing.expect_value(t, seed_default(seeded.fd, BOT), tp.Reason.None)
		testing.expect_value(t, rows(t, seeded), 1)
	}
}

@(test)
default_store_replacement_keeps_old_bytes_or_commits_once_at_every_cut :: proc(t: ^testing.T) {
	work := topic("topic:work")
	next := tp.Set_Policy{sync = .Presynced}
	for cut in 1 ..= CUT_POINTS {
		d := private_dir(t)
		defer drop_dir(d)
		testing.expect_value(t, apply_default(d.fd, BOT, work, repository_op(t, .Omitted)).reason, tp.Reason.None)
		before := committed(t, d)
		r := apply_default(d.fd, BOT, work, next, context.allocator, Options{cut = cut})
		if cut <= 4 {
			testing.expect_value(t, r.reason, tp.Reason.IO)
			testing.expect(t, committed(t, d) == before, "a prepublish cut changed the image")
			testing.expect_value(t, apply_default(d.fd, BOT, work, next).reason, tp.Reason.None)
		} else {
			testing.expect_value(t, r.reason, tp.Reason.Indeterminate)
			testing.expect_value(t, apply_default(d.fd, BOT, work, next).reason, tp.Reason.No_Op)
		}
		v, why := get(d.fd, BOT, work)
		testing.expect_value(t, why, tp.Reason.None)
		testing.expect_value(t, v.revision, tp.Revision(2))
		testing.expect_value(t, v.repository.mode, tp.Sync_Mode.Pre_Synced_Checkout)
	}
}

// Refuses exactly one numbered allocation and forwards everything else.
@(private = "file")
Refusing :: struct {
	inner:         mem.Allocator,
	seen, fail_at: int,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Refusing)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		f.seen += 1
		if f.seen == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
default_store_allocation_failures_change_nothing :: proc(t: ^testing.T) {
	d := private_dir(t)
	defer drop_dir(d)
	f := Refusing{inner = context.allocator}
	refusing := mem.Allocator{refusing_proc, &f}
	work := topic("topic:work")
	// The first pass creates on a pristine store, the second replaces.
	for op in ([]tp.Op{repository_op(t, .Omitted), tp.Set_Policy{sync = .Presynced}}) {
		before := committed(t, d)
		refused := 0
		done := false
		for site in 1 ..= 8 {
			f.seen, f.fail_at = 0, site
			r := apply_default(d.fd, BOT, work, op, refusing)
			if r.reason == .None {
				done = true
				break
			}
			refused += 1
			testing.expect_value(t, r.reason, tp.Reason.Out_Of_Memory)
			testing.expect(t, committed(t, d) == before && !exists(d, STAGE_NAME), "a failed allocation published")
		}
		testing.expect(t, done && refused > 0)
	}
}

@(test)
default_store_is_busy_under_another_writer :: proc(t: ^testing.T) {
	d := private_dir(t)
	defer drop_dir(d)
	held, why := begin(d.fd, true)
	testing.expect_value(t, why, tp.Reason.None)
	if why != .None {return}
	testing.expect_value(t, apply_default(d.fd, BOT, topic("topic:work"), tp.Create{title = "work"}).reason, tp.Reason.Busy)
	testing.expect_value(t, seed_default(d.fd, BOT), tp.Reason.Busy)
	finish(&held)
	testing.expect(t, !exists(d, IMAGE_NAME))
}
