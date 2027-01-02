#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import catalog "../../catalog"
@(require) import "core:mem/virtual"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import rh "../../runhost"
@(require) import task "../../taskcommand"
@(require) import evs "../../eventsserve"

when NOKO_INBOXPROOF {
	@(private = "file")
	inboxproof_native_row :: proc(r: ^Inboxproof_Reply_Replay, expected, op: string, first := "", second := "", third := "") -> bool {
		actual, ok := inboxproof_reply_apply(r, op, {first, second, third})
		return testing.expectf(r.t, ok && actual.result == expected, "%s(%s,%s,%s): expected %q got %q (row completed: %v)",
			op, first, second, third, expected, actual.result, ok)
	}

	@(private = "file")
	inboxproof_native_head :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		return inboxproof_native_row(r, "Ok", "arm") && inboxproof_native_row(r, "Ok", "witness", "Exact")
	}

	@(private = "file")
	inboxproof_native_project :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		return inboxproof_native_head(r) && inboxproof_native_row(r, "Committed", "reserve", "A", "Exact", "Commit") &&
			inboxproof_native_row(r, "Ok", "project", "Sync")
	}

	@(private = "file")
	inboxproof_native_restart :: proc(r: ^Inboxproof_Reply_Replay, expected: string, image := "Keep") -> bool {
		return inboxproof_native_row(r, "Closed", "crash", image) && inboxproof_native_row(r, expected, "reopen")
	}

	@(private = "file")
	inboxproof_native_check :: proc(t: ^testing.T, name: string, exercise: proc(^Inboxproof_Reply_Replay, rawptr) -> bool,
		user: rawptr = nil, platform: rh.Inbound_Platform = .Telegram, worker_catalog := false) -> bool {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return false
		defer virtual.arena_destroy(&arena)
		a := virtual.arena_allocator(&arena)
		return testing.expect(t, inboxproof_reply_fixture(t, name, a, platform, user, exercise, worker_catalog), name)
	}

	@(test)
	inboxproof_reply_native_admission_images :: proc(t: ^testing.T) {
		for &write in ([]string{"Old", "New"}) {
			if !inboxproof_native_check(t, "admission image", proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> bool {
				cut := (^string)(user)^
				if !inboxproof_native_head(r) ||
				   !inboxproof_native_row(r, "Stopped", "reserve", "A", "Stale", "Commit") ||
				   !inboxproof_native_row(r, "Uncertain", "reserve", "A", "Exact", cut) ||
				   !inboxproof_native_row(r, "Unrecorded", "lookup", "Conflict") {
					return false
				}
				if !inboxproof_native_row(r, "No_Effect" if cut == "Old" else "Duplicate", "lookup", "Exact") do return false
				image, ok := inboxproof_reply_observe(r)
				if !ok || image.owner != {} || image.attempt != {} || image.callbacks != 0 || image.posts != 0 do return false
				if cut == "New" {
					return image.session == r.admitted && image.claim == "Reserved" &&
						inboxproof_native_row(r, "Unrecorded", "recover", "Conflict", "Commit") &&
						inboxproof_native_row(r, "Ok", "project", "Sync") &&
						inboxproof_native_row(r, "Ok", "recover", "Exact", "Commit") &&
						inboxproof_native_restart(r, "No_Effect")
				}
				return image.session == {} && inboxproof_native_row(r, "Committed", "reserve", "A", "Exact", "Commit") &&
					inboxproof_native_row(r, "Duplicate", "reserve", "A", "Exact", "Commit") &&
					inboxproof_native_row(r, "Conflict", "reserve", "A", "Conflict", "Commit") &&
					inboxproof_native_row(r, "Duplicate", "reserve", "B", "Exact", "Commit") &&
					inboxproof_native_row(r, "Conflict", "reserve", "B", "Conflict", "Commit") &&
					inboxproof_native_row(r, "Ok", "project", "Sync") &&
					inboxproof_native_row(r, "Busy", "recover", "Exact", "Commit")
			}, &write) {
				return
			}
		}
	}

	@(test)
	inboxproof_reply_native_projection_images :: proc(t: ^testing.T) {
		for &cut in ([]string{"Torn", "Cut", "CutUnknown", "Append", "LoseAppend", "SyncUnknown", "MissingLF", "Session", "Envelope"}) {
			if !inboxproof_native_check(t, "projection image", inboxproof_native_projection_case, &cut) do return
		}
	}

	@(private = "file")
	inboxproof_native_projection_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> bool {
		cut := (^string)(user)^
		if !inboxproof_native_head(r) || !inboxproof_native_row(r, "Committed", "reserve", "A", "Exact", "Commit") do return false
		switch cut {
		case "Torn":
			_, code := ees_done_reason(ees_unsettled(.Torn, true))
			if code != "effect_unrecorded_log_damaged" do return false
			return inboxproof_native_row(r, "Torn", "project", cut) &&
				inboxproof_native_row(r, "Stopped", "activate", "Exact", "Commit") &&
				inboxproof_native_restart(r, "Log_Failed") &&
				inboxproof_native_row(r, "Log_Failed", "project", "Reuse") &&
				inboxproof_native_row(r, "Unrecorded", "seen", "Exact", "Commit")
		case "Cut", "CutUnknown":
			expected := "Log_Failed" if cut == "Cut" else "Cut_Unconfirmed"
			_, actual_code := ees_done_reason(ees_unsettled(.Failed if cut == "Cut" else .Cut_Unconfirmed, true))
			if actual_code != ("effect_unrecorded" if cut == "Cut" else "effect_unrecorded_recovery_unconfirmed") do return false
			return inboxproof_native_row(r, expected, "project", cut) && inboxproof_native_row(r, "Ok", "project", "Sync")
		case "Append", "LoseAppend", "SyncUnknown":
			if !inboxproof_native_row(r, "Uncertain", "project", "SyncUnknown" if cut == "SyncUnknown" else "Append") do return false
			raw, _, captured := ees_source_snapshot(r.cfg.root_fd, EES_LOG_NAME, r.a)
			if !captured || len(raw) == 0 || raw[len(raw)-1] != '\n' do return false
			if cut != "SyncUnknown" && !inboxproof_native_row(r, "Stopped", "activate", "Exact", "Commit") do return false
			if !inboxproof_native_restart(r, "Reserved", "LoseUnsynced" if cut == "LoseAppend" else "Keep") do return false
			if cut != "LoseAppend" && !inboxproof_native_row(r, "Unrecorded", "project", "ReuseUnknown") do return false
			if !inboxproof_native_row(r, "Ok", "project", "Reuse" if cut == "SyncUnknown" else "Sync") do return false
			again, _, read := ees_source_snapshot(r.cfg.root_fd, EES_LOG_NAME, r.a)
			return read && string(again) == string(raw) && r.projections == 1 &&
				inboxproof_native_row(r, "Ok", "recover", "Exact", "Commit")
		case "MissingLF", "Session", "Envelope":
			if !inboxproof_native_row(r, "Ok", "project", "Sync") do return false
			raw, _, captured := ees_source_snapshot(r.cfg.root_fd, EES_LOG_NAME, r.a)
			if !captured || len(raw) <= 1 do return false
			if cut == "MissingLF" {
				log: Ees_Log
				guard: Ees_Guard
				opened := inboxproof_reply_open_log(r, &log, &guard, true)
				trimmed := opened == .Ok && posix.ftruncate(posix.FD(log.fd), posix.off_t(len(raw)-1)) == .OK && ees_log_sync(&log)
				if !ees_log_close(&log) || !trimmed do return false
				raw = raw[:len(raw)-1]
				if !inboxproof_native_restart(r, "Log_Failed") do return false
			}
			log: Ees_Log
			guard: Ees_Guard
			opened := inboxproof_reply_open_log(r, &log, &guard, true)
			defer inboxproof_reply_expect(r, ees_log_close(&log), "close damage fixture log")
			if opened != .Ok || log.needs_lf != (cut == "MissingLF") do return false
			wanted := r.admitted
			job := Ees_Reply_Run{head = &r.head, receipt = r.receipt, log = &log, guard = &guard}
			if cut == "Session" do wanted.value[39] = 'f' if wanted.value[39] != 'f' else 'e'
			if cut == "Envelope" {
				envelope, valid := evs.source_envelope("source", "e", 1, `{"changed":true}`, r.a)
				if !valid do return false
				job.receipt.envelope = envelope
			}
			log.test_projection = {receipt_id = r.receipt.receipt_id, sync = .Reuse_Log}
			_, status := ees_reply_write_projection(&job, wanted, r.a)
			remaining, _, read := ees_source_snapshot(r.cfg.root_fd, EES_LOG_NAME, r.a)
			return status == .Unrecorded && log.test_projection.hits == 0 && read && string(remaining) == string(raw)
		}
		return false
	}

	@(test)
	inboxproof_reply_native_live_abandon :: proc(t: ^testing.T) {
		for &phase in ([]string{"Reserved", "Fenced", "Entered", "Silent", "Posted"}) {
			if !inboxproof_native_check(t, "live abandonment", inboxproof_native_abandon_case, &phase) do return
		}
	}

	@(private = "file")
	inboxproof_native_abandon_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> (ok: bool) {
		phase := (^string)(user)^
		// Composite reconciliation uses its own wall clock.
		r.at.seconds = 1_700_000_000
		if !inboxproof_native_project(r) do return false
		if phase != "Reserved" {
			if !inboxproof_native_row(r, "Committed", "activate", "Exact", "Commit") ||
			   !inboxproof_native_row(r, "Committed", "fence", "Valid", "Commit") {
				return false
			}
		}
		switch phase {
		case "Entered", "Posted":
			if !inboxproof_native_row(r, "Entered", "issue", "Current") do return false
			if phase == "Posted" && !inboxproof_native_row(r, "Posted", "transport", "Current") do return false
		case "Silent":
			if !inboxproof_native_row(r, "Cancelled", "issue", "Cancelled") do return false
		}
		owner := inboxproof_reply_owner(r)
		if owner == nil do return false
		w: Ees_Reply_Witness
		if !inboxproof_reply_read_witness(r, &w) || !w.present do return false
		p := Inboxproof_Reply_Progress{{head = &r.head, binding = r.b, receipt = r.receipt, witness = &w}, true, true}
		gate := inboxproof_reply_progress_gate(&p)
		before := inboxproof_reply_journal_image(r) or_return
		first := inboxproof_reply_observe(r) or_return
		p.synced = false
		if rh.inbound_abandon(owner, r.b, gate, r.at) != .Denied do return false
		p.synced = true
		if phase != "Reserved" {
			status := rh.inbound_abandon(owner, r.b, gate, r.at)
			if status != .Denied || ees_reply_status(status) != .Stopped ||
			   ees_reply_reconcile_live(&p.job, owner, gate, .Conflict) != .Conflict ||
			   ees_reply_status(.Conflict) != .Log_Failed {
				return false
			}
			after := inboxproof_reply_journal_image(r) or_return
			last := inboxproof_reply_observe(r) or_return
			if before != after || first != last || last.issue_phase != phase || last.journal_settled do return false
			if phase == "Fenced" && !inboxproof_native_row(r, "Entered", "issue", "Current") do return false
			if (phase == "Fenced" || phase == "Entered") && !inboxproof_native_row(r, "Posted", "transport", "Current") do return false
			return inboxproof_native_row(r, "Ok", "settle", "Lost" if phase == "Silent" else "Confirmed", "Exact", "Commit") &&
				inboxproof_native_restart(r, "Uncertain" if phase == "Silent" else "Delivered")
		}
		status := ees_reply_reconcile_live(&p.job, owner, gate, .Conflict)
		return status == .No_Effect && ees_reply_status(status) == .Ok &&
			inboxproof_native_restart(r, "No_Effect")
	}
	@(private = "file")
	Inboxproof_Reply_Boundary :: struct {
		value_bytes, text_chars: int,
		multibyte, invalid_json: bool,
		refusal: rh.Inbound_Status,
	}

	@(test)
	inboxproof_reply_native_effect_bounds :: proc(t: ^testing.T) {
		for &boundary in ([]Inboxproof_Reply_Boundary{
			{7_999_999, 3, false, false, .Committed},
			{8_000_000, 3, false, false, .Committed},
			{8_000_001, 3, false, false, .Conflict},
			{0, 3, false, true, .Conflict},
			{0, 2048, true, false, .Committed},
			{0, 2049, true, false, .Denied},
			{0, 2000, true, false, .Committed},
			{0, 2001, true, false, .Denied},
		}) {
			platform := rh.Inbound_Platform.Discord if boundary.text_chars == 2000 || boundary.text_chars == 2001 else .Telegram
			if !inboxproof_native_check(t, "effect boundary", inboxproof_native_bound_case, &boundary, platform) do return
		}
	}

	@(private = "file")
	inboxproof_native_bound_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> (ok: bool) {
		boundary := (^Inboxproof_Reply_Boundary)(user)^
		if !inboxproof_native_project(r) || !inboxproof_native_row(r, "Committed", "activate", "Exact", "Commit") do return false
		owner := inboxproof_reply_owner(r)
		if owner == nil do return false
		text, err := strings.repeat("é" if boundary.multibyte else "x",
			boundary.text_chars - (1 if boundary.text_chars == 2049 else 0), r.a)
		if err != nil do return false
		if boundary.text_chars == 2049 {
			joined, alloc_err := strings.concatenate({text, "x"}, r.a)
			if alloc_err != nil do return false
			text = joined
		}
		effect := rh.Inbound_Effect{r.b.worker_step, r.b.worker_node, r.b.input, text}
		if boundary.invalid_json do effect.input = "{"
		if boundary.value_bytes > 0 do effect.input = inboxproof_reply_padded_value(boundary.value_bytes, r) or_return
		journal := inboxproof_reply_journal_image(r) or_return
		image := inboxproof_reply_observe(r) or_return
		if !inboxproof_reply_start_send(r, owner, effect, true) do return false
		if boundary.refusal != .Committed {
			after := inboxproof_reply_journal_image(r) or_return
			last := inboxproof_reply_observe(r) or_return
			return r.send.point == .Done && r.send.status == boundary.refusal && journal == after && image == last &&
				ees_reply_status(r.send.status) == (.Stopped if boundary.refusal == .Denied else .Log_Failed)
		}
		if r.send.point != .Fenced do return false
		attempt, err_sql := strings.clone_to_cstring(fmt.tprintf(`
			SELECT count(*) FROM workflow_inbound_attempts WHERE session_id='%s' AND
			length(CAST(input AS BLOB))=%d AND length(CAST(text AS BLOB))=%d AND length(text)=%d
			AND json_valid(input) AND json_type(input)='object'`, rh.inbound_session_id(&r.admitted),
			len(effect.input), len(effect.text), boundary.text_chars), r.a)
		if err_sql != nil || !inboxproof_sql_count_is(r.probe.db, attempt, 1) do return false
		return inboxproof_native_row(r, "Entered", "issue", "Current") &&
			inboxproof_native_row(r, "Posted", "transport", "Current") &&
			inboxproof_native_row(r, "Ok", "settle", "Confirmed", "Exact", "Commit")
	}

	@(test)
	inboxproof_reply_native_history_limit :: proc(t: ^testing.T) {
		for &worker_next in ([]bool{false, true}) {
			name := "128th step is the reply worker" if worker_next else "128th data record conflicts"
			if !inboxproof_native_check(t, name, inboxproof_native_history_case, &worker_next) do return
		}
	}

	@(private = "file")
	inboxproof_native_history_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> (ok: bool) {
		worker_next := (^bool)(user)^
		if !worker_next {
			boundary := inboxproof_reply_parse_steps(task.INBOUND_MAX_STEPS, r)
			over := inboxproof_reply_parse_steps(task.INBOUND_MAX_STEPS + 1, r)
			if !testing.expectf(r.t, boundary == .Worker && over == .Invalid,
				"inbound_parse for %d/%d steps: expected Worker/Invalid, got %v/%v",
				task.INBOUND_MAX_STEPS, task.INBOUND_MAX_STEPS + 1, boundary, over) {
				return false
			}
		}
		if !inboxproof_native_project(r) do return false
		custody := inboxproof_reply_owner(r)
		if !testing.expect(r.t, custody != nil, "history fixture has no custody") do return false
		w: Ees_Reply_Witness
		if !testing.expect(r.t, inboxproof_reply_read_witness(r, &w) && w.present, "history fixture has no exact witness") do return false
		p := Inboxproof_Reply_Progress{{head = &r.head, binding = r.b, receipt = r.receipt, witness = &w}, r.log_synced, true}
		activated := rh.inbound_activate(custody, r.b, inboxproof_reply_progress_gate(&p), r.at)
		if !testing.expectf(r.t, activated == .Committed, "inbound_activate for history fixture: got %v", activated) do return false
		step := r.b.entry
		for i in 1 ..< rh.INBOUND_STEP_LIMIT {
			next := r.b.worker_step
			if !worker_next || i < rh.INBOUND_STEP_LIMIT-1 {
				transient := fmt.tprintf("fixture-data-%d", i)
				cloned, err := strings.clone(transient, r.a)
				if err != nil do return false
				next = cloned
			}
			recorded := rh.inbound_record(custody, r.b, {step, "data", r.b.input, r.b.input}, next, r.at)
			if !testing.expectf(r.t, recorded == .Committed, "inbound_record %d (%s to %s): got %v", i, step, next, recorded) do return false
			step = next
		}
		count :: "SELECT count(*) FROM workflow_runtime_executions"
		if !testing.expect(r.t, inboxproof_sql_count_is(r.probe.db, count, 127), "expected 127 committed data executions") do return false
		before, read_before := inboxproof_reply_journal_image(r)
		if !testing.expect(r.t, read_before, "read journal before extra data record") do return false
		// The limit is a journal Conflict when the current step is data.
		// A worker step passed to inbound_record is Denied at preflight.
		expected := rh.Inbound_Status.Denied if worker_next else .Conflict
		extra := rh.inbound_record(custody, r.b, {step, "data", r.b.input, r.b.input}, "overflow", r.at)
		if !testing.expectf(r.t, extra == expected, "inbound_record at %s after 127 records: expected %v got %v", step, expected, extra) do return false
		after, read_after := inboxproof_reply_journal_image(r)
		if !testing.expect(r.t, read_after && after == before, "extra data record changed the journal or history") do return false
		if !worker_next do return true
		return inboxproof_native_row(r, "Committed", "fence", "Valid", "Commit") &&
			inboxproof_native_row(r, "Entered", "issue", "Current") &&
			inboxproof_native_row(r, "Posted", "transport", "Current") &&
			inboxproof_native_row(r, "Ok", "settle", "Refused", "Exact", "Commit") &&
			testing.expect(r.t, inboxproof_sql_count_is(r.probe.db, count, 128), "expected 127 data executions plus the reply execution")
	}

	@(private = "file")
	Inboxproof_Reply_Retention_Case :: struct { outcome, age, cut: string }

	@(test)
	inboxproof_reply_native_retention_boundaries :: proc(t: ^testing.T) {
		for outcome in ([]string{"Delivered", "Rejected", "No_Effect", "Pending", "Uncertain"}) {
			for age in ([]string{"Below", "Equal", "Above"}) {
				row := Inboxproof_Reply_Retention_Case{outcome, age, "Commit"}
				if !inboxproof_native_check(t, "receipt retention", inboxproof_native_retention_case, &row) do return
			}
		}
		for &cut in ([]string{"Old", "New"}) {
			row := Inboxproof_Reply_Retention_Case{"Delivered", "Equal", cut}
			if !inboxproof_native_check(t, "retention commit image", inboxproof_native_retention_case, &row) do return
		}
	}

	@(private = "file")
	inboxproof_native_retention_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> (ok: bool) {
		row := (^Inboxproof_Reply_Retention_Case)(user)^
		if !inboxproof_native_project(r) do return false
		switch row.outcome {
		case "No_Effect":
			if !inboxproof_native_row(r, "Ok", "abandon", "Exact", "Commit") do return false
		case "Pending":
			if !inboxproof_native_restart(r, "Reserved") do return false
		case "Delivered", "Rejected", "Uncertain":
			if !inboxproof_native_row(r, "Committed", "activate", "Exact", "Commit") ||
			   !inboxproof_native_row(r, "Committed", "fence", "Valid", "Commit") ||
			   !inboxproof_native_row(r, "Entered", "issue", "Current") ||
			   !inboxproof_native_row(r, "Posted", "transport", "Current") {
				return false
			}
			observation := "Confirmed" if row.outcome == "Delivered" else "Refused" if row.outcome == "Rejected" else "Lost"
			if !inboxproof_native_row(r, "Ok", "settle", observation, "Exact", "Commit") do return false
		}
		if row.outcome == "Delivered" {
			// Distinguish the clocks. The constraint permits a later terminal
			// timestamp, which must never delay the delivered retention cut.
			stmt, err := strings.clone_to_cstring(fmt.tprintf(`UPDATE workflow_inbound_receipt_state
				SET terminal_at=terminal_at+2 WHERE session_id='%s' AND outcome='delivered'`, rh.inbound_session_id(&r.admitted)), r.a)
			if err != nil || inboxproof_sql_exec(r.probe.db, stmt, nil, nil, nil) != 0 do return false
		}
		eligible := row.age != "Below" && (row.outcome == "Delivered" || row.outcome == "Rejected" || row.outcome == "No_Effect")
		expected := "Full" if !eligible else "Committed" if row.cut == "Commit" else "Uncertain"
		if !inboxproof_native_row(r, expected, "prune", row.age, "Full", row.cut) do return false
		image := inboxproof_reply_observe(r) or_return
		pruned := eligible && row.cut != "Old"
		if image.journal_settled != (row.outcome == "Delivered" || row.outcome == "Rejected") ||
		   image.other_receipt != pruned || (image.session == {}) != pruned || image.log != "Durable" ||
		   image.log_id != r.admitted || r.promotions != 0 {
			return false
		}
		if !pruned do return true
		if image.claim != "Absent" || image.proof != "Absent" || image.attempt != {} || image.generation != 0 ||
		   image.terminal_snapshot || !inboxproof_native_restart(r, "Unrecorded") {
			return false
		}
		reopened := inboxproof_reply_observe(r) or_return
		return reopened.callbacks == image.callbacks && reopened.posts == image.posts &&
			reopened.journal_settled == image.journal_settled &&
			inboxproof_native_row(r, "Unrecorded", "reserve", "A", "Exact", "Commit")
	}

	@(test)
	inboxproof_reply_native_composite_dispatch :: proc(t: ^testing.T) {
		for &mode in ([]string{"Fresh", "Interrupted", "Conflict", "Pruned"}) {
			if !inboxproof_native_check(t, "composite dispatch", inboxproof_native_dispatch_case, &mode, worker_catalog = true) do return
		}
	}

	@(private = "file")
	inboxproof_native_dispatch_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> (ok: bool) {
		mode := (^string)(user)^
		if !inboxproof_native_row(r, "Ok", "arm") do return false
		origin := ees_remote_origin(&r.server.run) or_return
		r.head.origin = origin
		if mode == "Conflict" && !inboxproof_native_row(r, "Uncertain", "witness", "Conflict") do return false
		if mode == "Interrupted" || mode == "Pruned" {
			if !inboxproof_native_park_dispatch(r) || !inboxproof_native_restart(r, "Reserved") do return false
		}
		log: Ees_Log
		guard: Ees_Guard
		opened := inboxproof_reply_open_log(r, &log, &guard, true)
		defer inboxproof_reply_expect(r, ees_log_close(&log), "close composite receipt log")
		if opened != .Ok do return false
		item, status := ees_reply_dispatch(&r.head, r.grant, &log, r.receipt, &guard, 1)
		if mode == "Conflict" {
			return status == .Unrecorded && inboxproof_sql_count_is(r.probe.db, "SELECT count(*) FROM workflow_inbound_receipts", 0) &&
				inboxproof_sql_count_is(r.probe.db, "SELECT count(*) FROM workflow_inbound_attempts", 0)
		}
		if status != .Ok || item.receipt.outcome != .Dispatched || item.duplicate != (mode != "Fresh") do return false
		r.log_synced = true
		if !ees_log_close(&log) do return false
		image := inboxproof_reply_observe(r) or_return
		// The fixture has no transport credential. Fresh dispatch reaches a
		// committed fence but cannot write, while interrupted repair never fences.
		expected := "Uncertain" if mode == "Fresh" else "No_Effect"
		if image.outcome != expected || image.claim != "Released" || image.session == {} || image.session != image.log_id ||
		   image.posts != 0 || image.journal_settled || (image.attempt == {}) != (mode != "Fresh") {
			return false
		}
		if mode != "Pruned" do return true
		r.at = ees_reply_now()
		if !inboxproof_native_row(r, "Committed", "prune", "Above", "Room", "Commit") do return false
		return inboxproof_native_restart(r, "Unrecorded")
	}

	@(private = "file")
	inboxproof_native_park_dispatch :: proc(r: ^Inboxproof_Reply_Replay) -> (ok: bool) {
		log: Ees_Log
		guard: Ees_Guard
		opened := inboxproof_reply_open_log(r, &log, &guard, true)
		defer inboxproof_reply_expect(r, ees_log_close(&log), "close interrupted dispatch receipt log")
		if opened != .Ok do return false
		w: Ees_Reply_Witness
		if !ees_reply_witness_read(&r.head, r.receipt, r.b.key, &w, r.a) || w.present do return false
		job := Ees_Reply_Run{head = &r.head, store = &r.stores[0], log = &log, guard = &guard, receipt = r.receipt, witness = &w}
		if ees_reply_prepare(&job, r.grant, r.a) != .Ok do return false
		defer inboxproof_reply_expect(r, catalog.finish_inbound(&job.selection) == .None, "release worker selection")
		exact := rh.inbound_binding_witness(job.binding) or_return
		if !ees_reply_witness_write(&r.head, &w, exact, r.a) do return false
		id, status := rh.inbound_admit(job.store, job.binding, {&job, ees_reply_reserve, ees_reply_current}, ees_reply_now(), &r.custodies[0])
		if status != .Committed || id == {} do return false
		r.admitted, r.ids[0], r.witness, r.probe.pending = id, id, exact, w.pending
		return true
	}
	@(test)
	inboxproof_reply_native_send_precedence :: proc(t: ^testing.T) {
		for &stop in ([]string{"Fenced", "Entered", "Posted"}) {
			if !inboxproof_native_check(t, stop, inboxproof_native_send_case, &stop, .Discord) do return
		}
	}

	@(test)
	inboxproof_reply_native_discord_reopen :: proc(t: ^testing.T) {
		_ = inboxproof_native_check(t, "Discord reserved projection reopen", proc(r: ^Inboxproof_Reply_Replay, _: rawptr) -> bool {
			if !inboxproof_native_project(r) || !inboxproof_native_restart(r, "Reserved") do return false
			host, reader := &r.server.sources, r.reader
			if !testing.expect(r.t, reader.remote.descriptor.operation == .Discord_Messages &&
				reader.remote.reservation >= 0 && reader.remote.account_lock < 0 && host.remote.account_dir < 0 &&
				ees_remote_recheck(host, reader, r.a), "Discord source authority after shared reopen") {
				return false
			}
			image, read := inboxproof_reply_observe(r)
			return testing.expectf(r.t, read && image.open && image.armed && image.claim == "Reserved" &&
				image.outcome == "Absent" && image.witness == "Exact" && image.log == "Durable" &&
				image.session != {} && image.session == r.admitted && image.log_id == image.session &&
				image.owner == {} && image.attempt == {} && image.callbacks == 0 && image.posts == 0,
				"Discord reserved projection after reopen: read=%v image=%+v", read, image)
		}, platform = .Discord)
	}

	@(test)
	inboxproof_reply_native_discord_seen :: proc(t: ^testing.T) {
		_ = inboxproof_native_check(t, "Discord witness publication and reuse", proc(r: ^Inboxproof_Reply_Replay, _: rawptr) -> bool {
			if !inboxproof_native_project(r) ||
			   !inboxproof_native_row(r, "Ok", "abandon", "Exact", "Commit") ||
			   !inboxproof_native_restart(r, "No_Effect") {
				return false
			}
			before := inboxproof_reply_observe(r) or_return
			if !testing.expect(r.t, before.seen == "Absent" && !before.seen_checked &&
				before.armed && before.cursor == "Prior" && before.outcome == "No_Effect" &&
				before.session == r.admitted && before.session != {} && before.callbacks == 0 && before.posts == 0,
				"Discord terminal receipt before seen") {
				return false
			}
			if !inboxproof_native_row(r, "Unrecorded", "seen", "Conflict", "Commit") ||
			   !inboxproof_native_row(r, "Published", "seen", "Exact", "Commit") {
				return false
			}
			checked := before
			checked.seen, checked.seen_checked = "Exact", true
			published := inboxproof_reply_observe(r) or_return
			if !testing.expect(r.t, published == checked, "Discord witness leaf published without advancing the checkpoint") ||
			   !inboxproof_native_restart(r, "No_Effect") {
				return false
			}
			checked.seen_checked = false
			reopened := inboxproof_reply_observe(r) or_return
			if !testing.expect(r.t, reopened == checked, "Discord witness survives reopen without a cached check") ||
			   !inboxproof_native_row(r, "Reused", "seen", "Exact", "Commit") {
				return false
			}
			reused := inboxproof_reply_observe(r) or_return
			return testing.expect(r.t, reused == published && r.reader.remote.account_lock < 0 &&
				ees_remote_recheck(&r.server.sources, r.reader, r.a), "Discord witness reuse preserves source authority and state")
		}, platform = .Discord)
	}

	@(test)
	inboxproof_reply_native_telegram_reopen_locks :: proc(t: ^testing.T) {
		_ = inboxproof_native_check(t, "Telegram source and account lock contention", proc(r: ^Inboxproof_Reply_Replay, _: rawptr) -> bool {
			if !inboxproof_native_project(r) || !inboxproof_native_row(r, "Closed", "crash", "Keep") do return false
			before := inboxproof_reply_observe(r) or_return
			host, reader := &r.server.sources, r.reader
			for account in ([2]bool{false, true}) {
				dir := host.remote.account_dir if account else host.dir
				name := cstring(&reader.remote.account_name[0]) if account else cstring(&reader.remote.reservation_name[0])
				{
					contender := posix.openat(posix.FD(dir), name, {.RDWR, .NOFOLLOW, .NONBLOCK, .CLOEXEC}, {})
					if !testing.expectf(r.t, contender >= 0, "open competing Telegram lock (account=%v)", account) do return false
					defer inboxproof_reply_expect(r, posix.close(contender) == .OK, "close competing Telegram lock")
					if !testing.expectf(r.t, ees_source_lock(i32(contender)), "hold competing Telegram lock (account=%v)", account) do return false
					_, reopened := inboxproof_reply_apply(r, "reopen", {})
					after := inboxproof_reply_observe(r) or_return
					if !testing.expectf(r.t, !reopened && !r.open && after == before,
						"shared reopen refuses occupied Telegram lock (account=%v) without changing the persisted state", account) {
						return false
					}
					if !inboxproof_reply_close_source(r) do return false
				}
			}
			return inboxproof_native_row(r, "Reserved", "reopen") &&
				testing.expect(r.t, reader.remote.reservation >= 0 && reader.remote.account_lock >= 0 &&
					ees_remote_recheck(host, reader, r.a), "Telegram source authority after both locks are released")
		})
	}

	@(private = "file")
	inboxproof_native_send_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> (ok: bool) {
		phase := (^string)(user)^
		if !inboxproof_native_project(r) || !inboxproof_native_row(r, "Committed", "activate", "Exact", "Commit") do return false
		for input in ([]string{"Stale", "TextOver", "DiscordOver", "StepsOver", "ValueOver"}) {
			if !inboxproof_native_row(r, "Conflict" if input == "ValueOver" else "Stopped", "fence", input, "Commit") do return false
		}
		if !inboxproof_native_row(r, "Committed", "fence", "Valid", "Commit") do return false
		for input in ([]string{"Stale", "TextOver", "DiscordOver", "StepsOver", "ValueOver", "Valid"}) {
			expected := "Conflict" if input == "ValueOver" || input == "Valid" else "Stopped"
			if !inboxproof_native_row(r, expected, "fence", input, "Commit") do return false
		}
		if !inboxproof_native_row(r, "Cancelled" if phase == "Fenced" else "Entered",
			"issue", "Cancelled" if phase == "Fenced" else "Current") {
			return false
		}
		if phase != "Fenced" {
			if !inboxproof_native_row(r, "Cancelled" if phase == "Entered" else "Posted",
				"transport", "Current" if phase == "Posted" else "Cancelled") {
				return false
			}
		}
		r.send.current = false
		if !inboxproof_native_row(r, "Ok", "settle", "Confirmed" if phase == "Posted" else "Lost",
			"Conflict" if phase == "Posted" else "Exact", "Commit") ||
		   !inboxproof_native_restart(r, "Uncertain") ||
		   !testing.expectf(r.t, ees_remote_recheck(&r.server.sources, r.reader, r.a), "%s: verify reopened source authority", phase) {
			return false
		}
		image, read := inboxproof_reply_observe(r)
		if !testing.expectf(r.t, read && image.outcome == "Uncertain" && image.claim == "Released" &&
			image.terminal_snapshot && image.owner == {} && image.attempt == r.admitted &&
			inboxproof_reply_check_fence(&r.probe, true), "%s: expected released Uncertain fence after reopen, read=%v image=%+v",
			phase, read, image) {
			return false
		}
		return testing.expectf(r.t, image.callbacks == (0 if phase == "Fenced" else 1) &&
			image.posts == (1 if phase == "Posted" else 0) && !image.journal_settled,
			"%s: reopened callbacks=%d posts=%d journalSettled=%v", phase, image.callbacks, image.posts, image.journal_settled)
	}

	@(private = "file")
	Inboxproof_Reply_Cut_Case :: struct { transaction, write: string }

	@(test)
	inboxproof_reply_native_commit_images :: proc(t: ^testing.T) {
		for target in ([]string{"activate", "fence", "settle", "recover", "abandon"}) {
			for cut in ([]string{"Old", "New"}) {
				row := Inboxproof_Reply_Cut_Case{target, cut}
				if !inboxproof_native_check(t, "transaction commit image", inboxproof_native_commit_case, &row) do return
			}
		}
	}

	@(private = "file")
	inboxproof_native_commit_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> (ok: bool) {
		row := (^Inboxproof_Reply_Cut_Case)(user)^
		if !inboxproof_native_project(r) do return false
		after := "No_Effect"
		switch row.transaction {
		case "activate":
			after = "Reserved" if row.write == "Old" else "Active"
			if !inboxproof_native_row(r, "Uncertain", "activate", "Exact", row.write) do return false
		case "abandon":
			if row.write == "Old" do after = "Reserved"
			if !inboxproof_native_row(r, "Uncertain", "abandon", "Exact", row.write) do return false
		case "recover":
			if row.write == "Old" do after = "Reserved"
			if !inboxproof_native_restart(r, "Reserved") ||
			   !inboxproof_native_row(r, "Uncertain", "recover", "Exact", row.write) {
				return false
			}
		case "fence", "settle":
			if !inboxproof_native_row(r, "Committed", "activate", "Exact", "Commit") do return false
			if row.transaction == "fence" {
				after = "Active" if row.write == "Old" else "Uncertain"
				if !inboxproof_native_row(r, "Uncertain", "fence", "Valid", row.write) do return false
			} else {
				after = "Uncertain" if row.write == "Old" else "Delivered"
				if !inboxproof_native_row(r, "Committed", "fence", "Valid", "Commit") ||
				   !inboxproof_native_row(r, "Entered", "issue", "Current") ||
				   !inboxproof_native_row(r, "Posted", "transport", "Current") ||
				   !inboxproof_native_row(r, "Uncertain", "settle", "Confirmed", "Exact", row.write) {
					return false
				}
			}
		}
		if !inboxproof_native_restart(r, after) do return false
		image := inboxproof_reply_observe(r) or_return
		if image.owner != {} || image.journal_settled != (after == "Delivered") do return false
		count := i64(1) if row.transaction == "settle" else 0
		return image.callbacks == count && image.posts == count &&
			inboxproof_native_row(r, "Ok", "recover", "Exact", "Commit")
	}

	@(test)
	inboxproof_reply_native_publication_images :: proc(t: ^testing.T) {
		for target in ([]string{"seen", "save"}) {
			for cut in ([]string{"Old", "New"}) {
				row := Inboxproof_Reply_Cut_Case{target, cut}
				if !inboxproof_native_check(t, "source publication", inboxproof_native_publication_case, &row) do return
			}
		}
	}

	@(private = "file")
	inboxproof_native_publication_case :: proc(r: ^Inboxproof_Reply_Replay, user: rawptr) -> (ok: bool) {
		row := (^Inboxproof_Reply_Cut_Case)(user)^
		if !inboxproof_native_project(r) ||
		   !inboxproof_native_row(r, "Ok", "abandon", "Exact", "Commit") ||
		   !inboxproof_native_row(r, "Unrecorded", "seen", "Conflict", "Commit") {
			return false
		}
		if row.transaction == "seen" {
			if !inboxproof_native_row(r, "Uncertain", "seen", "Exact", row.write) ||
			   !inboxproof_native_restart(r, "No_Effect") {
				return false
			}
			state := inboxproof_reply_observe(r) or_return
			if state.cursor != "Prior" || !state.armed || state.promotions != 0 || state.seen_checked ||
			   state.seen != ("Exact" if row.write == "New" else "Absent") {
				return false
			}
		}
		expected := "Reused" if row.transaction == "seen" && row.write == "New" else "Published"
		if !inboxproof_native_row(r, expected, "seen", "Exact", "Commit") do return false
		for evidence in ([]string{"Conflict", "Marker", "Remaining"}) {
			if !inboxproof_native_row(r, "Unrecorded", "save", evidence, "Commit") do return false
		}
		cut := row.write if row.transaction == "save" else "Commit"
		if !inboxproof_native_row(r, "Ok" if cut == "Commit" else "Uncertain", "save", "Exact", cut) ||
		   !inboxproof_native_restart(r, "No_Effect") {
			return false
		}
		image := inboxproof_reply_observe(r) or_return
		promoted := cut != "Old"
		return image.cursor == ("Candidate" if promoted else "Prior") && image.armed != promoted &&
			image.seen == "Exact" && image.promotions == (1 if promoted else 0) && image.handoff_proven == promoted
	}
}
