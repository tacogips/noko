package webcollect


Point :: enum u8 { Before_Stage, After_Partial_Write, Before_File_Sync, Before_Rename, After_Rename, After_Sync }
Probe :: proc(data: rawptr, point: Point, committing: bool) -> bool
Permit :: proc(data: rawptr) -> bool

Observer :: struct {
	data: rawptr,
	probe: Probe,
	permit: Permit,
}

// Synchronous observers borrow caller data only for the duration of a command.
// The owner is heap-allocated by the caller and closed before it is freed.
Owner :: struct {
	home, key: string,
	source: Source,
	binding: Binding,
	dir, writer, transaction: i32,
	opened, transaction_held, writer_held, changed, loaded, marked: bool,
	expected_dev, expected_ino: u64,
	present: bool,
	buffer: [SNAPSHOT_LIMIT + 1]u8,
	replay, next: State,
	page: Page,
}
