#+test
#+build darwin
package store

// Replacement of the image between the read of its bytes and the confirmation of
// the read point. This file has content only in a verification build with
// -define:WORKBOARD_READ_BARRIER=true.

// Imports cannot live in a when block, so they are required here.
@(require) import wb ".."
@(require) import "core:fmt"
@(require) import "core:sys/posix"
@(require) import "core:testing"

when READ_BARRIER {

@(private = "file")
Swap :: enum {None, Publish, Same_Bytes, Open_Mode, Hard_Link}

// lifetime: the test owns it, and its writer, until the armed handle is closed.
@(private = "file")
Swapper :: struct {
	how:    Swap,
	root:   cstring,
	writer: ^Store,
	fired:  int,
	done:   bool, // the replacement itself succeeded
}

@(private = "file")
swap :: proc(ctx: rawptr) {
	s := (^Swapper)(ctx)
	s.fired += 1
	image := fmt.ctprintf("%s/%s", s.root, IMAGE_NAME)
	switch s.how {
	case .None: s.done = true
	case .Publish:
		s.done = apply(s.writer, 1, wb.Create{swap_topic(), .Task, "two", 0}).reason == .None
	case .Same_Bytes:
		// A new file with the committed bytes, published as a writer does.
		state, why := snapshot(s.writer)
		if why != .None {return}
		defer wb.state_release(&state)
		bytes, ierr := encode_image(&state, context.allocator)
		if ierr != .None {return}
		defer delete(bytes)
		s.done = publish(s.writer, bytes, state.version) == .None
	case .Open_Mode:
		s.done = posix.chmod(image, transmute(posix.mode_t)u16(0o644)) == .OK
	case .Hard_Link:
		s.done = posix.link(image, fmt.ctprintf("%s/board.link", s.root)) == .OK
	}
}

@(private = "file")
swap_topic :: proc() -> wb.Topic_ID {
	id, _ := wb.topic_make("topic:swap")
	return id
}

@(private = "file")
swap_open :: proc(t: ^testing.T, root: cstring) -> ^Store {
	fd := i32(posix.open(root, {.DIRECTORY, .CLOEXEC}))
	defer posix_close(fd)
	st, why := open(fd)
	if why != .None {testing.fail_now(t, "cannot open the private board")}
	return st
}

@(test)
a_newer_image_is_a_replacement_and_nothing_else_is :: proc(t: ^testing.T) {
	SUFFIX :: "/replaced-board.XXXXXX"
	for how in Swap {
		// Registered first, so it runs after the cleanup below has used the memory.
		defer free_all(context.temp_allocator)
		base := posix.getenv("TMPDIR")
		if base == nil {testing.fail_now(t, "TMPDIR is not set")}
		// lifetime: the iteration owns buf, which root and swapper.root borrow,
		// through the barrier callback and the cleanup.
		buf: [512]u8
		if len(string(base)) + len(SUFFIX) >= len(buf) {testing.fail_now(t, "TMPDIR is too long")}
		n := copy(buf[:], string(base))
		copy(buf[n:], SUFFIX)
		if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private board directory")}
		root := cstring(&buf[0])
		defer {
			posix.unlink(fmt.ctprintf("%s/board.link", root))
			posix.unlink(fmt.ctprintf("%s/%s", root, IMAGE_NAME))
			testing.expect(t, posix.rmdir(root) == .OK, "the private board directory was not removed")
		}
		writer := swap_open(t, root)
		defer close(writer)
		reader := swap_open(t, root)
		defer close(reader)
		testing.expect_value(t, apply(writer, 0, wb.Create{swap_topic(), .Task, "one", 0}).reason, wb.Reason.None)

		swapper := Swapper{how = how, root = root, writer = writer}
		set_read_barrier(reader, swap, &swapper)
		state, replaced, why := snapshot_or_replaced(reader)
		wb.state_release(&state)
		testing.expect(t, swapper.fired == 1 && swapper.done)
		newer := how == .Publish || how == .Same_Bytes
		testing.expect_value(t, why, how == .None ? wb.Reason.None : wb.Reason.Unsafe_Path)
		testing.expect_value(t, replaced, newer)

		// The barrier is spent. A newer image reads whole; an unsafe one stays
		// refused and is never called a replacement.
		next, again, later := snapshot_or_replaced(reader)
		wb.state_release(&next)
		unsafe := how == .Open_Mode || how == .Hard_Link
		testing.expect_value(t, later, unsafe ? wb.Reason.Unsafe_Path : wb.Reason.None)
		testing.expect(t, !again)

		// The ordinary read keeps refusing even identical bytes in a new file.
		if how == .Same_Bytes {
			swapper.done = false
			set_read_barrier(reader, swap, &swapper)
			refused, refusal := snapshot(reader)
			wb.state_release(&refused)
			testing.expect(t, swapper.done)
			testing.expect_value(t, refusal, wb.Reason.Unsafe_Path)
		}
	}
}

}
