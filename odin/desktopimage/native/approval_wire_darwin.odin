#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "base:intrinsics"
import "core:strings"
import "core:unicode/utf8"

IMAGE_APPROVAL_REQUEST_MAX :: 524288
IMAGE_APPROVAL_POLICY_MAX :: 262144
IMAGE_APPROVAL_PAYLOAD_MAX :: 1048576
IMAGE_APPROVAL_SEQUENCE_MAX :: 65536

Approval_Open :: struct {
	channel, child: dd.ID,
	argv: dd.Digest,
	grant: Engine_Grant,
	request_bytes, policy_bytes: []u8,
	// Verify uses produced. Handoff uses verified and approval.
	produced: Approval_Produced,
	verified: Approval_Verified,
	approval: Engine_Approval,
}

Approval_Opcode :: enum u8 {
	Open = 1, Validate_Produced, Validate_Verified, Validate_Approval,
	Consume, Current, Dispatch, Accepted, Terminal,
}

Approval_Call :: struct {
	opcode: Approval_Opcode,
	channel, child, nonce: dd.ID,
	sequence: u32,
	effect: di.Effect,
	produced: Approval_Produced,
	verified: Approval_Verified,
	approval: Engine_Approval,
	grant: Engine_Grant,
	dispatch: Engine_Submission_Dispatch,
	accepted: Approval_Accepted,
	result: Approval_Result,
}

Approval_Reply :: struct {
	opcode: Approval_Opcode, // request opcode, with bit 7 added on the wire
	channel, child, nonce: dd.ID,
	sequence: u32,
	effect: di.Effect,
	outcome: Engine_Outcome,
	now: u64,
	grant: Engine_Grant,
}

Approval_Publication :: enum u8 { None, Candidate, Moved_Pending, Recovery_Required }
Approval_Submission_Slot :: struct {
	dispatch: Engine_Submission_Dispatch,
	diagnostic_id: dd.ID,
	accepted: Approval_Accepted,
}
Approval_Result :: struct {
	outcome: Engine_Outcome,
	tool: Tool_Error,
	phase: di.Phase,
	publication: Approval_Publication,
	completion: di.Image_Command_Completion,
	submissions: [2]Approval_Submission_Slot,
	produced: Approval_Produced,
	verified: Approval_Verified,
	moved: Approval_Moved,
}

@(private)
Approval_Cursor :: struct {
	input, output: []u8,
	reading, comparing: bool,
	at, limit: int,
	bad: bool,
}

@(private)
approval_take :: proc(c: ^Approval_Cursor, size: int) -> []u8 {
	if c.bad || size < 0 || size > c.limit - c.at {
		c.bad = true
		return nil
	}
	start := c.at
	c.at += size
	return c.input[start:c.at]
}

@(private)
approval_write :: proc(c: ^Approval_Cursor, bytes: []u8) {
	if c.comparing {
		c.bad = string(bytes) != string(approval_take(c, len(bytes))) || c.bad
		return
	}
	if c.bad || len(bytes) > c.limit - c.at {
		c.bad = true
		return
	}
	if c.output != nil do copy(c.output[c.at:], bytes)
	c.at += len(bytes)
}

@(private)
approval_uint :: proc(c: ^Approval_Cursor, v: $T) -> T where intrinsics.type_is_unsigned(T) {
	if c.reading {
		n: T
		for b in approval_take(c, size_of(T)) do n = (n << 8) | T(b)
		return n
	}
	bytes: [size_of(T)]u8
	for &b, i in bytes do b = u8((v >> uint(8 * (len(bytes) - 1 - i))) & 255)
	approval_write(c, bytes[:])
	return v
}

@(private)
approval_enum :: proc(c: ^Approval_Cursor, v: $T) -> T {
	tag := u8(v)
	if !c.reading && T(tag) != v do c.bad = true
	return T(approval_uint(c, tag))
}

@(private)
approval_fixed :: proc(c: ^Approval_Cursor, v: $T) -> T {
	value := v
	if c.reading {
		copy(value[:], approval_take(c, len(value)))
	} else {
		approval_write(c, value[:])
	}
	return value
}

@(private)
approval_literal :: proc(c: ^Approval_Cursor, text: string) {
	if c.reading {
		if string(approval_take(c, len(text))) != text do c.bad = true
	} else {
		approval_write(c, transmute([]u8)text)
	}
}

@(private)
approval_blob :: proc(c: ^Approval_Cursor, v: []u8, limit: int, empty := false) -> []u8 {
	if len(v) > limit {
		c.bad = true
		return nil
	}
	size := approval_uint(c, u32(len(v)))
	if size > u32(limit) || (!empty && size == 0) {
		c.bad = true
		return nil
	}
	if c.reading do return approval_take(c, int(size))
	approval_write(c, v)
	return v
}

@(private)
approval_text :: proc(c: ^Approval_Cursor, v: string, limit: int, empty := false) -> string {
	text := string(approval_blob(c, transmute([]u8)v, limit, empty))
	if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 do c.bad = true
	return text
}

@(private)
approval_path :: proc(c: ^Approval_Cursor, v: string) -> string {
	path := approval_text(c, v, MAX_TOOL_PATH)
	if !tool_path_valid(path) {
		c.bad = true
		return ""
	}
	rest := path[1:]
	for part in strings.split_iterator(&rest, "/") {
		if len(part) > 255 do c.bad = true
	}
	return path
}

@(private)
approval_outcome :: proc(c: ^Approval_Cursor, value: Engine_Outcome) -> Engine_Outcome {
	o := value
	o.status = approval_enum(c, o.status)
	o.primary = approval_enum(c, o.primary)
	o.cleanup = approval_enum(c, o.cleanup)
	if o.status < .Complete || o.status > .Unknown ||
	   o.primary < .None || o.primary > .Timeout || o.cleanup < .None || o.cleanup > .Timeout ||
	   (o != engine_ok() if o.status == .Complete else o.primary == .None) {
		c.bad = true
	}
	return o
}

@(private)
approval_slot :: proc(c: ^Approval_Cursor, value: Approval_Submission_Slot, kind: Submission_Kind) -> Approval_Submission_Slot {
	s := value
	has_dispatch := approval_uint(c, u8(s.dispatch != {}))
	if has_dispatch == 1 do s.dispatch = approval_dispatch_fields(c, s.dispatch)
	s.diagnostic_id = approval_fixed(c, s.diagnostic_id)
	has_receipt := approval_uint(c, u8(s.accepted != {}))
	if has_receipt == 1 do s.accepted = approval_accepted_fields(c, s.accepted)
	if has_dispatch > 1 || has_receipt > 1 ||
	   (has_dispatch == 0 && (has_receipt != 0 || s.diagnostic_id != {})) ||
	   (has_dispatch == 1 && s.dispatch.kind != kind) ||
	   (has_receipt == 1 && (s.accepted.dispatch != s.dispatch ||
	    (s.diagnostic_id != {} && s.diagnostic_id != s.accepted.submission_id))) {
		c.bad = true
	}
	return s
}

@(private)
approval_result_fields :: proc(c: ^Approval_Cursor, value: Approval_Result) -> Approval_Result {
	r := value
	r.outcome = approval_outcome(c, r.outcome)
	r.tool = approval_enum(c, r.tool)
	r.phase = approval_enum(c, r.phase)
	r.publication = approval_enum(c, r.publication)
	code: u8
	if !c.reading {
		switch r.completion {
		case .Incomplete: code = 0
		case .Candidate_Closed: code = 1
		case .Observations_Complete: code = 2
		case .Handoff_Complete: code = 3
		case .Help_Written: c.bad = true
		case: c.bad = true
		}
	}
	switch approval_uint(c, code) {
	case 0: r.completion = .Incomplete
	case 1: r.completion = .Candidate_Closed
	case 2: r.completion = .Observations_Complete
	case 3: r.completion = .Handoff_Complete
	case: c.bad = true
	}
	r.submissions[0] = approval_slot(c, r.submissions[0], .App_Zip)
	r.submissions[1] = approval_slot(c, r.submissions[1], .DMG)
	a, b := r.submissions[0], r.submissions[1]
	if b.dispatch != {} && (a.accepted == {} || a.dispatch.invocation == b.dispatch.invocation) ||
	   (b.accepted != {} && a.accepted.submission_id == b.accepted.submission_id) {
		c.bad = true
	}
	if r.tool < .Invalid || r.tool > .Recovery_Required || r.phase > .Received ||
	   r.publication > .Recovery_Required {
		c.bad = true
	}
	if r.completion == .Incomplete {
		if r.outcome.status == .Complete || r.produced != {} || r.verified != {} || r.moved != {} ||
		   (r.publication != .None && r.publication != .Recovery_Required) ||
		   (r.phase == .Recovery && r.publication != .Recovery_Required) {
			c.bad = true
		}
		return r
	}
	if r.outcome != engine_ok() || (r.tool != .Invalid && r.tool != .None) ||
	   r.phase != .Active {
		c.bad = true
	}
	switch r.completion {
	case .Candidate_Closed:
		r.produced = approval_produced_fields(c, r.produced)
		if r.publication != .Candidate || r.verified != {} || r.moved != {} do c.bad = true
		for slot, i in r.submissions {
			if slot.accepted != approval_produced_accepted(r.produced.record, i) do c.bad = true
		}
	case .Observations_Complete:
		r.verified = approval_verified_fields(c, r.verified)
		if r.publication != .None || r.produced != {} || r.moved != {} || r.submissions != {} do c.bad = true
	case .Handoff_Complete:
		r.moved = approval_moved_fields(c, r.moved)
		if r.publication != .Moved_Pending || r.produced != {} || r.verified != {} || r.submissions != {} do c.bad = true
	case .Incomplete, .Help_Written:
		c.bad = true
	}
	return r
}

@(private)
approval_open_fields :: proc(c: ^Approval_Cursor, value: Approval_Open) -> Approval_Open {
	o := value
	if approval_uint(c, u8(1)) != 1 do c.bad = true
	o.channel = approval_fixed(c, o.channel)
	o.child = approval_fixed(c, o.child)
	o.argv = approval_fixed(c, o.argv)
	o.grant = approval_grant_fields(c, o.grant)
	o.request_bytes = approval_blob(c, o.request_bytes, IMAGE_APPROVAL_REQUEST_MAX)
	o.policy_bytes = approval_blob(c, o.policy_bytes, IMAGE_APPROVAL_POLICY_MAX)
	if o.channel == {} || o.child == {} || o.argv == {} || c.bad {
		c.bad = true
		return o
	}
	request, request_error := approval_decode(Approval_Request, o.request_bytes)
	policy, policy_error := approval_decode(Approval_Policy, o.policy_bytes)
	if request_error != .None || policy_error != .None ||
	   !approval_request_grant(&request, dd.digest_bytes(o.request_bytes), o.grant) ||
	   dd.digest_bytes(o.policy_bytes) != request.policy || !approval_policy_matches(&request, &policy) {
		c.bad = true
		return o
	}
	switch o.grant.operation {
	case .Produce:
		if o.produced != {} || o.verified != {} || o.approval != {} do c.bad = true
	case .Verify:
		o.produced = approval_produced_fields(c, o.produced)
		p := o.produced.record
		if o.verified != {} || o.approval != {} || !approval_prior_grants(p.grant, o.grant, p.set.manifest.digest) ||
		   !approval_request_grant(&request, o.grant.request, p.grant) {
			c.bad = true
		}
	case .Handoff:
		o.verified = approval_verified_fields(c, o.verified)
		o.approval = approval_approval_fields(c, o.approval)
		v := o.verified.record
		if o.produced != {} || !approval_handoff_matches(v, o.grant, o.approval, request.asset) ||
		   !approval_request_grant(&request, o.grant.request, v.grant) ||
		   !approval_request_grant(&request, o.grant.request, v.produced.grant) {
			c.bad = true
		}
	case .Invalid:
		c.bad = true
	}
	return o
}

@(private)
approval_exchange_header :: proc(c: ^Approval_Cursor, opcode: ^Approval_Opcode,
                                 channel, child, nonce: ^dd.ID, sequence: ^u32, effect: ^di.Effect, reply: bool) {
	tag := u8(opcode^)
	if !c.reading && tag >= 128 do c.bad = true
	if reply do tag |= 128
	tag = approval_uint(c, tag)
	if (tag >= 128) != reply do c.bad = true
	opcode^ = Approval_Opcode(tag & 127)
	channel^ = approval_fixed(c, channel^)
	child^ = approval_fixed(c, child^)
	nonce^ = approval_fixed(c, nonce^)
	sequence^ = approval_uint(c, sequence^)
	effect^ = di.Effect(approval_uint(c, u8(effect^)))
	if opcode^ < .Validate_Produced || opcode^ > .Terminal || channel^ == {} || child^ == {} || nonce^ == {} ||
	   sequence^ == 0 || sequence^ > IMAGE_APPROVAL_SEQUENCE_MAX || effect^ > .Receipt {
		c.bad = true
	}
}

@(private)
approval_call_fields :: proc(c: ^Approval_Cursor, value: Approval_Call) -> Approval_Call {
	v := value
	approval_exchange_header(c, &v.opcode, &v.channel, &v.child, &v.nonce, &v.sequence, &v.effect, false)
	unused := v
	switch v.opcode {
	case .Validate_Produced:
		v.produced = approval_produced_fields(c, v.produced)
		unused.produced = {}
	case .Validate_Verified:
		v.verified = approval_verified_fields(c, v.verified)
		unused.verified = {}
	case .Validate_Approval:
		v.approval = approval_approval_fields(c, v.approval)
		unused.approval = {}
	case .Consume:
		v.grant = approval_grant_fields(c, v.grant)
		unused.grant = {}
		if v.nonce != v.grant.nonce do c.bad = true
	case .Dispatch, .Accepted:
		dispatch: Engine_Submission_Dispatch
		if v.opcode == .Dispatch {
			v.dispatch = approval_dispatch_fields(c, v.dispatch)
			dispatch, unused.dispatch = v.dispatch, {}
		} else {
			v.accepted = approval_accepted_fields(c, v.accepted)
			dispatch, unused.accepted = v.accepted.dispatch, {}
		}
		if v.effect != (.App_Accept if dispatch.kind == .App_Zip else .Dmg_Accept) do c.bad = true
	case .Terminal:
		v.result = approval_result_fields(c, v.result)
		unused.result = {}
		grant: Engine_Grant
		#partial switch v.result.completion {
		case .Candidate_Closed:
			grant = v.result.produced.record.grant
			if v.effect != .Candidate_Close do c.bad = true
		case .Observations_Complete:
			grant = v.result.verified.record.grant
			if v.effect != .Candidate_Reopen do c.bad = true
		case .Handoff_Complete:
			grant = v.result.moved.record.grant
			if v.effect != .Durable_Reopen do c.bad = true
		}
		if grant != {} && grant.nonce != v.nonce do c.bad = true
	case .Current:
	case .Open:
		c.bad = true
	}
	if unused.produced != {} || unused.verified != {} || unused.approval != {} ||
	   unused.grant != {} || unused.dispatch != {} || unused.accepted != {} || unused.result != {} {
		c.bad = true
	}
	return v
}

@(private)
approval_reply_fields :: proc(c: ^Approval_Cursor, value: Approval_Reply) -> Approval_Reply {
	v := value
	approval_exchange_header(c, &v.opcode, &v.channel, &v.child, &v.nonce, &v.sequence, &v.effect, true)
	v.outcome = approval_outcome(c, v.outcome)
	v.now = approval_uint(c, v.now)
	v.grant = approval_grant_fields(c, v.grant)
	if v.now == 0 || v.nonce != v.grant.nonce do c.bad = true
	return v
}

@(private)
approval_fields :: proc(c: ^Approval_Cursor, v: $T) -> T {
	when T == Approval_Request do return approval_request_fields(c, v)
	else when T == Approval_Policy do return approval_policy_fields(c, v)
	else when T == Engine_Grant do return approval_grant_fields(c, v)
	else when T == di.Image_Measurement do return approval_measurement_fields(c, v)
	else when T == Engine_File {
		f := approval_file_fields(c, v)
		if !engine_file(f) do c.bad = true
		return f
	}
	else when T == Engine_Set {
		s := approval_set_fields(c, v)
		if !engine_set_valid(s, s.cask != {} || s.casks_dir != {}) do c.bad = true
		return s
	}
	else when T == Approval_Stamp do return approval_stamp_fields(c, v)
	else when T == Engine_Submission_Dispatch do return approval_dispatch_fields(c, v)
	else when T == Approval_Accepted do return approval_accepted_fields(c, v)
	else when T == Approval_Produced do return approval_produced_fields(c, v)
	else when T == Approval_Verified do return approval_verified_fields(c, v)
	else when T == Engine_Approval do return approval_approval_fields(c, v)
	else when T == Approval_Moved do return approval_moved_fields(c, v)
	else when T == Approval_Receipt do return approval_receipt_fields(c, v)
	else when T == Approval_Open || T == Approval_Call || T == Approval_Reply {
		approval_literal(c, "NOKOIMA1")
		when T == Approval_Open do return approval_open_fields(c, v)
		else when T == Approval_Call do return approval_call_fields(c, v)
		else do return approval_reply_fields(c, v)
	}
	else when T == Approval_Result do return approval_result_fields(c, v)
	else do #assert(false, "unsupported image approval record")
}

@(private)
approval_limit :: proc($T: typeid) -> int {
	when T == Approval_Request do return IMAGE_APPROVAL_REQUEST_MAX
	else when T == Approval_Policy do return IMAGE_APPROVAL_POLICY_MAX
	else do return IMAGE_APPROVAL_PAYLOAD_MAX
}

// Passive codec. Borrowed input bytes must stay immutable for as long as any
// decoded string, byte slice, or projection is used. No result authenticates
// a peer, grants permission, records an effect, or issues a receipt.
approval_decode :: proc($T: typeid, bytes: []u8) -> (T, dd.Error) {
	if len(bytes) > approval_limit(T) do return {}, .Bounds
	c := Approval_Cursor{input = bytes, reading = true, limit = len(bytes)}
	value := approval_fields(&c, T{})
	if c.bad || c.at != len(bytes) do return {}, .Record
	c = {input = bytes, comparing = true, limit = len(bytes)}
	approval_fields(&c, value)
	if c.bad || c.at != len(bytes) do return {}, .Record
	return value, .None
}

// A nil destination measures the exact encoded size. Otherwise writes into
// caller storage, which must not overlap any borrowed input. Errors publish
// no bytes. No allocation or retained reference to the destination.
approval_encode :: proc(buffer: []u8, value: $T) -> (int, dd.Error) {
	count := Approval_Cursor{limit = approval_limit(T)}
	approval_fields(&count, value)
	if count.bad do return 0, .Record
	if buffer == nil do return count.at, .None
	if len(buffer) < count.at do return 0, .Bounds
	c := Approval_Cursor{output = buffer, limit = count.at}
	approval_fields(&c, value)
	if c.bad || c.at != count.at do return 0, .Record
	return c.at, .None
}

// Project the actual engine row and diagnostics; terminal evidence is still
// provisional and must pass independent owner and launcher checks. The grant
// is the operation's supplied comparison value, or empty for early denial.
// Stamps must come from retained creation observations.
approval_result_from_engine :: proc(result: ^Engine_Result, grant: Engine_Grant,
                                     produced_stamps: [4]Approval_Stamp, moved_stamps: [6]Approval_Stamp) -> (Approval_Result, dd.Error) {
	if result == nil || result.receipt != {} do return {}, .Invalid
	r := Approval_Result{outcome = result.outcome, tool = result.tool, phase = result.row.s.phase}
	if grant != {} {
		if _, err := approval_encode(nil, grant); err != .None do return {}, err
	}
	for &slot, i in r.submissions {
		slot.dispatch, slot.diagnostic_id = result.submission_dispatches[i], result.notary_ids[i]
		receipt := result.submissions[i]
		if receipt != {} {
			slot.accepted = {slot.dispatch, receipt.reply.id}
			_, expected := approval_expand_accepted(grant, slot.accepted)
			if receipt != expected do return {}, .Record
		}
	}
	if grant.operation != .Produce && r.submissions != {} do return {}, .Record
	last := result.row.s.progress.last
	if r.outcome.status == .Complete {
		switch grant.operation {
		case .Produce:
			if last != .Candidate_Close || result.produced.grant != grant ||
			   result.verified != {} || result.moved != {} || moved_stamps != {} {
				return {}, .Record
			}
			r.completion, r.publication = .Candidate_Closed, .Candidate
			r.produced = {result.produced, produced_stamps}
		case .Verify:
			if last != .Candidate_Reopen || result.verified.grant != grant ||
			   result.produced != {} || result.moved != {} || moved_stamps != {} {
				return {}, .Record
			}
			r.completion = .Observations_Complete
			r.verified = {result.verified, produced_stamps}
		case .Handoff:
			if last != .Durable_Reopen || result.moved.grant != grant ||
			   result.produced != {} || result.verified != {} {
				return {}, .Record
			}
			r.completion, r.publication = .Handoff_Complete, .Moved_Pending
			r.moved = {result.moved, produced_stamps, moved_stamps}
		case .Invalid:
			return {}, .Record
		}
	} else {
		if result.produced != {} || result.verified != {} || result.moved != {} ||
		   produced_stamps != {} || moved_stamps != {} {
			return {}, .Record
		}
		if r.phase == .Recovery || result.row.s.publication.destination == .Moved ||
		   result.row.s.publication.destination == .Unknown {
			r.publication = .Recovery_Required
		}
	}
	if _, err := approval_encode(nil, r); err != .None do return {}, err
	return r, .None
}
