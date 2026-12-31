#+test
#+build darwin
package main

@(require) import "base:runtime"
@(require) import "core:sys/posix"

when NOKO_INBOXPROOF {
	@(private)
	Relay_Proof_Cut :: struct {
		reader: rawptr,
		saved_dir, replacement, target_dir: posix.FD,
		db_path: cstring,
		db: rawptr,
		installed, fired, displaced: bool,
	}

	@(private = "file", thread_local)
	relay_proof_active_cut: ^Relay_Proof_Cut

	foreign import relay_cut_sql "../../../vendor/hako/.raven/libhako_sqlite.a"
	foreign relay_cut_sql {
		@(private = "file", link_name = "sqlite3_auto_extension")
		relay_cut_register :: proc "c" (entry: proc "c" (rawptr, ^cstring, rawptr) -> i32) -> i32 ---
		@(private = "file", link_name = "sqlite3_cancel_auto_extension")
		relay_cut_unregister :: proc "c" (entry: proc "c" (rawptr, ^cstring, rawptr) -> i32) -> i32 ---
		@(private = "file", link_name = "sqlite3_trace_v2")
		relay_cut_trace :: proc "c" (db: rawptr, mask: u32, callback: proc "c" (u32, rawptr, rawptr, rawptr) -> i32, user: rawptr) -> i32 ---
		@(private = "file", link_name = "sqlite3_db_filename")
		relay_cut_db_path :: proc "c" (db: rawptr, schema: cstring) -> cstring ---
		@(private = "file", link_name = "sqlite3_sql")
		relay_cut_statement :: proc "c" (stmt: rawptr) -> cstring ---
		@(private = "file", link_name = "sqlite3_get_autocommit")
		relay_cut_autocommit :: proc "c" (db: rawptr) -> i32 ---
	}

	@(private = "file")
	relay_cut_setup_db :: proc "c" (db: rawptr, _: ^cstring, _: rawptr) -> i32 {
		context = runtime.default_context()
		cut := relay_proof_active_cut
		if cut == nil || string(relay_cut_db_path(db, "main")) != string(cut.db_path) do return 0
		cut.db = db
		return relay_cut_trace(db, 2, relay_cut_profile, nil) // SQLITE_TRACE_PROFILE
	}

	@(private = "file")
	relay_cut_profile :: proc "c" (_: u32, _, statement, _: rawptr) -> i32 {
		context = runtime.default_context()
		cut := relay_proof_active_cut
		if cut == nil || cut.fired || string(relay_cut_statement(statement)) != "COMMIT" ||
		   relay_cut_autocommit(cut.db) == 0 {
			return 0
		}
		// The COMMIT has executed. Withdraw the fixture directory descriptor
		// before the production owner's current check and directory sync.
		cut.fired = true
		cut.displaced = posix.dup2(cut.replacement, cut.target_dir) == cut.target_dir
		return 0
	}

	@(private)
	relay_proof_cut_begin :: proc(p: ^Relay_Proof, borrowed: rawptr, kind: string) -> bool {
		cut := (^Relay_Proof_Cut)(borrowed)
		switch kind {
		case "Commit": return true
		case "Old":
			if inboxproof_sql_open(p.db, &cut.reader, 1, nil) == 0 &&
			   inboxproof_sql_exec(cut.reader, "BEGIN", nil, nil, nil) == 0 &&
			   inboxproof_sql_exec(cut.reader, "SELECT key FROM replay LIMIT 1", nil, nil, nil) == 0 {
				return true
			}
		case "New":
			cut.target_dir, cut.db_path = posix.FD(p.reader.store.dir), p.db
			cut.saved_dir = posix.dup(cut.target_dir)
			cut.replacement = posix.openat(posix.FD(p.server.sources.remote.base_fd), "instance",
				{.NOFOLLOW, .CLOEXEC, .NONBLOCK})
			if cut.saved_dir >= 0 && cut.replacement >= 0 && relay_proof_active_cut == nil &&
			   relay_cut_register(relay_cut_setup_db) == 0 {
				cut.installed = true
				// lifetime: this synchronous fixture owner closes the database
				// and unregisters the extension before releasing the stack cut.
				relay_proof_active_cut = cut
				return true
			}
		}
		_ = relay_proof_cut_end(p, cut)
		return relay_proof_operand_error(p, "failed to arm the requested SQLite publication fault")
	}

	@(private)
	relay_proof_cut_end :: proc(p: ^Relay_Proof, cut: ^Relay_Proof_Cut) -> bool {
		ok := true
		if cut.installed {
			relay_proof_active_cut = nil
			ok = relay_cut_unregister(relay_cut_setup_db) == 1 && cut.fired && cut.displaced
		}
		if cut.displaced {
			ok = (posix.dup2(cut.saved_dir, cut.target_dir) == cut.target_dir) && ok
			ok = (posix.fcntl(cut.target_dir, .SETFD, posix.FD_CLOEXEC) >= 0) && ok
		}
		if cut.saved_dir >= 0 do ok = (posix.close(cut.saved_dir) == .OK) && ok
		if cut.replacement >= 0 do ok = (posix.close(cut.replacement) == .OK) && ok
		if cut.reader != nil {
			ok = inboxproof_sql_exec(cut.reader, "ROLLBACK", nil, nil, nil) == 0 && ok
			ok = inboxproof_sql_close(cut.reader) == 0 && ok
		}
		if !ok do return relay_proof_operand_error(p, "SQLite publication fault was not observed and restored")
		return true
	}
}
