#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import "core:strings"
@(require) import rh "../../runhost"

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
		return inboxproof_sql_exec(r.probe.db, cmd, nil, nil, nil) == 0
	}

	@(private = "file")
	inboxproof_reply_clear_room :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		return inboxproof_sql_exec(r.probe.db, `BEGIN IMMEDIATE;
			DELETE FROM workflow_inbound_receipt_state WHERE workflow='legacy-workflow';
			DELETE FROM workflow_inbound_receipts WHERE workflow='legacy-workflow';
			COMMIT`, nil, nil, nil) == 0
	}

	@(private = "file")
	inboxproof_reply_reserve_row :: proc(r: ^Inboxproof_Reply_Replay, who, evidence, write: string) -> (Inboxproof_Reply_Result, bool) {
		actor := 0 if who == "A" else 1
		store := &r.stores[actor]
		binding := r.b
		if evidence == "Stale" {
			binding.environment = 2
			stale: rh.Inbound_Custody
			_, result := rh.inbound_admit(store, binding, {r, inboxproof_reply_reserve, inboxproof_reply_current}, r.at, &stale)
			unowned := stale.store == nil
			return {inboxproof_reply_cli_status(result), {}}, rh.inbound_custody_close(&stale) && unowned
		}
		w: Ees_Reply_Witness
		if !inboxproof_reply_read_witness(r, &w) || !w.present do return {"Unrecorded", {}}, true
		id, found := rh.inbound_find_pending(store, w.pending)
		log: Ees_Log
		guard: Ees_Guard
		opened := inboxproof_reply_open_log(r, &log, &guard, true)
		defer testing_close_log(r, &log)
		_, recorded, valid := ees_reply_prior(&log, r.receipt)
		if found == .No_Effect && (recorded || !valid || opened != .Ok) {
			_, result := ees_reply_dispatch(&r.head, {origin = r.b.key.origin, workflow = r.b.key.workflow}, &log, r.receipt, &guard, 1)
			return {fmt.tprintf("%v", result), {}}, true
		}
		if evidence == "Conflict" {
			if found == .No_Effect do return {"Unrecorded", {}}, true
			binding.account = "conflicting-account"
		}
		if found == .Duplicate && evidence == "Exact" {
			// A contender must enter the public admission path without
			// reusing the owner's custody object.
			rival: rh.Inbound_Custody
			same, status := rh.inbound_admit(store, binding, {r, inboxproof_reply_reserve, inboxproof_reply_current}, r.at, &rival)
			ok := rival.store == nil
			ok = rh.inbound_custody_close(&rival) && ok
			if status == .Duplicate && same == id && r.custodies[1-actor].store != nil && r.rival == "" do r.rival = "Duplicate"
			return {inboxproof_reply_raw_status(status), same}, ok
		}
		if write == "Quota" && !inboxproof_reply_seed_room(r, true) do return {}, false
		if (write == "Old" || write == "Busy") && !inboxproof_reply_hold(r, write == "Busy") do return {}, false
		status: rh.Inbound_Status
		id, status = rh.inbound_admit(store, binding, {r, inboxproof_reply_reserve, inboxproof_reply_current}, r.at, &r.custodies[actor])
		if !inboxproof_reply_unhold(r) do return {}, false
		if write == "Quota" && !inboxproof_reply_clear_room(r) do return {}, false
		if status == .Committed {
			r.ids[actor], r.admitted, r.probe.id = id, id, id
			if write == "New" {
				// Drop the successful reply at the caller boundary, retaining
				// the real committed image and discarding custody.
				if !rh.inbound_custody_close(&r.custodies[actor]) do return {}, false
				id, status = {}, .Unknown
			}
		}
		if status == .Unknown do r.blocked = "Admission"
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
		// Append and Torn use the production receipt writer's I/O faults.
		fault: Ees_Faults
		if write == "Append" || write == "Torn" {
			receipt := r.receipt
			receipt.outcome, receipt.agent_access, receipt.detail = .Dispatched, .None, rh.inbound_session_id(&id)
			fault = {fail_append = 1, sync = write == "Append"}
			if write == "Torn" {
				line := ees_log_line(&log, &guard, receipt)
				if line != .Ok || len(log.line.bytes) < 2 do return {}, false
				fault.short, fault.error, fault.truncate = len(log.line.bytes)-2, .ENOSPC, true
			}
			log.fault = &fault
			appended := ees_log_append(&log, &guard, receipt)
			if appended != .Uncertain && appended != .Torn do return {fmt.tprintf("%v", appended), id}, true
			r.projected = id
			return {fmt.tprintf("%v", ees_unsettled(appended, false)), id}, true
		}
		_, result := ees_reply_write_projection(&job, id, r.a)
		if result == .Ok {
			r.projected = id
			if !r.log_synced {
				r.log_synced = true
				r.projections += 1
				r.repaired = r.custodies[0].store == nil && r.custodies[1].store == nil
			}
			if write == "SyncUnknown" {
				for &custody in r.custodies {
					if !rh.inbound_custody_close(&custody) do return {}, false
				}
				r.blocked, result = "Storage", .Uncertain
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
		w: Ees_Reply_Witness
		exact := inboxproof_reply_read_witness(r, &w)
		pending := w.pending
		if evidence == "Conflict" do pending.witness[0] = 'f' if pending.witness[0] != 'f' else 'e'
		id, found := rh.inbound_find_pending(&r.stores[1], pending)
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
	inboxproof_reply_recover_row :: proc(r: ^Inboxproof_Reply_Replay, evidence, write: string) -> (Inboxproof_Reply_Result, bool) {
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
		if write == "Old" && !inboxproof_reply_hold(r, false) do return {}, false
		status := rh.inbound_recover(store, id, pending, {&job, ees_reply_projected_recovery}, r.at)
		if !inboxproof_reply_unhold(r) do return {}, false
		if status == .Busy {
			if r.rival == "Duplicate" do r.rival = "Busy"
			return {inboxproof_reply_cli_status(status), {}}, true
		}
		if write == "New" && ees_reply_status(status) == .Ok do status = .Unknown
		if status == .Unknown do r.blocked = "Storage"
		return {inboxproof_reply_cli_status(status), id}, true
	}

	@(private = "file")
	inboxproof_reply_owner :: proc(r: ^Inboxproof_Reply_Replay) -> ^rh.Inbound_Custody {
		for &custody in r.custodies {
			if custody.store != nil do return &custody
		}
		return nil
	}

	@(private = "file")
	inboxproof_reply_progress_row :: proc(r: ^Inboxproof_Reply_Replay, op, evidence, write: string) -> (Inboxproof_Reply_Result, bool) {
		custody := inboxproof_reply_owner(r)
		if custody == nil do return {}, false
		id := custody.id
		w: Ees_Reply_Witness
		if !inboxproof_reply_read_witness(r, &w) do return {}, false
		job := inboxproof_reply_progress(r, &w)
		if evidence == "Conflict" || !r.log_synced do job.receipt.envelope = "{}"
		if evidence == "Stale" do job.binding.environment = 2
		gate := rh.Inbound_Progress{&job, ees_reply_projected_binding,
			proc(user: rawptr, binding: rh.Inbound_Binding) -> bool {
				current := (^Ees_Reply_Run)(user)
				offer := current.head.run.source_offer
				return binding.environment == current.binding.environment &&
					ees_remote_recheck(offer.host, offer.reader, offer.a)
			}}
		if write == "Old" && !inboxproof_reply_hold(r, false) do return {}, false
		status: rh.Inbound_Status
		if op == "activate" {
			status = rh.inbound_activate(custody, r.b, gate, r.at)
		} else {
			status = rh.inbound_abandon(custody, r.b, gate, r.at)
		}
		if !inboxproof_reply_unhold(r) do return {}, false
		if status == .Committed && op == "activate" {
			if write == "Commit" {
				recorded := rh.inbound_record(custody, r.b, {"data", "data", r.b.input, r.b.input}, "reply", r.at)
				return {inboxproof_reply_raw_status(status), id}, recorded == .Committed
			}
			status = .Unknown
		}
		if write == "New" && status == .No_Effect do status = .Unknown
		if status == .Unknown || status == .No_Effect {
			if !rh.inbound_custody_close(custody) do return {}, false
			if status == .Unknown do r.blocked = "Storage"
		}
		return {inboxproof_reply_cli_status(status), id}, true
	}

	@(private = "file")
	inboxproof_reply_send_row :: proc(r: ^Inboxproof_Reply_Replay, op: string, args: [3]string) -> (Inboxproof_Reply_Result, bool) {
		s := &r.send
		custody := inboxproof_reply_owner(r)
		if custody == nil do return {}, false
		id := custody.id
		switch op {
		case "fence":
			if s.worker != nil {
				// A second attempt reaches the real fence with the first
				// call parked. It may not enter the transport callback.
				actual := rh.inbound_send(custody, r.b, s.effect, {nil,
					proc(_: rawptr, _: rh.Inbound_Binding) -> bool { return true },
					proc(_: rawptr, _: rh.Inbound_Ticket) -> rh.Inbound_Completion { return {} }, nil}, r.at)
				return {inboxproof_reply_raw_status(actual), id}, actual == .Conflict
			}
			if args[0] == "StepsOver" do return inboxproof_reply_steps_over(r, id)
			if !inboxproof_reply_start_send(r, custody, args[0], args[1] == "Old") do return {}, false
			if s.point == .Fenced {
				if args[1] == "Commit" do return {"Committed", id}, true
				if !inboxproof_reply_stop_send(r) || !rh.inbound_custody_close(custody) do return {}, false
				r.blocked = "Storage"
				return {"Uncertain", id}, true
			}
			if s.status == .Unknown {
				if !rh.inbound_custody_close(custody) do return {}, false
				r.blocked = "Storage"
				return {inboxproof_reply_cli_status(s.status), id}, true
			}
			status := inboxproof_reply_cli_status(s.status)
			if s.status == .Conflict do status = "Conflict"
			return {status, id}, true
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
			if args[2] == "Old" && !inboxproof_reply_hold(r, false) do return {}, false
			s.observation = .Unknown
			switch args[0] {
			case "Confirmed": s.observation = .Confirmed
			case "Refused": s.observation = .Refused
			}
			s.stale = args[1] != "Exact"
			inboxproof_reply_send_next(s)
			if !inboxproof_reply_unhold(r) || !rh.inbound_custody_close(custody) || s.fault do return {}, false
			status := s.status
			if args[2] == "New" && ees_reply_status(status) == .Ok do status = .Unknown
			if status == .Unknown do r.blocked = "Storage"
			return {inboxproof_reply_cli_status(status), id}, true
		}
		return {}, false
	}

	@(private)
	inboxproof_reply_apply :: proc(r: ^Inboxproof_Reply_Replay, op: string, args: [3]string) -> (Inboxproof_Reply_Result, bool) {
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
			if args[2] == "Old" && !inboxproof_reply_hold(r, false) do return {}, false
			neighbor: rh.Inbound_Custody
			_, status := rh.inbound_admit(&r.stores[1], inboxproof_reply_binding("neighbor"),
				{r, inboxproof_reply_reserve, inboxproof_reply_current}, at, &neighbor)
			closed := rh.inbound_custody_close(&neighbor)
			if !inboxproof_reply_unhold(r) || !closed || !inboxproof_reply_clear_room(r) do return {}, false
			if args[2] == "New" && status == .Committed do status = .Unknown
			if status == .Unknown do r.blocked = "Storage"
			return {inboxproof_reply_raw_status(status) if status == .Committed else inboxproof_reply_cli_status(status), {}}, true
		}
		return {}, false
	}
}
