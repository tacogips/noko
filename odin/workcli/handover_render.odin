package workcli

// Result model and renderers of the handover actions. A committed edit reports
// its fences and history entry ID. `handover-show` reports the signing inputs
// and the signed history of one task. Payload bytes are never rendered and
// keys, digests and nonces are public values shown as lowercase hex. Findings
// are escaped like every other stored text.

import wb "../workboard"

// Fences and the history entry ID of one committed handover edit.
Fence :: struct {
	generation: u64,
	attempt:    u64,
	phase:      wb.Phase,
	entry:      wb.Digest,
}

// Read-only inputs for one task. It borrows the state, which the caller keeps
// alive while rendering. The nonce is the bound one, or a fresh offer when the
// store is not yet bound. Nothing is written either way.
Handover_View :: struct {
	state:   ^wb.State,
	task:    wb.Task_ID,
	nonce:   [16]u8,
	bound:   bool,
	managed: bool,
	rec:     wb.Managed,
	content: wb.Digest,
}

@(rodata)
PHASE_NAMES := [wb.Phase]string {
	.Active   = "active",
	.Pending  = "pending",
	.Returned = "returned",
	.Accepted = "accepted",
	.Suspended   = "suspended",
	.Interrupted = "interrupted",
	.Cancelled   = "cancelled",
}

@(rodata)
ACTION_NAMES := [wb.Action]string {
	.None      = "none",
	.Assign    = "assign",
	.Deliver   = "deliver",
	.Reject    = "reject",
	.Retry     = "retry",
	.Supersede = "supersede",
	.Accept    = "accept",
	.Reopen    = "reopen",
	.Renew     = "renew",
	.Suspend   = "suspend",
	.Answer    = "answer",
	.Release   = "release",
	.Cancel    = "cancel",
}

// False when the task is missing from the state.
handover_view_make :: proc(s: ^wb.State, task: wb.Task_ID, offer: [16]u8) -> (v: Handover_View, ok: bool) {
	ti := wb.find_task(s, task)
	if ti < 0 {return {}, false}
	v.state, v.task = s, task
	v.bound = s.handover.bound
	v.nonce = v.bound ? s.handover.nonce : offer
	v.content = wb.task_content(&s.tasks[ti])
	if i := wb.managed_index(&s.handover, task); i >= 0 {
		v.managed, v.rec = true, s.handover.tasks[i]
	}
	return v, true
}

// The fences of a committed edit, read from a snapshot only when that
// snapshot is exactly the committed version and holds the entry. Anything else
// reports no fence rather than a possibly newer one.
fence_of :: proc(s: ^wb.State, version: u64, task: wb.Task_ID, entry: wb.Digest) -> (f: Fence, ok: bool) {
	if s.version != version {return {}, false}
	i := wb.managed_index(&s.handover, task)
	if i < 0 {return {}, false}
	found := false
	for e in s.handover.log {
		if e.id == entry {
			found = true
			break
		}
	}
	if !found {return {}, false}
	m := s.handover.tasks[i]
	return Fence{generation = m.generation, attempt = m.attempt, phase = m.phase, entry = entry}, true
}

@(private)
put_hex_bytes :: proc(b: ^Buffer, data: []u8) {
	for c in data {
		put_byte(b, HEX[c >> 4])
		put_byte(b, HEX[c & 0xf])
	}
}

@(private)
put_hex_quoted :: proc(b: ^Buffer, data: []u8) {
	put_byte(b, '"')
	put_hex_bytes(b, data)
	put_byte(b, '"')
}

@(private)
zero_digest :: proc(d: wb.Digest) -> bool {
	return d == wb.Digest{}
}

@(private)
line_hex :: proc(b: ^Buffer, name: string, data: []u8) {
	put(b, name)
	put(b, ": ")
	put_hex_bytes(b, data)
	put_byte(b, '\n')
}

@(private)
human_fence :: proc(f: ^Fence, b: ^Buffer) {
	line_u64(b, "generation", f.generation)
	line_u64(b, "attempt", f.attempt)
	put(b, "phase: ")
	put(b, PHASE_NAMES[f.phase])
	put_byte(b, '\n')
	entry := f.entry
	line_hex(b, "entry", entry[:])
}

@(private)
json_fence :: proc(f: ^Fence, b: ^Buffer) {
	put(b, `{"generation":`)
	j_id(b, f.generation)
	put(b, `,"attempt":`)
	j_id(b, f.attempt)
	put(b, `,"phase":"`)
	put(b, PHASE_NAMES[f.phase])
	put(b, `","entry":`)
	entry := f.entry
	put_hex_quoted(b, entry[:])
	put_byte(b, '}')
}

// Visit the signed history of the viewed task in order. The sequence is the
// board wide position, the number a retry names as its finding.
@(private)
for_each_entry :: proc(v: ^Handover_View, ctx: rawptr, visit: proc(ctx: rawptr, seq: int, e: ^wb.Entry)) {
	for &e, i in v.state.handover.log {
		if e.req.task == v.task {visit(ctx, i + 1, &e)}
	}
}

@(private)
Render_Ctx :: struct {
	b:     ^Buffer,
	json:  bool,
	count: int,
}

@(private)
human_entry :: proc(ctx: rawptr, seq: int, e: ^wb.Entry) {
	c := cast(^Render_Ctx)ctx
	b := c.b
	put(b, "entry ")
	put_int(b, seq)
	put_byte(b, ' ')
	put(b, ACTION_NAMES[e.req.action])
	put(b, " generation=")
	put_u64(b, e.req.generation)
	put(b, " attempt=")
	put_u64(b, e.req.attempt)
	put(b, " payload-bytes=")
	put_int(b, len(e.req.payload))
	actor := e.req.actor
	put(b, " actor=")
	put_hex_bytes(b, actor[:])
	id := e.id
	put(b, " id=")
	put_hex_bytes(b, id[:])
	if len(e.req.finding) > 0 {
		put(b, " finding=")
		put_quoted(b, e.req.finding, false)
	}
	put_byte(b, '\n')
}

@(private)
json_entry :: proc(ctx: rawptr, seq: int, e: ^wb.Entry) {
	c := cast(^Render_Ctx)ctx
	b := c.b
	if c.count > 0 {put_byte(b, ',')}
	c.count += 1
	put(b, `{"seq":`)
	j_id(b, u64(seq))
	put(b, `,"action":"`)
	put(b, ACTION_NAMES[e.req.action])
	put(b, `","generation":`)
	j_id(b, e.req.generation)
	put(b, `,"attempt":`)
	j_id(b, e.req.attempt)
	put(b, `,"payload_bytes":`)
	put_int(b, len(e.req.payload))
	actor := e.req.actor
	put(b, `,"actor":`)
	put_hex_quoted(b, actor[:])
	id := e.id
	put(b, `,"id":`)
	put_hex_quoted(b, id[:])
	put(b, `,"finding":`)
	if len(e.req.finding) > 0 {put_quoted(b, e.req.finding, true)} else {put(b, "null")}
	put_byte(b, '}')
}

@(private)
human_handover :: proc(v: ^Handover_View, b: ^Buffer) {
	h := &v.state.handover
	ti := wb.find_task(v.state, v.task)
	t := &v.state.tasks[ti]
	put(b, "handover: ")
	put(b, v.bound ? "bound\n" : "unbound\n")
	line_u64(b, "store-device", h.device)
	line_u64(b, "store-inode", h.inode)
	nonce := v.nonce
	line_hex(b, v.bound ? "nonce" : "nonce-offered", nonce[:])
	line_u64(b, "task", u64(v.task))
	line_u64(b, "revision", t.revision)
	line_u64(b, "edit-version", t.edit_version)
	put(b, "status: ")
	put(b, wb.status_names[t.status])
	put_byte(b, '\n')
	content := v.content
	line_hex(b, "content", content[:])
	if !v.managed {
		put(b, "managed: no\n")
		return
	}
	m := v.rec
	put(b, "managed: yes\n")
	line_hex(b, "owner", m.owner[:])
	line_hex(b, "worker", m.worker[:])
	line_hex(b, "reviewer", m.reviewer[:])
	line_u64(b, "generation", m.generation)
	line_u64(b, "attempt", m.attempt)
	put(b, "phase: ")
	put(b, PHASE_NAMES[m.phase])
	put_byte(b, '\n')
	line_hex(b, "head", m.head[:])
	if !zero_digest(m.delivery) {line_hex(b, "delivery", m.delivery[:])}
	if m.finding != 0 {line_u64(b, "finding-seq", m.finding)}
	ctx := Render_Ctx {
		b = b,
	}
	for_each_entry(v, &ctx, human_entry)
}

@(private)
json_handover :: proc(v: ^Handover_View, b: ^Buffer) {
	h := &v.state.handover
	ti := wb.find_task(v.state, v.task)
	t := &v.state.tasks[ti]
	put(b, `{"bound":`)
	put(b, v.bound ? "true" : "false")
	put(b, `,"device":`)
	j_id(b, h.device)
	put(b, `,"inode":`)
	j_id(b, h.inode)
	nonce := v.nonce
	put(b, v.bound ? `,"nonce":` : `,"nonce_offered":`)
	put_hex_quoted(b, nonce[:])
	put(b, `,"task":`)
	j_id(b, u64(v.task))
	put(b, `,"revision":`)
	j_id(b, t.revision)
	put(b, `,"edit_version":`)
	j_id(b, t.edit_version)
	put(b, `,"status":"`)
	put(b, wb.status_names[t.status])
	content := v.content
	put(b, `","content":`)
	put_hex_quoted(b, content[:])
	put(b, `,"managed":`)
	if !v.managed {
		put(b, "null}")
		return
	}
	m := v.rec
	put(b, `{"owner":`)
	put_hex_quoted(b, m.owner[:])
	put(b, `,"worker":`)
	put_hex_quoted(b, m.worker[:])
	put(b, `,"reviewer":`)
	put_hex_quoted(b, m.reviewer[:])
	put(b, `,"generation":`)
	j_id(b, m.generation)
	put(b, `,"attempt":`)
	j_id(b, m.attempt)
	put(b, `,"phase":"`)
	put(b, PHASE_NAMES[m.phase])
	put(b, `","head":`)
	put_hex_quoted(b, m.head[:])
	put(b, `,"delivery":`)
	if zero_digest(m.delivery) {put(b, "null")} else {put_hex_quoted(b, m.delivery[:])}
	put(b, `,"finding_seq":`)
	if m.finding == 0 {put(b, "null")} else {j_id(b, m.finding)}
	put(b, `,"history":[`)
	ctx := Render_Ctx {
		b    = b,
		json = true,
	}
	for_each_entry(v, &ctx, json_entry)
	put(b, "]}}")
}
