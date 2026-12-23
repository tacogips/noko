#+build darwin
package main

// The launch operands and the private FD 3 binding of `noko task serve
// --attempts`. Both are complete before any bind. Request data never widens
// them.

import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import ta "../../taskattempt"
import th "../../taskhandover"
import wb "../../workboard"
import workcli "../../workcli"
import gql "../../../vendor/odin-graphql/graphql"

TASK_BINDING_BYTES :: 32 * 1024
// Sequence numbers must survive the GraphQL Int type.
TASK_MAX_WIRE_INT :: u64(2147483646)

Task_Operation :: enum u8 {
	Takeover,
	Heartbeat,
	Report,
}

task_field_name :: proc(op: Task_Operation) -> string {
	switch op {
	case .Takeover: return "takeoverTask"
	case .Heartbeat: return "heartbeatAttempt"
	case .Report: return "reportAttempt"
	}
	return ""
}

// Strings borrow argv for the whole run.
Task_Grant :: struct {
	root:          string,
	topic_text:    string,
	task_text:     string,
	revision_text: string,
	expected_text: string,
	principal:     string,
	host:          string,
	operation:     Task_Operation,
	topic:         wb.Topic_ID,
	task:          u64,
	revision:      u64,
	expected:      u64,
	// A t- identifier selects the sealed packet store. Never both namespaces.
	packet:        bool,
}

// The operator's expectation of one sealed packet and the trusted placement.
// Strings live as long as the decode arena.
Task_Packet_Grant :: struct {
	handover:       string,
	source_attempt: string,
	source_session: string,
	digest:         string,
	generation:     u64,
	fence:          u64,
	traits:         [th.MAX_TRAITS]string,
	trait_count:    int,
}

Task_Binding :: struct {
	device:          u64,
	inode:           u64,
	source:          ta.Source,
	sealed:          Task_Packet_Grant,
	lease:           ta.Binding,
	receipt_only:    bool,
	snapshot_digest: ta.Digest,
	granted:         ta.Items,
}

// Canonical unsigned decimal.
task_decimal :: proc(s: string) -> (u64, bool) {
	if len(s) < 1 || len(s) > 20 || (len(s) > 1 && s[0] == '0') {return 0, false}
	v: u64
	for ch in transmute([]u8)s {
		if ch < '0' || ch > '9' {return 0, false}
		d := u64(ch - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

// The exact serve tail after `task`. Order is fixed, so a repeated, missing,
// mixed or extra flag cannot match.
task_attempts_parse :: proc(tail: []string) -> (g: Task_Grant, ok: bool) {
	if len(tail) != 24 {return {}, false}
	if tail[0] != "serve" || tail[1] != "--attempts" || tail[2] != "--store" || tail[4] != "--topic" ||
	   tail[6] != "--task" || tail[8] != "--revision" || tail[10] != "--profile" || tail[11] != "local" ||
	   tail[12] != "--target" || tail[13] != "local" || tail[14] != "--operation" || tail[16] != "--write" ||
	   tail[17] != "--expected" || tail[19] != "--principal" || tail[21] != "--host" || tail[23] != "--once" {
		return {}, false
	}
	g.root, g.topic_text, g.task_text = tail[3], tail[5], tail[7]
	g.revision_text, g.expected_text = tail[9], tail[18]
	g.principal, g.host = tail[20], tail[22]
	switch tail[15] {
	case "takeoverTask": g.operation = .Takeover
	case "heartbeatAttempt": g.operation = .Heartbeat
	case "reportAttempt": g.operation = .Report
	case: return {}, false
	}
	topic, topic_ok := wb.topic_make(g.topic_text)
	g.packet = strings.has_prefix(g.task_text, "t-")
	task: u64
	task_ok: bool
	if g.packet {
		task_ok = th.task_id_ok(g.task_text) && th.topic_ok(g.topic_text)
	} else {
		task, task_ok = task_decimal(g.task_text)
		task_ok = task_ok && task != 0
	}
	revision, revision_ok := task_decimal(g.revision_text)
	expected, expected_ok := task_decimal(g.expected_text)
	_, principal_ok := ta.text_make(g.principal)
	_, host_ok := ta.text_make(g.host)
	if !topic_ok || !task_ok || !revision_ok || !expected_ok || !principal_ok || !host_ok || !workcli.path_ok(g.root) {
		return {}, false
	}
	g.topic, g.task, g.revision, g.expected = topic, task, revision, expected
	return g, true
}

// Exactly these keys, returned in the order named.
task_fields :: proc(v: gql.Value, names: []string, out: []gql.Value) -> bool {
	if v.kind != .Object || len(v.fields) != len(names) || len(out) < len(names) {return false}
	for name, i in names {
		got, ok := gql.value_get(v, name)
		if !ok {return false}
		out[i] = got
	}
	return true
}

task_id_value :: proc(v: gql.Value) -> (ta.Text, bool) {
	if v.kind != .String {return {}, false}
	return ta.text_make(v.s)
}

task_int_value :: proc(v: gql.Value) -> (u64, bool) {
	if v.kind != .Int || v.i < 0 {return 0, false}
	return u64(v.i), true
}

task_hex_value :: proc(v: gql.Value) -> (d: ta.Digest, ok: bool) {
	if v.kind != .String || len(v.s) != 64 {return {}, false}
	for i in 0 ..< 64 {
		ch := v.s[i]
		n: u8
		switch ch {
		case '0' ..= '9': n = ch - '0'
		case 'a' ..= 'f': n = ch - 'a' + 10
		case: return {}, false
		}
		d[i / 2] |= n * 16 if i % 2 == 0 else n
	}
	return d, true
}

task_list_value :: proc(v: gql.Value) -> (l: ta.List, ok: bool) {
	if v.kind != .List || len(v.items) > ta.MAX_LIST {return {}, false}
	for item, i in v.items {
		t := task_id_value(item) or_return
		l.at[i] = t
	}
	l.n = u8(len(v.items))
	return l, ta.list_unique(&l)
}

@(private = "file")
task_source_value :: proc(v: gql.Value, grant: ^Task_Grant, device, inode: u64) -> (s: ta.Source, ok: bool) {
	names := [?]string{
		"handoverId", "sourceAttemptId", "sourceSessionId", "workflowId", "resumeStepId", "outcome",
		"taskRevision", "editVersion", "generation", "fence", "supersededFence", "openClaim", "liveLease",
		"requiredSteps", "deliverables", "priorExecutionIds", "contentDigest", "digest",
	}
	f: [len(names)]gql.Value
	if !task_fields(v, names[:], f[:]) {return {}, false}
	s.topic = ta.text_make(grant.topic_text) or_return
	s.task, s.device, s.inode = grant.task, device, inode
	s.handover = task_id_value(f[0]) or_return
	s.source_attempt = task_id_value(f[1]) or_return
	s.source_session = task_id_value(f[2]) or_return
	s.workflow = task_id_value(f[3]) or_return
	s.resume_step = task_id_value(f[4]) or_return
	s.outcome = task_id_value(f[5]) or_return
	s.revision = task_int_value(f[6]) or_return
	s.edit_version = task_int_value(f[7]) or_return
	s.generation = task_int_value(f[8]) or_return
	s.fence = task_int_value(f[9]) or_return
	s.superseded = task_int_value(f[10]) or_return
	if f[11].kind != .Bool || f[12].kind != .Bool {return {}, false}
	s.open_claim, s.live_lease = f[11].b, f[12].b
	s.required = task_list_value(f[13]) or_return
	s.deliverables = task_list_value(f[14]) or_return
	s.prior = task_list_value(f[15]) or_return
	s.content = task_hex_value(f[16]) or_return
	s.digest = task_hex_value(f[17]) or_return
	if s.fence >= TASK_MAX_WIRE_INT - 1 || s.generation >= TASK_MAX_WIRE_INT {return {}, false}
	return s, ta.source_valid(&s)
}

@(private = "file")
task_report_value :: proc(v: gql.Value, b: ^Task_Binding) -> bool {
	mode, has_mode := gql.value_get(v, "mode")
	if !has_mode || mode.kind != .String {return false}
	if mode.s == "receipt" {
		b.receipt_only = true
		return len(v.fields) == 1
	}
	if mode.s != "settle" {return false}
	f: [3]gql.Value
	if !task_fields(v, {"mode", "snapshotDigest", "deliverables"}, f[:]) {return false}
	digest, dok := task_hex_value(f[1])
	if !dok || f[2].kind != .List || len(f[2].items) > ta.MAX_LIST {return false}
	b.snapshot_digest = digest
	for item, i in f[2].items {
		d: [3]gql.Value
		if !task_fields(item, {"id", "length", "digest"}, d[:]) {return false}
		id, iok := task_id_value(d[0])
		length, lok := task_int_value(d[1])
		sum, sok := task_hex_value(d[2])
		if !iok || !lok || !sok {return false}
		b.granted.at[i] = ta.Item{id, length, sum}
	}
	b.granted.n = u8(len(f[2].items))
	return true
}

// The exact source key and placement of one sealed packet claim.
@(private = "file")
task_packet_grant_value :: proc(source, placement: gql.Value) -> (g: Task_Packet_Grant, ok: bool) {
	f: [6]gql.Value
	if !task_fields(source, {"handoverId", "sourceAttemptId", "sourceSessionId", "generation", "fence", "digest"}, f[:]) {return {}, false}
	for i in ([]int{0, 1, 2, 5}) {
		if f[i].kind != .String {return {}, false}
	}
	g.handover, g.source_attempt, g.source_session, g.digest = f[0].s, f[1].s, f[2].s, f[5].s
	g.generation = task_int_value(f[3]) or_return
	g.fence = task_int_value(f[4]) or_return
	p: [1]gql.Value
	if !task_fields(placement, {"traits"}, p[:]) || p[0].kind != .List || len(p[0].items) > th.MAX_TRAITS {return {}, false}
	for item, i in p[0].items {
		if item.kind != .String || !th.trait_ok(item.s) {return {}, false}
		g.traits[i] = item.s
	}
	g.trait_count = len(p[0].items)
	return g, th.handover_id_ok(g.handover)
}

// Strict agreement of the private object with the launch operands.
task_binding_decode :: proc(data: string, grant: ^Task_Grant, arena: mem.Allocator) -> (b: Task_Binding, ok: bool) {
	root := task_json_parse(data, arena) or_return
	top: [3]gql.Value
	switch grant.operation {
	case .Takeover:
		if grant.packet {
			if !task_fields(root, {"grant", "source", "placement"}, top[:]) {return {}, false}
		} else {
			if !task_fields(root, {"grant", "source"}, top[:]) {return {}, false}
		}
	case .Heartbeat: if !task_fields(root, {"grant", "lease"}, top[:]) {return {}, false}
	case .Report: if !task_fields(root, {"grant", "lease", "report"}, top[:]) {return {}, false}
	}
	names := [?]string{"operation", "topic", "task", "revision", "expected", "principal", "host", "device", "inode"}
	f: [len(names)]gql.Value
	if !task_fields(top[0], names[:], f[:]) {return {}, false}
	for v in f {
		if v.kind != .String {return {}, false}
	}
	if f[0].s != task_field_name(grant.operation) || f[1].s != grant.topic_text || f[2].s != grant.task_text ||
	   f[3].s != grant.revision_text || f[4].s != grant.expected_text || f[5].s != grant.principal || f[6].s != grant.host {
		return {}, false
	}
	b.device = task_decimal(f[7].s) or_return
	b.inode = task_decimal(f[8].s) or_return
	if grant.operation == .Takeover {
		if grant.packet {
			b.sealed = task_packet_grant_value(top[1], top[2]) or_return
		} else {
			b.source = task_source_value(top[1], grant, b.device, b.inode) or_return
		}
		return b, true
	}
	l: [4]gql.Value
	if !task_fields(top[1], {"attemptId", "sessionId", "generation", "fence"}, l[:]) {return {}, false}
	b.lease.actor = ta.text_make(grant.principal) or_return
	b.lease.host = ta.text_make(grant.host) or_return
	b.lease.attempt = task_id_value(l[0]) or_return
	b.lease.session = task_id_value(l[1]) or_return
	b.lease.generation = task_int_value(l[2]) or_return
	b.lease.fence = task_int_value(l[3]) or_return
	if grant.operation == .Report && !task_report_value(top[2], &b) {return {}, false}
	return b, true
}

// True only for an inherited pipe opened in the named direction.
task_pipe_ok :: proc(fd: i32, writing: bool) -> bool {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return false}
	if u32(transmute(posix._mode_t)st.st_mode) & 0o170000 != 0o010000 {return false}
	flags := i32(posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(3)))
	return flags >= 0 && flags & 3 == (1 if writing else 0)
}

// Read the whole binding from FD 3 through EOF. The hard alarm of the service
// bounds a writer that never closes.
task_binding_read :: proc(out: []u8) -> (int, bool) {
	if !task_pipe_ok(3, false) {return 0, false}
	total := 0
	for total < len(out) {
		remaining: int = len(out) - total
		n := posix.read(posix.FD(3), raw_data(out[total:]), c.size_t(uint(remaining)))
		if n == 0 {
			posix.close(posix.FD(3))
			return total, total > 0 && total <= TASK_BINDING_BYTES
		}
		if n < 0 {return 0, false}
		total += int(n)
	}
	return 0, false
}
