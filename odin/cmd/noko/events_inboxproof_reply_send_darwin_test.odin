#+test
#+build darwin
package main

@(require) import "core:fmt"
@(require) import "core:strings"
@(require) import "core:sync"
@(require) import "core:thread"
@(require) import "core:sys/posix"
@(require) import evs "../../eventsserve"
@(require) import rh "../../runhost"
@(require) import task "../../taskcommand"
@(require) import tr "../../taskreconcile"

when NOKO_INBOXPROOF {
	@(private)
	Inboxproof_Reply_Send_Point :: enum { None, Fenced, Entered, Transport, Done }

	@(private)
	Inboxproof_Reply_Send :: struct {
		worker: ^thread.Thread,
		ready, next: sync.Sema,
		point: Inboxproof_Reply_Send_Point,
		r: ^Inboxproof_Reply_Replay,
		custody: ^rh.Inbound_Custody,
		binding: rh.Inbound_Binding,
		effect: rh.Inbound_Effect,
		current, write, wrote, stale, authorized, fault, park: bool,
		checks: int,
		callbacks: i64,
		observation: rh.Inbound_Observation,
		status: rh.Inbound_Status,
	}

	// The worker publishes each boundary through ready and waits for next.
	// The trace owner only inspects or changes shared data at those rendezvous
	// or after joining. The custody and production call stay on one stack
	// through fence, authority, transport and settlement.
	@(private = "file")
	inboxproof_reply_pause :: proc(s: ^Inboxproof_Reply_Send, point: Inboxproof_Reply_Send_Point) {
		s.point = point
		sync.sema_post(&s.ready)
		sync.sema_wait(&s.next)
	}

	@(private = "file")
	inboxproof_reply_send_current :: proc(user: rawptr, b: rh.Inbound_Binding) -> bool {
		s := (^Inboxproof_Reply_Send)(user)
		if b != s.binding do return false
		s.checks += 1
		if s.checks == 3 {
			s.authorized = inboxproof_reply_check_fence(&s.r.probe, false)
			s.fault = !s.authorized
			if s.park do inboxproof_reply_pause(s, .Fenced)
			if !s.authorized do return false
		}
		if !s.current do return false
		return inboxproof_reply_send_projection(s, b)
	}

	@(private = "file")
	inboxproof_reply_send_projection :: proc(s: ^Inboxproof_Reply_Send, b: rh.Inbound_Binding) -> bool {
		r := s.r
		w: Ees_Reply_Witness
		if !ees_remote_recheck(&r.server.sources, r.reader, r.a) ||
		   !inboxproof_reply_read_witness(r, &w) || !w.present { return false }
		job := Ees_Reply_Run{head = &r.head, binding = b, receipt = r.receipt, witness = &w}
		return r.log_synced && ees_reply_projected_recovery(&job, w.pending.key, s.custody.id, w.pending.witness)
	}

	@(private)
	INBOXPROOF_REPLY_POSTS :: cstring("fixture-posts")

	@(private = "file")
	inboxproof_reply_post :: proc(dir: i32, id: rh.Inbound_ID) -> bool {
		// This private sink is the synthetic transport. The callback can
		// enter without writing, and recovery can inspect it after reopen.
		fd := posix.openat(posix.FD(dir), INBOXPROOF_REPLY_POSTS,
			{.WRONLY, .APPEND, .CREAT, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd < 0 do return false
		line: [41]u8
		session := id
		copy(line[:40], session.value[:])
		line[40] = '\n'
		written := rd_write(i32(fd), line[:]) && rd_sync(i32(fd))
		return posix.close(fd) == .OK && written && rd_sync(dir)
	}

	@(private = "file")
	inboxproof_reply_send_once :: proc(user: rawptr, ticket: rh.Inbound_Ticket) -> rh.Inbound_Completion {
		s := (^Inboxproof_Reply_Send)(user)
		s.callbacks += 1
		s.authorized = s.authorized && ticket.session == s.custody.id && ticket.attempt == ticket.session &&
			ticket.generation == 1 && ticket.binding == s.binding && ticket.text == s.effect.text &&
			inboxproof_reply_check_fence(&s.r.probe, false) && inboxproof_reply_send_projection(s, ticket.binding)
		s.fault = !s.authorized
		if s.park do inboxproof_reply_pause(s, .Entered)
		if s.write {
			s.wrote = inboxproof_reply_post(s.r.cfg.root_fd, ticket.session)
			s.fault = s.fault || !s.wrote
		}
		if s.park do inboxproof_reply_pause(s, .Transport)
		completion := rh.Inbound_Completion{ticket.session, ticket.attempt, ticket.generation, s.observation}
		if s.stale do completion.generation += 1
		return completion
	}

	@(private = "file")
	inboxproof_reply_send_clock :: proc(user: rawptr) -> tr.Instant {
		s := (^Inboxproof_Reply_Send)(user)
		if s.point == .Fenced do inboxproof_reply_pause(s, .Transport)
		return s.r.at
	}

	@(private = "file")
	inboxproof_reply_send_worker :: proc(s: ^Inboxproof_Reply_Send) {
		s.status = rh.inbound_send(s.custody, s.binding, s.effect,
			{s, inboxproof_reply_send_current, inboxproof_reply_send_once, inboxproof_reply_send_clock}, s.r.at)
		s.point = .Done
		sync.sema_post(&s.ready)
	}

	@(private = "file")
	inboxproof_reply_send_wait :: proc(s: ^Inboxproof_Reply_Send) {
		sync.sema_wait(&s.ready)
		if s.point == .Done {
			thread.destroy(s.worker)
			s.worker = nil
		}
	}

	@(private)
	inboxproof_reply_send_next :: proc(s: ^Inboxproof_Reply_Send) {
		sync.sema_post(&s.next)
		inboxproof_reply_send_wait(s)
	}

	@(private)
	inboxproof_reply_hold :: proc(r: ^Inboxproof_Reply_Replay, exclusive: bool) -> bool {
		sql := cstring("BEGIN; SELECT count(*) FROM workflow_inbound_receipt_state")
		if exclusive do sql = "BEGIN EXCLUSIVE"
		r.probe.held = inboxproof_sql_exec(r.probe.db, sql, nil, nil, nil) == 0
		if !r.probe.held do _ = inboxproof_sql_exec(r.probe.db, "ROLLBACK", nil, nil, nil)
		return r.probe.held
	}

	@(private)
	inboxproof_reply_unhold :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		if !r.probe.held do return true
		ok := inboxproof_sql_exec(r.probe.db, "ROLLBACK", nil, nil, nil) == 0
		r.probe.held = false
		return ok
	}

	@(private)
	inboxproof_reply_stop_send :: proc(r: ^Inboxproof_Reply_Replay) -> bool {
		s := &r.send
		if s.worker == nil do return inboxproof_reply_unhold(r)
		// No completion can reach the journal when the owner dies at a
		// rendezvous. First drain without an exchange, then block settlement.
		if s.point == .Fenced || s.point == .Entered {
			s.current, s.write = false, false
			inboxproof_reply_send_next(s)
		}
		ok := s.point == .Transport && inboxproof_reply_hold(r, true)
		s.observation = .Unknown
		inboxproof_reply_send_next(s)
		return inboxproof_reply_unhold(r) && ok && s.status == .Busy && !s.fault
	}

	@(private)
	inboxproof_reply_parse_steps :: proc(count: int, r: ^Inboxproof_Reply_Replay) -> task.Inbound_Parse {
		wire := evs.writer(r.a, task.INBOUND_MAX_SOURCE_BYTES)
		evs.put(&wire, `{"id":"chat-test","nodes":[{"id":"data","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"enabled":true}}},{"id":"reply","kind":"plugin","pluginId":"noko/chat-reply-worker","version":"1","config":{"textTemplate":"synthetic reply"}}],"steps":[`)
		for i in 0 ..< count-1 {
			evs.put(&wire, fmt.tprintf(`{{"id":"s%d","nodeId":"data","transitions":[{{"toStepId":"s%d"}}]}},`, i, i+1))
		}
		evs.put(&wire, fmt.tprintf(`{{"id":"s%d","nodeId":"reply"}}]}}`, count-1))
		if wire.failed do return .Out_Of_Memory
		_, parsed := task.inbound_parse(r.b.key.workflow, string(wire.bytes[:]), r.a, r.a)
		return parsed
	}

	@(private)
	inboxproof_reply_steps_over :: proc(r: ^Inboxproof_Reply_Replay, id: rh.Inbound_ID) -> (Inboxproof_Reply_Result, bool) {
		// Graph admission prevents an oversized plan from reaching the
		// journal. Check the adjacent valid graph through the same parser.
		boundary := inboxproof_reply_parse_steps(task.INBOUND_MAX_STEPS, r)
		rejected := inboxproof_reply_parse_steps(task.INBOUND_MAX_STEPS+1, r)
		if boundary != .Worker || rejected != .Invalid do return {}, false
		return {"Stopped", id}, true
	}

	@(private)
	inboxproof_reply_padded_value :: proc(size: int, r: ^Inboxproof_Reply_Replay) -> (string, bool) {
		prefix :: `{"padding":"`
		suffix :: `"}`
		value, err := make([]u8, size, r.a)
		if err != nil do return "", false
		copy(value, prefix)
		for &byte in value[len(prefix):len(value)-len(suffix)] do byte = 'x'
		copy(value[len(value)-len(suffix):], suffix)
		return string(value), true
	}

	@(private)
	inboxproof_reply_effect :: proc(r: ^Inboxproof_Reply_Replay, input: string) -> (out: rh.Inbound_Effect, ok: bool) {
		effect := rh.Inbound_Effect{r.b.worker_step, r.b.worker_node, r.b.input, "synthetic reply"}
		switch input {
		case "TextOver":
			text, err := strings.repeat("€", 1365, r.a)
			if err != nil do return {}, false
			whole, alloc_err := strings.concatenate({text, "xx"}, r.a)
			if alloc_err != nil do return {}, false
			effect.text = whole
		case "ValueOver":
			effect.input = inboxproof_reply_padded_value(rh.INBOUND_VALUE_LIMIT + 1, r) or_return
		case "DiscordOver":
			text, err := strings.repeat("é", 2001, r.a)
			if err != nil do return {}, false
			effect.text = text
			if r.b.platform != .Discord do return {}, false
		}
		return effect, true
	}

	@(private)
	inboxproof_reply_repeat_send :: proc(r: ^Inboxproof_Reply_Replay, custody: ^rh.Inbound_Custody,
		input: string) -> (status: rh.Inbound_Status, ok: bool) {
		effect := inboxproof_reply_effect(r, input) or_return
		s := Inboxproof_Reply_Send{r = r, custody = custody, binding = r.b, effect = effect,
			current = input != "Stale", write = true, observation = .Confirmed}
		actual := rh.inbound_send(custody, s.binding, effect,
			{&s, inboxproof_reply_send_current, inboxproof_reply_send_once, inboxproof_reply_send_clock}, r.at)
		r.send.callbacks += s.callbacks
		return actual, s.callbacks == 0 && !s.wrote && !s.fault
	}

	@(private)
	inboxproof_reply_start_send :: proc(r: ^Inboxproof_Reply_Replay, custody: ^rh.Inbound_Custody,
		effect: rh.Inbound_Effect, current: bool) -> bool {
		s := &r.send
		s^ = {r = r, custody = custody, binding = r.b, effect = effect,
			current = current, park = true, callbacks = s.callbacks}
		// lifetime: r owns the stable send field and joins the worker before
		// closing any stores or destroying the trace fixture.
		s.worker = thread.create_and_start_with_poly_data(s, inboxproof_reply_send_worker)
		if s.worker == nil do return false
		inboxproof_reply_send_wait(s)
		return !s.fault
	}
}
