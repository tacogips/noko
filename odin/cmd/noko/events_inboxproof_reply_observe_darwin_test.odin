#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import "core:mem"
@(require) import "core:mem/virtual"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import evs "../../eventsserve"
@(require) import rh "../../runhost"
@(require) import q "../../../vendor/raven/quint-odin"

when NOKO_INBOXPROOF {
	@(private)
	Inboxproof_Reply_Actual :: struct {
		open, armed, journal_settled, terminal_snapshot, seen_checked, other_receipt: bool,
		repaired, issue_authorized, handoff_proven: bool,
		blocked, witness, claim, log, outcome, proof, issue_phase, seen, cursor, rival: string,
		session, owner, log_id, attempt, admitted: rh.Inbound_ID,
		generation, attempt_generation, projections, callbacks, posts, promotions: i64,
	}

	@(private)
	inboxproof_reply_expect :: proc(r: ^Inboxproof_Reply_Replay, ok: bool, detail: string) {
		testing.expect(r.t, ok, detail)
	}

	@(private = "file")
	inboxproof_reply_new_reader :: proc(r: ^Inboxproof_Reply_Replay, reader: ^Ees_Reader, host: ^Ees_Sources, a: mem.Allocator) -> bool {
		reader.binding, reader.mode = r.reader.binding, .Remote
		reader.store = {lock = -1, binding = r.binding, remote = true, operation = r.reader.store.operation}
		reader.remote.seen_dir = -1
		host.dir, host.config, host.read_only, host.allocator = r.server.sources.dir, &r.cfg, true, a
		return ees_checkpoint_open(host, reader, a)
	}

	@(private)
	inboxproof_reply_disk_checkpoint :: proc(r: ^Inboxproof_Reply_Replay, a: mem.Allocator) -> (Ees_Checkpoint, bool) {
		host: Ees_Sources
		reader: Ees_Reader
		if !inboxproof_reply_new_reader(r, &reader, &host, a) do return {}, false
		return ees_checkpoint(&reader.store, a)
	}

	@(private = "file")
	inboxproof_reply_observe_source :: proc(r: ^Inboxproof_Reply_Replay, image: ^Inboxproof_Reply_Actual, a: mem.Allocator) -> bool {
		host: Ees_Sources
		reader: Ees_Reader
		if !inboxproof_reply_new_reader(r, &reader, &host, a) do return false
		cp := ees_checkpoint(&reader.store, a) or_return
		image.armed = cp.armed
		switch cp.remote_position {
		case {}: image.cursor = "Prior"
		case {1, "17"}: image.cursor = "Candidate"
		case: image.cursor = "Conflicting position"
		}
		w: Ees_Reply_Witness
		// Read historical witness bytes against their original stamp after the
		// indexed cursor advances. A live read would intentionally skip them.
		stamp := cp
		if image.cursor == "Candidate" do stamp = r.stamped
		run := r.server.run
		offer := Ees_Source_Offer{host = &host, reader = &reader, cp = &stamp, a = a}
		run.source_offer = &offer
		head := Ees_Reply_Head{run = &run, origin = r.head.origin}
		image.witness = "Absent"
		if !ees_reply_witness_read(&head, r.receipt, r.b.key, &w, a) {
			image.witness = "Conflict"
		} else if w.present {
			image.witness = "Exact" if w.pending.witness == r.witness else "Conflict"
		}
		if !ees_remote_seen_open(&host, &reader, &cp) {
			if reader.remote.seen_open do inboxproof_reply_expect(r, posix.close(posix.FD(reader.remote.seen_dir)) == .OK, "close seen reader")
			return false
		}
		defer inboxproof_reply_expect(r, posix.close(posix.FD(reader.remote.seen_dir)) == .OK, "close seen reader")
		key := evs.digest_fields({"noko.events.source.seen.v1", string(reader.store.binding[:]), r.receipt.event_id})
		hash := evs.digest_text(key)
		name: [65]u8
		copy(name[:], hash[:])
		image.seen = "Absent"
		if !ees_remote_private_named(reader.remote.seen_dir, cstring(&name[0])) {
			info: posix.stat_t
			if posix.fstatat(posix.FD(reader.remote.seen_dir), cstring(&name[0]), &info, {.SYMLINK_NOFOLLOW}) == .OK ||
			   posix.errno() != .ENOENT { image.seen = "Conflict" }
			return true
		}
		exact := false
		if image.cursor == "Candidate" {
			exact = ees_remote_all_seen(&reader, &stamp, a) && cp.seen_key == string(hash[:]) && cp.seen_count == 1
		} else if len(cp.events) > cp.head {
			_, exact = ees_remote_seen_before_head(&host, &reader, &cp, {event_id = r.receipt.event_id}, a)
			exact = exact && ees_remote_check_page_log(&r.server, &reader, &cp, a) == .Ok
		}
		image.seen = "Exact" if exact else "Conflict"
		return true
	}

	@(private = "file")
	inboxproof_reply_decode_id :: proc(text: string) -> (rh.Inbound_ID, bool) {
		id: rh.Inbound_ID
		if text == "" do return id, true
		if len(text) != len(id.value) || !strings.has_prefix(text, "session-") do return {}, false
		for c in text[8:] {
			if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return {}, false
		}
		copy(id.value[:], text)
		return id, true
	}

	@(private)
	inboxproof_reply_observe_log :: proc(r: ^Inboxproof_Reply_Replay, image: ^Inboxproof_Reply_Actual, a: mem.Allocator) -> bool {
		guard: Ees_Guard
		_ = ees_guard_init(&guard, a)
		log: Ees_Log
		opened := ees_log_open(&log, r.cfg.root_fd, false, .Serve, &r.server.run.agents, &guard, existing_only = true, try_once = true)
		defer inboxproof_reply_expect(r, ees_log_close(&log), "close observed receipt log")
		image.log = "Absent"
		if log.fd < 0 {
			return opened == .Ok || (opened == .Log_Failed && posix.errno() == .ENOENT)
		}
		prior, found, valid := ees_reply_prior(&log, r.receipt)
		if opened != .Ok || !valid || log.needs_lf {
			image.log = "Torn"
			raw, _, read := ees_source_snapshot(r.cfg.root_fd, EES_LOG_NAME, a)
			if !read do return false
			id := r.projected
			if id != {} && strings.contains(string(raw), rh.inbound_session_id(&id)) do image.log_id = id
		} else if found {
			image.log_id = inboxproof_reply_decode_id(prior.detail) or_return
			image.log = "Unsynced"
			if r.log_synced do image.log = "Durable"
		}
		return true
	}

	@(private = "file")
	inboxproof_reply_observe_journal :: proc(r: ^Inboxproof_Reply_Replay, image: ^Inboxproof_Reply_Actual, a: mem.Allocator) -> bool {
		db: rawptr
		opened := inboxproof_sql_open(r.db_path, &db, 1, nil)
		defer if db != nil do inboxproof_reply_expect(r, inboxproof_sql_close(db) == 0, "close journal reader")
		if opened != 0 do return false
		history := ""
		if r.admitted != {} do history = rh.inbound_session_id(&r.admitted)
		sql, err := strings.clone_to_cstring(fmt.tprintf(`
			SELECT COALESCE(r.session_id,''), COALESCE(c.phase,''), CAST(COALESCE(c.generation,'0') AS INTEGER),
				COALESCE(j.attempt,''), CAST(COALESCE(j.generation,'0') AS INTEGER), COALESCE(r.outcome,''),
				COALESCE(p.owner,''), COALESCE(p.settled,0),
				COALESCE(r.terminal_at IS NOT NULL AND json_extract(s.header_json,'$.status') =
					CASE r.outcome WHEN 'delivered' THEN 'completed' ELSE 'failed' END,0),
				EXISTS(SELECT 1 FROM workflow_inbound_receipts WHERE (origin,workflow,receipt)=('%s','chat-test','neighbor'))
			FROM (SELECT 1) singleton
			LEFT JOIN workflow_inbound_receipt_state r ON (r.origin,r.workflow,r.receipt)=('%s','chat-test','%s')
			LEFT JOIN workflow_session_claims c ON c.session_id=r.session_id AND c.owner='local:owner'
			LEFT JOIN workflow_inbound_attempts j ON j.session_id=r.session_id
			LEFT JOIN workflow_attempt_proofs p ON p.session_id='%s' AND p.attempt_id=p.session_id
			LEFT JOIN workflow_runtime_snapshots s ON s.session_id=r.session_id`,
			r.b.key.origin, r.b.key.origin, r.b.key.receipt, history), a)
		if err != nil do return false
		stmt: rawptr
		if inboxproof_sql_prepare(db, sql, -1, &stmt, nil) != 0 do return false
		defer inboxproof_reply_expect(r, inboxproof_sql_finalize(stmt) == 0, "finalize journal observation")
		if inboxproof_sql_step(stmt) != 100 do return false
		image.session = inboxproof_reply_decode_id(string(cstring(inboxproof_sql_text(stmt, 0)))) or_return
		switch string(cstring(inboxproof_sql_text(stmt, 1))) {
		case "": image.claim = "Absent"
		case "reserved": image.claim = "Reserved"
		case "active": image.claim = "Active"
		case "released": image.claim = "Released"
		case: return false
		}
		image.generation = inboxproof_sql_int(stmt, 2)
		image.attempt = inboxproof_reply_decode_id(string(cstring(inboxproof_sql_text(stmt, 3)))) or_return
		image.attempt_generation = inboxproof_sql_int(stmt, 4)
		switch string(cstring(inboxproof_sql_text(stmt, 5))) {
		case "", "pending": image.outcome = "Absent"
		case "delivered": image.outcome = "Delivered"
		case "rejected": image.outcome = "Rejected"
		case "uncertain": image.outcome = "Uncertain"
		case "no_effect": image.outcome = "No_Effect"
		case: return false
		}
		image.proof = "Absent"
		if image.attempt != {} && string(cstring(inboxproof_sql_text(stmt, 6))) == "local:owner" {
			image.proof = "Settled" if image.claim == "Released" else "Unsettled"
		}
		bit := inboxproof_sql_int(stmt, 7)
		if bit != 0 && bit != 1 do return false
		image.journal_settled = bit == 1
		image.terminal_snapshot = inboxproof_sql_int(stmt, 8) == 1
		image.other_receipt = inboxproof_sql_int(stmt, 9) == 1
		return inboxproof_sql_step(stmt) == 101
	}

	// Compare the exact stored binding, journal and history across refusals
	// and prune. The caller keeps the independent probe connection open.
	@(private)
	inboxproof_reply_journal_image :: proc(r: ^Inboxproof_Reply_Replay, include_slots := true) -> (digest: evs.Digest, ok: bool) {
		id := rh.inbound_session_id(&r.admitted) if r.admitted != {} else ""
		sql, err := strings.clone_to_cstring(fmt.tprintf(`
			WITH target(id) AS (VALUES ('%s'))
			SELECT json_array(
				CASE WHEN %d THEN (SELECT json_group_array(json_array(origin,workflow,receipt))
					FROM (SELECT * FROM workflow_inbound_receipts ORDER BY origin,workflow,receipt)) END,
				CASE WHEN %d THEN (SELECT json_group_array(json_array(outcome,session_id,created_at,terminal_at,delivered_at))
					FROM (SELECT * FROM workflow_inbound_receipt_state ORDER BY origin,workflow,receipt)) END,
				(SELECT json_array(binding,source,input,witness) FROM workflow_inbound_bindings, target WHERE session_id=id),
				(SELECT json_array(phase,generation,owner,execution_id) FROM workflow_session_claims, target WHERE session_id=id),
				(SELECT json_array(result,attempt,generation,ordinal,step,node,text,input,output,issued_at)
					FROM workflow_inbound_attempts, target WHERE session_id=id),
				(SELECT json_array(attempt_id,owner,settled) FROM workflow_attempt_proofs, target WHERE session_id=id),
				(SELECT header_json FROM workflow_runtime_snapshots, target WHERE session_id=id),
				(SELECT json_group_array(json_array(ordinal,payload_sha256)) FROM
					(SELECT ordinal,payload_sha256 FROM workflow_runtime_executions, target WHERE session_id=id ORDER BY ordinal)),
				(SELECT json_group_array(json_array(sha256,CAST(payload AS TEXT))) FROM
					(SELECT sha256,payload FROM workflow_runtime_payloads, target WHERE root_session_id=id ORDER BY sha256)))
			`, id, int(include_slots), int(include_slots)), r.a)
		if err != nil do return
		stmt: rawptr
		if inboxproof_sql_prepare(r.probe.db, sql, -1, &stmt, nil) != 0 do return
		read := inboxproof_sql_step(stmt) == 100
		if read {
			text := cstring(inboxproof_sql_text(stmt, 0))
			read = text != nil
			if read do digest = evs.digest_bytes(transmute([]u8)string(text))
			read = inboxproof_sql_step(stmt) == 101 && read
		}
		return digest, inboxproof_sql_finalize(stmt) == 0 && read
	}

	@(private = "file")
	inboxproof_reply_observe_posts :: proc(r: ^Inboxproof_Reply_Replay, image: ^Inboxproof_Reply_Actual, a: mem.Allocator) -> bool {
		info: posix.stat_t
		if posix.fstatat(posix.FD(r.cfg.root_fd), INBOXPROOF_REPLY_POSTS, &info, {.SYMLINK_NOFOLLOW}) != .OK do return posix.errno() == .ENOENT
		bytes, _, read := ees_source_snapshot(r.cfg.root_fd, INBOXPROOF_REPLY_POSTS, a)
		if !read || len(bytes) % 41 != 0 do return false
		for offset := 0; offset < len(bytes); offset += 41 {
			id := inboxproof_reply_decode_id(string(bytes[offset:offset+40])) or_return
			if id != r.admitted || bytes[offset+40] != '\n' do return false
			image.posts += 1
		}
		return true
	}

	@(private)
	inboxproof_reply_observe :: proc(r: ^Inboxproof_Reply_Replay) -> (Inboxproof_Reply_Actual, bool) {
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil do return {}, false
		defer virtual.arena_destroy(&scratch)
		a := virtual.arena_allocator(&scratch)
		image := Inboxproof_Reply_Actual{open = r.open && r.stores[0].ready && r.stores[1].ready,
			blocked = r.blocked, admitted = r.admitted, projections = r.projections, promotions = r.promotions,
			rival = r.rival, repaired = r.repaired, seen_checked = r.seen_checked,
			callbacks = r.send.callbacks, issue_authorized = r.send.callbacks > 0 && r.send.authorized,
			issue_phase = "Absent", handoff_proven = r.handoff}
		for &custody in r.custodies {
			if custody.store != nil {
				if image.owner != {} do return {}, false
				image.owner = custody.id
			}
		}
		if r.send.worker != nil {
			#partial switch r.send.point {
			case .Fenced: image.issue_phase = "Fenced"
			case .Entered: image.issue_phase = "Entered"
			case .Transport: image.issue_phase = "Posted" if r.send.wrote else "Silent"
			case: return {}, false
			}
		}
		ok := inboxproof_reply_observe_source(r, &image, a) &&
			inboxproof_reply_observe_log(r, &image, a) && inboxproof_reply_observe_journal(r, &image, a) &&
			inboxproof_reply_observe_posts(r, &image, a)
		return image, ok
	}

	@(private = "file")
	inboxproof_reply_symbol :: proc(r: ^Inboxproof_Reply_Replay, id: rh.Inbound_ID) -> i64 {
		if id == {} do return 0
		for session, i in r.ids {
			if id == session do return i64(i + 1)
		}
		return -1
	}

	@(private = "file")
	Inboxproof_Reply_Field :: struct {
		name: string,
		actual: union {string, bool, i64},
	}

	@(private)
	inboxproof_reply_compare :: proc(r: ^Inboxproof_Reply_Replay, path: string, index: int, op: string, row, expected: q.Record, result: Inboxproof_Reply_Result, observed: Inboxproof_Reply_Actual) -> bool {
		image := observed
		mutant := ees_env("NOKO_INBOXPROOF_MUTANT")
		switch mutant {
		case "", "dropped_pending":
		case "duplicate_send":
			if path == "reply/named/lost_run.itf.json" && index == 11 && op == "reopen" && image.posts == 1 do image.posts = 2
		case "early_promotion":
			if path == "reply/named/prefix_run.itf.json" && index == 10 && op == "seen" && image.cursor == "Prior" do image.cursor = "Candidate"
		case:
			return testing.expectf(r.t, false, "unknown NOKO_INBOXPROOF_MUTANT %q", mutant)
		}
		fields := [?]Inboxproof_Reply_Field{
			{"result", result.result}, {"id", inboxproof_reply_symbol(r, result.id)},
			{"open", image.open}, {"blocked", image.blocked}, {"armed", image.armed}, {"witness", image.witness},
			{"claim", image.claim}, {"session", inboxproof_reply_symbol(r, image.session)}, {"generation", image.generation}, {"owner", inboxproof_reply_symbol(r, image.owner)},
			{"log", image.log}, {"logId", inboxproof_reply_symbol(r, image.log_id)}, {"attempt", inboxproof_reply_symbol(r, image.attempt)}, {"attemptGeneration", image.attempt_generation},
			{"outcome", image.outcome}, {"proof", image.proof}, {"journalSettled", image.journal_settled},
			{"terminalSnapshot", image.terminal_snapshot}, {"issuePhase", image.issue_phase}, {"seen", image.seen}, {"seenChecked", image.seen_checked},
			{"cursor", image.cursor}, {"otherReceipt", image.other_receipt}, {"admittedId", inboxproof_reply_symbol(r, image.admitted)},
			{"projections", image.projections}, {"callbacks", image.callbacks}, {"posts", image.posts}, {"promotions", image.promotions},
			{"rival", image.rival}, {"repaired", image.repaired}, {"issueAuthorized", image.issue_authorized}, {"handoffProven", image.handoff_proven},
		}
		for field, i in fields {
			want := q.field_value(row if i < 2 else expected, field.name)
			switch got in field.actual {
			case string:
				value, err := q.expect_string(want)
				if err != nil || got != value do return testing.expectf(r.t, false, "%s row %d %s field %s expected %q actual %q", path, index, op, field.name, value, got)
			case bool:
				value, err := q.expect_bool(want)
				if err != nil || got != value do return testing.expectf(r.t, false, "%s row %d %s field %s expected %v actual %v", path, index, op, field.name, value, got)
			case i64:
				value, err := q.expect_int(want, i64)
				if err != nil || got != value do return testing.expectf(r.t, false, "%s row %d %s field %s expected %d actual %d", path, index, op, field.name, value, got)
			}
		}
		return true
	}
}
