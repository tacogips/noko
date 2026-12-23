// The historical GraphQL write intent and the claim rules it needs
// (docs/migration/noko-graphql-manager-operations.md). Pure: no SQL, transport,
// filesystem or provider imports.
//
// A legacy request carries no wire revision. The host's launch revision fences a
// fresh publication and is not part of the recorded intent, so an equal request
// under a later launch still finds its receipt.
package managerpolicy

// Intent frame versions.
INTENT_COMMAND :: "NMR1"
INTENT_WIRE :: "NMR2"

// Presence of each optional wire input. Absent and null are one absent value.
// `actions` and `attachments` record an explicit empty array, the only array
// that is accepted.
Wire :: struct {
	named, keyed, texted, actions, attachments: bool,
}

// The recoverable original payload of one recorded intent. Strings borrow the
// frame. An empty manager, body or node means the input was absent: the grammar
// refuses every empty value of those three.
Intent :: struct {
	op:                   Op,
	manager, body, node:  string,
	actions, attachments: bool,
}

// Who holds the claim of the authorized run.
Holder :: enum u8 {None, Private, Same_Name, Other_Name}

// Prefix of identities that no public manager name or key can spell.
PRIVATE_PREFIX :: "~"

// The claim facts of one request. A request without a name targets the run's
// existing history. A first named send adopts private history.
resolve_claim :: proc(named: bool, holder: Holder, name_elsewhere: bool) -> (claim: Claim, adopt: bool) {
	if named && name_elsewhere { return .Other, false }
	switch holder {
	case .None: return .Absent, false
	case .Private:
		if named { return .Absent, true }
		return .Same, false
	case .Same_Name: return .Same, false
	case .Other_Name:
		if named { return .Other, false }
		return .Same, false
	}
	return .Other, false
}

// The legacy wire reports success only for a confirmed local delivery.
wire_outcome :: proc(status: Status) -> Code {
	switch status {
	case .Delivered: return .None
	case .Failed: return .Continuation_Failed
	case .Pending: return .Unavailable
	}
	return .Unavailable
}

@(private)
wire_shape :: proc(r: Request, wire: Wire) -> Code {
	if r.run_id == 0 || r.revision == 0 || !hex_ok(r.workflow, 64) { return .Invalid_Input }
	if wire.named && !opaque_ok(r.manager, ID_MAX) { return .Invalid_Input }
	if !wire.named && len(r.manager) != 0 { return .Invalid_Input }
	if wire.keyed && !opaque_ok(r.key, KEY_MAX) { return .Invalid_Input }
	if !wire.keyed && len(r.key) != 0 { return .Invalid_Input }
	if _, has := r.attachment.?; has { return .Invalid_Input }
	reason, has_reason := r.reason.?
	node, has_node := r.node.?
	if has_reason && !text_ok(reason, REASON_MAX) { return .Invalid_Input }
	if has_node && !hex_ok(node, NODE_HEX) { return .Invalid_Input }
	switch r.op {
	case .Send:
		if wire.texted && !text_ok(r.body, BODY_MAX) { return .Invalid_Input }
		if !wire.texted && len(r.body) != 0 { return .Invalid_Input }
		if len(r.source) != 0 || has_reason { return .Invalid_Input }
	case .Replay, .Retry:
		if !opaque_ok(r.source, ID_MAX) || len(r.body) != 0 || has_node || wire.texted || wire.actions || wire.attachments {
			return .Invalid_Input
		}
	}
	return .None
}

@(private)
put_flag :: proc(w: ^Writer, value: bool) {
	put_bytes(w, "1" if value else "0")
}

@(private)
wire_canonical :: proc(r: Request, wire: Wire, out: []u8) -> (int, bool) {
	w := Writer{buf = out, ok = true}
	put_bytes(&w, INTENT_WIRE)
	put_bytes(&w, op_name(r.op))
	put_u64(&w, r.run_id)
	put_bytes(&w, r.workflow)
	put_flag(&w, wire.named)
	put_bytes(&w, r.manager)
	put_flag(&w, wire.keyed)
	put_bytes(&w, r.key)
	put_flag(&w, wire.texted)
	put_bytes(&w, r.body)
	put_flag(&w, wire.actions)
	put_flag(&w, wire.attachments)
	put_bytes(&w, r.source)
	reason, has_reason := r.reason.?
	put_flag(&w, has_reason)
	put_bytes(&w, reason)
	node, has_node := r.node.?
	put_flag(&w, has_node)
	put_bytes(&w, node)
	return w.n, w.ok
}

@(private)
Reader :: struct {
	frame: []u8,
	ok:    bool,
}

@(private)
take :: proc(r: ^Reader) -> string {
	if !r.ok || len(r.frame) < 4 {
		r.ok = false
		return ""
	}
	n := int(u32(r.frame[0]) | u32(r.frame[1]) << 8 | u32(r.frame[2]) << 16 | u32(r.frame[3]) << 24)
	if n < 0 || n > len(r.frame) - 4 {
		r.ok = false
		return ""
	}
	field := string(r.frame[4:4 + n])
	r.frame = r.frame[4 + n:]
	return field
}

@(private)
take_flag :: proc(r: ^Reader) -> bool {
	switch take(r) {
	case "0": return false
	case "1": return true
	}
	r.ok = false
	return false
}

// Recover the original inputs from a recorded frame of either version. False
// for an unknown version, a truncated frame or trailing bytes.
intent :: proc(frame: []u8) -> (out: Intent, ok: bool) {
	r := Reader{frame = frame, ok = true}
	version := take(&r)
	switch take(&r) {
	case "send": out.op = .Send
	case "replay": out.op = .Replay
	case "retry": out.op = .Retry
	case: return {}, false
	}
	_ = take(&r) // run
	_ = take(&r) // workflow
	switch version {
	case INTENT_COMMAND:
		out.manager = take(&r)
		_ = take(&r) // revision
		_ = take(&r) // key
		out.body = take(&r)
		_ = take(&r) // source
		_ = take_flag(&r)
		_ = take(&r) // reason
		has_node := take_flag(&r)
		node := take(&r)
		if has_node { out.node = node }
		_ = take_flag(&r)
		_ = take(&r) // attachment
	case INTENT_WIRE:
		named := take_flag(&r)
		manager := take(&r)
		if named { out.manager = manager }
		_ = take_flag(&r)
		_ = take(&r) // key
		texted := take_flag(&r)
		body := take(&r)
		if texted { out.body = body }
		out.actions = take_flag(&r)
		out.attachments = take_flag(&r)
		_ = take(&r) // source
		_ = take_flag(&r)
		_ = take(&r) // reason
		has_node := take_flag(&r)
		node := take(&r)
		if has_node { out.node = node }
	case:
		return {}, false
	}
	if !r.ok || len(r.frame) != 0 { return {}, false }
	return out, true
}
