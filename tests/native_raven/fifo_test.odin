@(test)
test_noko_cross_volume_fifo :: proc(t: ^testing.T) {
	box := sandbox(t)
	defer remove_sandbox(box)
	for path in ([]string{box.local, box.paired}) {
		folder(t, path)
		put(t, path_join(path, "old"), path_name(path))
		fifo_error := posix.mkfifo(cstr(path_join(path, "fifo")), {.IRUSR, .IWUSR})
		testing.expect_value(t, fifo_error, .OK)
		testing.expect_value(t, make_link("old", path_join(path, "ref")).kind, "")
	}
	state := Faults{box = box, cross = true}
	fs := with_faults(&state)
	fs.rename_exclusive = cross_device_rename
	ok, err := run_prepare(fs, box)
	testing.expect(t, !ok, "prepare must refuse local output")
	mentions(t, err, {"conflicts", "raven builds migrate"})
	for path in ([]string{box.local, box.paired}) {
		testing.expect_value(t, kind_of_entry(path), Entry_Kind.Directory)
		testing.expect_value(t, kind_of_entry(path_join(path, "fifo")), Entry_Kind.Fifo)
	}
	for _ in 0 ..< 2 {
		moved, failure := run_prepare(fs, box, true)
		testing.expectf(t, moved, "%s", failure.message)
	}
	testing.expect_value(t, state.calls, 2)
	for path in ([]string{box.local, box.paired}) {
		testing.expect_value(t, kind_of_entry(path), Entry_Kind.Symlink)
		testing.expect_value(t, kind_of_entry(path_join(path, "fifo")), Entry_Kind.Fifo)
		testing.expect_value(t, kind_of_entry(path_join(path, "ref")), Entry_Kind.Symlink)
		target, errno := read_link(path_join(path, "ref"))
		testing.expect_value(t, errno, 0)
		testing.expect_value(t, target, "old")
		testing.expect_value(t, content(path_join(path, "ref")), path_name(path))
	}
}
