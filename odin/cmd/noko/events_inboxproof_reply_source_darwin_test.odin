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
		routes[0], semantics[0] = r.head.origin.route, semantic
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
		dir := r.reader.store.dir
		name := cstring(&r.reader.store.key[0])
		original, _, captured := ees_source_snapshot(dir, name, r.a)
		if !captured do return {}, false
		checked := ees_remote_check_page_log(&r.server, r.reader, &r.cp, r.a)
		if checked != .Ok do return {fmt.tprintf("%v", checked), before.session}, true
		receipt := r.receipt
		receipt.outcome, receipt.detail = .Dispatched, rh.inbound_session_id(&before.session)
		if evidence == "Conflict" do receipt.detail = "session-conflict"
		doc, ok := evs.parse(transmute([]u8)receipt.envelope, r.a)
		if !ok do return {}, false
		envelope, valid := evs.envelope_full(&doc)
		if !valid do return {}, false
		variant := Ees_Publication_Op.Seen_Leaf
		if before.seen == "Exact" do variant = .Seen_Resync
		fault := &r.reader.store.test_publication
		if write == "Old" {
			fault^ = {op = variant, key = ees_remote_event_key(r.reader, r.receipt.event_id),
				cut = .New if variant == .Seen_Resync else .Old}
		}
		staged := r.cp
		result := ees_remote_witness(&r.server.sources, r.reader, &staged, envelope, {{receipt, false}}, r.a)
		if evidence == "Conflict" && result != .Ok {
			after, verified := inboxproof_reply_observe(r)
			return {"Unrecorded", before.session}, verified && after == before &&
				inboxproof_reply_checkpoint_same(r, dir, name, original)
		}
		if write == "Old" {
			r.seen_checked, r.seen_cp = false, {}
			if result != .Uncertain || fault.hits != 1 || !r.reader.disabled do return {}, false
			r.blocked = "Storage"
			after, verified := inboxproof_reply_observe(r)
			return {fmt.tprintf("%v", result), before.session}, verified && after.seen == before.seen &&
				after.armed && after.cursor == before.cursor &&
				inboxproof_reply_checkpoint_same(r, dir, name, original)
		}
		if result != .Ok do return {fmt.tprintf("%v", result), before.session}, true
		r.seen_checked, r.seen_cp = true, staged
		if write == "New" {
			// The leaf is durable, while a staged drained index fails before
			// rename. The old armed checkpoint must remain readable.
			index := staged
			index.armed = false
			index.head += 1
			fault^ = {op = .Seen_Index, cut = .Old}
			copy(fault.key[:], r.reader.store.key[:64])
			if ees_source_save(&r.server.sources, r.reader, index, r.a, .Seen_Index) ||
			   fault.hits != 1 || !r.reader.disabled {
				return {}, false
			}
			r.blocked = "Storage"
			after, verified := inboxproof_reply_observe(r)
			return {"Uncertain", before.session}, verified && after.seen == "Exact" && after.armed &&
				after.cursor == before.cursor && inboxproof_reply_checkpoint_same(r, dir, name, original)
		}
		return {"Reused" if before.seen == "Exact" else "Published", before.session},
			inboxproof_reply_checkpoint_same(r, dir, name, original)
	}

	@(private = "file")
	inboxproof_reply_checkpoint_same :: proc(r: ^Inboxproof_Reply_Replay, dir: i32, name: cstring, before: []u8) -> bool {
		after, _, read := ees_source_snapshot(dir, name, r.a)
		return read && string(after) == string(before)
	}

	@(private)
	inboxproof_reply_save :: proc(r: ^Inboxproof_Reply_Replay, evidence, write: string) -> (Inboxproof_Reply_Result, bool) {
		before, read := inboxproof_reply_observe(r)
		if !read do return {}, false
		if !inboxproof_reply_terminal(r, before) || before.seen != "Exact" || !r.seen_checked do return {"Unrecorded", before.session}, true
		host, reader := &r.server.sources, r.reader
		cp := r.seen_cp
		// Recheck the physical leaf, its predecessor and the exact receipt
		// before passing the witness to the source promotion path.
		disk, valid := inboxproof_reply_disk_checkpoint(r, r.a)
		if !valid do return {}, false
		key := ees_remote_event_key(reader, r.receipt.event_id)
		leaf_name: [65]u8
		copy(leaf_name[:], key[:])
		leaf, _, leaf_read := ees_source_snapshot(reader.remote.seen_dir, cstring(&leaf_name[0]), r.a)
		if !leaf_read || len(leaf) < 66 || leaf[64] != '\n' do return {}, false
		hash := evs.digest_text(evs.digest_bytes(leaf[65:]))
		if evidence == "Conflict" {
			// Compare a genuinely different candidate chain against the
			// independent bytes before allowing any checkpoint publication.
			cp.seen_chain = "0000000000000000000000000000000000000000000000000000000000000000"
			if cp.seen_chain == string(hash[:]) {
				cp.seen_chain = "1111111111111111111111111111111111111111111111111111111111111111"
			}
		}
		cp.armed = false
		cp.head += 1
		if evidence == "Marker" do cp.marker = "fixture-marker"
		if evidence == "Remaining" do cp.head -= 1
		name := cstring(&reader.store.key[0])
		raw, _, before_ok := ees_source_snapshot(reader.store.dir, name, r.a)
		if !before_ok do return {}, false
		proven := disk.armed && disk.remote_position == cp.remote_position &&
			disk.seen_key != cp.seen_key && cp.seen_key == string(key[:]) &&
			string(hash[:]) == string(leaf[:64]) && string(leaf[:64]) == cp.seen_chain &&
			ees_remote_check_page_log(&r.server, reader, &disk, r.a) == .Ok
		allowed := evs.source_commit_allowed(len(cp.events)-cp.head, cp.marker != "")
		saved := false
		if allowed && proven {
			fault := &reader.store.test_publication
			if write != "Commit" {
				fault^ = {op = .Promotion, cut = .Old if write == "Old" else .New}
				copy(fault.key[:], reader.store.key[:64])
			}
			saved = ees_source_advance(host, reader, &cp, r.a)
			if write != "Commit" && (saved || fault.hits != 1 || !reader.disabled) do return {}, false
		}
		persisted, persisted_ok := inboxproof_reply_disk_checkpoint(r, r.a)
		after, _, after_ok := ees_source_snapshot(reader.store.dir, name, r.a)
		if !persisted_ok || !after_ok do return {}, false
		if persisted.remote_position == cp.remote_candidate {
			if !proven || !allowed || string(after) == string(raw) ||
			   persisted.armed || persisted.seen_count != cp.seen_count ||
			   persisted.seen_key != cp.seen_key || persisted.seen_chain != cp.seen_chain {
				return {}, false
			}
			r.cp = persisted
			r.handoff = true
			r.promotions += 1
		} else if string(after) != string(raw) || persisted.remote_position != disk.remote_position {
			return {}, false
		}
		if !allowed || !proven do return {"Unrecorded", before.session}, true
		if !saved {
			r.blocked = "Storage"
			return {"Uncertain", before.session}, true
		}
		return {"Ok", before.session}, true
	}
}
