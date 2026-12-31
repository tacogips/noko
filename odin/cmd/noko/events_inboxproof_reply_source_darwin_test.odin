#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import "core:sys/posix"
@(require) import evs "../../eventsserve"
@(require) import rh "../../runhost"

when NOKO_INBOXPROOF {
	@(private)
	inboxproof_reply_arm :: proc(r: ^Inboxproof_Reply_Replay) -> (Inboxproof_Reply_Result, bool) {
		log: Ees_Log
		guard: Ees_Guard
		opened := inboxproof_reply_open_log(r, &log, &guard, true)
		defer inboxproof_reply_expect(r, ees_log_close(&log), "close receipt log")
		if opened != .Ok do return {fmt.tprintf("%v", opened), {}}, true
		digest := evs.digest_text(r.binding)
		pin, cloned := clone_remote_hash(&digest, r.a)
		if !cloned do return {}, false
		doc, parsed := evs.parse(transmute([]u8)r.receipt.envelope, r.a)
		if !parsed do return {}, false
		envelope, complete := evs.envelope_full(&doc)
		if !complete do return {}, false
		content, valid := evs.source_content(&doc, envelope, false, r.a)
		if !valid do return {}, false
		semantic_digest := evs.digest_text(content)
		semantic, copied := clone_remote_hash(&semantic_digest, r.a)
		if !copied do return {}, false
		cp := Ees_Checkpoint{batch = pin, rules = pin, pins = r.reader.remote.pins, credentials = r.cp.credentials,
			generation = 1, attempt = 1, remote_candidate = {1, "17"}}
		routes, route_err := make([]evs.Remote_Route, 1, r.a)
		semantics, semantic_err := make([]string, 1, r.a)
		if route_err != nil || semantic_err != nil do return {}, false
		routes[0], semantics[0] = {"-4321", "17"}, semantic
		cp.routes, cp.semantics = routes, semantics
		cp.events = make([dynamic]string, r.a)
		if _, err := append(&cp.events, r.receipt.envelope); err != nil do return {}, false
		r.cp = cp
		result := ees_remote_preflight(&r.server.run, &log, {source_id = r.receipt.source_id, event_id = r.receipt.event_id}, r.a)
		r.stamped = r.cp
		return {fmt.tprintf("%v", result), {}}, true
	}

	@(private)
	inboxproof_reply_crash :: proc(r: ^Inboxproof_Reply_Replay, bytes: string) -> (Inboxproof_Reply_Result, bool) {
		if !inboxproof_reply_close_stores(r) || !inboxproof_reply_close_source(r) do return {}, false
		r.seen_checked, r.seen_cp = false, {}
		if bytes == "LoseUnsynced" {
			// The pre-append image in this one-receipt fixture is the same
			// empty inode. Preserve its identity for the armed checkpoint.
			log: Ees_Log
			guard: Ees_Guard
			opened := inboxproof_reply_open_log(r, &log, &guard, true)
			truncated := opened == .Ok && !r.log_synced && posix.ftruncate(posix.FD(log.fd), 0) == .OK &&
				ees_log_sync(&log) && rd_sync(r.cfg.root_fd)
			closed := ees_log_close(&log)
			if !truncated || !closed do return {}, false
			r.projected = {}
		}
		return {"Closed", {}}, true
	}

	@(private)
	inboxproof_reply_reopen :: proc(r: ^Inboxproof_Reply_Replay) -> (Inboxproof_Reply_Result, bool) {
		if !inboxproof_reply_open_source(r) || !inboxproof_reply_open_stores(r) do return {}, false
		state, read := inboxproof_reply_observe(r)
		if !read do return {}, false
		if r.blocked == "Admission" do return {"LookupRequired", state.session}, true
		r.blocked = ""
		if state.witness == "Conflict" || state.log == "Torn" do return {"Log_Failed", state.session}, true
		if state.armed && state.session == {} && state.log != "Absent" {
			log: Ees_Log
			guard: Ees_Guard
			opened := inboxproof_reply_open_log(r, &log, &guard, true)
			defer inboxproof_reply_expect(r, ees_log_close(&log), "close receipt log")
			if opened != .Ok do return {fmt.tprintf("%v", opened), {}}, true
			_, result := ees_reply_dispatch(&r.head, {origin = r.b.key.origin, workflow = r.b.key.workflow}, &log, r.receipt, &guard, 1)
			return {fmt.tprintf("%v", result), {}}, true
		}
		if state.outcome != "Absent" do return {state.outcome, state.session}, true
		if state.claim != "Absent" do return {state.claim, state.session}, true
		return {"Idle", {}}, true
	}

	@(private = "file")
	inboxproof_reply_terminal :: proc(r: ^Inboxproof_Reply_Replay, state: Inboxproof_Reply_Actual) -> bool {
		if state.claim != "Released" || !state.terminal_snapshot || state.log != "Durable" || state.witness != "Exact" do return false
		id, found := rh.inbound_find_pending(&r.stores[1], r.probe.pending)
		return found == .Duplicate && id == state.session && state.log_id == id &&
			(state.outcome == "No_Effect" && state.proof == "Absent" ||
			 state.attempt == id && state.proof == "Settled")
	}

	@(private)
	inboxproof_reply_seen :: proc(r: ^Inboxproof_Reply_Replay, evidence, write: string) -> (Inboxproof_Reply_Result, bool) {
		before, read := inboxproof_reply_observe(r)
		if !read do return {}, false
		if !inboxproof_reply_terminal(r, before) do return {"Unrecorded", before.session}, true
		if before.seen == "Conflict" do return {"Unrecorded", before.session}, true

		// Rebuild the index from the durable checkpoint. An unindexed witness
		// is reused through the same production path after a second offer.
		if !inboxproof_reply_close_source(r) || !inboxproof_reply_open_source(r) do return {}, false
		checked := ees_remote_check_page_log(&r.server, r.reader, &r.cp, r.a)
		if checked != .Ok do return {fmt.tprintf("%v", checked), before.session}, true
		receipt := r.receipt
		receipt.outcome, receipt.detail = .Dispatched, rh.inbound_session_id(&before.session)
		if evidence == "Conflict" do receipt.detail = "session-conflict"
		doc, ok := evs.parse(transmute([]u8)receipt.envelope, r.a)
		if !ok do return {}, false
		envelope, valid := evs.envelope_full(&doc)
		if !valid do return {}, false
		seen_fd := posix.FD(r.reader.remote.seen_dir)
		if write == "Old" && posix.fchmod(seen_fd, {.IRUSR, .IXUSR}) != .OK do return {}, false
		staged := r.cp
		result := ees_remote_witness(&r.server.sources, r.reader, &staged, envelope, {{receipt, false}}, r.a)
		if write == "Old" && posix.fchmod(seen_fd, {.IRUSR, .IWUSR, .IXUSR}) != .OK do return {}, false
		if evidence == "Conflict" && result != .Ok do return {"Unrecorded", before.session}, true
		if write == "Old" {
			r.seen_checked, r.seen_cp = false, {}
			if result == .Ok do return {"Ok", before.session}, true
			r.blocked = "Storage"
			return {fmt.tprintf("%v", result), before.session}, true
		}
		if result != .Ok do return {fmt.tprintf("%v", result), before.session}, true
		r.seen_checked, r.seen_cp = true, staged
		if write == "New" {
			r.blocked = "Storage"
			return {"Uncertain", before.session}, true
		}
		return {"Reused" if before.seen == "Exact" else "Published", before.session}, true
	}

	@(private)
	inboxproof_reply_save :: proc(r: ^Inboxproof_Reply_Replay, evidence, write: string) -> (Inboxproof_Reply_Result, bool) {
		before, read := inboxproof_reply_observe(r)
		if !read do return {}, false
		if !inboxproof_reply_terminal(r, before) || before.seen != "Exact" || !r.seen_checked do return {"Unrecorded", before.session}, true
		cp := r.seen_cp
		cp.armed = false
		cp.head += 1
		if evidence == "Marker" do cp.marker = "fixture-marker"
		if evidence == "Remaining" do cp.head -= 1
		if !evs.source_commit_allowed(len(cp.events)-cp.head, cp.marker != "") || evidence == "Conflict" do return {"Unrecorded", before.session}, true
		dir := posix.FD(r.server.sources.dir)
		if write == "Old" && posix.fchmod(dir, {.IRUSR, .IXUSR}) != .OK do return {}, false
		saved := ees_source_advance(&r.server.sources, r.reader, &cp, r.a)
		if write == "Old" && posix.fchmod(dir, {.IRUSR, .IWUSR, .IXUSR}) != .OK do return {}, false
		persisted, valid := inboxproof_reply_disk_checkpoint(r, r.a)
		if !valid do return {}, false
		if persisted.remote_position == cp.remote_candidate {
			r.cp = persisted
			r.handoff = persisted.seen_key == cp.seen_key && persisted.seen_chain == cp.seen_chain
			r.promotions += 1
		}
		if !saved || write == "New" {
			r.blocked = "Storage"
			return {"Uncertain", before.session}, true
		}
		return {"Ok", before.session}, true
	}
}
