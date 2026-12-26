"""Instrument a staged listener at the no-wait SQLite step and poll boundary."""

STORE = "odin/webdevice/local/store_darwin.odin"
SQLITE = "odin/webdevice/local/sqlite_darwin.odin"

POLL_BEGIN = """poll :: proc(s: ^Store, id, secret: string, now: i64, issuer := Issuer{}) -> (result: Polled, err: wd.Error) {
	at, begun := begin(s, now)
	if !begun {return {}, .Store_Unavailable}
	row, found, ok := load(s, id)"""

# The listener processes requests serially. Its private per-poll record is
# closed before the response. Missing records are a harness failure.
EDITS = [
    (STORE, 'import "core:mem"', 'import "core:mem"\nimport "core:fmt"\nimport "core:os"'),
    (STORE, "DATABASE_NAME ::", """@(private, thread_local)
trace_ordinal: int
@(private, thread_local)
trace_active: bool
@(private, thread_local)
trace_rc: i32
@(private, thread_local)
trace_restored: bool

DATABASE_NAME ::"""),
    (STORE, "	if taken && !restored", "	if trace_active {trace_restored = restored}\n	if taken && !restored"),
    (STORE, POLL_BEGIN, POLL_BEGIN.splitlines()[0] + """
	trace_dir := os.get_env("NOKO_TEST_POLL_TRACE", context.temp_allocator)
	trace_control := os.get_env("NOKO_TEST_POLL_CONTROL", context.temp_allocator)
	trace_active = trace_dir != ""
	if trace_active {
		trace_ordinal += 1
		trace_rc, trace_restored = -1, false
	}
	defer if trace_active {
		path := fmt.tprintf("%s/%d", trace_dir, trace_ordinal)
		line := fmt.tprintf("%d %v", trace_rc, trace_restored)
		file, err := strings.clone_to_cstring(path, context.temp_allocator)
		written := false
		if err == nil {
			fd := posix.open(file, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
			if fd >= 0 {
				n := posix.write(fd, raw_data(line), uint(len(line)))
				closed := posix.close(fd)
				written = int(n) == len(line) && closed == .OK
			}
		}
		if !written {
			_ = os.write_entire_file_from_string(fmt.tprintf("%s/trace-error", trace_dir), "poll", {.Read_User, .Write_User})
		}
		trace_active = false
	}
	force_clock := trace_active && (trace_control == "clock" ||
		(trace_control == "idle" && trace_ordinal == 1))
	at, begun := begin(s, -1 if force_clock else now)
	if !begun {return {}, .Store_Unavailable}
	row, found, ok := load(s, id)"""),
    (SQLITE, "		switch sqlite3_step(stmt) {", """		rc := sqlite3_step(stmt)
		if trace_active && string(sql) == "BEGIN IMMEDIATE" {trace_rc = rc}
		switch rc {"""),
]
