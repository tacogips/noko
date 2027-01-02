#+build darwin
package runhost

// RC5 offline execution coordinator. It drives one fixed operation that records
// two ordered local parts inside an operation directory under an already pinned
// private root. It accepts no destination, command, writer or callback. It adds
// no CLI route and no grant.
//
// Every decision is partialbudget.apply. A receipt is durable and selected by
// revision and digest before the step it authorizes. The single transport call,
// clock, wait and join are private ports that package tests replace.

import fr "../flowrun"
import pb "../partialbudget"
import st "../runstore"
import "core:mem"
import "core:sys/posix"
import "core:time"

PARTIAL_ROUTE_LOCAL_PARTS :: u32(1)
PARTIAL_MAX_PAYLOAD :: 64 * 1024

@(private)
PB_MAX_REVISION :: u64(256)
@(private)
PB_MAX_WAKES :: 16
@(private)
PB_MAX_RETRY_AFTER_MS :: u64(60_000)

Partial_Request :: struct {
	run_id, step_id, operation: u64,
	route:                      u32,
	policy_revision:            u64,
	// Admission only. A resume keeps the sealed values of the receipt.
	limit:                      u32,
	budget_ms:                  u64,
	parent_remaining_ms:        u64,
	backoff_ms:                 u64,
	payload:                    []u8, // borrowed until return
}

Partial_Status :: enum u8 {
	Invalid,
	Accepted,
	Stopped,
	Fenced_Unknown,
	Duplicate,
	Missing,
	Mismatch,
	Busy,
	Corrupt,
	Store_Failed,
}

Partial_Report :: struct {
	status:   Partial_Status,
	effect:   pb.Effect,
	stop:     pb.Stop,
	spent:    u32,
	calls:    u32, // transport calls made by this process
	revision: u64,
}

@(private)
PB_Call :: struct {
	dir:          i32,
	device:       u64,
	ordinal:      u32,
	remaining_ms: u64,
	payload:      []u8, // borrowed until join returns
}

@(private)
PB_Reply :: struct {
	kind:           pb.Kind, // None means no reply yet
	applied:        u8,
	retry:          pb.Retry_After,
	retry_after_ms: u64,
}

@(private)
PB_Cut :: enum u8 {Before_Select, After_Select, After_Dispatch, After_Call}

@(private)
PB_Ports :: struct {
	ctx:        rawptr,
	sample:     proc(ctx: rawptr) -> pb.Sample,
	cancelled:  proc(ctx: rawptr) -> bool,
	continuity: proc(ctx: rawptr) -> (history, cancel: bool),
	wait:       proc(ctx: rawptr, ms: u64), // may return early
	call:       proc(ctx: rawptr, call: ^PB_Call) -> PB_Reply,
	stop:       proc(ctx: rawptr, call: ^PB_Call),
	// Returns only after the child is physically joined or cannot be. Late
	// output is drained into `late`.
	join:       proc(ctx: rawptr, call: ^PB_Call, late: ^PB_Reply) -> (cleanup_ok: bool),
	cut:        proc(ctx: rawptr, point: PB_Cut),
}

@(private)
PB_Owner :: struct {
	dir:      i32,
	device:   u64,
	binding:  st.Digest,
	revision: u64,
	digest:   st.Digest,
	state:    pb.State,
	poisoned: bool,
}

// Admit one operation and run it to a terminal receipt.
partial_budget_run :: proc(root: string, req: Partial_Request, a := context.allocator) -> Partial_Report {
	return pb_execute(root, req, true, pb_native_ports(), a)
}

// Reopen an existing operation. This entry has no durable cancellation source,
// so a queued retry is fenced and an unsettled dispatch stays unknown.
partial_budget_resume :: proc(root: string, req: Partial_Request, a := context.allocator) -> Partial_Report {
	return pb_execute(root, req, false, pb_native_ports(), a)
}

@(private)
pb_native_ports :: proc() -> PB_Ports {
	return {
		sample = pb_native_sample,
		cancelled = pb_native_cancelled,
		continuity = pb_native_continuity,
		wait = pb_native_wait,
		call = pb_native_call,
		stop = pb_native_stop,
		join = pb_native_join,
		cut = pb_native_cut,
	}
}

@(private)
pb_native_sample :: proc(ctx: rawptr) -> pb.Sample {
	uuid, ok := fr.native_boot_uuid()
	c := PB_Cursor{bytes = uuid[:]}
	nanos := time.to_unix_nanoseconds(time.now())
	return {
		wall_ms = u64(max(nanos, 0) / 1_000_000),
		mono_ms = fr.native_now_ms(),
		epoch = pb_get(&c, 8),
		ok = ok && nanos > 0,
	}
}

@(private)
pb_native_cancelled :: proc(ctx: rawptr) -> bool {
	return false
}

@(private)
pb_native_continuity :: proc(ctx: rawptr) -> (history, cancel: bool) {
	// The boot epoch check covers elapsed history. Nothing carries a stop.
	return true, false
}

@(private)
pb_native_wait :: proc(ctx: rawptr, ms: u64) {
	fr.native_wait_ms(ms)
}

// The fixed operation. Parts are exclusive and never overwritten. Any failure
// is ambiguous, so it is never retried.
@(private)
pb_native_call :: proc(ctx: rawptr, call: ^PB_Call) -> PB_Reply {
	half := len(call.payload) / 2
	parts := [2][]u8{call.payload[:half], call.payload[half:]}
	names := [2]string{"part-1", "part-2"}
	start := fr.native_now_ms()
	for i in 0 ..< len(parts) {
		if fr.native_now_ms() - start >= call.remaining_ms ||
		   write_immutable(call.dir, names[i], parts[i], call.device) != .None {
			return {kind = .Ambiguous, applied = u8(i)}
		}
	}
	return {kind = .Success, applied = pb.PARTS}
}

@(private)
pb_native_stop :: proc(ctx: rawptr, call: ^PB_Call) {}

@(private)
pb_native_join :: proc(ctx: rawptr, call: ^PB_Call, late: ^PB_Reply) -> bool {
	return true // the native call is synchronous
}

@(private)
pb_native_cut :: proc(ctx: rawptr, point: PB_Cut) {}

@(private)
pb_request_ok :: proc(req: Partial_Request) -> bool {
	return req.run_id != 0 && req.step_id != 0 && req.operation != 0 &&
		req.route == PARTIAL_ROUTE_LOCAL_PARTS && req.policy_revision != 0 &&
		len(req.payload) >= int(pb.PARTS) && len(req.payload) <= PARTIAL_MAX_PAYLOAD
}

@(private)
pb_binding :: proc(req: Partial_Request) -> st.Digest {
	buf: [76]u8
	input := sha256(req.payload)
	c := PB_Cursor{bytes = buf[:]}
	pb_put(&c, u64(PB_MAGIC), 4)
	pb_put(&c, req.run_id, 8)
	pb_put(&c, req.step_id, 8)
	pb_put(&c, req.operation, 8)
	pb_put(&c, u64(req.route), 4)
	pb_put(&c, req.policy_revision, 8)
	pb_copy(&c, input[:])
	return sha256(buf[:c.at])
}

@(private)
pb_hex :: proc(dst: []u8, src: []u8) -> int {
	digits := "0123456789abcdef"
	n := 0
	for b in src {
		dst[n] = digits[b >> 4]
		dst[n + 1] = digits[b & 15]
		n += 2
	}
	return n
}

@(private)
pb_hex_word :: proc(dst: []u8, value: u64) -> int {
	bytes: [8]u8
	for i in 0 ..< 8 {
		bytes[i] = u8((value >> uint(56 - 8 * i)) & 255)
	}
	return pb_hex(dst, bytes[:])
}

// "pb-RUN-STEP-OPERATION" in fixed width hex.
@(private)
pb_dir_name :: proc(buf: ^[128]u8, req: Partial_Request) -> string {
	n := copy(buf[:], "pb-")
	n += pb_hex_word(buf[n:], req.run_id)
	n += copy(buf[n:], "-")
	n += pb_hex_word(buf[n:], req.step_id)
	n += copy(buf[n:], "-")
	n += pb_hex_word(buf[n:], req.operation)
	return string(buf[:n])
}

// "PREFIX-REVISION-DIGEST" in fixed width hex.
@(private)
pb_entry_name :: proc(buf: ^[128]u8, prefix: string, revision: u64, digest: st.Digest) -> string {
	digest := digest
	n := copy(buf[:], prefix)
	n += pb_hex_word(buf[n:], revision)
	n += copy(buf[n:], "-")
	n += pb_hex(buf[n:], digest[:])
	return string(buf[:n])
}

// Write the record, then atomically select it. Barriers complete before return.
@(private)
pb_publish :: proc(o: ^PB_Owner, ports: PB_Ports, e: pb.Event, next: pb.State) -> st.Reason {
	if o.revision >= PB_MAX_REVISION {
		return .Limit
	}
	revision := o.revision + 1
	record, scratch: [PB_RECORD_BYTES]u8
	if !pb_record_encode(&record, revision, o.digest, o.binding, e, next) {
		return .Invalid
	}
	digest: st.Digest = sha256(record[:])
	nbuf: [128]u8
	name := pb_entry_name(&nbuf, "rec-", revision, digest)
	if r := progress_write_same(o.dir, name, record[:], scratch[:], o.device); r != .None {
		return r
	}
	head: [PB_HEAD_BYTES]u8
	selected := digest
	c := PB_Cursor{bytes = head[:]}
	pb_put(&c, u64(PB_MAGIC), 4)
	pb_put(&c, revision, 8)
	pb_copy(&c, selected[:])
	staging := pb_entry_name(&nbuf, "sel-", revision, digest)
	if r := progress_write_same(o.dir, staging, head[:], scratch[:], o.device); r != .None {
		return r
	}
	sbuf, sok := name_buffer(staging)
	hbuf, hok := name_buffer("head")
	if !sok || !hok {
		return .Invalid
	}
	ports.cut(ports.ctx, .Before_Select)
	if posix.renameat(posix.FD(o.dir), cname_of(&sbuf), posix.FD(o.dir), cname_of(&hbuf)) != .OK ||
	   posix.fsync(posix.FD(o.dir)) != .OK {
		return .IO
	}
	if r := resync_named(o.dir, "head", o.device); r != .None {
		return r
	}
	o.revision = revision
	o.digest = digest
	o.state = next
	ports.cut(ports.ctx, .After_Select)
	return .None
}

@(private)
pb_read_head :: proc(o: ^PB_Owner) -> (revision: u64, digest: st.Digest, reason: st.Reason) {
	head: [PB_HEAD_BYTES]u8
	_, r := read_private_file(o.dir, "head", head[:], PB_HEAD_BYTES, o.device)
	if r != .None {
		return 0, {}, r
	}
	c := PB_Cursor{bytes = head[:]}
	magic := pb_get(&c, 4)
	revision = pb_get(&c, 8)
	pb_take(&c, digest[:])
	if c.bad || magic != u64(PB_MAGIC) || revision == 0 || revision > PB_MAX_REVISION {
		return 0, {}, .Corrupt
	}
	return revision, digest, .None
}

// Walk the selected chain backward by digest, then replay it forward.
@(private)
pb_load :: proc(o: ^PB_Owner, a: mem.Allocator) -> st.Reason {
	revision, head, hr := pb_read_head(o)
	if hr != .None {
		return hr
	}
	records, err := make([][PB_RECORD_BYTES]u8, int(revision), a)
	if err != nil {
		return .Limit
	}
	defer delete(records, a)
	want := head
	nbuf: [128]u8
	for rev := revision; rev >= 1; rev -= 1 {
		record := &records[rev - 1]
		name := pb_entry_name(&nbuf, "rec-", rev, want)
		_, r := read_private_file(o.dir, name, record[:], PB_RECORD_BYTES, o.device)
		if r != .None {
			return r == .Missing ? .Corrupt : r
		}
		actual: st.Digest = sha256(record[:])
		if actual != want {
			return .Corrupt
		}
		c := PB_Cursor{bytes = record[:]}
		magic := pb_get(&c, 4)
		version := pb_get(&c, 4)
		stored := pb_get(&c, 8)
		previous, binding: st.Digest
		pb_take(&c, previous[:])
		pb_take(&c, binding[:])
		if c.bad || magic != u64(PB_MAGIC) || version != 1 || stored != rev {
			return .Corrupt
		}
		if binding != o.binding {
			return .Stale
		}
		want = previous
	}
	if want != (st.Digest{}) {
		return .Corrupt
	}
	state: pb.State
	for &record in records {
		c := PB_Cursor{bytes = record[PB_HEADER_BYTES:PB_HEADER_BYTES + PB_EVENT_BYTES]}
		e := pb_event_get(&c)
		next, result := pb.apply(state, e)
		if c.bad || result == .Invalid || result == .Stale || result == .Ignored {
			return .Corrupt
		}
		encoded: [PB_STATE_BYTES]u8
		w := PB_Cursor{bytes = encoded[:]}
		pb_state_put(&w, next)
		if w.bad || string(encoded[:]) != string(record[PB_HEADER_BYTES + PB_EVENT_BYTES:]) {
			return .Corrupt
		}
		state = next
	}
	o.revision = revision
	o.digest = head
	o.state = state
	return .None
}

// Apply one input and persist it. An input that changes nothing writes nothing.
// A failed publication poisons this owner.
@(private)
pb_commit :: proc(o: ^PB_Owner, ports: PB_Ports, e: pb.Event) -> (result: pb.Result, ok: bool) {
	if o.poisoned {
		return .Invalid, false
	}
	next: pb.State
	next, result = pb.apply(o.state, e)
	if result == .Invalid || result == .Stale || result == .Ignored {
		return result, true
	}
	if pb_publish(o, ports, e, next) != .None {
		o.poisoned = true
		return result, false
	}
	return result, true
}

// An event of this owner with live controls sampled now.
@(private)
pb_live_event :: proc(o: ^PB_Owner, ports: PB_Ports, op: pb.Op) -> pb.Event {
	return {
		op = op,
		at = ports.sample(ports.ctx),
		cancelled = ports.cancelled(ports.ctx),
		generation = o.state.generation,
		ordinal = op == .Dispatch ? o.state.ticket : o.state.spent,
	}
}

@(private)
pb_observe :: proc(o: ^PB_Owner, ports: PB_Ports, reply: PB_Reply) {
	e := pb_live_event(o, ports, .Observe)
	e.kind = reply.kind
	e.applied = reply.applied
	e.retry = reply.retry
	e.retry_after_ms = reply.retry_after_ms
	pb_commit(o, ports, e)
}

// The one retry loop. It owns every wait. Nothing below it retries.
@(private)
pb_drive :: proc(o: ^PB_Owner, ports: PB_Ports, payload: []u8) -> (calls: u32) {
	wakes := 0
	for !o.poisoned && o.state.phase == .Queued {
		pb_commit(o, ports, pb_live_event(o, ports, .Check))
		if o.poisoned || o.state.phase != .Queued {
			break
		}
		if residual := pb.residual_ms(o.state); residual > 0 {
			if wakes >= PB_MAX_WAKES {
				// The wait source does not advance the clock.
				lost := pb_live_event(o, ports, .Check)
				lost.at.ok = false
				pb_commit(o, ports, lost)
				continue
			}
			wakes += 1
			ports.wait(ports.ctx, residual)
			continue
		}
		result, committed := pb_commit(o, ports, pb_live_event(o, ports, .Dispatch))
		if !committed || result == .Invalid || result == .Stale {
			break
		}
		if result != .Ok {
			continue
		}
		ports.cut(ports.ctx, .After_Dispatch)
		revision, digest, reason := pb_read_head(o)
		if reason != .None || revision != o.revision || digest != o.digest {
			o.poisoned = true
			break
		}
		pb_commit(o, ports, pb_live_event(o, ports, .Check))
		if o.poisoned {
			break
		}
		cleanup := true
		// A pre-call stop keeps the charge and makes no call.
		if o.state.stop == .None {
			call := PB_Call{
				dir = o.dir, device = o.device, ordinal = o.state.spent,
				remaining_ms = pb.remaining_ms(o.state), payload = payload,
			}
			calls += 1
			reply := ports.call(ports.ctx, &call)
			ports.cut(ports.ctx, .After_Call)
			if reply.kind != .None {
				pb_observe(o, ports, reply)
			}
			pb_commit(o, ports, pb_live_event(o, ports, .Check))
			if o.poisoned || o.state.stop != .None {
				ports.stop(ports.ctx, &call)
			}
			// Join even when the store failed. The child still owns its input.
			late: PB_Reply
			cleanup = ports.join(ports.ctx, &call, &late)
			if late.kind != .None {
				pb_observe(o, ports, late)
			}
		}
		joined := pb_live_event(o, ports, .Join)
		joined.cleanup_ok = cleanup
		pb_commit(o, ports, joined)
	}
	return
}

@(private)
pb_refusal :: proc(status: Partial_Status) -> Partial_Report {
	return {status = status}
}

@(private)
pb_execute :: proc(root: string, req: Partial_Request, admitting: bool, ports: PB_Ports, a: mem.Allocator) -> Partial_Report {
	if !pb_request_ok(req) {
		return pb_refusal(.Invalid)
	}
	root_fd, device, _, wr := walk_root(root)
	if wr != .None {
		return pb_refusal(.Invalid)
	}
	defer close_fd(root_fd)
	name_bytes: [128]u8
	name := pb_dir_name(&name_bytes, req)
	admission: pb.Event
	dir: i32 = -1
	if admitting {
		admission = {
			op = .Admit, at = ports.sample(ports.ctx), cancelled = ports.cancelled(ports.ctx), generation = 1,
			limit = req.limit, budget_ms = req.budget_ms, parent_ms = req.parent_remaining_ms,
			max_budget_ms = u64(fr.MAX_DEADLINE_MS), backoff_ms = req.backoff_ms,
			max_retry_after_ms = PB_MAX_RETRY_AFTER_MS,
		}
		// Refuse an impossible budget before anything is created.
		if _, result := pb.apply({}, admission); result != .Ok {
			return pb_refusal(.Invalid)
		}
		made, mr := make_host_dir(root_fd, name)
		if mr != .None {
			return pb_refusal(mr == .Stale ? .Duplicate : .Store_Failed)
		}
		dir = made
		if write_immutable(dir, "lock", nil, device) != .None {
			close_fd(dir)
			return pb_refusal(.Store_Failed)
		}
	} else {
		opened, open_reason := open_named_dir(root_fd, name)
		if open_reason != .None {
			return pb_refusal(open_reason == .Missing ? .Missing : .Store_Failed)
		}
		dir = opened
	}
	defer close_fd(dir)
	lock, lr := open_lock_file(dir, "lock", device)
	if lr != .None {
		return pb_refusal(lr == .Missing ? .Missing : .Store_Failed)
	}
	defer close_fd(lock)
	if lock_short(lock, 1) != .None {
		return pb_refusal(.Busy)
	}
	defer unlock_short(lock)

	o := PB_Owner{dir = dir, device = device, binding = pb_binding(req)}
	if admitting {
		pb_commit(&o, ports, admission)
	} else {
		#partial switch pb_load(&o, a) {
		case .None:
		case .Missing: return pb_refusal(.Missing)
		case .Stale: return pb_refusal(.Mismatch)
		case .Corrupt: return pb_refusal(.Corrupt)
		case: return pb_refusal(.Store_Failed)
		}
		reopen := pb_live_event(&o, ports, .Reopen)
		reopen.generation = o.state.generation + 1
		reopen.history_continuous, reopen.cancel_continuous = ports.continuity(ports.ctx)
		pb_commit(&o, ports, reopen)
	}
	calls := pb_drive(&o, ports, req.payload)

	report := Partial_Report{
		status = .Store_Failed, effect = o.state.effect, stop = o.state.stop,
		spent = o.state.spent, calls = calls, revision = o.revision,
	}
	switch {
	case o.poisoned:
	case o.state.accepted: report.status = .Accepted
	case o.state.effect == .Unknown: report.status = .Fenced_Unknown
	case o.state.phase == .Closed: report.status = .Stopped
	}
	return report
}
