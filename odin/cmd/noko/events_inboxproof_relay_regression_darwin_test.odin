#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import "core:mem/virtual"
@(require) import "core:os"
@(require) import "core:strings"
@(require) import "core:sys/posix"
@(require) import "core:testing"
@(require) import evs "../../eventsserve"
@(require) import q "../../../vendor/raven/quint-odin"

when NOKO_INBOXPROOF {
	@(private = "file")
	relay_proof_commit_and_cleanup :: proc(p: ^Relay_Proof, _: ^q.Trace, _: string) -> bool {
		steps := [?]struct {op: string, args: [3]string, result: string}{
			{"connect", {}, "Open"},
			{"exchange", {"Original", "Base", ""}, "Page"},
			{"prepare", {"Exact", "Base", "Old"}, "Unknown"},
			{"disconnect", {}, "Closed"},
			{"connect", {}, "Open"},
			{"reopen", {"Prior", "Base", ""}, "Idle"},
			{"exchange", {"Original", "Base", ""}, "Page"},
			{"prepare", {"Exact", "Base", "New"}, "Unknown"},
			{"disconnect", {}, "Closed"},
			{"connect", {}, "Open"},
			{"rawRecover", {"Successor", "Base", ""}, "Idle"},
			{"reopen", {"Prior", "Base", ""}, "Page"},
			{"saveCandidate", {"Exact", "Commit", ""}, "Ok"},
			{"reopen", {"Prior", "Base", ""}, "Page"},
			{"verifyBatch", {"Exact", "", ""}, "Ok"},
			{"receipt", {"Exact", "Commit", ""}, "Ok"},
			{"seen", {"Exact", "Commit", ""}, "Ok"},
			{"promote", {"Exact", "Commit", ""}, "Ok"},
			{"disconnect", {}, "Closed"},
			{"connect", {}, "Open"},
			{"reopen", {"Successor", "Base", ""}, "Idle"},
			{"settled", {"Wrong", "Exact", "Commit"}, "False"},
			{"settled", {"Successor", "SeenIndex", "Commit"}, "Unwitnessed"},
			{"settled", {"Successor", "Exact", "Old"}, "Unknown"},
			{"reopen", {"Successor", "Base", ""}, "Idle"},
			{"settled", {"Successor", "Exact", "Commit"}, "True"},
			{"reopen", {"Successor", "Base", ""}, "Idle"},
			{"exchange", {"Original", "AtExpiry", ""}, "Page"},
			{"prepare", {"Exact", "AtExpiry", "Commit"}, "Duplicate"},
			{"exchange", {"BodyConflict", "AtExpiry", ""}, "Page"},
			{"prepare", {"Exact", "AtExpiry", "Commit"}, "Denied"},
			{"disconnect", {}, "Closed"},
			{"connect", {}, "Open"},
			{"exchange", {"Original", "AfterExpiry", ""}, "Invalid"},
		}
		cleaned := false
		for step, i in steps {
			p.index, p.op, p.args = i, step.op, step.args
			out: evs.Remote_Observation
			got: string
			ok: bool
			if step.op == "rawRecover" {
				ok = relay_proof_reopen(p, true, &out)
				got = fmt.tprintf("%v", out.result)
			} else {
				got, ok = relay_proof_step(p, &out)
			}
			if !testing.expectf(p.t, ok && relay_proof_peer_counts(p) && got == step.result, "%s row %d op %s field result expected %s actual %s",
				p.path, i, step.op, step.result, got) {
				return false
			}
			if step.op == "prepare" && step.args[2] == "Old" {
				if !testing.expect(p.t, relay_proof_count(p, "SELECT count(*) FROM replay", 0) &&
				   relay_proof_count(p, "SELECT count(*) FROM pending", 0)) {
					return false
				}
			}
			if step.op == "prepare" && step.args[2] == "New" {
				if !testing.expect(p.t, relay_proof_count(p, "SELECT count(*) FROM replay WHERE expires=2000000600", 1) &&
				   relay_proof_count(p, "SELECT count(*) FROM pending", 1)) {
					return false
				}
			}
			if (step.op == "reopen" || step.op == "rawRecover") && step.args[0] == "Successor" {
				// Recovery reports a successor match in the relay store. The
				// owner still has to prove its actual checkpoint and witness.
				if !testing.expect(p.t, ees_relay_recovered_promotion(p.reader.remote.state) == !cleaned &&
				   relay_proof_count(p, "SELECT count(*) FROM pending", 0 if cleaned else 1)) {
					return false
				}
			}
			if step.op == "settled" {
				cleaned = got == "True"
				if !testing.expect(p.t, relay_proof_count(p, "SELECT count(*) FROM pending", 0 if cleaned else 1)) do return false
			}
			if step.op == "exchange" && step.args[0] == "BodyConflict" {
				if !testing.expect(p.t, p.alternate.key == p.original.key && p.alternate.token != p.original.token &&
				   p.alternate.wire != p.original.wire && p.alternate.signed != p.original.signed &&
				   p.alternate.canonical != p.original.canonical) {
					return false
				}
			}
		}
		return testing.expect(p.t, p.link == "Closed" && !p.tls_active &&
			relay_proof_count(p, "SELECT count(*) FROM pending", 0) &&
			relay_proof_count(p, "SELECT count(*) FROM replay WHERE expires=2000000600", 1))
	}

	@(test)
	inboxproof_relay_commit_refusal_and_witnessed_cleanup :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		testing.expect(t, relay_proof_fixture(t, "relay/commit-refusal-and-witnessed-cleanup", virtual.arena_allocator(&arena), relay_proof_commit_and_cleanup))
	}

	@(private = "file")
	relay_proof_truncated_frames :: proc(p: ^Relay_Proof, _: ^q.Trace, _: string) -> bool {
		parts := [?]string{"Header", "Length", "Payload"}
		for part in parts {
			steps := [?]struct {op, arg, result: string}{
				{"connect", "", "Open"}, {"fragment", part, "Partial"},
				{"lost", "", "Transient"}, {"connect", "", "Open"},
				{"reopen", "Prior", "Idle"}, {"disconnect", "", "Closed"},
			}
			for step in steps {
				p.index += 1
				p.op, p.args = step.op, {step.arg, "Base", ""}
				out: evs.Remote_Observation
				got, ok := relay_proof_step(p, &out)
				if !testing.expectf(p.t, ok && relay_proof_peer_counts(p) && got == step.result, "%s row %d op %s field result expected %s actual %s",
					p.path, p.index, p.op, step.result, got) {
					return false
				}
			}
			if !testing.expect(p.t, relay_proof_count(p, "SELECT count(*) FROM pending", 0) &&
			   relay_proof_count(p, "SELECT count(*) FROM replay", 0)) {
				return false
			}
		}
		return true
	}

	@(test)
	inboxproof_relay_truncated_frames_leave_no_handoff :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		testing.expect(t, relay_proof_fixture(t, "relay/truncated-frames", virtual.arena_allocator(&arena), relay_proof_truncated_frames))
	}

	@(private = "file")
	Relay_Proof_Step :: struct {
		op: string,
		args: []string,
		result: string,
	}

	@(private = "file")
	relay_proof_steps :: proc(p: ^Relay_Proof, steps: []Relay_Proof_Step) -> bool {
		for step in steps {
			p.index += 1
			p.op, p.args = step.op, {}
			if len(step.args) > len(p.args) do return false
			copy(p.args[:], step.args)
			out: evs.Remote_Observation
			got, ok := relay_proof_step(p, &out)
			if !testing.expectf(p.t, ok && relay_proof_peer_counts(p) && got == step.result,
				"%s row %d op %s args %v expected %s actual %s", p.path, p.index, p.op, p.args, step.result, got) {
				return false
			}
		}
		return true
	}

	@(private = "file")
	RELAY_PROOF_PUBLISH :: []Relay_Proof_Step{
		{"connect", {}, "Open"},
		{"exchange", {"Original", "Base"}, "Page"},
		{"prepare", {"Exact", "Base", "Commit"}, "Publish"},
	}

	@(private = "file")
	RELAY_PROOF_DRAIN :: []Relay_Proof_Step{
		{"saveCandidate", {"Exact", "Commit"}, "Ok"},
		{"receipt", {"Exact", "Commit"}, "Ok"},
		{"seen", {"Exact", "Commit"}, "Ok"},
	}

	@(private = "file")
	relay_proof_image :: proc(p: ^Relay_Proof, cursor: i64, candidate, has_receipt, leaf, indexed, pending: bool) -> bool {
		snapshot: Ees_Reader
		cp := relay_proof_read_checkpoint(p, &snapshot, p.a) or_return
		receipt, indexed_read, valid := relay_proof_witness_read(p, p.original.token, p.original.wire, "Exact", p.a)
		if !valid do return false
		orphan := relay_proof_armed_seen(p, &snapshot, &cp) or_return
		return testing.expectf(p.t, cp.remote_position.batch == cursor &&
			(cp.remote_position.token == (p.original.token if cursor == 1 else "")) &&
			(cp.batch != "") == candidate && (receipt.receipt_id != "") == has_receipt &&
			(indexed_read || orphan) == leaf && indexed_read == indexed &&
			(cp.seen_count == 1) == indexed && relay_proof_count(p, "SELECT count(*) FROM pending", 1 if pending else 0),
			"%s row %d op %s: checkpoint, receipt, leaf, index or pending differs", p.path, p.index, p.op)
	}

	@(private = "file")
	relay_proof_checkpoint_regression :: proc(p: ^Relay_Proof, _: ^q.Trace, _: string) -> bool {
		if !relay_proof_steps(p, RELAY_PROOF_PUBLISH) ||
		   !relay_proof_steps(p, {{"saveCandidate", {"Exact", "Old"}, "Unknown"}}) ||
		   !relay_proof_image(p, 0, false, false, false, false, true) ||
		   !relay_proof_steps(p, {
			{"reopen", {"Prior", "Base"}, "Page"},
			{"saveCandidate", {"Exact", "New"}, "Unknown"},
		   }) || !relay_proof_image(p, 0, true, false, false, false, true) {
			return false
		}

		if !relay_proof_steps(p, {
			{"reopen", {"Prior", "Base"}, "Page"}, {"verifyBatch", {"Exact"}, "Ok"},
			{"receipt", {"Wrong", "Commit"}, "Invalid"}, {"receipt", {"Exact", "Old"}, "Unknown"},
		   }) || !relay_proof_image(p, 0, true, false, false, false, true) ||
		   !relay_proof_steps(p, {
			{"reopen", {"Prior", "Base"}, "Page"}, {"verifyBatch", {"Exact"}, "Ok"},
			{"receipt", {"Exact", "New"}, "Unknown"},
		   }) || !relay_proof_image(p, 0, true, true, false, false, true) {
			return false
		}

		if !relay_proof_steps(p, {
			{"reopen", {"Prior", "Base"}, "Page"}, {"verifyBatch", {"Exact"}, "Ok"},
			{"seen", {"Wrong", "Commit"}, "Invalid"}, {"seen", {"Exact", "Old"}, "Unknown"},
		   }) || !relay_proof_image(p, 0, true, true, false, false, true) ||
		   !relay_proof_steps(p, {
			{"reopen", {"Prior", "Base"}, "Page"}, {"verifyBatch", {"Exact"}, "Ok"},
			{"seen", {"Exact", "New"}, "Unknown"},
		   }) || !relay_proof_image(p, 0, true, true, true, false, true) {
			return false
		}
		key := ees_remote_event_key(p.reader, p.original.token)
		leaf: [65]u8
		copy(leaf[:], key[:])
		before, _, read := ees_source_snapshot(p.reader.remote.seen_dir, cstring(&leaf[0]), p.a)
		if !read || !relay_proof_steps(p, {
			{"reopen", {"Prior", "Base"}, "Page"}, {"verifyBatch", {"Exact"}, "Ok"},
			{"promote", {"Exact", "Commit"}, "Invalid"},
		   }) || !relay_proof_foreign_leaf(p, cstring(&leaf[0])) || !relay_proof_steps(p, {
			{"seen", {"Wrong", "Commit"}, "Invalid"}, {"seen", {"Exact", "Old"}, "Unknown"},
		   }) || !relay_proof_image(p, 0, true, true, true, false, true) ||
		   !relay_proof_steps(p, {
			{"reopen", {"Prior", "Base"}, "Page"}, {"verifyBatch", {"Exact"}, "Ok"},
			{"seen", {"Exact", "Commit"}, "Ok"},
		   }) || !relay_proof_image(p, 0, true, true, true, true, true) {
			return false
		}
		after, _, reopened := ees_source_snapshot(p.reader.remote.seen_dir, cstring(&leaf[0]), p.a)
		if !testing.expect(p.t, reopened && string(before) == string(after)) do return false

		return relay_proof_steps(p, {
			{"promote", {"Marker", "Commit"}, "Invalid"}, {"promote", {"Remaining", "Commit"}, "Invalid"},
			{"promote", {"Wrong", "Commit"}, "Invalid"}, {"promote", {"Exact", "Old"}, "Unknown"},
		}) && relay_proof_image(p, 0, true, true, true, true, true) && relay_proof_steps(p, {
			{"reopen", {"Prior", "Base"}, "Page"}, {"verifyBatch", {"Exact"}, "Ok"},
			{"promote", {"Exact", "New"}, "Unknown"},
		}) && relay_proof_image(p, 1, false, true, true, true, true) && testing.expect(p.t, p.page.result != .Page)
	}

	@(private = "file")
	relay_proof_foreign_leaf :: proc(p: ^Relay_Proof, name: cstring) -> bool {
		dir := posix.FD(p.reader.remote.seen_dir)
		if posix.renameat(dir, name, dir, "held-exact-leaf") != .OK do return false
		moved_back := false
		defer if !moved_back do testing.expect(p.t, posix.renameat(dir, "held-exact-leaf", dir, name) == .OK)
		foreign_bytes := "foreign-seen-leaf"
		if !relay_proof_write(i32(dir), name, foreign_bytes) do return false
		refused := relay_proof_steps(p, {{"seen", {"Exact", "Commit"}, "Invalid"}})
		bytes, _, read := ees_source_snapshot(i32(dir), name, p.a)
		moved_back = posix.renameat(dir, "held-exact-leaf", dir, name) == .OK
		return moved_back && rd_sync(i32(dir)) && refused && read && string(bytes) == foreign_bytes
	}

	@(test)
	inboxproof_relay_checkpoint_and_seen_images :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		testing.expect(t, relay_proof_fixture(t, "relay/checkpoint-and-seen-images",
			virtual.arena_allocator(&arena), relay_proof_checkpoint_regression))
	}

	@(private = "file")
	relay_proof_raw_recovery :: proc(p: ^Relay_Proof, position: evs.Remote_Position, result: evs.Remote_Result, hint: bool) -> bool {
		cp := ees_checkpoint_disk(&p.reader.store, p.a) or_return
		state, opened := relay_proof_open_state(p)
		if !opened do return false
		r := &p.reader.remote
		defer testing.expect(p.t, r.driver.close(state))
		// This request belongs to the isolated readback handle.
		req := ees_remote_request(&p.server.sources, p.reader, &cp, p.a)
		req.state, req.ticket.predecessor = state, position
		out := r.driver.recover(state, req)
		if !testing.expect(p.t, out.result == result && out.ticket == req.ticket &&
			ees_relay_recovered_promotion(state) == hint && !ees_relay_test_readback(state).needs_reopen) {
			return false
		}
		if result == .Page {
			return testing.expect(p.t, out.token == p.original.token && len(out.events) == 1 &&
				out.events[0] == (evs.Remote_Event{envelope = p.original.wire}))
		}
		return testing.expect(p.t, out.token == "" && len(out.events) == 0)
	}

	@(private = "file")
	relay_proof_recovery_and_cleanup :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		if !relay_proof_steps(p, {
			{"connect", {}, "Open"}, {"exchange", {"Original", "Base"}, "Page"},
			{"prepare", {"Exact", "Base", "New"}, "Unknown"},
		   }) {
			return false
		}
		r := &p.reader.remote
		cp := ees_checkpoint_disk(&p.reader.store, p.a) or_return
		request := ees_remote_request(&p.server.sources, p.reader, &cp, p.a)
		latched := r.driver.recover(r.state, request)
		if !testing.expect(p.t, latched.result == .Unknown && latched.ticket == request.ticket &&
		   ees_relay_test_readback(r.state).needs_reopen) {
			return false
		}

		if !relay_proof_steps(p, {{"disconnect", {}, "Closed"}, {"connect", {}, "Open"}}) do return false
		successor := evs.Remote_Position{1, p.original.token}
		if !relay_proof_raw_recovery(p, {}, .Page, false) || !relay_proof_raw_recovery(p, successor, .Idle, true) ||
		   !relay_proof_raw_recovery(p, {2, successor.token}, .Invalid, false) ||
		   !relay_proof_raw_recovery(p, {successor.batch, "relay:wrong"}, .Invalid, false) ||
		   !relay_proof_steps(p, {{"reopen", {"Successor", "Base"}, "Invalid"}}) ||
		   !testing.expect(p.t, p.history.needs_reopen && p.page.result != .Page &&
			!ees_relay_recovered_promotion(r.state) && relay_proof_image(p, 0, false, false, false, false, true)) ||
		   !relay_proof_steps(p, {{"reopen", {"Prior", "AfterExpiry"}, "Page"}}) ||
		   !relay_proof_steps(p, RELAY_PROOF_DRAIN) {
			return false
		}
		if mode == "combined" {
			drained := ees_checkpoint_disk(&p.reader.store, p.a) or_return
			return testing.expect(p.t, drained.head == len(drained.events) &&
				ees_source_advance(&p.server.sources, p.reader, &drained, p.a) &&
				relay_proof_image(p, 1, false, true, true, true, false) &&
				relay_proof_steps(p, {{"reopen", {"Successor", "Base"}, "Idle"}}) &&
				!ees_relay_recovered_promotion(r.state))
		}

		if !relay_proof_steps(p, {{"promote", {"Exact", "New"}, "Unknown"}}) ||
		   !relay_proof_image(p, 1, false, true, true, true, true) ||
		   !relay_proof_steps(p, {{"disconnect", {}, "Closed"}, {"connect", {}, "Open"}}) ||
		   !relay_proof_raw_recovery(p, {}, .Page, false) ||
		   !relay_proof_steps(p, {{"reopen", {"Prior", "Base"}, "Invalid"}}) ||
		   !testing.expect(p.t, p.history.needs_reopen && p.page.result != .Page && !ees_relay_recovered_promotion(r.state)) ||
		   !relay_proof_steps(p, {{"reopen", {"Successor", "Base"}, "Idle"}}) ||
		   !testing.expect(p.t, ees_relay_recovered_promotion(r.state) && !p.history.needs_reopen) ||
		   !relay_proof_steps(p, {
			{"settled", {"Successor", "Log", "Commit"}, "Unwitnessed"},
			{"settled", {"Successor", "SeenIndex", "Commit"}, "Unwitnessed"},
			{"settled", {"Successor", "Exact", "Old"}, "Unknown"},
			{"reopen", {"Successor", "Base"}, "Idle"},
		   }) || !testing.expect(p.t, ees_relay_recovered_promotion(r.state) && !p.history.needs_reopen) {
			return false
		}
		return relay_proof_steps(p, {{"settled", {"Successor", "Exact", "New"}, "Unknown"}}) &&
			testing.expect(p.t, p.history.needs_reopen && !ees_relay_recovered_promotion(r.state) &&
				relay_proof_count(p, "SELECT count(*) FROM replay WHERE expires=2000000600", 1)) &&
			relay_proof_image(p, 1, false, true, true, true, false) &&
			relay_proof_steps(p, {{"reopen", {"Successor", "Base"}, "Idle"}, {"reopen", {"Successor", "Base"}, "Idle"}}) &&
			testing.expect(p.t, !p.history.needs_reopen && !ees_relay_recovered_promotion(r.state))
	}

	@(test)
	inboxproof_relay_owner_recovery_and_settlement_images :: proc(t: ^testing.T) {
		for mode in ([]string{"ambiguous", "combined"}) {
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
			defer virtual.arena_destroy(&arena)
			if !testing.expect(t, relay_proof_fixture(t, "relay/owner-recovery-and-settlement-images",
				virtual.arena_allocator(&arena), relay_proof_recovery_and_cleanup, mutant = mode), mode) {
				return
			}
		}
	}

	@(private = "file")
	relay_proof_stale_draft :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		if !relay_proof_steps(p, RELAY_PROOF_PUBLISH) ||
		   !relay_proof_steps(p, {{"exchange", {"Original", "Base"}, "Page"}}) ||
		   !relay_proof_steps(p, RELAY_PROOF_DRAIN) ||
		   !relay_proof_steps(p, {{"promote", {"Exact", "Commit"}, "Ok"}}) {
			return false
		}
		frame, prior, stamp := relay_proof_draft_image(p) or_return
		if !testing.expect(p.t, frame == "Original" && prior == "Prior" && stamp == INBOXPROOF_RELAY_BASE + 300) do return false
		cleaned := mode == "owner-after" || mode == "raw-after"
		if cleaned && !relay_proof_steps(p, {{"settled", {"Successor", "Exact", "Commit"}, "True"}}) do return false
		clock := "AtExpiry" if cleaned else "AfterExpiry"
		if mode == "raw-after" || mode == "raw-before" {
			// A separate fixture owns this draft. Replacing the predecessor
			// in both operands still cannot authenticate the captured draft.
			req, obs := p.request, p.draft
			prior_read := ees_relay_test_readback(req.state)
			req.ticket.predecessor = {1, p.original.token}
			obs.ticket = req.ticket
			p.seconds = INBOXPROOF_RELAY_BASE + (600 if cleaned else 601)
			if !testing.expect(p.t, ees_relay_prepare(req.state, req, obs) == .Denied) do return false
			substituted := ees_relay_test_readback(req.state)
			if !testing.expect(p.t, substituted.draft == prior_read.draft &&
			   substituted.test.prepare_clock_reads == prior_read.test.prepare_clock_reads) {
			return false
		}
			got := ees_relay_prepare(p.request.state, p.request, p.draft)
			return testing.expect(p.t, got == (.Duplicate if cleaned else .Publish) &&
				ees_relay_test_readback(req.state).draft.key.len == 0 &&
				relay_proof_image(p, 1, false, true, true, true, !cleaned))
		}
		if !relay_proof_steps(p, {{"prepare", {"Exact", clock, "Commit"}, "Denied"}}) ||
		   !relay_proof_image(p, 1, false, true, true, true, !cleaned) {
			return false
		}
		after_frame, after_prior, after_stamp := relay_proof_draft_image(p) or_return
		if !testing.expect(p.t, after_frame == frame && after_prior == prior && after_stamp == stamp) do return false
		if !relay_proof_steps(p, {
			{"disconnect", {}, "Closed"}, {"connect", {}, "Open"},
			{"exchange", {"Original", "AtExpiry" if cleaned else "Base"}, "Page"},
		   }) {
			return false
		}
		_, new_prior, _ := relay_proof_draft_image(p) or_return
		return testing.expect(p.t, new_prior == "Successor") &&
			relay_proof_steps(p, {{"prepare", {"Exact", clock, "Commit"}, "Duplicate" if cleaned else "Denied"}}) &&
			relay_proof_image(p, 1, false, true, true, true, !cleaned) &&
			relay_proof_count(p, "SELECT count(*) FROM replay WHERE expires=2000000600", 1)
	}

	@(test)
	inboxproof_relay_draft_predecessor_ownership :: proc(t: ^testing.T) {
		for mode in ([]string{"owner-before", "owner-after", "raw-before", "raw-after"}) {
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
			defer virtual.arena_destroy(&arena)
			if !testing.expect(t, relay_proof_fixture(t, "relay/draft-predecessor-ownership",
				virtual.arena_allocator(&arena), relay_proof_stale_draft, mutant = mode), mode) {
				return
			}
		}
	}

	@(private = "file")
	relay_proof_candidate_evidence :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		slash := strings.index_byte(mode, '/')
		if slash < 0 || !relay_proof_steps(p, RELAY_PROOF_PUBLISH) do return false
		stage, evidence := mode[:slash], mode[slash+1:]
		if stage == "verify" {
			return relay_proof_steps(p, {
				{"saveCandidate", {"Exact", "Commit"}, "Ok"}, {"reopen", {"Prior", "Base"}, "Page"},
				{"verifyBatch", {evidence}, "Suspended"},
			}) && relay_proof_image(p, 0, true, false, false, false, true)
		}
		if stage == "disabled" {
			cp := ees_checkpoint_disk(&p.reader.store, p.a) or_return
			req := relay_proof_request(p, &cp)
			page := ees_relay_recover_owner(&p.server.sources, p.reader, req)
			if !testing.expect(p.t, page.result == .Page) do return false
			ees_source_disable(p.reader)
			wire := [1]string{p.original.wire}
			route := [1]evs.Remote_Route{}
			accepted := ees_remote_candidate_from_recovery(&p.server.sources, p.reader, &cp,
				req, page, p.original.token, wire[:], route[:], p.a)
			return testing.expect(p.t, !accepted && p.reader.disabled && cp.batch == "") &&
				relay_proof_image(p, 0, false, false, false, false, true)
		}
		if stage == "ambiguous" {
			if !relay_proof_steps(p, {
				{"exchange", {"Original", "Base"}, "Page"}, {"saveCandidate", {"Exact", "New"}, "Unknown"},
			   }) || !relay_proof_image(p, 0, true, false, false, false, true) {
				return false
			}
			frame, prior, stamp := relay_proof_draft_image(p) or_return
			return testing.expect(p.t, frame == "Original" && prior == "Prior" && stamp == INBOXPROOF_RELAY_BASE + 300) &&
				relay_proof_steps(p, {
					{"disconnect", {}, "Closed"}, {"connect", {}, "Open"},
					{"reopen", {"Prior", "Base"}, "Page"}, {"verifyBatch", {"Exact"}, "Ok"},
				}) && relay_proof_image(p, 0, true, false, false, false, true)
		}
		return relay_proof_steps(p, {
			{"exchange", {"Original", "Base"}, "Page"},
			{"saveCandidate", {evidence, "Commit"}, "Suspended"},
		}) && relay_proof_image(p, 0, false, false, false, false, true)
	}

	@(test)
	inboxproof_relay_candidate_refuses_changed_evidence :: proc(t: ^testing.T) {
		for mode in ([]string{"save/Ticket", "save/Page", "save/Routes", "save/Candidate",
			"verify/Ticket", "verify/Page", "verify/Routes", "verify/Candidate", "disabled/Exact", "ambiguous/Exact"}) {
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
			defer virtual.arena_destroy(&arena)
			if !testing.expect(t, relay_proof_fixture(t, "relay/candidate-evidence",
				virtual.arena_allocator(&arena), relay_proof_candidate_evidence, mutant = mode), mode) {
				return
			}
		}
	}

	@(private = "file")
	relay_proof_profile_vectors :: proc(p: ^Relay_Proof, _: ^q.Trace, _: string) -> bool {
		return relay_proof_steps(p, {
			{"connect", {}, "Open"}, {"exchange", {"WrongHost", "Base"}, "Invalid"},
			{"connect", {}, "Open"}, {"exchange", {"IncompleteFrame", "Base"}, "Invalid"},
			{"connect", {}, "Open"}, {"exchange", {"TooEarly", "Base"}, "Invalid"},
			{"connect", {}, "Open"}, {"exchange", {"TooLate", "Base"}, "Invalid"},
			{"connect", {}, "Open"}, {"exchange", {"Early", "Base"}, "Page"}, {"disconnect", {}, "Closed"},
			{"connect", {}, "Open"}, {"exchange", {"Original", "Base"}, "Page"}, {"disconnect", {}, "Closed"},
			{"connect", {}, "Open"}, {"reopen", {"Prior", "Base"}, "Idle"},
		}) && testing.expect(p.t, p.peer_upgrades == 6 && p.peer_frames == 6 &&
			relay_proof_count(p, "SELECT count(*) FROM pending", 0) && relay_proof_count(p, "SELECT count(*) FROM replay", 0))
	}

	@(test)
	inboxproof_relay_signed_profiles_and_skew :: proc(t: ^testing.T) {
		for profile in ([]string{"svix-v1", "timestamp-body-v1"}) {
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
			defer virtual.arena_destroy(&arena)
			if !testing.expect(t, relay_proof_fixture(t, "relay/signed-profiles-and-skew",
				virtual.arena_allocator(&arena), relay_proof_profile_vectors, profile = profile), profile) {
				return
			}
		}
	}

	@(private = "file")
	relay_proof_all_prefixes :: proc(p: ^Relay_Proof, _: ^q.Trace, _: string) -> bool {
		if !relay_proof_steps(p, {{"connect", {}, "Open"}}) do return false
		cp := ees_checkpoint_disk(&p.reader.store, p.a) or_return
		if !relay_proof_transport(p, &cp) do return false
		path, alloc := strings.concatenate({p.dir, "/frame-size"}, p.a)
		if alloc != nil do return false
		_, safe := inboxproof_path(path, p.a)
		if !safe do return false
		raw, read := os.read_entire_file(path, p.a)
		if read != nil do return false
		size := evs.parse_integer(string(raw)) or_return
		// The fixed signed JSON envelope uses the 16-bit WebSocket length.
		if !testing.expect(p.t, size > 126 && size <= 1024) do return false
		for prefix in 1..<size {
			if !relay_proof_steps(p, {
				{"fragment", {fmt.tprintf("Prefix %d", prefix)}, "Partial"},
				{"lost", {}, "Transient"}, {"connect", {}, "Open"}, {"reopen", {"Prior", "Base"}, "Idle"},
			}) || !relay_proof_count(p, "SELECT count(*) FROM pending", 0) ||
			   !relay_proof_count(p, "SELECT count(*) FROM replay", 0) {
				return false
			}
		}
		return testing.expect(p.t, p.peer_frames == 0 && p.peer_fragments == int(size - 1) &&
			p.peer_upgrades == p.peer_fragments && !p.tls_active)
	}

	@(test)
	inboxproof_relay_all_partial_frame_prefixes :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		testing.expect(t, relay_proof_fixture(t, "relay/all-partial-frame-prefixes",
			virtual.arena_allocator(&arena), relay_proof_all_prefixes))
	}

	@(private = "file")
	relay_proof_prepare_refusals :: proc(p: ^Relay_Proof, clock: string) -> bool {
		for evidence in ([]string{"Registration", "Ticket", "Predecessor", "Digest", "Authority"}) {
			if !relay_proof_steps(p, {{"prepare", {evidence, clock, "Commit"}, "Denied"}}) do return false
		}
		return true
	}

	@(private = "file")
	relay_proof_retained_digests :: proc(p: ^Relay_Proof, _: ^q.Trace, _: string) -> bool {
		if !relay_proof_steps(p, {{"connect", {}, "Open"}, {"exchange", {"Original", "Base"}, "Page"}}) ||
		   !relay_proof_prepare_refusals(p, "Base") ||
		   !relay_proof_steps(p, {
			{"prepare", {"Exact", "Zero", "Commit"}, "Denied"},
			{"prepare", {"Exact", "Overflow", "Commit"}, "Denied"},
			{"prepare", {"Exact", "AfterExpiry", "Commit"}, "Denied"},
			{"prepare", {"Exact", "Base", "Commit"}, "Publish"},
			{"exchange", {"Original", "Base"}, "Page"},
		   }) || !relay_proof_prepare_refusals(p, "AfterExpiry") ||
		   !relay_proof_steps(p, {{"prepare", {"Exact", "AfterExpiry", "Commit"}, "Publish"}}) ||
		   !relay_proof_steps(p, RELAY_PROOF_DRAIN) || !relay_proof_steps(p, {
			{"promote", {"Exact", "Commit"}, "Ok"},
			{"settled", {"Successor", "Exact", "Commit"}, "True"},
		   }) {
			return false
		}

		db: rawptr
		seed :: "INSERT INTO replay SELECT 'aged',signed,canonical,1 FROM replay WHERE key='signed-one'"
		opened := inboxproof_sql_open(p.db, &db, 2, nil) == 0
		added := opened && inboxproof_sql_exec(db, seed, nil, nil, nil) == 0
		if db != nil && inboxproof_sql_close(db) != 0 do return false
		if !added do return false

		return relay_proof_steps(p, {
			{"exchange", {"Original", "BeforeExpiry"}, "Page"},
			{"prepare", {"Exact", "BeforeExpiry", "Commit"}, "Duplicate"},
			{"exchange", {"Original", "AtExpiry"}, "Page"},
			{"prepare", {"Exact", "AtExpiry", "Commit"}, "Duplicate"},
			{"exchange", {"SignedConflict", "AtExpiry"}, "Page"},
			{"prepare", {"Exact", "AtExpiry", "Commit"}, "Denied"},
			{"disconnect", {}, "Closed"}, {"connect", {}, "Open"},
			{"exchange", {"CanonicalConflict", "AtExpiry"}, "Page"},
			{"prepare", {"Authority", "AtExpiry", "Commit"}, "Denied"},
			{"prepare", {"Exact", "AfterExpiry", "Commit"}, "Denied"},
			{"prepare", {"Exact", "AtExpiry", "Commit"}, "Denied"},
			{"disconnect", {}, "Closed"}, {"connect", {}, "Open"},
			{"exchange", {"BodyConflict", "AtExpiry"}, "Page"},
			{"prepare", {"Exact", "AtExpiry", "Commit"}, "Denied"},
			{"disconnect", {}, "Closed"}, {"connect", {}, "Open"},
			{"exchange", {"Original", "AfterExpiry"}, "Invalid"},
		}) && testing.expect(p.t,
			relay_proof_count(p, "SELECT count(*) FROM replay WHERE key='aged' AND expires=1", 1) &&
			relay_proof_count(p, "SELECT count(*) FROM replay WHERE key='signed-one' AND expires=2000000600", 1) &&
			relay_proof_count(p, "SELECT count(*) FROM replay", 2) && relay_proof_image(p, 1, false, true, true, true, false))
	}

	@(test)
	inboxproof_relay_retained_digest_and_clock_controls :: proc(t: ^testing.T) {
		arena: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
		defer virtual.arena_destroy(&arena)
		testing.expect(t, relay_proof_fixture(t, "relay/retained-digests",
			virtual.arena_allocator(&arena), relay_proof_retained_digests))
	}

	@(private = "file")
	relay_proof_room_identity :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		if !relay_proof_steps(p, {
			{"seedQuota", {"Full"}, "Ok"}, {"connect", {}, "Open"}, {"exchange", {"Room", "AtExpiry"}, "Page"},
			{"prepare", {"Exact", "AtExpiry", "Commit"}, "Hold"},
		   }) || !relay_proof_count(p, "SELECT count(*) FROM replay WHERE expires=2000000600", 100_000) ||
		   !relay_proof_count(p, "SELECT count(*) FROM pending", 0) {
			return false
		}
		if mode == "ambiguous" {
			return relay_proof_steps(p, {{"prepare", {"Exact", "AfterExpiry", "Old"}, "Unknown"}}) &&
				relay_proof_count(p, "SELECT count(*) FROM replay WHERE expires=2000000600", 100_000) &&
				relay_proof_count(p, "SELECT count(*) FROM pending", 0) &&
				relay_proof_steps(p, {
					{"disconnect", {}, "Closed"}, {"connect", {}, "Open"}, {"reopen", {"Prior", "Base"}, "Idle"},
					{"exchange", {"Room", "AfterExpiry"}, "Page"}, {"prepare", {"Exact", "AfterExpiry", "New"}, "Unknown"},
					{"disconnect", {}, "Closed"}, {"connect", {}, "Open"}, {"reopen", {"Prior", "AfterExpiry"}, "Page"},
				}) && relay_proof_count(p, "SELECT count(*) FROM replay", 1) &&
				relay_proof_count(p, "SELECT count(*) FROM replay JOIN pending USING(key) WHERE expires=2000001201", 1)
		}
		return relay_proof_steps(p, {
			{"prepare", {"Exact", "AfterExpiry", "Commit"}, "Publish"},
			{"exchange", {"Room", "AfterExpiry"}, "Page"}, {"prepare", {"Exact", "AfterExpiry", "Commit"}, "Publish"},
			{"exchange", {"Original", "Base"}, "Page"}, {"prepare", {"Exact", "Base", "Commit"}, "Denied"},
			{"disconnect", {}, "Closed"}, {"connect", {}, "Open"},
			{"exchange", {"BodyConflict", "Base"}, "Page"}, {"prepare", {"Exact", "Base", "Commit"}, "Denied"},
			{"disconnect", {}, "Closed"}, {"connect", {}, "Open"},
		}) && relay_proof_count(p, "SELECT count(*) FROM replay", 1) &&
			relay_proof_count(p, "SELECT count(*) FROM replay JOIN pending USING(key) WHERE expires=2000001201", 1) &&
			relay_proof_steps(p, RELAY_PROOF_DRAIN) && relay_proof_steps(p, {
				{"promote", {"Exact", "Commit"}, "Ok"}, {"settled", {"Successor", "Exact", "Commit"}, "True"},
				{"exchange", {"Room", "AfterExpiry"}, "Page"}, {"prepare", {"Exact", "AfterExpiry", "Commit"}, "Duplicate"},
			}) && relay_proof_count(p, "SELECT count(*) FROM replay WHERE expires=2000001201", 1) &&
			relay_proof_image(p, 1, false, true, true, true, false)
	}

	@(test)
	inboxproof_relay_room_identity_and_rollback :: proc(t: ^testing.T) {
		for mode in ([]string{"ambiguous", "identity"}) {
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
			defer virtual.arena_destroy(&arena)
			if !testing.expect(t, relay_proof_fixture(t, "relay/room-identity",
				virtual.arena_allocator(&arena), relay_proof_room_identity, mutant = mode), mode) {
				return
			}
		}
	}

	@(private = "file")
	relay_proof_physical_sqlite_cut :: proc(p: ^Relay_Proof, _: ^q.Trace, mode: string) -> bool {
		if !relay_proof_steps(p, {{"connect", {}, "Open"}, {"exchange", {"Original", "Base"}, "Page"}}) do return false
		cut := Relay_Proof_Cut{saved_dir = -1, replacement = -1}
		// lifetime: the SQLite profile hook borrows this cut through the
		// synchronous prepare and is unregistered before any readback.
		if !relay_proof_cut_begin(p, rawptr(&cut), mode) do return false
		got := ees_relay_prepare_owner(&p.server.sources, p.reader, p.request, p.draft)
		if !relay_proof_cut_end(p, &cut) do return false
		if !testing.expect(p.t, got == .Unknown && ees_relay_test_readback(p.request.state).needs_reopen) do return false
		p.history.needs_reopen = true
		committed := mode == "New"
		if !relay_proof_count(p, "SELECT count(*) FROM replay", 1 if committed else 0) ||
		   !relay_proof_count(p, "SELECT count(*) FROM pending", 1 if committed else 0) {
			return false
		}
		if committed {
			id, _, valid := relay_proof_reference(p, "Original")
			if !valid do return false
			p.original = id
		}
		if !relay_proof_steps(p, {
			{"disconnect", {}, "Closed"}, {"connect", {}, "Open"}, {"reopen", {"Prior", "Base"}, "Page" if committed else "Idle"},
		   }) {
			return false
		}
		if !committed && !relay_proof_steps(p, {
			{"exchange", {"Original", "Base"}, "Page"}, {"prepare", {"Exact", "Base", "Commit"}, "Publish"},
		   }) {
			return false
		}
		if !relay_proof_steps(p, RELAY_PROOF_DRAIN) ||
		   !relay_proof_steps(p, {
			{"promote", {"Exact", "Commit"}, "Ok"}, {"reopen", {"Successor", "Base"}, "Idle"},
		   }) || !relay_proof_image(p, 1, false, true, true, true, true) {
			return false
		}
		cp := ees_checkpoint_disk(&p.reader.store, p.a) or_return
		cut = {saved_dir = -1, replacement = -1}
		// lifetime: same synchronous registration scope for pending deletion.
		if !relay_proof_cut_begin(p, rawptr(&cut), mode) do return false
		settled := p.reader.remote.driver.settled(p.reader.remote.state, cp.remote_position)
		if !relay_proof_cut_end(p, &cut) do return false
		read := ees_relay_test_readback(p.reader.remote.state)
		if !testing.expect(p.t, !settled && read.needs_reopen && read.recovered_promotion == !committed) do return false
		p.history.needs_reopen = read.needs_reopen
		return relay_proof_image(p, 1, false, true, true, true, !committed) &&
			relay_proof_steps(p, {{"reopen", {"Successor", "Base"}, "Idle"}}) &&
			testing.expect(p.t, ees_relay_recovered_promotion(p.reader.remote.state) == !committed &&
				relay_proof_count(p, "SELECT count(*) FROM replay WHERE expires=2000000600", 1))
	}

	@(test)
	inboxproof_relay_sqlite_lock_and_sync_cuts :: proc(t: ^testing.T) {
		for mode in ([]string{"Old", "New"}) {
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
			defer virtual.arena_destroy(&arena)
			if !testing.expect(t, relay_proof_fixture(t, "relay/sqlite-lock-and-sync-cuts",
				virtual.arena_allocator(&arena), relay_proof_physical_sqlite_cut, mutant = mode), mode) {
				return
			}
		}
	}
}
