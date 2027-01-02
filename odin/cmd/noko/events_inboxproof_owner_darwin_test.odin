#+test
#+build darwin
package main

@(require) import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import relay "../../connectors/webhooky"
import evs "../../eventsserve"
import hook "../../hookintake"
import rh "../../runhost"
@(require) import q "../../../vendor/raven/quint-odin"

Ees_Relay_Commit_Test :: struct {
	op: Ees_Relay_Transaction,
	key: hook.Replay_Key,
	cut: Ees_Publication_Cut,
	hits: int,
}
Ees_Relay_Canonical_Test :: struct {
	key: hook.Replay_Key,
	retained_signed, retained_canonical, offered_signed, offered_canonical: [64]u8,
	hits: int,
}
Ees_Relay_Test :: struct {
	commit: Ees_Relay_Commit_Test,
	canonical: Ees_Relay_Canonical_Test,
	prepare_calls, prepare_clock_reads, settled_calls: int,
	prepare_seconds: i64,
}

Ees_Relay_Readback :: struct {
	draft: relay.Evidence,
	ticket: evs.Remote_Ticket,
	digest: evs.Digest,
	connected, terminal, recovered_promotion, needs_reopen: bool,
	notice: relay.Notice,
	test: Ees_Relay_Test,
}

// The caller owns the fixture and joins any exchange before reading or
// arming a fault. Readback copies values and does not consume the notice.
ees_relay_test_readback :: proc(state: rawptr) -> Ees_Relay_Readback {
	if state == nil do return {}
	s := (^Ees_Relay_State)(state)
	return {
		draft = s.draft, ticket = s.draft_ticket, digest = s.draft_digest,
		connected = s.session.connected, terminal = s.session.terminal, notice = s.session.notice,
		recovered_promotion = s.recovered_promotion, needs_reopen = s.needs_reopen, test = s.test,
	}
}

ees_relay_test_arm_commit :: proc(state: rawptr, op: Ees_Relay_Transaction, key: hook.Replay_Key, cut: Ees_Publication_Cut) {
	(^Ees_Relay_State)(state).test.commit = {op = op, key = key, cut = cut}
}

ees_relay_test_arm_canonical :: proc(state: rawptr, key: hook.Replay_Key) {
	(^Ees_Relay_State)(state).test.canonical = {key = key}
}


@(private)
ees_relay_test_seed_quota :: proc(state: rawptr, expire: bool) -> bool {
	db := ees_relay_db_open((^Ees_Relay_State)(state))
	if db == nil do return false
	sql := cstring("UPDATE replay SET expires=1 WHERE key LIKE 'seed-%'")
	if !expire {
		sql = "WITH RECURSIVE seed(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM seed WHERE n<100000) INSERT INTO replay SELECT 'seed-'||n,printf('%064d',n),printf('%064d',n),9223372036854775807 FROM seed"
	}
	ok := relay_exec(db, sql) == 0
	return relay_sql_close(db) == 0 && ok
}

@(private)
ees_relay_test_replay_count_is :: proc(state: rawptr, count: i64) -> bool {
	db := ees_relay_db_open((^Ees_Relay_State)(state))
	if db == nil do return false
	ok := relay_expect_int(db, "SELECT count(*) FROM replay", count)
	return relay_sql_close(db) == 0 && ok
}

@(private = "file")
inboxproof_owner_store_key :: proc(store: ^Ees_Source_Store) -> (key: [64]u8) {
	copy(key[:], store.key[:64])
	return
}

@(test)
inboxproof_owner_checkpoint_publication_images :: proc(t: ^testing.T) {
	for cut in ([]Ees_Publication_Cut{.Old, .New}) {
		box: Ees_Box
		if !ees_box_open(t, &box) do return
		defer ees_box_close(&box)
		a := virtual.arena_allocator(&box.arena)
		host := Ees_Sources{dir = box.config.root_fd, allocator = context.allocator}
		reader := Ees_Reader{binding = {id = "hook"}, store = {lock = -1, binding = evs.digest_fields({"owner-cut"})}}
		defer {
			if reader.store.lock >= 0 do testing.expect(t, posix.close(posix.FD(reader.store.lock)) == .OK)
			delete(reader.store.data, host.allocator)
		}
		if !testing.expect(t, ees_checkpoint_open(&host, &reader, a)) do return
		old := Ees_Checkpoint{position = {generation = 1, inventory = "[]"}}
		next := Ees_Checkpoint{position = {generation = 2, inventory = "[]"}}
		if !testing.expect(t, ees_source_save(&host, &reader, old, a)) do return
		before, _, read := ees_source_snapshot(host.dir, cstring(&reader.store.key[0]), a)
		if !testing.expect(t, read) do return
		reader.store.test_publication = {op = .Promotion, key = inboxproof_owner_store_key(&reader.store), cut = cut}
		if !testing.expect(t, ees_source_save(&host, &reader, old, a) && reader.store.test_publication.hits == 0) do return
		if !testing.expect(t, !ees_source_save(&host, &reader, next, a, .Promotion)) do return
		testing.expect(t, reader.disabled && reader.store.publication_failed &&
			reader.store.test_publication.hits == 1 && !ees_checkpoint_current(&reader.store))
		_, cached := ees_checkpoint(&reader.store, a)
		testing.expect(t, !cached && !ees_source_save(&host, &reader, next, a, .Promotion))

		after, _, present := ees_source_snapshot(host.dir, cstring(&reader.store.key[0]), a)
		if !testing.expect(t, present && (string(before) == string(after)) == (cut == .Old)) do return
		dir_fd := posix.openat(posix.FD(host.dir), ".", {.DIRECTORY, .CLOEXEC}, {})
		if !testing.expect(t, dir_fd >= 0) do return
		stream := posix.fdopendir(dir_fd)
		if stream == nil {
			testing.expect(t, posix.close(dir_fd) == .OK)
			testing.expect(t, false, "open checkpoint directory")
			return
		}
		for {
			posix.set_errno(.NONE)
			entry := posix.readdir(stream)
			if entry == nil {
				testing.expect_value(t, posix.errno(), posix.Errno.NONE)
				break
			}
			testing.expect(t, !strings.has_prefix(string(cstring(&entry.d_name[0])), ".tmp-"))
		}
		testing.expect(t, posix.closedir(stream) == .OK)

		snapshot_host := Ees_Sources{dir = host.dir, allocator = a, read_only = true}
		snapshot := Ees_Reader{binding = reader.binding, store = {lock = -1, binding = reader.store.binding}}
		if !testing.expect(t, ees_checkpoint_open(&snapshot_host, &snapshot, a)) do return
		cp, decoded := ees_checkpoint(&snapshot.store, a)
		testing.expect(t, decoded && cp.position == (old.position if cut == .Old else next.position))
		testing.expect_value(t, string(snapshot.store.data), string(after))
	}
}

@(test)
inboxproof_owner_projection_sync_images :: proc(t: ^testing.T) {
	for want in ([]Ees_Done{.Log_Failed, .Torn, .Cut_Unconfirmed, .Uncertain}) {
		box: Ees_Box
		if !ees_box_open(t, &box) do return
		defer ees_box_close(&box)
		a := virtual.arena_allocator(&box.arena)
		guard: Ees_Guard
		_ = ees_guard_init(&guard, a)
		root := box.config.root_fd
		log := Ees_Log{fd = -1}
		defer testing.expect(t, ees_log_close(&log))
		if !testing.expect_value(t, ees_log_open(&log, root, true, .Serve, &box.run.agents, &guard, try_once = true), Ees_Done.Ok) do return
		id: rh.Inbound_ID
		copy(id.value[:], "session-11111111111111111111111111111111")
		session := rh.inbound_session_id(&id)
		digest := evs.receipt_id("hook", "event", "r1")
		// Receipt equality after reopen uses the canonical envelope from ingress.
		envelope, rendered := evs.source_envelope("hook", "event", 1, "{}", a)
		if !testing.expect(t, rendered) do return
		receipt := evs.Receipt{source_id = "hook", event_id = "event", rule_id = "r1", receipt_id = string(digest[:]),
			envelope = envelope}
		head := Ees_Reply_Head{run = &box.run}
		job := Ees_Reply_Run{head = &head, log = &log, guard = &guard, receipt = receipt}
		fault := Ees_Faults{fail_append = 1}
		if want == .Uncertain {
			log.test_projection = {receipt_id = receipt.receipt_id, sync = .Directory}
		} else {
			fault.short, fault.error = 17, .ENOSPC
			fault.truncate, fault.sync = want == .Torn, want == .Cut_Unconfirmed
			log.fault = &fault
		}
		_, got := ees_reply_write_projection(&job, id, a)
		if !testing.expect_value(t, got, want) do return
		if want == .Uncertain {
			testing.expect_value(t, log.test_projection.hits, 1)
		} else {
			testing.expect(t, fault.short_writes == 1 && fault.write_errors == 1 && fault.cuts == 1)
			testing.expect_value(t, fault.failed_syncs, 1 if want == .Cut_Unconfirmed else 0)
		}
		if !testing.expect(t, ees_log_close(&log)) do return
		raw, _, present := ees_source_snapshot(root, EES_LOG_NAME, a)
		if !testing.expect(t, present) do return
		#partial switch want {
		case .Torn: testing.expect_value(t, len(raw), 17)
		case .Uncertain: testing.expect(t, strings.contains(string(raw), session) && raw[len(raw)-1] == '\n')
		case: testing.expect_value(t, len(raw), 0)
		}
		if want != .Uncertain do continue
		log = {fd = -1}
		if !testing.expect_value(t, ees_log_open(&log, root, true, .Serve, &box.run.agents, &guard, existing_only = true, try_once = true), Ees_Done.Ok) do return
		if !testing.expect(t, len(log.receipts) == 1 && !log.needs_lf && guard.failures == 0) do return
		prior := log.receipts[0]
		testing.expect_value(t, evs.receipt_key(prior), evs.receipt_key(receipt))
		testing.expect_value(t, prior.receipt_id, receipt.receipt_id)
		testing.expect_value(t, prior.envelope, receipt.envelope)
		testing.expect_value(t, prior.detail, session)
		log.test_projection = {receipt_id = receipt.receipt_id, sync = .Reuse_Log}
		_, refused := ees_reply_write_projection(&job, id, a)
		testing.expect(t, refused == .Unrecorded && log.test_projection.hits == 1)
		refused_raw, _, refused_present := ees_source_snapshot(root, EES_LOG_NAME, a)
		testing.expect(t, refused_present && string(refused_raw) == string(raw))
		recovered, reused := ees_reply_write_projection(&job, id, a)
		if !testing.expect_value(t, reused, Ees_Done.Ok) do return
		testing.expect_value(t, log.test_projection.hits, 1)
		testing.expect_value(t, recovered.detail, session)
		testing.expect(t, log.fd < 0)
		again, _, unchanged := ees_source_snapshot(root, EES_LOG_NAME, a)
		testing.expect(t, unchanged && string(again) == string(raw))
	}
}

@(test)
inboxproof_owner_projection_refuses_changed_evidence :: proc(t: ^testing.T) {
	box: Ees_Box
	if !ees_box_open(t, &box) do return
	defer ees_box_close(&box)
	a := virtual.arena_allocator(&box.arena)
	guard: Ees_Guard
	_ = ees_guard_init(&guard, a)
	root := box.config.root_fd
	log := Ees_Log{fd = -1}
	defer testing.expect(t, ees_log_close(&log))
	if !testing.expect_value(t, ees_log_open(&log, root, true, .Serve, &box.run.agents, &guard, try_once = true), Ees_Done.Ok) do return

	id: rh.Inbound_ID
	copy(id.value[:], "session-11111111111111111111111111111111")
	digest := evs.receipt_id("hook", "event", "r1")
	envelope, rendered := evs.source_envelope("hook", "event", 1, "{}", a)
	if !testing.expect(t, rendered) do return
	receipt := evs.Receipt{source_id = "hook", event_id = "event", rule_id = "r1",
		receipt_id = string(digest[:]), envelope = envelope}
	head := Ees_Reply_Head{run = &box.run}
	job := Ees_Reply_Run{head = &head, log = &log, guard = &guard, receipt = receipt}
	if _, written := ees_reply_write_projection(&job, id, a); !testing.expect_value(t, written, Ees_Done.Ok) do return
	raw, _, present := ees_source_snapshot(root, EES_LOG_NAME, a)
	if !testing.expect(t, present) do return
	if !testing.expect_value(t, ees_log_open(&log, root, true, .Serve, &box.run.agents, &guard, existing_only = true, try_once = true), Ees_Done.Ok) do return

	log.test_projection = {receipt_id = receipt.receipt_id, sync = .Reuse_Log}
	Evidence :: enum { Envelope, Source, Session }
	for change in Evidence {
		job.receipt = receipt
		wanted := id
		switch change {
		case .Envelope:
			job.receipt.envelope, rendered = evs.source_envelope("hook", "event", 1, `{"changed":true}`, a)
		case .Source:
			// Keep the receipt ID and canonical envelope to isolate the key check.
			job.receipt.source_id = "other"
		case .Session:
			wanted.value[len(wanted.value)-1] = '2'
		}
		if !testing.expect(t, rendered) do return
		_, refused := ees_reply_write_projection(&job, wanted, a)
		if !testing.expect(t, refused == .Unrecorded, fmt.tprintf("changed %v: got %v", change, refused)) do return
		testing.expect_value(t, log.test_projection.hits, 0)
		again, _, read := ees_source_snapshot(root, EES_LOG_NAME, a)
		testing.expect(t, read && string(again) == string(raw))
	}
}

when NOKO_INBOXPROOF {
	@(private = "file")
	inboxproof_owner_exchange :: proc(p: ^Relay_Proof) -> (evs.Remote_Request, evs.Remote_Observation, bool) {
		if !p.reader.remote.opened && !relay_proof_open(p) do return {}, {}, false
		r := &p.reader.remote
		cp, valid := ees_checkpoint(&p.reader.store, p.a)
		if !valid do return {}, {}, false
		r.attempt += 1
		request := ees_remote_request(&p.server.sources, p.reader, &cp, p.a)
		hello := r.driver.exchange(r.driver.user, request)
		p.tls_active = hello.result == .Continue
		if !p.tls_active || !relay_proof_control(p, "Original") do return {}, {}, false
		page := r.driver.exchange(r.driver.user, request)
		return request, page, page.result == .Page && len(page.events) == 1 && page.ticket == request.ticket
	}

	@(private = "file")
	inboxproof_owner_collision :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		req, page, exchanged := inboxproof_owner_exchange(p)
		if !exchanged do return false
		draft := ees_relay_test_readback(req.state).draft
		key := hook.replay_key_view(&draft.key)
		signed, canonical := evs.digest_text(draft.signed), evs.digest_text(draft.canonical)
		bad :: "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
		if key != "signed-one" || string(signed[:]) == bad || string(canonical[:]) == bad do return false
		x := bad if mode == "signed" || mode == "both" else string(signed[:])
		y := bad if mode == "canonical" || mode == "both" else string(canonical[:])
		seed, err := strings.clone_to_cstring(fmt.tprintf(
			"INSERT INTO replay VALUES ('signed-one','%s','%s',2000000600),('aged','%s','%s',1)", x, y, bad, bad), p.a)
		if err != nil do return false
		db: rawptr
		if inboxproof_sql_open(p.db, &db, 2, nil) != 0 {
			if db != nil do testing.expect(p.t, inboxproof_sql_close(db) == 0)
			return false
		}
		defer testing.expect(p.t, inboxproof_sql_close(db) == 0)
		if inboxproof_sql_exec(db, seed, nil, nil, nil) != 0 do return false
		expected_row, row_err := strings.clone_to_cstring(fmt.tprintf(
			"SELECT count(*) FROM replay WHERE key='signed-one' AND signed='%s' AND canonical='%s' AND expires=2000000600", x, y), p.a)
		if row_err != nil do return false
		p.seconds = INBOXPROOF_RELAY_BASE + 600
		if mode == "fault" {
			ees_relay_test_arm_canonical(req.state, draft.key)
			changed := req
			changed.ticket.attempt += 1
			if !testing.expect(p.t, ees_relay_prepare(req.state, changed, page) == .Denied &&
				ees_relay_test_readback(req.state).test.canonical.hits == 0) {
			return false
		}
		}
		got := ees_relay_prepare(req.state, req, page)
		actual := ees_relay_test_readback(req.state)
		if mode == "fault" {
			if !testing.expect(p.t, actual.test.canonical.hits == 1 && actual.test.canonical.retained_signed == signed &&
				actual.test.canonical.offered_signed == signed && actual.test.canonical.retained_canonical == canonical &&
				actual.test.canonical.offered_canonical == canonical && actual.draft == draft) {
			return false
		}
			if !testing.expect_value(p.t, ees_relay_prepare(req.state, req, page), Ees_Relay_Prepare.Duplicate) do return false
			testing.expect_value(p.t, ees_relay_test_readback(req.state).test.canonical.hits, 1)
		}
		return testing.expect(p.t, got == (.Duplicate if mode == "equal" else .Denied) &&
			actual.test.prepare_clock_reads == 1 && actual.test.prepare_seconds == p.seconds &&
			(actual.draft.key.len == 0) == (mode == "equal") &&
			inboxproof_sql_count_is(db, expected_row, 1) &&
			inboxproof_sql_count_is(db, "SELECT count(*) FROM replay WHERE key='aged' AND expires=1", 1) &&
			inboxproof_sql_count_is(db, "SELECT count(*) FROM pending", 0) &&
			inboxproof_sql_count_is(db, "SELECT count(*) FROM replay", 2))
	}

	@(test)
	inboxproof_owner_retained_digest_comparisons :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		for mode in ([]string{"equal", "signed", "canonical", "both", "fault"}) {
			if !testing.expect(t, relay_proof_fixture(t, "relay/owner-digests", virtual.arena_allocator(&arena),
				inboxproof_owner_collision, mutant = mode), mode) {
				return
			}
		}
	}

	@(private = "file")
	inboxproof_owner_recovered :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		host, reader := &p.server.sources, p.reader
		req, original, exchanged := inboxproof_owner_exchange(p)
		if !exchanged || ees_relay_prepare_owner(host, reader, req, original) != .Publish do return false
		cp, valid := ees_checkpoint_disk(&reader.store, p.a)
		if !valid do return false

		recovery, opened := ees_relay_open({descriptor = req.descriptor, binding = req.ticket.binding, instance = p.instance,
			base_fd = host.remote.base_fd, store = &reader.store, test = p.setup, test_seconds = &p.seconds}, context.allocator)
		if !opened do return false
		defer testing.expect(p.t, reader.remote.driver.close(recovery))
		req.state = recovery
		actual := ees_remote_recover_owner(host, reader, req)
		if !testing.expect(p.t, actual.result == .Page && len(actual.events) == 1 &&
			actual.events[0] == original.events[0] && actual.token == original.token) {
			return false
		}
		actual_event := [1]evs.Remote_Event{actual.events[0]}
		actual.events = actual_event[:]
		switch mode {
		case "ticket": actual.ticket.attempt += 1
		case "envelope": actual_event[0].envelope = "{}"
		case "route": actual_event[0].route = {"different", "message"}
		case "token": actual.token = "relay:different"
		}
		envelopes := [1]string{original.events[0].envelope}
		routes := [1]evs.Remote_Route{original.events[0].route}
		before := evs.digest_bytes(reader.store.data)
		accepted := ees_remote_candidate_from_recovery(host, reader, &cp, req, actual, original.token, envelopes[:], routes[:], p.a)
		if mode != "exact" {
			return testing.expect(p.t, !accepted && reader.disabled && ees_checkpoint_current(&reader.store) &&
				evs.digest_bytes(reader.store.data) == before && cp.batch == "")
		}
		if !accepted || !ees_source_save(host, reader, cp, p.a, .Candidate) do return false
		disk, read := ees_checkpoint_disk(&reader.store, p.a)
		if !read do return false
		ees_remote_verify_recovered(host, reader, &disk, req, actual, p.a)
		return testing.expect(p.t, reader.remote.recovered && disk.remote_position == req.ticket.predecessor &&
			disk.remote_candidate.token == original.token && len(disk.events) == 1 && disk.events[0] == envelopes[0])
	}

	@(test)
	inboxproof_owner_recovered_page_exact :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		for mode in ([]string{"exact", "ticket", "envelope", "route", "token"}) {
			if !testing.expect(t, relay_proof_fixture(t, "relay/owner-recovery", virtual.arena_allocator(&arena),
				inboxproof_owner_recovered, mutant = mode), mode) {
				return
			}
		}
	}
}

when NOKO_INBOXPROOF {
	@(private = "file")
	inboxproof_owner_seen_fixture :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		host, reader := &p.server.sources, p.reader
		req, original, exchanged := inboxproof_owner_exchange(p)
		if !exchanged do return false
		delivery := ees_relay_test_readback(req.state).draft.key
		if ees_relay_prepare_owner(host, reader, req, original) != .Publish do return false
		cp, valid := ees_checkpoint_disk(&reader.store, p.a)
		if !valid do return false
		page := ees_remote_recover_owner(host, reader, req)
		envelopes := [1]string{original.events[0].envelope}
		routes := [1]evs.Remote_Route{original.events[0].route}
		if !ees_remote_candidate_from_recovery(host, reader, &cp, req, page, original.token, envelopes[:], routes[:], p.a) ||
		   !ees_source_save(host, reader, cp, p.a, .Candidate) {
			return false
		}

		doc := evs.parse(transmute([]u8)envelopes[0], p.a, evs.MAX_CONFIG_DEPTH-1) or_return
		head := evs.envelope_full(&doc) or_return
		if !inboxproof_owner_receipt(p, &cp, head, envelopes[0]) do return false
		receipt_id := evs.receipt_id(head.source_id, head.event_id, "relay-rule")
		items := [1]Ees_Item{{receipt = {source_id = head.source_id, event_id = head.event_id, rule_id = "relay-rule",
			receipt_id = string(receipt_id[:]), envelope = envelopes[0], outcome = .Skipped}}}
		key := ees_remote_event_key(reader, head.event_id)
		leaf: [65]u8
		copy(leaf[:], key[:])

		// First fail before publishing the exact seen leaf, then lose its
		// durability acknowledgement after rename. Both leave the index armed.
		for cut in ([]Ees_Publication_Cut{.Old, .New}) {
			reader.store.test_publication = {op = .Seen_Leaf, key = key, cut = cut}
			got := ees_remote_witness(host, reader, &cp, head, items[:], p.a)
			if !testing.expect(p.t, got == .Uncertain && reader.disabled && reader.store.test_publication.hits == 1) do return false
			_, _, present := ees_source_snapshot(reader.remote.seen_dir, cstring(&leaf[0]), p.a)
			if !testing.expect_value(p.t, present, cut == .New) do return false
			if !inboxproof_owner_reopen(p, &cp) || !cp.armed || cp.head != 0 || cp.seen_count != 0 do return false
		}
		before, _, present := ees_source_snapshot(reader.remote.seen_dir, cstring(&leaf[0]), p.a)
		if !present do return false
		reader.store.test_publication = {op = .Seen_Resync, key = key, cut = .New}
		if !testing.expect(p.t, ees_remote_witness(host, reader, &cp, head, items[:], p.a) == .Uncertain &&
			reader.disabled && reader.store.test_publication.hits == 1) {
			return false
		}
		if !inboxproof_owner_reopen(p, &cp) || !cp.armed || cp.seen_count != 0 do return false

		// The frozen seen/New row reaches a synced leaf, then refuses the
		// independent index publication before its rename.
		reader.store.test_publication = {op = .Seen_Index, key = inboxproof_owner_store_key(&reader.store), cut = .Old}
		if !inboxproof_owner_drain(p, &cp, head, items[:]) do return false
		if !testing.expect(p.t, !ees_source_save(host, reader, cp, p.a, .Seen_Index) &&
			reader.disabled && reader.remote.seen == nil && reader.store.test_publication.hits == 1) {
			return false
		}
		if !inboxproof_owner_reopen(p, &cp) || !cp.armed || cp.seen_count != 0 do return false
		after, _, unchanged := ees_source_snapshot(reader.remote.seen_dir, cstring(&leaf[0]), p.a)
		if !testing.expect(p.t, unchanged && string(after) == string(before)) do return false
		if !inboxproof_owner_drain(p, &cp, head, items[:]) || !ees_source_save(host, reader, cp, p.a, .Seen_Index) do return false
		if !inboxproof_owner_reopen(p, &cp) || cp.armed || cp.head != 1 || cp.seen_count != 1 ||
		   !ees_remote_all_seen(reader, &cp, p.a) {
			return false
		}
		page_to_check := cp
		page_to_check.head = 0
		indexed: bool
		if !testing.expect(p.t, ees_remote_check_page_log(&p.server, reader, &page_to_check, p.a, &indexed) == .Ok && indexed) do return false

		// Publish the witnessed successor separately from cleanup, then use
		// the actual reopened position to target the pending deletion.
		stale_req, stale_page, observed := inboxproof_owner_exchange(p)
		if !observed do return false
		stale := ees_relay_test_readback(stale_req.state)
		successor := Ees_Checkpoint{remote_position = cp.remote_candidate, credentials = cp.credentials,
			seen_count = cp.seen_count, seen_key = cp.seen_key, seen_chain = cp.seen_chain}
		if !ees_source_save(host, reader, successor, p.a, .Promotion) ||
		   !testing.expect_value(p.t, ees_relay_prepare_owner(host, reader, stale_req, stale_page), Ees_Relay_Prepare.Denied) {
			return false
		}
		refused := ees_relay_test_readback(stale_req.state)
		if !testing.expect(p.t, stale.draft.key.len != 0 && refused.draft == stale.draft && refused.ticket == stale.ticket &&
			refused.test.prepare_calls == stale.test.prepare_calls && refused.test.prepare_clock_reads == stale.test.prepare_clock_reads) {
			return false
		}
		if !inboxproof_owner_reopen(p, &cp) do return false
		current := ees_remote_request(host, reader, &cp, p.a)
		out := ees_relay_recover_owner(host, reader, current)
		if !testing.expect(p.t, out.result == .Idle && ees_relay_recovered_promotion(current.state)) do return false
		cut := Ees_Publication_Cut.Old if mode == "old" else Ees_Publication_Cut.New
		ees_relay_test_arm_commit(current.state, .Settled, delivery, cut)
		if !testing.expect(p.t, !reader.remote.driver.settled(current.state, cp.remote_position)) do return false
		state := ees_relay_test_readback(current.state)
		if !testing.expect(p.t, state.test.commit.hits == 1 && state.needs_reopen &&
			state.recovered_promotion == (cut == .Old) &&
			ees_relay_recover_owner(host, reader, current).result == .Unknown) {
			return false
		}
		if !inboxproof_owner_reopen(p, &cp) do return false
		current = ees_remote_request(host, reader, &cp, p.a)
		return testing.expect(p.t, ees_relay_recover_owner(host, reader, current).result == .Idle &&
			ees_relay_recovered_promotion(current.state) == (cut == .Old) && ees_relay_test_replay_count_is(current.state, 1))
	}

	@(private = "file")
	inboxproof_owner_reopen :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint) -> bool {
		if !relay_proof_close(p) || !relay_proof_reload_owner(p) do return false
		p.reader.disabled = false
		if !relay_proof_open(p) do return false
		reopened := ees_checkpoint_disk(&p.reader.store, p.a) or_return
		cp^ = reopened
		return true
	}

	@(private = "file")
	inboxproof_owner_receipt :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint, head: evs.Envelope, wire: string) -> bool {
		guard: Ees_Guard
		_ = ees_guard_init(&guard, p.a)
		log := Ees_Log{fd = -1}
		defer testing.expect(p.t, ees_log_close(&log))
		if ees_log_open(&log, p.config.root_fd, true, .Serve, &p.server.run.agents, &guard, try_once = true) != .Ok do return false
		offer := Ees_Source_Offer{host = &p.server.sources, reader = p.reader, cp = cp, a = p.a}
		p.server.run.source_offer = &offer
		defer p.server.run.source_offer = nil
		if ees_remote_preflight(&p.server.run, &log, head, p.a) != .Ok do return false
		id := evs.receipt_id(head.source_id, head.event_id, "relay-rule")
		record := evs.Receipt{receipt_id = string(id[:]), event_id = head.event_id, rule_id = "relay-rule",
			source_id = head.source_id, envelope = wire, outcome = .Skipped}
		return ees_log_append(&log, &guard, record) == .Ok && ees_log_close(&log)
	}

	@(private = "file")
	inboxproof_owner_drain :: proc(p: ^Relay_Proof, cp: ^Ees_Checkpoint, head: evs.Envelope, items: []Ees_Item) -> bool {
		if ees_remote_witness(&p.server.sources, p.reader, cp, head, items, p.a) != .Ok do return false
		cp.head += 1
		cp.armed = false
		return true
	}

	@(test)
	inboxproof_owner_seen_and_cleanup_images :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		for mode in ([]string{"old", "new"}) {
			if !testing.expect(t, relay_proof_fixture(t, "relay/owner-seen", virtual.arena_allocator(&arena),
				inboxproof_owner_seen_fixture, mutant = mode), mode) {
				return
			}
		}
	}
}

when NOKO_INBOXPROOF {
	@(private = "file")
	inboxproof_owner_prepare_cut :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		host, reader := &p.server.sources, p.reader
		req, page, exchanged := inboxproof_owner_exchange(p)
		if !exchanged do return false
		draft := ees_relay_test_readback(req.state).draft
		cut := Ees_Publication_Cut.Old if mode == "old" else Ees_Publication_Cut.New
		ees_relay_test_arm_commit(req.state, .Prepare, draft.key, cut)
		if !testing.expect_value(p.t, ees_relay_prepare_owner(host, reader, req, page), Ees_Relay_Prepare.Unknown) do return false
		actual := ees_relay_test_readback(req.state)
		if !testing.expect(p.t, actual.test.commit.hits == 1 && actual.needs_reopen && actual.draft == draft &&
			reader.remote.driver.exchange(reader.remote.driver.user, req).result == .Denied &&
			ees_relay_recover_owner(host, reader, req).result == .Unknown) {
			return false
		}
		db: rawptr
		if inboxproof_sql_open(p.db, &db, 1, nil) != 0 {
			if db != nil do testing.expect(p.t, inboxproof_sql_close(db) == 0)
			return false
		}
		defer testing.expect(p.t, inboxproof_sql_close(db) == 0)
		count := i64(0 if cut == .Old else 1)
		if !testing.expect(p.t, inboxproof_sql_count_is(db, "SELECT count(*) FROM pending", count) &&
			inboxproof_sql_count_is(db, "SELECT count(*) FROM replay WHERE expires=2000000600", count)) {
			return false
		}
		cp: Ees_Checkpoint
		if !inboxproof_owner_reopen(p, &cp) do return false
		reopened := ees_remote_request(host, reader, &cp, p.a)
		p.seconds = INBOXPROOF_RELAY_BASE + 601
		got := ees_relay_recover_owner(host, reader, reopened)
		if cut == .Old do return testing.expect_value(p.t, got.result, evs.Remote_Result.Idle)
		return testing.expect(p.t, got.result == .Page && got.token == page.token &&
			len(got.events) == 1 && got.events[0] == page.events[0] &&
			ees_relay_test_readback(reopened.state).test.prepare_clock_reads == 0)
	}

	@(test)
	inboxproof_owner_prepare_images :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		for mode in ([]string{"old", "new"}) {
			if !testing.expect(t, relay_proof_fixture(t, "relay/owner-prepare", virtual.arena_allocator(&arena),
				inboxproof_owner_prepare_cut, mutant = mode), mode) {
				return
			}
		}
	}
}
