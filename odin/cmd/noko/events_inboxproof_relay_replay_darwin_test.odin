#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import "core:mem"
@(require) import "core:mem/virtual"
@(require) import "core:os"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import relay "../../connectors/webhooky"
@(require) import evs "../../eventsserve"
@(require) import hook "../../hookintake"
@(require) import q "../../../vendor/raven/quint-odin"

when NOKO_INBOXPROOF {
	@(private = "file")
	relay_proof_clock :: proc(label: string) -> i64 {
		switch label {
		case "Base": return INBOXPROOF_RELAY_BASE
		case "BeforeExpiry": return INBOXPROOF_RELAY_BASE + 599
		case "AtExpiry": return INBOXPROOF_RELAY_BASE + 600
		case "AfterExpiry": return INBOXPROOF_RELAY_BASE + 601
		case "Zero": return 0
		case "Overflow": return max(i64) - relay.REPLAY_SECONDS + 1
		}
		return -1
	}

	@(private)
	INBOXPROOF_RELAY_BASE :: 2_000_000_000

	@(private)
	relay_proof_reference :: proc(p: ^Relay_Proof, frame: string) -> (id: Relay_Proof_Identity, stamp: i64, ok: bool) {
		path, err := strings.concatenate({p.dir, "/", frame, ".golden"}, p.a)
		if err != nil do return
		_, safe := inboxproof_path(path, p.a)
		if !safe do return
		wire, read := os.read_entire_file(path, p.a)
		if read != nil do return
		fields, split := strings.split(string(wire), "\n", p.a)
		if split != nil || len(fields) != 6 || fields[0] == "" || fields[3] == "" || fields[4] == "" ||
		   !evs.remote_digest_string(fields[1]) || !evs.remote_digest_string(fields[2]) {
			return
		}
		stamp = evs.parse_integer(fields[5]) or_return
		return {fields[0], fields[1], fields[2], fields[3], fields[4]}, stamp, true
	}

	@(private)
	relay_proof_request :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint) -> evs.Remote_Request {
		p.reader.remote.attempt += 1
		return ees_remote_request(&p.server.sources, p.reader, cp, p.a)
	}

	@(private = "file")
	relay_proof_position :: proc(p: ^Relay_Proof, name: string) -> evs.Remote_Position {
		switch name {
		case "Prior": return {}
		case "Successor":
			if p.original.token != "" do return {1, p.original.token}
			return {1, "relay:absent"}
		}
		return {2, "relay:wrong"}
	}

	@(private)
	relay_proof_operand_error :: proc(p: ^Relay_Proof, detail: string) -> bool {
		return testing.expectf(p.t, false, "%s row %d op %s: %s", p.path, p.index, p.op, detail)
	}

	@(private)
	relay_proof_transport :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint) -> bool {
		if p.history.needs_reopen || p.link != "Open" ||
		   !ees_remote_recheck(&p.server.sources, p.reader, p.a) {
			return false
		}
		if p.tls_active do return true
		r := &p.reader.remote
		request := relay_proof_request(p, cp)
		hello := r.driver.exchange(r.driver.user, request)
		read := ees_relay_test_readback(r.state)
		p.tls_active = read.connected
		if p.tls_active do p.peer_upgrades += 1
		return read.connected && !read.terminal && hello.result == .Continue &&
			hello.ticket == request.ticket && len(hello.events) == 0 && hello.token == "" &&
			read.draft.key.len == 0 && relay_proof_peer_counts(p)
	}

	@(private = "file")
	relay_proof_exchange :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint, out: ^evs.Remote_Observation) -> bool {
		frame := p.args[0]
		p.seconds = relay_proof_clock(p.args[1])
		if !relay_proof_transport(p, cp) || !relay_proof_control(p, frame) do return false
		p.peer_frames += 1
		r := &p.reader.remote
		p.request = relay_proof_request(p, cp)
		out^ = r.driver.exchange(r.driver.user, p.request)
		if out.ticket != p.request.ticket do return false
		read := ees_relay_test_readback(r.state)
		if out.result == .Invalid {
			notice := ees_relay_notice(r.state)
			ok := !read.connected && read.terminal && read.notice == .Unsafe_Output && notice != "" &&
				len(out.events) == 0 && out.token == "" && read.draft.key.len == 0
			return relay_proof_close(p) && ok
		}
		if out.result != .Page do return false
		id, stamp, valid := relay_proof_reference(p, frame)
		signed, canonical := evs.digest_text(read.draft.signed), evs.digest_text(read.draft.canonical)
		if !valid || out.token != id.token || len(out.events) != 1 ||
		   out.events[0] != (evs.Remote_Event{envelope = id.wire}) ||
		   hook.replay_key_view(&read.draft.key) != id.key || string(signed[:]) != id.signed ||
		   string(canonical[:]) != id.canonical || read.draft.stamp != stamp {
			return relay_proof_operand_error(p, "exchange differs from the independent signed-frame vector")
		}
		if frame == "BodyConflict" do p.alternate = id
		p.draft, p.draft_frame, p.draft_stamp = out^, frame, stamp
		return true
	}

	@(private = "file")
	relay_proof_publication_cut :: proc(label: string) -> Ees_Publication_Cut {
		if label == "Old" do return .Old
		if label == "New" do return .New
		return .None
	}

	@(private = "file")
	relay_proof_prepare :: proc(p: ^Relay_Proof) -> (result_text: string, ok: bool) {
		host, reader := &p.server.sources, p.reader
		req, obs := p.request, p.draft
		if req.state != reader.remote.state || obs.result != .Page do return "", false
		p.seconds = relay_proof_clock(p.args[1])
		before := ees_relay_test_readback(req.state)
		current := ees_remote_owner_ticket(host, reader, req.ticket, obs.ticket)
		had_pending := relay_proof_sqlite(p, "SELECT 1 FROM pending", nil, nil, optional = true) or_return
		variant: [1]evs.Remote_Event
		switch p.args[0] {
		case "Exact":
		case "Ticket": obs.ticket.attempt += 1
		case "Predecessor":
			req.ticket.predecessor = {2, "relay:wrong"}
			obs.ticket = req.ticket
		case "Digest":
			changed, err := strings.concatenate({obs.events[0].envelope, " "}, p.a)
			if err != nil do return "", false
			variant[0] = {envelope = changed}
			obs.events = variant[:]
		case "Authority":
			req.cancelled = proc(_: rawptr) -> bool {return true}
		case "Registration":
		}
		owner_match := ees_remote_owner_ticket(host, reader, req.ticket, obs.ticket)
		base := posix.FD(host.remote.base_fd)
		withdrawn := p.args[0] == "Registration"
		if withdrawn && posix.renameat(base, "registrations", base, "withdrawn") != .OK do return "", false
		cut := relay_proof_publication_cut(p.args[2])
		if cut != .None do ees_relay_test_arm_commit(req.state, .Prepare, before.draft.key, cut)
		canonical_fault := p.draft_frame == "CanonicalConflict" && current && p.args[0] == "Exact" && !had_pending &&
			(p.seconds == INBOXPROOF_RELAY_BASE + 599 || p.seconds == INBOXPROOF_RELAY_BASE + 600)
		if canonical_fault do ees_relay_test_arm_canonical(req.state, before.draft.key)

		result := ees_relay_prepare_owner(host, reader, req, obs)
		if withdrawn && (posix.renameat(base, "withdrawn", base, "registrations") != .OK || !rd_sync(i32(base))) {
			return "", false
		}
		after := ees_relay_test_readback(req.state)
		fresh_check := current && p.args[0] == "Exact" && !had_pending
		if after.test.prepare_clock_reads - before.test.prepare_clock_reads != (1 if fresh_check else 0) ||
		   (fresh_check && after.test.prepare_seconds != p.seconds) ||
		   (!owner_match && (result != .Denied || after.test.prepare_calls != before.test.prepare_calls)) ||
		   (cut != .None && (after.test.commit.hits != 1 || result != .Unknown)) ||
		   after.needs_reopen != (result == .Unknown) {
			return "", relay_proof_operand_error(p, "prepare authority, clock, commit cut or reopen latch differs")
		}
		if canonical_fault {
			fault := after.test.canonical
			if result != .Denied || fault.hits != 1 ||
			   fault.retained_signed != evs.digest_text(before.draft.signed) || fault.retained_signed != fault.offered_signed ||
			   fault.retained_canonical != evs.digest_text(before.draft.canonical) ||
			   fault.retained_canonical != fault.offered_canonical {
				return "", relay_proof_operand_error(p, "canonical-only comparison did not hit the exact retained inputs")
			}
		}
		consumed := result == .Publish || result == .Duplicate
		if (consumed && after.draft.key.len != 0) ||
		   (!consumed && (after.draft != before.draft || after.ticket != before.ticket || after.digest != before.digest)) {
			return "", relay_proof_operand_error(p, "prepare changed ownership of the draft")
		}
		if (result == .Publish || (result == .Unknown && cut == .New)) && !had_pending {
			id, _, valid := relay_proof_reference(p, p.draft_frame)
			if !valid || p.original.key != "" do return "", false
			p.original = id
		}
		if consumed do p.draft, p.draft_frame, p.draft_stamp = {}, "", 0
		p.history.held |= result == .Hold
		p.history.needs_reopen = after.needs_reopen
		return fmt.tprintf("%v", result), true
	}

	@(private = "file")
	relay_proof_sqlite :: proc(p: ^Relay_Proof, statement: cstring, text: []string, ints: []i64, optional := false) -> (found, ok: bool) {
		db: rawptr
		defer if db != nil do testing.expect(p.t, inboxproof_sql_close(db) == 0)
		if inboxproof_sql_open(p.db, &db, 1, nil) != 0 do return
		stmt: rawptr
		if inboxproof_sql_prepare(db, statement, -1, &stmt, nil) != 0 do return
		defer testing.expect(p.t, inboxproof_sql_finalize(stmt) == 0)
		step := inboxproof_sql_step(stmt)
		if step == 101 do return false, optional
		if step != 100 do return
		for &field, i in text {
			if inboxproof_sql_type(stmt, i32(i)) != 3 do return
			value := relay_proof_sql_text(stmt, i32(i))
			if value == nil do return
			size := relay_proof_sql_bytes(stmt, i32(i))
			if size < 0 || size > evs.MAX_ENVELOPE_BYTES do return
			owned, err := strings.clone(string(mem.byte_slice(value, int(size))), p.a)
			if err != nil do return
			field = owned
		}
		for &field, i in ints {
			column := i32(len(text) + i)
			if inboxproof_sql_type(stmt, column) != 1 do return
			field = inboxproof_sql_int(stmt, column)
		}
		return true, inboxproof_sql_step(stmt) == 101
	}

	foreign import relay_proof_sql "../../../vendor/hako/.raven/libhako_sqlite.a"
	foreign relay_proof_sql {
		@(private = "file", link_name = "sqlite3_column_text")
		relay_proof_sql_text :: proc "c" (stmt: rawptr, index: i32) -> rawptr ---
		@(private = "file", link_name = "sqlite3_column_bytes")
		relay_proof_sql_bytes :: proc "c" (stmt: rawptr, index: i32) -> i32 ---
	}

	@(private = "file")
	relay_proof_seed :: proc(p: ^Relay_Proof) -> bool {
		count := "100000" if p.args[0] == "Full" else "99999"
		raw, err := strings.concatenate({`WITH RECURSIVE seeds(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seeds WHERE n<`,
			count, `) INSERT INTO replay SELECT 'fixture-seed-'||n,printf('%064d',n),printf('%064d',n),2000000600 FROM seeds`}, p.a)
		if err != nil do return false
		sql, c_err := strings.clone_to_cstring(raw, p.a)
		if c_err != nil do return false
		db: rawptr
		defer if db != nil do testing.expect(p.t, inboxproof_sql_close(db) == 0)
		return inboxproof_sql_open(p.db, &db, 2, nil) == 0 &&
			inboxproof_sql_exec(db, sql, nil, nil, nil) == 0
	}

	@(private)
	relay_proof_read_checkpoint :: proc(p: ^Relay_Proof, snapshot: ^Ees_Reader, a: mem.Allocator) -> (checkpoint: Ees_Checkpoint, ok: bool) {
		host := Ees_Sources{dir = p.server.sources.dir, read_only = true, allocator = a}
		snapshot^ = {binding = p.reader.binding, mode = .Remote, store = {binding = p.reader.store.binding,
			lock = -1, remote = true, operation = .Relay_Verify},
			remote = {descriptor = p.reader.remote.descriptor, seen_dir = -1}}
		if !ees_checkpoint_open(&host, snapshot, a) do return {}, false
		cp := ees_checkpoint(&snapshot.store, a) or_return
		return cp, ees_checkpoint_shape(snapshot, &cp)
	}

	@(private)
	relay_proof_receipt_read :: proc(p: ^Relay_Proof, token, wire: string, root: i32, a: mem.Allocator) -> (evs.Receipt, bool) {
		if token == "" do return {}, true
		guard: Ees_Guard
		_ = ees_guard_init(&guard, a)
		log := Ees_Log{fd = -1}
		defer testing.expect(p.t, ees_log_close(&log))
		if ees_log_open(&log, root, false, .Serve, &p.server.run.agents, &guard, try_once = true) != .Ok do return {}, false
		for receipt in log.receipts {
			if receipt.event_id == token && receipt.rule_id == "relay-rule" && receipt.source_id == "relay" {
				if receipt.envelope != wire do return {}, false
				id, id_err := strings.clone(receipt.receipt_id, a)
				detail, detail_err := strings.clone(receipt.detail, a)
				if id_err != nil || detail_err != nil do return {}, false
				return {receipt_id = id, event_id = token, rule_id = "relay-rule", source_id = "relay",
					envelope = wire, detail = detail}, true
			}
		}
		return {}, true
	}

	@(private)
	relay_proof_witness_read :: proc(p: ^Relay_Proof, token, wire: string, evidence: string, a: mem.Allocator) ->
		(receipt: evs.Receipt, seen, valid: bool) {
		snapshot: Ees_Reader
		cp := relay_proof_read_checkpoint(p, &snapshot, a) or_return
		host := Ees_Sources{dir = p.server.sources.dir, allocator = a, read_only = true}
		defer if snapshot.remote.seen_open do testing.expect(p.t, posix.close(posix.FD(snapshot.remote.seen_dir)) == .OK)
		if evidence == "SeenIndex" {
			// Reopen the actual witness directory without the requested index
			// entry. The authoritative checkpoint and leaf remain untouched.
			cp.seen_key, cp.seen_chain, cp.seen_count = "", "", 0
		}
		if !ees_remote_seen_open(&host, &snapshot, &cp) do return
		root := p.config.root_fd
		if evidence == "Log" do root = p.server.sources.remote.base_fd
		r := relay_proof_receipt_read(p, token, wire, root, a) or_return
		if r.receipt_id == "" do return r, false, true

		// Recheck the exact log and indexed witness through the public owner
		// preflight with the original relay envelope as the sole page member.
		page_doc := evs.parse(transmute([]u8)wire, a, evs.MAX_CONFIG_DEPTH-1) or_return
		envelope := evs.envelope_full(&page_doc) or_return
		content := evs.source_content(&page_doc, envelope, false, a) or_return
		hash := evs.digest_text(content)
		page := cp
		page.head, page.armed = 0, false
		page.events = make([dynamic]string, a)
		if _, err := append(&page.events, wire); err != nil do return
		semantics := [1]string{string(hash[:])}
		page.semantics = semantics[:]
		config := Ees_Config{root_fd = root, rules = p.config.rules}
		server := Ees_Server{run = {config = &config, mode = .Serve}}
		indexed: bool
		checked := ees_remote_check_page_log(&server, &snapshot, &page, a, &indexed)
		if checked != .Ok && cp.seen_count > 0 do return r, false, false
		return r, checked == .Ok && indexed, true
	}

	@(private)
	relay_proof_armed_seen :: proc(p: ^Relay_Proof, snapshot: ^Ees_Reader, cp: ^Ees_Checkpoint) -> (found, valid: bool) {
		if !cp.armed || cp.head >= len(cp.events) do return false, true
		host := &p.server.sources
		read_host := Ees_Sources{dir = host.dir, allocator = p.a, read_only = true}
		defer if snapshot.remote.seen_open do testing.expect(p.t, posix.close(posix.FD(snapshot.remote.seen_dir)) == .OK)
		if !ees_remote_seen_open(&read_host, snapshot, cp) do return
		head := relay_proof_head(cp, p.a) or_return
		key := evs.digest_text(evs.digest_fields({"noko.events.source.seen.v1", string(snapshot.store.binding[:]), head.event_id}))
		leaf, err := strings.clone_to_cstring(string(key[:]), p.a)
		if err != nil do return
		st: posix.stat_t
		if posix.fstatat(posix.FD(snapshot.remote.seen_dir), leaf, &st, {.SYMLINK_NOFOLLOW}) != .OK {
			return false, posix.errno() == .ENOENT
		}
		_, exact := ees_remote_seen_before_head(&read_host, snapshot, cp, head, p.a)
		return true, exact && ees_remote_check_page_log(&p.server, snapshot, cp, p.a) == .Ok
	}

	@(private = "file")
	relay_proof_save :: proc(p: ^Relay_Proof, cp: Ees_Checkpoint, op: Ees_Publication_Op,
		cut: Ees_Publication_Cut) -> (saved, executable: bool) {
		store := &p.reader.store
		key: [64]u8
		copy(key[:], store.key[:64])
		store.test_publication = {op = op, key = key, cut = cut}
		saved = ees_source_save(&p.server.sources, p.reader, cp, p.a, op)
		fault := store.test_publication
		store.test_publication = {}
		if cut != .None {
			return saved, !saved && fault.hits == 1 && store.publication_failed && p.reader.disabled
		}
		return saved, saved
	}

	@(private = "file")
	relay_proof_change_page :: proc(page: ^evs.Remote_Observation, event: ^[1]evs.Remote_Event, evidence: string) -> bool {
		if page.result != .Page || len(page.events) != 1 do return false
		event[0] = page.events[0]
		page.events = event[:]
		switch evidence {
		case "Exact":
		case "Ticket": page.ticket.attempt += 1
		case "Page": event[0].envelope = "{}"
		case "Routes": event[0].route = {"unexpected", "message"}
		case "Candidate": page.token = "relay:wrong"
		case: return false
		}
		return true
	}

	@(private = "file")
	relay_proof_checkpoint_unchanged :: proc(p: ^Relay_Proof) -> bool {
		snapshot: Ees_Reader
		_, ok := relay_proof_read_checkpoint(p, &snapshot, p.a)
		return ok && string(snapshot.store.data) == string(p.reader.store.data)
	}

	@(private = "file")
	relay_proof_candidate :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint) -> (result_text: string, ok: bool) {
		host, reader := &p.server.sources, p.reader
		request, page := p.page_request, p.page
		if page.result != .Page {
			// Recovery of a pending Page clears a raw handle's draft. Stage
			// from a separate handle while the owner still holds the draft.
			before := ees_relay_test_readback(reader.remote.state)
			state, opened := relay_proof_open_state(p)
			if !opened do return "", false
			request = p.request if p.draft.result == .Page else relay_proof_request(p, cp)
			request.state = state
			page = ees_relay_recover_owner(host, reader, request)
			if !reader.remote.driver.close(state) do return "", false
			request.state = reader.remote.state
			after := ees_relay_test_readback(request.state)
			if after.draft != before.draft || after.ticket != before.ticket || after.digest != before.digest {
				return "", relay_proof_operand_error(p, "staging recovery changed the exchange owner's draft")
			}
		}
		event: [1]evs.Remote_Event
		if !relay_proof_change_page(&page, &event, p.args[0]) do return "", false
		envelopes := [1]string{p.original.wire}
		routes := [1]evs.Remote_Route{}
		if !ees_remote_candidate_from_recovery(host, reader, cp, request, page, p.original.token, envelopes[:], routes[:], p.a) {
			return "Suspended", reader.disabled && relay_proof_checkpoint_unchanged(p) && relay_proof_close(p)
		}
		if ees_remote_check_page_log(&p.server, reader, cp, p.a) != .Ok do return "", false
		cut := relay_proof_publication_cut(p.args[1])
		saved := relay_proof_save(p, cp^, .Candidate, cut) or_return
		p.history.batch_checked, p.history.needs_reopen = saved, !saved
		return "Ok" if saved else "Unknown", true
	}

	@(private = "file")
	relay_proof_batch :: proc(p: ^Relay_Proof, _: Ees_Checkpoint) -> (result_text: string, ok: bool) {
		reader := p.reader
		cp := ees_checkpoint_disk(&reader.store, p.a) or_return
		page := p.page
		event: [1]evs.Remote_Event
		if !relay_proof_change_page(&page, &event, p.args[0]) do return "", false
		reader.remote.recovered = false
		ees_remote_verify_recovered(&p.server.sources, reader, &cp, p.page_request, page, p.a)
		if reader.disabled do return "Suspended", relay_proof_checkpoint_unchanged(p) && relay_proof_close(p)
		p.history.batch_checked = reader.remote.recovered
		return "Ok" if reader.remote.recovered else "Unverified", true
	}

	@(private = "file")
	relay_proof_head :: proc(cp: ^Ees_Checkpoint, a: mem.Allocator) -> (head: evs.Envelope, ok: bool) {
		if cp.head >= len(cp.events) do return {}, false
		doc := evs.parse(transmute([]u8)cp.events[cp.head], a, evs.MAX_CONFIG_DEPTH-1) or_return
		return evs.envelope_full(&doc)
	}

	@(private = "file")
	relay_proof_receipt :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint) -> (output: string, ok: bool) {
		head := relay_proof_head(cp, p.a) or_return
		if p.args[0] == "Wrong" do head.source_id = "other-source"
		if evs.admit_envelope(head, p.reader.binding.id, len(cp.events[cp.head])) != .Ok do return "Invalid", true
		host := &p.server.sources
		guard: Ees_Guard
		_ = ees_guard_init(&guard, p.a)
		log := Ees_Log{fd = -1}
		defer testing.expect(p.t, ees_log_close(&log))
		offer := Ees_Source_Offer{host = host, reader = p.reader, cp = cp, a = p.a}
		p.server.run.source_offer = &offer
		defer p.server.run.source_offer = nil
		if ees_remote_check_page_log(&p.server, p.reader, cp, p.a) != .Ok ||
		   ees_log_open(&log, p.config.root_fd, true, .Serve, &p.server.run.agents, &guard, try_once = true) != .Ok ||
		   ees_remote_preflight(&p.server.run, &log, head, p.a) != .Ok {
			return "Invalid", true
		}
		fault := Ees_Faults{fail_append = 1}
		switch p.args[1] {
		case "Old": fault.error = .EIO
		case "New": fault.sync = true
		}
		if p.args[1] != "Commit" do log.fault = &fault
		id := evs.receipt_id(head.source_id, head.event_id, "relay-rule")
		record := evs.Receipt{receipt_id = string(id[:]), event_id = head.event_id, rule_id = "relay-rule",
			source_id = head.source_id, envelope = cp.events[cp.head], outcome = .Skipped}
		result := ees_log_append(&log, &guard, record)
		if (p.args[1] == "Old" && fault.write_errors != 1) ||
		   (p.args[1] == "New" && fault.failed_syncs != 1) {
			return "", relay_proof_operand_error(p, "requested receipt write fault did not fire")
		}
		p.history.needs_reopen = result != .Ok
		p.history.batch_checked = result == .Ok
		return "Ok" if result == .Ok else "Unknown", true
	}

	@(private = "file")
	relay_proof_seen :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint) -> (output: string, ok: bool) {
		head := relay_proof_head(cp, p.a) or_return
		r := relay_proof_receipt_read(p, head.event_id, cp.events[cp.head], p.config.root_fd, p.a) or_return
		if p.args[0] == "Wrong" do r.receipt_id = "wrong"
		items := [1]Ees_Item{{receipt = r}}
		reader, host := p.reader, &p.server.sources
		if p.args[1] == "Old" {
			snapshot: Ees_Reader
			disk := relay_proof_read_checkpoint(p, &snapshot, p.a) or_return
			has_leaf := relay_proof_armed_seen(p, &snapshot, &disk) or_return
			reader.store.test_publication = {
				op = .Seen_Resync if has_leaf else .Seen_Leaf,
				key = ees_remote_event_key(reader, head.event_id),
				cut = .New if has_leaf else .Old,
			}
		}
		// The production witness reopens and syncs the exact log and reuses
		// the identical leaf if a prior index save was interrupted.
		result := ees_remote_witness(host, reader, cp, head, items[:], p.a)
		if p.args[1] == "Old" {
			hits := reader.store.test_publication.hits
			reader.store.test_publication = {}
			p.history.needs_reopen, p.history.batch_checked = true, false
			return "Unknown", result == .Uncertain && hits == 1 && reader.disabled && reader.store.publication_failed
		}
		if result != .Ok do return "Invalid", true
		cp.armed = false
		cp.head += 1
		// The leaf has synced. The next cut is before publishing its index.
		cut := Ees_Publication_Cut.Old if p.args[1] == "New" else .None
		saved := relay_proof_save(p, cp^, .Seen_Index, cut) or_return
		p.history.batch_checked, p.history.needs_reopen = saved, !saved
		return "Ok" if saved else "Unknown", true
	}

	@(private = "file")
	relay_proof_promote :: proc(p: ^Relay_Proof, stored: Ees_Checkpoint) -> (result: string, ok: bool) {
		cp := stored
		token := cp.remote_candidate.token
		if p.args[0] == "Marker" do cp.marker = token
		if p.args[0] == "Remaining" do cp.head = 0
		if p.args[0] == "Wrong" do token = "relay:wrong"
		_, witnessed, readable := relay_proof_witness_read(p, token, p.original.wire, "Exact", p.a)
		if !readable do return "", false
		if !witnessed || !evs.source_commit_allowed(len(cp.events)-cp.head, cp.marker != "") ||
		   !ees_remote_recheck(&p.server.sources, p.reader, p.a) || !ees_remote_all_seen(p.reader, &cp, p.a) {
			return "Invalid", true
		}
		successor := Ees_Checkpoint{remote_position = cp.remote_candidate, credentials = cp.credentials,
			seen_key = cp.seen_key, seen_chain = cp.seen_chain, seen_count = cp.seen_count}
		// Save only. The normal source advance combines this with settled.
		cut := relay_proof_publication_cut(p.args[1])
		ok = relay_proof_save(p, successor, .Promotion, cut) or_return
		p.history.needs_reopen, p.history.batch_checked = !ok, false
		disk: Ees_Reader
		observed := relay_proof_read_checkpoint(p, &disk, p.a) or_return
		if observed.remote_position == successor.remote_position do p.page, p.page_request = {}, {}
		return "Ok" if ok else "Unknown", true
	}

	@(private = "file")
	relay_proof_settle :: proc(p: ^Relay_Proof, _: Ees_Checkpoint) -> (result_text: string, ok: bool) {
		r := &p.reader.remote
		before := ees_relay_test_readback(r.state)
		position := relay_proof_position(p, p.args[0])
		snapshot: Ees_Reader
		cp := relay_proof_read_checkpoint(p, &snapshot, p.a) or_return
		if p.args[0] == "Successor" && (position != cp.remote_position || cp.batch != "" || position.batch == 0) {
			// A symbolic successor cannot authorize the raw driver when
			// the independent checkpoint still belongs to the predecessor.
			return "False", ees_relay_test_readback(r.state).test.settled_calls == before.test.settled_calls
		}
		if p.args[0] != "Successor" {
			// Exercise the raw driver's wrong-position refusal on the real
			// store. It cannot delete pending or set the reopen latch.
			settled := r.driver.settled(r.state, position)
			after := ees_relay_test_readback(r.state)
			return "False", !settled && !after.needs_reopen && after.test.settled_calls == before.test.settled_calls + 1
		}
		_, witnessed, readable := relay_proof_witness_read(p, cp.remote_position.token, p.original.wire, p.args[1], p.a)
		if !readable do return "", false
		if !witnessed {
			return "Unwitnessed", ees_relay_test_readback(r.state).test.settled_calls == before.test.settled_calls
		}
		if !ees_remote_recheck(&p.server.sources, p.reader, p.a) do return "", false
		cut := relay_proof_publication_cut(p.args[2])
		if cut != .None {
			key: hook.Replay_Key
			if len(p.original.key) == 0 || len(p.original.key) > len(key.buf) do return "", false
			key.len = u8(len(p.original.key))
			copy(key.buf[:], p.original.key)
			ees_relay_test_arm_commit(r.state, .Settled, key, cut)
		}
		settled := r.driver.settled(r.state, cp.remote_position)
		after := ees_relay_test_readback(r.state)
		if after.test.settled_calls != before.test.settled_calls + 1 ||
		   (cut != .None && (after.test.commit.hits != 1 || settled || !after.needs_reopen)) ||
		   (cut == .Old && after.recovered_promotion != before.recovered_promotion) ||
		   (cut != .Old && after.recovered_promotion) {
			return "", false
		}
		p.history.needs_reopen = after.needs_reopen
		return "True" if settled else ("Unknown" if after.needs_reopen else "False"), true
	}

	@(private)
	relay_proof_reopen :: proc(p: ^Relay_Proof, raw: bool, observation: ^evs.Remote_Observation) -> bool {
		p.seconds = relay_proof_clock(p.args[1])
		if p.history.needs_reopen {
			// Release the actual relay handle before the stores it borrows.
			// Preserve the logical link without doing a TLS upgrade.
			link := p.link
			if !relay_proof_close(p) || !relay_proof_reload_owner(p) || !relay_proof_open(p) do return false
			p.reader.disabled = false
			p.link = link
		}
		cp := ees_checkpoint_disk(&p.reader.store, p.a) or_return
		request := relay_proof_request(p, &cp)
		request.ticket.predecessor = relay_proof_position(p, p.args[0])
		r := &p.reader.remote
		observation^ = r.driver.recover(r.state, request) if raw else ees_relay_recover_owner(&p.server.sources, p.reader, request)
		if observation.ticket != request.ticket do return false
		if observation.result == .Page {
			if len(observation.events) != 1 || observation.token != p.original.token ||
			   observation.events[0] != (evs.Remote_Event{envelope = p.original.wire}) {
				return false
			}
		} else if len(observation.events) != 0 || observation.token != "" {
			return false
		}
		if !raw {
			p.page, p.page_request = observation^, request
			p.history.batch_checked = false
			if observation.result == .Page || observation.result == .Idle do p.history.needs_reopen = false
		}
		return true
	}

	@(private)
	relay_proof_step :: proc(p: ^Relay_Proof, observation: ^evs.Remote_Observation) -> (output: string, ok: bool) {
		// A failed publication invalidates the cache. Reacquire first.
		if p.op == "reopen" {
			if !relay_proof_reopen(p, false, observation) do return "", false
			return fmt.tprintf("%v", observation.result), true
		}
		r := &p.reader.remote
		switch p.op {
		case "init": return "", true
		case "seedQuota": return "Ok", relay_proof_seed(p)
		case "connect":
			if !relay_proof_reload_owner(p) || !relay_proof_open(p) do return "", false
			p.reader.disabled = false
			p.link = "Open"
			return p.link, true
		case "disconnect":
			return "Closed", relay_proof_close(p)
		}
		cp := ees_checkpoint(&p.reader.store, p.a) or_return
		switch p.op {
		case "fragment":
			if !relay_proof_transport(p, &cp) || !relay_proof_control(p, p.args[0]) do return "", false
			p.peer_fragments += 1
			p.link = p.args[0]
			return "Partial", true
		case "lost":
			if !relay_proof_control(p, "Lost") do return "", false
			p.tls_active = false
			request := relay_proof_request(p, &cp)
			result := r.driver.exchange(r.driver.user, request)
			read := ees_relay_test_readback(r.state)
			if result.ticket != request.ticket || len(result.events) != 0 || result.token != "" ||
			   read.connected || read.draft.key.len != 0 || read.notice != .Disconnected || ees_relay_notice(r.state) == "" {
				return "", relay_proof_operand_error(p, "a truncated TLS frame did not disconnect without data")
			}
			return fmt.tprintf("%v", result.result), relay_proof_close(p)
		case "exchange":
			if !relay_proof_exchange(p, &cp, observation) do return "", false
			return fmt.tprintf("%v", observation.result), true
		case "prepare": return relay_proof_prepare(p)
		case "saveCandidate": return relay_proof_candidate(p, &cp)
		case "verifyBatch": return relay_proof_batch(p, cp)
		case "receipt": return relay_proof_receipt(p, &cp)
		case "seen": return relay_proof_seen(p, &cp)
		case "promote": return relay_proof_promote(p, cp)
		case "settled": return relay_proof_settle(p, cp)
		}
		return "", false
	}

	@(private = "file")
	relay_proof_symbol :: proc(value, reference, exact: string, different := "Unexpected") -> string {
		if value == "" do return ""
		return exact if reference != "" && value == reference else different
	}

	@(private = "file")
	relay_proof_token :: proc(p: ^Relay_Proof, token: string) -> string {
		return relay_proof_symbol(token, p.original.token, "Token", "ChangedToken" if token == p.alternate.token else "UnexpectedToken")
	}

	@(private = "file")
	relay_proof_wire :: proc(p: ^Relay_Proof, wire: string) -> string {
		return relay_proof_symbol(wire, p.original.wire, "Wire", "ChangedWire" if wire == p.alternate.wire else "UnexpectedWire")
	}

	@(private = "file")
	relay_proof_compare :: proc(p: ^Relay_Proof, expected: q.Record, actual: []q.Record_Field, prefix := "") -> bool {
		for field in actual {
			want := q.field_value(expected, field.name)
			if !q.value_equal(want, field.value) {
				return testing.expectf(p.t, false, "%s row %d op %s field %s%s expected %v actual %v",
					p.path, p.index, p.op, prefix, field.name, want, field.value)
			}
		}
		return true
	}

	@(private)
	relay_proof_draft_image :: proc(p: ^Relay_Proof) -> (frame, prior: string, stamp: i64, ok: bool) {
		read := ees_relay_test_readback(p.reader.remote.state)
		if read.draft.key.len == 0 do return "", "", 0, p.draft_frame == "" && p.draft.result != .Page
		if p.draft_frame == "" || p.draft.result != .Page || len(p.draft.events) != 1 do return
		req := p.request
		ticket := req.ticket
		ticket.predecessor.token = ""
		digest := evs.digest_fields({req.ticket.predecessor.token, p.draft.token, p.draft.events[0].envelope})
		if read.ticket != ticket || read.digest != digest || read.draft.stamp != p.draft_stamp do return
		position := ""
		if req.ticket.predecessor == {} do position = "Prior"
		if p.original.token != "" && req.ticket.predecessor == (evs.Remote_Position{1, p.original.token}) do position = "Successor"
		return p.draft_frame, position, read.draft.stamp, position != ""
	}

	@(private = "file")
	relay_proof_observe :: proc(p: ^Relay_Proof, model, row: q.Record, result: string, out: evs.Remote_Observation, mutant: string) -> bool {
		draft, draft_prior, stamp := relay_proof_draft_image(p) or_return
		wire := out.events[0].envelope if len(out.events) == 1 else ""
		token_label, wire_label := relay_proof_token(p, out.token), relay_proof_wire(p, wire)
		if p.op == "exchange" && out.result == .Page {
			reference, _, valid := relay_proof_reference(p, "Original")
			if !valid do return false
			token_label = relay_proof_symbol(out.token, reference.token, "Token", "ChangedToken")
			wire_label = relay_proof_symbol(wire, reference.wire, "Wire", "ChangedWire")
		}
		if !relay_proof_compare(p, row, {{"result", result}, {"token", token_label}, {"wire", wire_label}}, "row.") {
			return false
		}
		replay_values: [3]string
		expiry: [1]i64
		active := relay_proof_sqlite(p, "SELECT key,signed,canonical,expires FROM replay WHERE key NOT LIKE 'fixture-seed-%'",
			replay_values[:], expiry[:], optional = true) or_return
		quota: [1]i64
		_ = relay_proof_sqlite(p, "SELECT count(*) FROM replay WHERE key LIKE 'fixture-seed-%' AND expires=2000000600", nil, quota[:]) or_return
		total: [1]i64
		_ = relay_proof_sqlite(p, "SELECT count(*) FROM replay", nil, total[:]) or_return
		if total[0] != quota[0] + i64(1 if active else 0) do return false
		authority: [1]string
		_ = relay_proof_sqlite(p, "SELECT binding FROM authority", authority[:], nil) or_return
		binding := evs.digest_text(p.reader.store.binding)
		expected_authority := evs.digest_text(evs.digest_fields({"noko.webhooky.replay.v1", string(binding[:]),
			p.reader.remote.descriptor.registration_sha256}))
		if authority[0] != string(expected_authority[:]) {
			return relay_proof_operand_error(p, "independent store binding differs from the fixture registration and source slot")
		}
		pending_values: [5]string
		batch: [1]i64
		pending := relay_proof_sqlite(p, "SELECT key,prior,token,wire,checksum,batch FROM pending",
			pending_values[:], batch[:], optional = true) or_return
		prior := ""
		checksum := ""
		if pending {
			prior = "Unexpected"
			if batch[0] == 0 && pending_values[1] == "" do prior = "Prior"
			if batch[0] == 1 && pending_values[1] == p.original.token do prior = "Successor"
			if batch[0] < 0 do return false
			batch_bytes := evs.u64be(u64(batch[0]))
			sum := evs.digest_text(evs.digest_fields({"noko.webhooky.pending.v1", authority[0], string(batch_bytes[:]),
				pending_values[1], pending_values[2], pending_values[3], pending_values[0], replay_values[1], replay_values[2]}))
			if pending_values[4] == string(sum[:]) && active && pending_values[0] == replay_values[0] {
				checksum = "Checksum"
				if prior != "Prior" || pending_values[2] != p.original.token || pending_values[3] != p.original.wire ||
				   replay_values[1] != p.original.signed || replay_values[2] != p.original.canonical {
					checksum = "ChangedChecksum"
				}
			} else {
				checksum = "InvalidChecksum"
			}
		}
		snapshot: Ees_Reader
		cp := relay_proof_read_checkpoint(p, &snapshot, p.a) or_return
		advanced := cp.remote_position.batch != 0
		cursor := "Prior"
		if advanced {
			cursor = "Successor" if cp.remote_position == (evs.Remote_Position{1, p.original.token}) else "Unexpected"
		}
		if cp.batch != "" && (len(cp.events) != 1 || len(cp.routes) != 1 || cp.routes[0] != {} ||
		   cp.events[0] != p.original.wire || cp.remote_candidate != (evs.Remote_Position{1, p.original.token})) {
			return relay_proof_operand_error(p, "independent checkpoint contains different candidate bytes, routes or position")
		}
		receipt, indexed, witness_ok := relay_proof_witness_read(p, p.original.token, p.original.wire, "Exact", p.a)
		if !witness_ok do return false
		unindexed := relay_proof_armed_seen(p, &snapshot, &cp) or_return
		h := &p.history
		if active && (h.replay != replay_values || h.expiry != expiry[0]) do h.accepts += 1
		if advanced && h.cursor != cp.remote_position do h.promotions += 1
		h.replay, h.expiry, h.cursor = replay_values, expiry[0], cp.remote_position
		h.had_pending |= pending

		model_pending := q.field_value(model, "pending").(q.Record)
		if model_pending == nil do return false
		model_key := q.field_value(model_pending, "key").(string)
		// Pin the reviewed action index and mutate one scalar in the actual
		// observation. Keep the readback, history and checkpoint intact.
		actual_pending := pending
		if mutant == "dropped_pending" && p.path == "relay/named/pending_run.itf.json" && p.index == 5 {
			if p.op != "prepare" || result != "Publish" || !actual_pending {
				return relay_proof_operand_error(p, "dropped_pending injection point did not observe committed Publish")
			}
			actual_pending = false
		}
		want_pending := "present" if model_key != "" else "absent"
		got_pending := "present" if actual_pending else "absent"
		if !testing.expectf(p.t, want_pending == got_pending, "%s row %d op %s field pending expected %s actual %s",
			p.path, p.index, p.op, want_pending, got_pending) {
			return false
		}
		if !relay_proof_compare(p, model_pending, {
			{"key", relay_proof_symbol(pending_values[0], p.original.key, "Key")},
			{"binding", relay_proof_symbol(authority[0], string(expected_authority[:]), "Binding") if pending else string("")},
			{"prior", prior}, {"token", relay_proof_token(p, pending_values[2])},
			{"wire", relay_proof_wire(p, pending_values[3])}, {"checksum", checksum},
		}, "pending.") {
			return false
		}
		model_replay := q.field_value(model, "replay").(q.Record)
		if model_replay == nil do return false
		if !relay_proof_compare(p, model_replay, {
			{"key", relay_proof_symbol(replay_values[0], p.original.key, "Key")},
			{"signed", relay_proof_symbol(replay_values[1], p.original.signed, "Signed", "ChangedSigned")},
			{"canonical", relay_proof_symbol(replay_values[2], p.original.canonical, "Canonical", "ChangedCanonical")},
			{"expires", q.Big_Int(fmt.tprintf("%d", expiry[0]))},
		}, "replay.") {
			return false
		}
		return relay_proof_compare(p, model, {
			{"link", p.link}, {"draft", draft}, {"draftPrior", draft_prior}, {"stamp", q.Big_Int(fmt.tprintf("%d", stamp))},
			{"needsReopen", h.needs_reopen}, {"page", p.page.result == .Page},
			{"flagged", ees_relay_recovered_promotion(p.reader.remote.state)},
			{"quotaRows", q.Big_Int(fmt.tprintf("%d", quota[0]))}, {"held", h.held},
			{"candidate", cp.batch != ""}, {"batchChecked", h.batch_checked},
			{"receipt", receipt.receipt_id != ""}, {"seen", indexed || unindexed}, {"indexed", indexed}, {"cursor", cursor},
			{"cleaned", h.had_pending && !pending && advanced},
			{"accepts", q.Big_Int(fmt.tprintf("%d", h.accepts))}, {"promotions", q.Big_Int(fmt.tprintf("%d", h.promotions))},
			{"promotionProven", advanced && indexed},
		})
	}

	@(private = "file")
	relay_proof_rows :: proc(p: ^Relay_Proof, tr: ^q.Trace, mutant: string) -> bool {
		for state, i in tr.states {
			p.index = i
			rec := state.(q.Record)
			row := q.field_value(rec, "row").(q.Record)
			p.op = q.field_value(row, "op").(string)
			args := q.field_value(row, "args").(q.List)
			p.args = {}
			for arg, j in args {
				p.args[j] = arg.(string)
			}
			out: evs.Remote_Observation
			result, executed := relay_proof_step(p, &out)
			if !executed || !relay_proof_peer_counts(p) {
				return relay_proof_operand_error(p, "could not observe the requested production operation")
			}
			model := q.field_value(rec, "s").(q.Record)
			if !relay_proof_observe(p, model, row, result, out, mutant) do return false
		}
		return true
	}

	inboxproof_replay_relay :: proc(t: ^testing.T, path: string, tr: ^q.Trace, a: mem.Allocator) -> bool {
		mutant := ees_env("NOKO_INBOXPROOF_MUTANT")
		if !testing.expectf(t, mutant == "" || mutant == "dropped_pending" || mutant == "duplicate_send" || mutant == "early_promotion",
			"%s: unknown NOKO_INBOXPROOF_MUTANT %q", path, mutant) {
			return false
		}
		return relay_proof_fixture(t, path, a, relay_proof_rows, tr, mutant)
	}

	@(private)
	relay_proof_count :: proc(p: ^Relay_Proof, sql: cstring, expected: i64) -> bool {
		n: [1]i64
		_ = relay_proof_sqlite(p, sql, nil, n[:]) or_return
		return n[0] == expected
	}
}
