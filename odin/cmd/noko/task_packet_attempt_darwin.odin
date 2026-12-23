#+build darwin
package main

// The sealed packet side of the attempt host. It maps one granted command to
// the runhost store and returns the record shape that the replies are built
// from. A packet grant never reaches the work board.

import "base:runtime"
import runhost "../../runhost"
import ta "../../taskattempt"
import wb "../../workboard"

@(private = "file")
task_packet_record :: proc(lease: ^runhost.Task_Lease) -> (record: ta.Record, code: runhost.Task_Code) {
	attempt, attempt_ok := ta.text_make(runhost.task_text(&lease.attempt))
	session, session_ok := ta.text_make(runhost.task_text(&lease.session))
	host, host_ok := ta.text_make(runhost.task_text(&lease.host))
	handover, handover_ok := ta.text_make(runhost.task_text(&lease.handover))
	if !attempt_ok || !session_ok || !host_ok || !handover_ok {return {}, .Internal}
	record.attempt, record.session, record.host = attempt, session, host
	record.source.handover = handover
	record.expiry_ms, record.fence = lease.expiry, lease.fence
	// A replay carries no resume step or digest. Only a claim projects them.
	record.source.resume_step, _ = ta.text_make(runhost.task_text(&lease.resume))
	for i in 0 ..< len(record.source.digest) {
		nibble :: proc(c: u8) -> u8 {return c - '0' if c <= '9' else c - 'a' + 10}
		record.source.digest[i] = nibble(lease.digest[2 * i]) << 4 | nibble(lease.digest[2 * i + 1])
	}
	return record, .None
}

@(private = "file")
task_packet_bound :: proc(server: ^Attempt_Server, cmd: ^wb.Attempt_Command) -> runhost.Task_Bound {
	b := &server.binding.lease
	return {
		device = server.binding.device,
		inode = server.binding.inode,
		expected_version = server.grant.expected,
		revision = server.grant.revision,
		actor = ta.text_of(&b.actor),
		host = ta.text_of(&b.host),
		attempt = ta.text_of(&b.attempt),
		session = ta.text_of(&b.session),
		generation = b.generation,
		fence = b.fence,
		credential = cmd.credential,
	}
}

task_packet_take :: proc(server: ^Attempt_Server, cmd: ^wb.Attempt_Command) -> (record: ta.Record, code: runhost.Task_Code) {
	sealed := &server.binding.sealed
	claim := runhost.Task_Claim{
		device = server.binding.device,
		inode = server.binding.inode,
		expected_version = server.grant.expected,
		revision = server.grant.revision,
		generation = sealed.generation,
		fence = sealed.fence,
		handover = sealed.handover,
		source_attempt = sealed.source_attempt,
		source_session = sealed.source_session,
		digest = sealed.digest,
		actor = server.grant.principal,
		host = server.grant.host,
		attempt = ta.text_of(&cmd.binding.attempt),
		session = ta.text_of(&cmd.binding.session),
		decision = ta.text_of(&cmd.decision),
		traits = sealed.traits[:sealed.trait_count],
		verifier = cmd.credential,
	}
	lease, got := runhost.task_claim(server.grant.root, server.grant.topic_text, server.grant.task_text, claim, runtime.heap_allocator())
	if got != .None {return {}, got}
	return task_packet_record(&lease)
}

task_packet_beat :: proc(server: ^Attempt_Server, cmd: ^wb.Attempt_Command) -> (record: ta.Record, code: runhost.Task_Code) {
	lease, got := runhost.task_beat(server.grant.root, server.grant.topic_text, server.grant.task_text, task_packet_bound(server, cmd), runtime.heap_allocator())
	if got != .None {return {}, got}
	return task_packet_record(&lease)
}

task_packet_settle :: proc(server: ^Attempt_Server, cmd: ^wb.Attempt_Command) -> (record: ta.Record, code: runhost.Task_Code) {
	report := runhost.Task_Settlement{
		receipt_only = server.binding.receipt_only,
		decision = ta.text_of(&cmd.decision),
		evidence = cmd.evidence,
		payload = cmd.payload,
	}
	lease, got := runhost.task_settle(server.grant.root, server.grant.topic_text, server.grant.task_text, task_packet_bound(server, cmd), &report, runtime.heap_allocator())
	if got != .None {return {}, got}
	// The replay lease has no digest. Settlement replies do not project it.
	return task_packet_record(&lease)
}
