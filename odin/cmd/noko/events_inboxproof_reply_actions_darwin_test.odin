#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import "core:strings"
@(require) import rh "../../runhost"
@(require) import evs "../../eventsserve"

when NOKO_INBOXPROOF {
	@(private)
	inboxproof_reply_open_log :: proc(r: ^Inboxproof_Reply_Replay, log: ^Ees_Log, guard: ^Ees_Guard, writer := false) -> Ees_Done {
		_ = ees_guard_init(guard, r.a)
		return ees_log_open(log, r.cfg.root_fd, writer, .Serve, &r.server.run.agents, guard, existing_only = !writer, try_once = true)
	}

	@(private)
	inboxproof_reply_read_witness :: proc(r: ^Inboxproof_Reply_Replay, w: ^Ees_Reply_Witness) -> bool {
		return ees_reply_witness_read(&r.head, r.receipt, r.b.key, w, r.a) &&
			(!w.present || w.pending.witness == r.witness)
	}

	@(private = "file")
	inboxproof_reply_current :: proc(user: rawptr, b: rh.Inbound_Binding) -> bool {
		r := (^Inboxproof_Reply_Replay)(user)
		return b.environment == 1 && (r.cp.armed || b.key.receipt == "neighbor") &&
			ees_remote_recheck(&r.server.sources, r.reader, r.a)
	}

	@(private = "file")
	inboxproof_reply_progress :: proc(r: ^Inboxproof_Reply_Replay, w: ^Ees_Reply_Witness) -> Ees_Reply_Run {
		return {head = &r.head, binding = r.b, receipt = r.receipt, witness = w}
	}

	@(private)
	inboxproof_reply_raw_status :: proc(status: rh.Inbound_Status) -> string {
		return fmt.tprintf("%v", status)
	}

	@(private)
	inboxproof_reply_cli_status :: proc(status: rh.Inbound_Status) -> string {
		return fmt.tprintf("%v", ees_reply_status(status))
	}

	@(private = "file")
	inboxproof_reply_seed_room :: proc(r: ^Inboxproof_Reply_Replay, full: bool) -> bool {
		// Same legacy receipts used by runhost's quota test. Reconfigure only
		// fixture rows, keeping the current distinguished receipt untouched.
		distinguished := i64(0)
		query, query_err := strings.clone_to_cstring(fmt.tprintf(
			"SELECT count(*) FROM workflow_inbound_receipts WHERE (origin,workflow,receipt)=('%s','chat-test','%s')",
			r.b.key.origin, r.b.key.receipt), r.a)
		if query_err != nil do return false
		if inboxproof_sql_count_is(r.probe.db, query, 1) {
			distinguished = 1
		} else if !inboxproof_sql_count_is(r.probe.db, query, 0) {
			return false
		}
		limit := rh.INBOUND_CLAIM_LIMIT - (0 if full else 1) - distinguished
		cmd, err := strings.clone_to_cstring(fmt.tprintf(`
			BEGIN IMMEDIATE;
			DELETE FROM workflow_inbound_receipt_state WHERE workflow='legacy-workflow' AND CAST(substr(receipt,6) AS INTEGER)>%d;
			DELETE FROM workflow_inbound_receipts WHERE workflow='legacy-workflow' AND CAST(substr(receipt,6) AS INTEGER)>%d;
			WITH RECURSIVE seed(i) AS (
				SELECT 1 UNION ALL SELECT i+1 FROM seed WHERE i<%d
			) INSERT OR IGNORE INTO workflow_inbound_receipts
			SELECT '%s','legacy-workflow','seed-'||i FROM seed;
			INSERT OR IGNORE INTO workflow_inbound_receipt_state(origin,workflow,receipt,created_at,outcome)
			SELECT origin,workflow,receipt,0,'uncertain' FROM workflow_inbound_receipts WHERE workflow='legacy-workflow';
			COMMIT`, limit, limit, limit, r.b.key.origin), r.a)
		if err != nil do return false
		if inboxproof_sql_exec(r.probe.db, cmd, nil, nil, nil) != 0 do return false
		want := i64(rh.INBOUND_CLAIM_LIMIT) - (0 if full else 1)
		for table in ([]string{"workflow_inbound_receipts", "workflow_inbound_receipt_state"}) {
			check, check_err := strings.clone_to_cstring(fmt.tprintf("SELECT count(*) FROM %s WHERE origin='%s'",
				table, r.b.key.origin), r.a)
			if check_err != nil || !inboxproof_sql_count_is(r.probe.db, check, want) do return false
		}
		return true
	}

	@(private = "file")
	inboxproof_reply_clear_room :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		return inboxproof_sql_exec(r.probe.db, `BEGIN IMMEDIATE;
			DELETE FROM workflow_inbound_receipt_state WHERE workflow='legacy-workflow';
			DELETE FROM workflow_inbound_receipts WHERE workflow='legacy-workflow';
			COMMIT`, nil, nil, nil) == 0
	}

	@(private)
	inboxproof_reply_arm_commit :: proc(store: ^rh.Inbound_Store, target: rh.Inbound_Test_Transaction,
		key: rh.Inbound_Key, write: string) -> bool {
		if write != "Old" && write != "New" do return true
		return rh.inbound_test_fault_arm(store, target, key, .Old if write == "Old" else .New)
	}

	@(private)
	inboxproof_reply_commit_observed :: proc(store: ^rh.Inbound_Store, write: string, status: rh.Inbound_Status) -> bool {
		if write != "Old" && write != "New" do return true
		hit := rh.inbound_test_fault_read(store)
		rh.inbound_test_fault_clear(store)
		return status == .Unknown && hit == (rh.Inbound_Test_Commit_Result{1, true})
	}

	@(private = "file")
	Inboxproof_Reply_Admission :: struct {
		r: ^Inboxproof_Reply_Replay,
		job: Ees_Reply_Run,
	}

	@(private = "file")
	inboxproof_reply_admission_gate :: proc(admission: ^Inboxproof_Reply_Admission) -> rh.Inbound_Admission {
		return {admission,
			proc(user: rawptr, id: rh.Inbound_ID) -> rh.Inbound_Status {
				return ees_reply_reserve(&(^Inboxproof_Reply_Admission)(user).job, id)
			},
			proc(user: rawptr, binding: rh.Inbound_Binding) -> bool {
				return inboxproof_reply_current((^Inboxproof_Reply_Admission)(user).r, binding)
			}}
	}

	@(private = "file")
	inboxproof_reply_reserve_row :: proc(r: ^Inboxproof_Reply_Replay, who, evidence, write: string) -> (row_result: Inboxproof_Reply_Result, row_ok: bool) {
		actor := 0 if who == "A" else 1
		store := &r.stores[actor]
		binding := r.b
		before, observed := inboxproof_reply_observe(r)
		if !observed do return {}, false
		log: Ees_Log
		guard: Ees_Guard
		opened := inboxproof_reply_open_log(r, &log, &guard, true)
		defer testing_close_log(r, &log)
		admission := Inboxproof_Reply_Admission{r, {head = &r.head, binding = r.b, receipt = r.receipt, log = &log, guard = &guard}}
		gate := inboxproof_reply_admission_gate(&admission)
		if evidence == "Stale" {
			binding.environment = 2
			stale: rh.Inbound_Custody
			_, result := rh.inbound_admit(store, binding, gate, r.at, &stale)
			unowned := stale.store == nil
			return {inboxproof_reply_cli_status(result), {}}, rh.inbound_custody_close(&stale) && unowned
		}
		w: Ees_Reply_Witness
		if !inboxproof_reply_read_witness(r, &w) || !w.present do return {"Unrecorded", {}}, true
		_, found := rh.inbound_find_pending(store, w.pending)
		_, recorded, valid := ees_reply_prior(&log, r.receipt)
		if found == .No_Effect && (recorded || !valid || opened != .Ok) {
			_, result := ees_reply_dispatch(&r.head, {origin = r.b.key.origin, workflow = r.b.key.workflow}, &log, r.receipt, &guard, 1)
			return {fmt.tprintf("%v", result), {}}, true
		}
		if evidence == "Conflict" {
			if found == .No_Effect do return {"Unrecorded", {}}, true
			binding.account = "conflicting-account"
		}
		if found != .Duplicate && found != .No_Effect do return {}, false
		if write == "Quota" && !inboxproof_reply_seed_room(r, true) do return {}, false
		if write == "Busy" && !inboxproof_reply_hold(r, true) do return {}, false
		if !inboxproof_reply_arm_commit(store, .Admission, binding.key, write) do return {}, false
		image_before := inboxproof_reply_journal_image(r) or_return
		contender: rh.Inbound_Custody
		id, status := rh.inbound_admit(store, binding, gate, r.at, &contender)
		if status == .Committed {
			if r.custodies[actor].store != nil {
				_ = rh.inbound_custody_close(&contender)
				return {}, false
			}
			r.custodies[actor] = contender
			contender = {}
			r.ids[actor], r.admitted, r.probe.id = id, id, id
		}
		unowned := contender.store == nil
		closed := rh.inbound_custody_close(&contender)
		log_closed := ees_log_close(&log)
		if !inboxproof_reply_unhold(r) || !log_closed || !closed || !unowned ||
		   !inboxproof_reply_commit_observed(store, write, status) {
			return {}, false
		}
		if write == "Quota" && !inboxproof_reply_clear_room(r) do return {}, false
		after, read := inboxproof_reply_observe(r)
		if !read do return {}, false
		if found == .Duplicate {
			image_after := inboxproof_reply_journal_image(r) or_return
			exact := evidence == "Exact"
			expected_status := rh.Inbound_Status.Duplicate if exact else .Conflict
			expected_id := before.session if exact else rh.Inbound_ID{}
			if image_after != image_before || after != before || status != expected_status || id != expected_id do return {}, false
			if status == .Duplicate && r.custodies[1-actor].store != nil && r.rival == "" do r.rival = "Duplicate"
		}
		if status == .Unknown {
			if id != {} || after.owner != {} do return {}, false
			if write == "New" {
				if after.session == {} || after.claim != "Reserved" || after.generation != 1 || after.attempt != {} do return {}, false
				r.ids[actor], r.admitted, r.probe.id = after.session, after.session, after.session
			} else if after != before {
				return {}, false
			}
			r.blocked = "Admission"
		}
		#partial switch status {
		case .Committed, .Duplicate, .Conflict: return {inboxproof_reply_raw_status(status), id}, true
		case: return {inboxproof_reply_cli_status(status), id}, true
		}
	}

	@(private)
	inboxproof_reply_project_row :: proc(r: ^Inboxproof_Reply_Replay, write: string) -> (Inboxproof_Reply_Result, bool) {
		id, found := rh.inbound_find_pending(&r.stores[1], r.probe.pending)
		if found != .Duplicate do return {}, false
		log: Ees_Log
		guard: Ees_Guard
		opened := inboxproof_reply_open_log(r, &log, &guard, true)
		defer testing_close_log(r, &log)
		if opened != .Ok do return {fmt.tprintf("%v", opened), id}, true
		w: Ees_Reply_Witness
		if !inboxproof_reply_read_witness(r, &w) || !w.present do return {}, false
		job := inboxproof_reply_progress(r, &w)
		job.log, job.guard = &log, &guard
		had_owner := inboxproof_reply_owner(r) != nil
		fault := Ees_Faults{fail_append = 1}
		switch write {
		case "Append": fault.sync = true
		case "Torn", "Cut", "CutUnknown":
			receipt := r.receipt
			receipt.outcome, receipt.agent_access, receipt.detail = .Dispatched, .None, rh.inbound_session_id(&id)
			if ees_log_line(&log, &guard, receipt) != .Ok || len(log.line.bytes) < 2 do return {}, false
			fault.short, fault.error = len(log.line.bytes)-2, .ENOSPC
			fault.truncate, fault.sync = write == "Torn", write == "CutUnknown"
		case "SyncUnknown":
			log.test_projection = {receipt_id = r.receipt.receipt_id, sync = .Directory}
		case "ReuseUnknown":
			log.test_projection = {receipt_id = r.receipt.receipt_id, sync = .Reuse_Log}
		}
		log.fault = &fault
		receipt, result := ees_reply_write_projection(&job, id, r.a)
		hits := log.test_projection.hits
		log.fault = nil
		// Projection closes on success. Close explicitly before inspecting any
		// surviving bytes through the independent reader.
		if !ees_log_close(&log) do return {}, false
		image: Inboxproof_Reply_Actual
		if write == "Torn" do r.projected = id
		if !inboxproof_reply_observe_log(r, &image, r.a) do return {}, false
		switch write {
		case "Append":
			if result != .Uncertain || fault.appends != 1 || fault.failed_syncs != 1 ||
			   image.log != "Unsynced" || image.log_id != id {
				return {}, false
			}
		case "Torn", "Cut", "CutUnknown":
			want := Ees_Done.Torn if write == "Torn" else .Cut_Unconfirmed if write == "CutUnknown" else .Log_Failed
			if result != want || fault.appends != 1 || fault.short_writes != 1 || fault.write_errors != 1 ||
			   fault.cuts != 1 || fault.failed_syncs != (1 if write == "CutUnknown" else 0) ||
			   image.log != ("Torn" if write == "Torn" else "Absent") ||
			   image.log_id != (id if write == "Torn" else {}) {
				return {}, false
			}
		case "SyncUnknown":
			if result != .Uncertain || hits != 1 ||
			   image.log_id != id || image.log == "Torn" {
				return {}, false
			}
			// This cut follows the file sync on an existing log inode. The
			// model compares the surviving image, with authority blocked.
			for &custody in r.custodies {
				if !rh.inbound_custody_close(&custody) do return {}, false
			}
			r.blocked = "Storage"
		case "ReuseUnknown":
			if result != .Unrecorded || hits != 1 || fault.appends != 0 ||
			   image.log_id != id {
				return {}, false
			}
		case "Sync", "Reuse":
			if result == .Ok && (image.log_id != id ||
				receipt.detail != rh.inbound_session_id(&id)) {
				return {}, false
			}
		}
		if result == .Ok || write == "SyncUnknown" {
			r.projected = id
			if !r.log_synced {
				r.log_synced = true
				r.projections += 1
				r.repaired = !had_owner
			}
		}

		return {fmt.tprintf("%v", result), id}, true
	}

	@(private = "file")
	testing_close_log :: proc(r: ^Inboxproof_Reply_Replay, log: ^Ees_Log) {
		inboxproof_reply_expect(r, ees_log_close(log), "close receipt log")
	}

	@(private = "file")
	inboxproof_reply_lookup_row :: proc(r: ^Inboxproof_Reply_Replay, evidence: string) -> (Inboxproof_Reply_Result, bool) {
		store := &r.stores[1]
		if !rh.inbound_close(store) || rh.inbound_open(store, r.cfg.root, r.cfg.root_fd) != .Committed do return {}, false
		before, observed := inboxproof_reply_observe(r)
		if !observed do return {}, false
		w: Ees_Reply_Witness
		exact := inboxproof_reply_read_witness(r, &w)
		pending := w.pending
		if evidence == "Conflict" do pending.witness[0] = 'f' if pending.witness[0] != 'f' else 'e'
		id, found := rh.inbound_find_pending(store, pending)
		after, read := inboxproof_reply_observe(r)
		if !read || before != after do return {}, false
		if exact && evidence == "Exact" && (found == .Duplicate || found == .No_Effect) do r.blocked = ""
		if found == .Duplicate do return {"Duplicate", id}, true
		log: Ees_Log
		guard: Ees_Guard
		opened := inboxproof_reply_open_log(r, &log, &guard)
		defer testing_close_log(r, &log)
		_, recorded, valid := ees_reply_prior(&log, r.receipt)
		if !exact || evidence == "Conflict" || recorded || !valid || opened != .Ok do return {"Unrecorded", {}}, true
		return {inboxproof_reply_raw_status(found), {}}, true
	}

	@(private = "file")
	inboxproof_reply_recover_row :: proc(r: ^Inboxproof_Reply_Replay, evidence, write: string) -> (row_result: Inboxproof_Reply_Result, row_ok: bool) {
		w: Ees_Reply_Witness
		if !inboxproof_reply_read_witness(r, &w) || !w.present do return {"Unrecorded", {}}, true
		pending := w.pending
		if evidence == "Conflict" do pending.witness[0] = 'f' if pending.witness[0] != 'f' else 'e'
		store := &r.stores[1]
		id, found := rh.inbound_find_pending(store, pending)
		job := inboxproof_reply_progress(r, &w)
		if found != .Duplicate {
			log: Ees_Log
			guard: Ees_Guard
			opened := inboxproof_reply_open_log(r, &log, &guard)
			defer testing_close_log(r, &log)
			_, recorded, valid := ees_reply_prior(&log, r.receipt)
			if evidence != "Exact" || opened != .Ok || recorded || !valid || found == .Conflict do return {"Unrecorded", {}}, true
			return {inboxproof_reply_raw_status(found), {}}, true
		}
		if !ees_reply_projected_recovery(&job, pending.key, id, pending.witness) || !r.log_synced {
			log: Ees_Log
			guard: Ees_Guard
			opened := inboxproof_reply_open_log(r, &log, &guard)
			defer testing_close_log(r, &log)
			_, recorded, valid := ees_reply_prior(&log, r.receipt)
			return {"Unrecorded" if recorded || !valid || opened != .Ok else "Log_Failed", {}}, true
		}
		before := inboxproof_reply_journal_image(r) or_return
		if !inboxproof_reply_arm_commit(store, .Recovery, pending.key, write) do return {}, false
		status := rh.inbound_recover(store, id, pending, {&job, ees_reply_projected_recovery}, r.at)
		if !inboxproof_reply_commit_observed(store, write, status) do return {}, false
		if status == .Busy || write == "Old" {
			after := inboxproof_reply_journal_image(r) or_return
			if after != before do return {}, false
		}
		if status == .Busy {
			if r.rival == "Duplicate" do r.rival = "Busy"
			return {inboxproof_reply_cli_status(status), {}}, true
		}
		if status == .Unknown do r.blocked = "Storage"
		return {inboxproof_reply_cli_status(status), id}, true
	}

	@(private)
	inboxproof_reply_owner :: proc(r: ^Inboxproof_Reply_Replay) -> ^rh.Inbound_Custody {
		for &custody in r.custodies {
			if custody.store != nil do return &custody
		}
		return nil
	}

	@(private)
	Inboxproof_Reply_Progress :: struct {
		job: Ees_Reply_Run,
		synced, current: bool,
	}

	@(private)
	inboxproof_reply_progress_gate :: proc(p: ^Inboxproof_Reply_Progress) -> rh.Inbound_Progress {
		return {p,
			proc(user: rawptr, binding: rh.Inbound_Binding, id: rh.Inbound_ID) -> bool {
				p := (^Inboxproof_Reply_Progress)(user)
				return p.synced && ees_reply_projected_binding(&p.job, binding, id)
			},
			proc(user: rawptr, binding: rh.Inbound_Binding) -> bool {
				p := (^Inboxproof_Reply_Progress)(user)
				offer := p.job.head.run.source_offer
				return p.current && binding == p.job.binding && ees_remote_recheck(offer.host, offer.reader, offer.a)
			}}
	}

	@(private = "file")
	inboxproof_reply_progress_row :: proc(r: ^Inboxproof_Reply_Replay, op, evidence, write: string) -> (row_result: Inboxproof_Reply_Result, row_ok: bool) {
		custody := inboxproof_reply_owner(r)
		if custody == nil do return {}, false
		id := custody.id
		w: Ees_Reply_Witness
		if !inboxproof_reply_read_witness(r, &w) do return {}, false
		p := Inboxproof_Reply_Progress{inboxproof_reply_progress(r, &w), r.log_synced, evidence != "Stale"}
		if evidence == "Conflict" {
			p.job.receipt.envelope = evs.source_envelope("source", "e", 1, `{"changed":true}`, r.a) or_return
		}
		gate := inboxproof_reply_progress_gate(&p)
		store := custody.store
		target := rh.Inbound_Test_Transaction.Activation if op == "activate" else .Abandon
		if !inboxproof_reply_arm_commit(store, target, r.b.key, write) do return {}, false
		before := inboxproof_reply_journal_image(r) or_return
		status: rh.Inbound_Status
		if op == "activate" {
			status = rh.inbound_activate(custody, r.b, gate, r.at)
		} else {
			status = rh.inbound_abandon(custody, r.b, gate, r.at)
		}
		if !inboxproof_reply_commit_observed(store, write, status) do return {}, false
		if status == .Denied || write == "Old" {
			after := inboxproof_reply_journal_image(r) or_return
			if before != after do return {}, false
		}
		if status == .Committed && op == "activate" {
			recorded := rh.inbound_record(custody, r.b, {"data", "data", r.b.input, r.b.input}, "reply", r.at)
			return {inboxproof_reply_raw_status(status), id}, recorded == .Committed
		}
		if status == .Unknown || status == .No_Effect {
			if !rh.inbound_custody_close(custody) do return {}, false
			if status == .Unknown do r.blocked = "Storage"
		}
		return {inboxproof_reply_cli_status(status), id}, true
	}

	@(private = "file")
	inboxproof_reply_send_row :: proc(r: ^Inboxproof_Reply_Replay, op: string, args: [3]string) -> (row_result: Inboxproof_Reply_Result, row_ok: bool) {
		s := &r.send
		custody := inboxproof_reply_owner(r)
		if custody == nil do return {}, false
		id := custody.id
		switch op {
		case "fence":
			before := inboxproof_reply_journal_image(r) or_return
			if args[0] == "StepsOver" {
				result, parsed := inboxproof_reply_steps_over(r, id)
				after := inboxproof_reply_journal_image(r) or_return
				return result, parsed && before == after
			}
			status: rh.Inbound_Status
			if s.worker != nil {
				variable_ok: bool
				status, variable_ok = inboxproof_reply_repeat_send(r, custody, args[0])
				if !variable_ok do return {}, false
			} else {
				store := custody.store
				effect := inboxproof_reply_effect(r, args[0]) or_return
				if !inboxproof_reply_arm_commit(store, .Fence, r.b.key, args[1]) ||
				   !inboxproof_reply_start_send(r, custody, effect, args[0] != "Stale") {
					return {}, false
				}
				if s.point == .Fenced {
					return {"Committed", id}, args[1] == "Commit"
				}
				status = s.status
				if !inboxproof_reply_commit_observed(store, args[1], status) do return {}, false
			}
			if status == .Denied || status == .Conflict || args[1] == "Old" {
				after := inboxproof_reply_journal_image(r) or_return
				if before != after do return {}, false
			}
			if status == .Unknown {
				if !rh.inbound_custody_close(custody) do return {}, false
				r.blocked = "Storage"
			}
			return {inboxproof_reply_raw_status(status) if status == .Conflict else inboxproof_reply_cli_status(status), id}, true
		case "issue":
			if s.point != .Fenced do return {}, false
			s.current = args[0] == "Current"
			inboxproof_reply_send_next(s)
			if s.point == .Entered do return {"Entered", id}, !s.fault
			return {"Cancelled", id}, s.point == .Transport && !s.fault
		case "transport":
			if s.point != .Entered do return {}, false
			s.write = args[0] == "Current"
			inboxproof_reply_send_next(s)
			return {"Posted" if s.wrote else "Cancelled", id}, s.point == .Transport && !s.fault
		case "settle":
			if s.point != .Transport do return {}, false
			before := inboxproof_reply_journal_image(r) or_return
			store := custody.store
			if !inboxproof_reply_arm_commit(store, .Settlement, r.b.key, args[2]) do return {}, false
			s.observation = .Unknown
			switch args[0] {
			case "Confirmed": s.observation = .Confirmed
			case "Refused": s.observation = .Refused
			}
			s.stale = args[1] != "Exact"
			inboxproof_reply_send_next(s)
			status := s.status
			if !rh.inbound_custody_close(custody) || s.fault ||
			   !inboxproof_reply_commit_observed(store, args[2], status) {
				return {}, false
			}
			if args[2] == "Old" {
				after := inboxproof_reply_journal_image(r) or_return
				if after != before do return {}, false
			}
			if status == .Unknown do r.blocked = "Storage"
			return {inboxproof_reply_cli_status(status), id}, true
		}
		return {}, false
	}

	@(private)
	inboxproof_reply_apply :: proc(r: ^Inboxproof_Reply_Replay, op: string, args: [3]string) -> (row_result: Inboxproof_Reply_Result, row_ok: bool) {
		if !r.open && op != "reopen" do return {}, false
		if r.open && op == "reopen" do return {}, false
		if r.blocked != "" && op != "crash" && op != "reopen" &&
		   !(r.blocked == "Admission" && op == "lookup") {
			return {}, false
		}
		switch op {
		case "init": return {}, r.open
		case "arm": return inboxproof_reply_arm(r)
		case "witness":
			w: Ees_Reply_Witness
			if !inboxproof_reply_read_witness(r, &w) || w.present do return {}, false
			witness := r.witness
			if args[0] == "Conflict" do w.stamp[0] = 'f' if w.stamp[0] != 'f' else 'e'
			if !ees_reply_witness_write(&r.head, &w, witness, r.a) do return {"Uncertain", {}}, true
			w = {}
			return {"Ok" if inboxproof_reply_read_witness(r, &w) && w.present else "Uncertain", {}}, true
		case "reserve": return inboxproof_reply_reserve_row(r, args[0], args[1], args[2])
		case "lookup": return inboxproof_reply_lookup_row(r, args[0])
		case "project": return inboxproof_reply_project_row(r, args[0])
		case "activate", "abandon": return inboxproof_reply_progress_row(r, op, args[0], args[1])
		case "recover": return inboxproof_reply_recover_row(r, args[0], args[1])
		case "fence", "issue", "transport", "settle": return inboxproof_reply_send_row(r, op, args)
		case "crash": return inboxproof_reply_crash(r, args[0])
		case "reopen": return inboxproof_reply_reopen(r)
		case "seen": return inboxproof_reply_seen(r, args[0], args[1])
		case "save": return inboxproof_reply_save(r, args[0], args[1])
		case "prune":
			if !inboxproof_reply_seed_room(r, args[1] == "Full") do return {}, false
			at := r.at
			at.seconds += rh.INBOUND_RETENTION_SECONDS + (i64(-1) if args[0] == "Below" else i64(1) if args[0] == "Above" else 0)
			store := &r.stores[1]
			binding := inboxproof_reply_binding("neighbor")
			binding.key.origin = r.b.key.origin
			if !inboxproof_reply_arm_commit(store, .Admission, binding.key, args[2]) do return {}, false
			history := inboxproof_reply_journal_image(r, false) or_return
			slots := inboxproof_reply_journal_image(r) or_return
			neighbor: rh.Inbound_Custody
			_, status := rh.inbound_admit(store, binding,
				{r, inboxproof_reply_reserve, inboxproof_reply_current}, at, &neighbor)
			closed := rh.inbound_custody_close(&neighbor)
			if !closed || !inboxproof_reply_commit_observed(store, args[2], status) do return {}, false
			kept := inboxproof_reply_journal_image(r, false) or_return
			if kept != history do return {}, false
			if args[2] == "Old" || status == .Quota {
				restored := inboxproof_reply_journal_image(r) or_return
				if slots != restored do return {}, false
			}
			if !inboxproof_reply_clear_room(r) do return {}, false
			if status == .Unknown do r.blocked = "Storage"
			return {inboxproof_reply_raw_status(status) if status == .Committed else inboxproof_reply_cli_status(status), {}}, true
		}
		return {}, false
	}
}
