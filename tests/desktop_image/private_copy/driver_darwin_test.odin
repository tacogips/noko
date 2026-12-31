#+test
#+build darwin
package private_copy

import dd "../../../odin/desktopdelivery"
import local "../../../odin/desktopdelivery/local"
import di "../../../odin/desktopimage"
import n "../../../odin/desktopimage/native"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:unicode/utf8"

foreign import darwin "system:System"
foreign darwin {
	@(link_name = "clock_gettime_nsec_np")
	raw_clock :: proc "c"(clock: c.int) -> u64 ---
	@(link_name = "proc_pidinfo")
	pid_info :: proc "c"(pid, flavor: c.int, arg: u64, buffer: rawptr, size: c.int) -> c.int ---
}

WORKSPACE :: posix.FD(3)
PARENT :: posix.FD(4)
CHANNEL :: posix.FD(5)
STORE :: posix.FD(6)
MAGIC :: "NOKOCPT1"
CASE :: 1
FRAME_LIMIT :: 1048576
CHUNK :: 262144
PROJECTED_LIMIT :: 1048961
PAIR_LIMIT :: 65536
DATA_LIMIT :: 18627
CONTROL_LIMIT :: 46909
GRANT_SIZE :: 255 // Approval v1 Produce G with empty destination.
IO_WINDOW :: 5_000_000_000
REQUEST_WINDOW :: 120_000_000_000
GRANT_MARGIN :: 1_000_000_000
IO_ATTEMPTS :: 65536
SHORT_FILE :: 128 * 1024
CLEAN :: n.Engine_Outcome{.Complete, .None, .None}
IO_FAILED :: n.Engine_Outcome{.Failed, .IO, .None}
REFUSED :: n.Engine_Outcome{.Refused, .Authority, .None}

Kind :: enum u8 { Inspect = 1, Inspected, Projected, Consume, Current, Observe, Bytes, Containment, Final }
Call :: enum u8 {
	Baseline_Decode = 1, Workspace_Open, Store_Open, Bind, Build_Inventory, Release_Inventory,
	Baseline_Equal, Encode_Original, Encode_Observed, Inventory_Bytes, Inventory_Ack,
	Inspect_Staged, Workspace_Close, Store_Close, Inspect_Ack, Open_Decode, Parse, Decide,
	Project, Expected, Bind_Projection, Walk_Open, Consume, Read, Baseline_Matches,
	Continuity, Copy, Walk, Contain, Walk_Close, Descriptor_Close, Current, Containment, Direct_Current,
	Source_Observe, Disk_Observe, Files_Stable, Walk_Observe,
}

Reader :: struct { bytes: []u8, bad: bool }
take :: proc(r: ^Reader, size: int) -> []u8 {
	if r.bad || size < 0 || size > len(r.bytes) {
		r.bad = true
		return nil
	}
	part := r.bytes[:size]
	r.bytes = r.bytes[size:]
	return part
}
number :: proc(r: ^Reader, width: int) -> (value: u64) {
	for b in take(r, width) do value = (value << 8) | u64(b)
	return
}
text :: proc(r: ^Reader, limit: int) -> string {
	size := number(r, 4)
	if size == 0 || size > u64(limit) {
		r.bad = true
		return ""
	}
	value := string(take(r, int(size)))
	if !utf8.valid_string(value) || strings.index_byte(value, 0) >= 0 do r.bad = true
	return value
}
done :: proc(r: Reader) -> bool { return !r.bad && len(r.bytes) == 0 }

Writer :: struct { bytes: []u8, at: int, bad: bool }
put :: proc(w: ^Writer, bytes: []u8) {
	if w.bad || len(bytes) > len(w.bytes) - w.at {
		w.bad = true
		return
	}
	w.at += copy(w.bytes[w.at:], bytes)
}
put_number :: proc(w: ^Writer, value: u64, width: int) {
	bytes: [8]u8
	for i in 0..<width do bytes[i] = u8((value >> uint(8*(width-1-i))) & 255)
	put(w, bytes[:width])
}
put_text :: proc(w: ^Writer, value: string) {
	put_number(w, u64(len(value)), 4)
	put(w, transmute([]u8)value)
}
put_id :: proc(w: ^Writer, id: dd.Root_ID) {
	put_number(w, id.device, 8)
	put_number(w, id.inode, 8)
}
put_outcome :: proc(w: ^Writer, value: n.Engine_Outcome) {
	put_number(w, u64(value.status), 1)
	put_number(w, u64(value.primary), 1)
	put_number(w, u64(value.cleanup), 1)
}

Event :: struct {
	call: Call,
	returned: bool,
	step: di.Effect,
	ordinal: u32,
	status, primary, cleanup, publication: u8,
	after, owner_now: u64,
	owner_result: n.Engine_Outcome,
}
Current_Cut :: struct {
	entry, sequence: int,
	step: di.Effect,
	ordinal: u32,
	before, after, owner_now: u64,
	owner, delivered: n.Engine_Outcome,
	delivered_now: u64,
}

Session :: struct {
	allocator: mem.Allocator,
	rx, projected, req: []u8,
	inspect_wire: [5*(16+4+n.MAX_TOOL_PATH)+128+local.RELEASE_BASELINE_SIZE]u8,
	inspect_size: int,
	attempt: dd.ID,
	roots: [5]local.Release_Source_Root,
	build: dd.Build_Pin,
	bundle: dd.Bundle_Pin,
	tree: dd.Digest,
	baseline: local.Release_Baseline,
	inspected: dd.Bundle,
	projection: n.Approval_Projection,
	expected: local.Release_Source_Expected,
	input: n.Engine_Input,
	owner: n.Source_Walk_Owner,
	paths: [6][n.MAX_TOOL_PATH]u8,
	channel, child: dd.ID,
	grant_wire: [GRANT_SIZE]u8,
	deadline, grant_deadline, previous, high_water: u64,
	grant_digest: dd.Digest,
	cut: Current_Cut,
	clock_failed, reply_late: bool,
	received_after: u64,
	sequence, control, data, parts: int,
	poisoned, consumed, direct_current, forward_failed: bool,
	step: di.Effect,
	samples, sample_limit, contain_samples: int,
	last: di.Effect,
	flags: bit_set[0..=4; u8],
	results: [7]n.Engine_Outcome,
	primary, cleanup: dd.Error,
	transport_error: string,
	consumed_count, batches, records, extensions: int,
	active: [Call]bool,
	entry_steps: [Call]di.Effect,
	diagnostics: [32]struct {call: Call, detail: string, value: i64},
	diagnostic_count: int,
	events: [64]Event,
	event_count: int,
	ordinals: [Call]u32,
}

clock :: proc() -> u64 { return raw_clock(4) } // Darwin CLOCK_MONOTONIC_RAW.

sample_clock :: proc(s: ^Session) -> u64 {
	now := clock()
	if now == 0 || now < s.high_water do s.clock_failed = true
	s.high_water = max(s.high_water, now)
	return now
}

wait_ready :: proc(s: ^Session, writing: bool, start, deadline: u64, attempts: ^int) -> bool {
	event := posix.pollfd{fd = CHANNEL, events = {.OUT} if writing else {.IN}}
	for attempts^ > 0 {
		attempts^ -= 1
		now := sample_clock(s)
		if s.clock_failed || start == 0 || now - start >= IO_WINDOW ||
		   (deadline != 0 && now >= deadline) {
			return false
		}
		left := IO_WINDOW - (now - start)
		if deadline != 0 do left = min(left, deadline - now)
		ms := min(u64(20), left / 1_000_000)
		count := posix.poll(&event, 1, c.int(ms))
		if count == 0 || (count < 0 && posix.errno() == .EINTR) do continue
		ready := count == 1 && event.revents & {.ERR, .NVAL} == {} &&
		         (event.revents & event.events != {} || (!writing && .HUP in event.revents))
		if !ready do return false
		after := sample_clock(s)
		return !s.clock_failed && after-start < IO_WINDOW && (deadline == 0 || after < deadline)
	}
	return false
}

// recvmsg owns any rights copied out by the kernel, even on a rejected
// reply. Darwin aligns ancillary records to four bytes.
read_socket :: proc(s: ^Session, dest: []u8) -> int {
	control: [1024]c.int
	iov := posix.iovec{iov_base = raw_data(dest), iov_len = c.size_t(len(dest))}
	msg := posix.msghdr{msg_iov = &iov, msg_iovlen = 1,
	                    msg_control = &control, msg_controllen = size_of(control)}
	count := posix.recvmsg(CHANNEL, &msg, {})
	if count < 0 do return int(count)
	span := min(int(msg.msg_controllen), size_of(control))
	for at := 0; span-at >= size_of(posix.cmsghdr); {
		header := (^posix.cmsghdr)(&control[at/size_of(c.int)])
		declared := int(header.cmsg_len)
		if declared < size_of(posix.cmsghdr) do break
		size := min(declared, span-at)
		if header.cmsg_level == c.int(posix.SOL_SOCKET) && header.cmsg_type == posix.SCM_RIGHTS {
			for i := at + size_of(posix.cmsghdr); i+size_of(c.int) <= at+size; i += size_of(c.int) {
				fd := posix.FD(control[i/size_of(c.int)])
				if posix.close(fd) != .OK {
					diagnostic(s, .Descriptor_Close, "received descriptor close errno", i64(posix.errno()))
					if s.cleanup == .None do s.cleanup = .IO
				}
			}
		}
		if declared > span-at do break
		at += (declared+3) &~ 3
	}
	if msg.msg_controllen != 0 || .CTRUNC in msg.msg_flags || .TRUNC in msg.msg_flags {
		_, _ = wire_failure(s, "unexpected ancillary data or truncation")
		return -2
	}
	return int(count)
}
transfer :: proc(s: ^Session, bytes: []u8, writing: bool, start, deadline: u64, attempts: ^int) -> bool {
	for at := 0; at < len(bytes); {
		if !wait_ready(s, writing, start, deadline, attempts) do return false
		part := bytes[at:]
		count: int
		if writing {
			count = int(posix.write(CHANNEL, raw_data(part), uint(len(part))))
		} else {
			count = read_socket(s, part)
		}
		if count == -1 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
		if count <= 0 || count > len(part) do return false
		at += count
	}
	return true
}

request_header :: proc(w: ^Writer, kind: Kind, seq, size: int, attempt: dd.ID) -> bool {
	initial := kind == .Inspect
	binding_size := 0 if initial else 20
	if seq <= 0 || seq > PAIR_LIMIT || kind < .Inspect || kind > .Final ||
	   initial != (seq == 1) || size < 0 || size > FRAME_LIMIT-5-binding_size ||
	   (initial && size != 0) || (!initial && attempt == {}) {
		return false
	}
	put(w, transmute([]u8)string(MAGIC))
	put_number(w, u64(5+binding_size+size), 4)
	put_number(w, u64(seq), 4)
	put_number(w, u64(kind), 1)
	if !initial {
		id := attempt
		put(w, id[:])
		put_number(w, CASE, 4)
	}
	return !w.bad
}

reply_size :: proc(header: []u8, capacity: int) -> (int, bool) {
	if len(header) != 12 || string(header[:8]) != MAGIC || capacity < 25 do return 0, false
	r := Reader{bytes = header[8:]}
	size := number(&r, 4)
	if size < 25 || size > FRAME_LIMIT || size > u64(capacity) do return 0, false
	return int(size), true
}

reply_body :: proc(payload: []u8, seq: int, kind: Kind, attempt: ^dd.ID) -> (Reader, bool) {
	r := Reader{bytes = payload}
	if number(&r, 4) != u64(seq) || number(&r, 1) != u64(kind) do return {}, false
	echo: dd.ID
	copy(echo[:], take(&r, len(echo)))
	if echo == {} || (kind != .Inspect && echo != attempt^) ||
	   number(&r, 4) != CASE || r.bad {
		return {}, false
	}
	attempt^ = echo
	return r, true
}

wire_failure :: proc(s: ^Session, reason: string) -> (Reader, bool) {
	s.poisoned = true
	if s.transport_error == "" do s.transport_error = reason
	return {}, false
}

// Returned body borrows rx until the next exchange. Persistent handshake and
// projected bytes must be copied into their own storage before another call.
exchange :: proc(s: ^Session, kind: Kind, body: []u8) -> (Reader, bool) {
	if s.poisoned do return {}, false
	data := s.data + int(kind == .Bytes)
	control := s.control + int(kind != .Bytes)
	seq := s.sequence + 1
	header: [37]u8
	w := Writer{bytes = header[:]}
	if data > DATA_LIMIT || control > CONTROL_LIMIT ||
	   (kind != .Projected && !(kind == .Containment && s.last != .Private_Copy) &&
	    kind != planned_kind(seq, s.parts)) ||
	   !request_header(&w, kind, seq, len(body), s.attempt) {
		return wire_failure(s, "request bounds")
	}
	s.sequence, s.data, s.control = seq, data, control
	start := sample_clock(s)
	deadline := s.grant_deadline
	if kind == .Containment do deadline = s.deadline
	attempts := IO_ATTEMPTS
	if !transfer(s, header[:w.at], true, start, deadline, &attempts) ||
	   !transfer(s, body, true, start, deadline, &attempts) ||
	   !transfer(s, header[:12], false, start, deadline, &attempts) {
		return wire_failure(s, "request or reply header transfer")
	}
	size, sized := reply_size(header[:12], len(s.rx))
	if !sized do return wire_failure(s, "reply frame bounds")
	if !transfer(s, s.rx[:size], false, start, deadline, &attempts) {
		return wire_failure(s, "reply payload transfer")
	}
	s.received_after = sample_clock(s)
	s.reply_late = s.clock_failed || s.received_after-start >= IO_WINDOW ||
	               (deadline != 0 && s.received_after >= deadline)
	reply, bound := reply_body(s.rx[:size], seq, kind, &s.attempt)
	if !bound do return wire_failure(s, "reply frame binding")
	if s.reply_late {
		_, _ = wire_failure(s, "reply deadline")
		// Keep a received decision available for diagnostics. No late reply
		// can authorize forward work, removal or terminal completion.
		if kind != .Consume && kind != .Current && kind != .Containment do return {}, false
	}
	return reply, true
}

ack :: proc(s: ^Session, kind: Kind, body: []u8) -> bool {
	reply, exchanged := exchange(s, kind, body)
	if !exchanged || !done(reply) {
		_, _ = wire_failure(s, "nonempty acknowledgement")
		return false
	}
	return true
}

diagnostic :: proc(s: ^Session, call: Call, detail: string, value: i64) {
	if s.diagnostic_count < len(s.diagnostics) {
		s.diagnostics[s.diagnostic_count] = {call, detail, value}
		s.diagnostic_count += 1
	}
}

event :: proc(s: ^Session, call: Call, returned: bool, outcome := n.Engine_Outcome{},
              after := u64(0), owner_now := u64(0), owner_result := n.Engine_Outcome{}, delivery := dd.Outcome{}) {
	if returned == !s.active[call] {
		s.poisoned = true
		return
	}
	if !returned {
		s.ordinals[call] += 1
		s.entry_steps[call] = s.step
	}
	s.active[call] = !returned
	e := Event{call, returned, s.entry_steps[call], s.ordinals[call],
	           u8(outcome.status), u8(outcome.primary), u8(outcome.cleanup), 0, after, owner_now, owner_result}
	if returned && (call == .Build_Inventory || call == .Release_Inventory || call == .Inspect_Staged) {
		e.status, e.primary, e.cleanup, e.publication =
			u8(delivery.decision), u8(delivery.primary), u8(delivery.cleanup), u8(delivery.publication)
	}
	if s.event_count < len(s.events) {
		s.events[s.event_count] = e
		s.event_count += 1
	} else {
		s.poisoned = true
	}
	if returned {
		primary, cleanup := dd.Error(e.primary), dd.Error(e.cleanup)
		// Teardown errors have their own slot even when a forward failure
		// already latched primary. Preserve the raw tuple in the event.
		#partial switch call {
		case .Workspace_Close, .Store_Close, .Contain, .Walk_Close, .Descriptor_Close:
			if cleanup == .None do cleanup = primary
		case:
		}
		if s.primary == .None do s.primary = primary
		if s.cleanup == .None do s.cleanup = cleanup
	}
}
put_events :: proc(s: ^Session, w: ^Writer) {
	put_number(w, u64(s.event_count), 1)
	for e in s.events[:s.event_count] {
		put_number(w, u64(e.call), 1)
		put_number(w, u64(e.returned), 1)
		put_number(w, u64(e.step), 1)
		put_number(w, u64(e.ordinal), 4)
		put_number(w, u64(e.status), 1)
		put_number(w, u64(e.primary), 1)
		put_number(w, u64(e.cleanup), 1)
		put_number(w, u64(e.publication), 1)
		if (e.call == .Current || e.call == .Direct_Current) && e.returned {
			put_number(w, e.after, 8)
			put_number(w, e.owner_now, 8)
			put_outcome(w, e.owner_result)
		}
	}
}
delivery_result :: proc(s: ^Session, call: Call, out: dd.Outcome) -> bool {
	event(s, call, true, delivery = out)
	diagnostic(s, call, "delivery decision", i64(out.decision))
	return out.decision == .Allow && out.publication == .Unchanged && out.primary == .None && out.cleanup == .None
}
error_result :: proc(s: ^Session, call: Call, err: dd.Error) -> bool {
	event(s, call, true, CLEAN if err == .None else { .Refused, err, .None })
	return err == .None
}

socket_ready :: proc() -> bool {
	kind: c.int
	size := posix.socklen_t(size_of(kind))
	if posix.getsockopt(CHANNEL, posix.SOL_SOCKET, .TYPE, &kind, &size) != .OK ||
	   size != size_of(kind) || kind != c.int(posix.Sock.STREAM) {
		return false
	}
	peer: posix.sockaddr_storage
	size = size_of(peer)
	if posix.getpeername(CHANNEL, cast(^posix.sockaddr)&peer, &size) != .OK ||
	   posix.AF(peer.ss_family) != .UNIX {
		return false
	}
	on := c.int(1)
	if posix.setsockopt(CHANNEL, posix.SOL_SOCKET, posix.Sock_Option(0x1022), &on, size_of(on)) != .OK do return false
	flags := posix.fcntl(CHANNEL, .GETFL)
	return flags >= 0 && posix.fcntl(CHANNEL, .SETFL, flags | posix.O_NONBLOCK) >= 0
}

exact_fds :: proc(expected: bit_set[0..=6]) -> (int, bool) {
	// PROC_PIDLISTFDS (flavor 1), proc_fdinfo is two 32-bit fields. Space
	// for one excess entry makes a truncated listing a refusal as well.
	entries: [8][2]c.int
	size := pid_info(c.int(posix.getpid()), 1, 0, &entries, size_of(entries))
	if size <= 0 || size >= size_of(entries) || size % size_of(entries[0]) != 0 do return 0, false
	count := int(size) / size_of(entries[0])
	seen: bit_set[0..=6]
	for entry in entries[:count] {
		fd := entry[0]
		if fd < 0 || fd > 6 || int(fd) in seen do return count, false
		seen += {int(fd)}
	}
	return count, seen == expected
}
canonical :: proc(path: string) -> bool {
	if len(path) < 2 || path[0] != '/' || !utf8.valid_string(path) do return false
	for byte in transmute([]u8)path {
		if byte < ' ' || byte == 127 do return false
	}
	start := 1
	for i in 1..=len(path) {
		if i == len(path) || path[i] == '/' {
			if path[start:i] == "" || path[start:i] == "." || path[start:i] == ".." do return false
			start = i+1
		}
	}
	return true
}
under :: proc(path, parent: string) -> bool {
	return len(path) > len(parent) && strings.has_prefix(path, parent) && path[len(parent)] == '/'
}
root_at :: proc(fd: posix.FD, expected: local.Release_Source_Root) -> bool {
	stat: posix.stat_t
	path: [1024]u8
	return posix.fstat(fd, &stat) == .OK &&
	       dd.Root_ID{u64(u32(stat.st_dev)), u64(stat.st_ino)} == expected.id &&
	       transmute(u16)stat.st_mode == 0o040700 && stat.st_uid == posix.geteuid() && stat.st_flags == 0 &&
	       posix.fcntl(fd, posix.FCNTL_Cmd(50), raw_data(path[:])) >= 0 &&
	       strings.index_byte(string(path[:]), 0) == len(expected.path) &&
	       string(path[:len(expected.path)]) == expected.path
}

handshake :: proc(s: ^Session) -> bool {
	r, received := exchange(s, .Inspect, nil)
	if !received || len(r.bytes) > len(s.inspect_wire) do return false
	size := copy(s.inspect_wire[:], r.bytes)
	s.inspect_size = size
	r = {bytes = s.inspect_wire[:size]}
	for &root, i in s.roots {
		root.id = {number(&r, 8), number(&r, 8)}
		root.path = text(&r, n.MAX_TOOL_PATH)
		if root.id.device == 0 || root.id.device > u64(max(u32)) || root.id.inode == 0 ||
		   !canonical(root.path) || strings.index_byte(root.path, ' ') < 0 {
			return false
		}
		for previous, j in s.roots[:i] {
			if previous.id == root.id || previous.path == root.path do return false
			if i == 1 && j == 0 do continue // Metadata owner encloses workspace.
			if under(previous.path, root.path) || under(root.path, previous.path) do return false
		}
	}
	copy(s.build.generation[:], take(&r, 16))
	copy(s.build.digest[:], take(&r, 32))
	copy(s.bundle.generation[:], take(&r, 16))
	copy(s.bundle.digest[:], take(&r, 32))
	copy(s.tree[:], take(&r, 32))
	original := take(&r, local.RELEASE_BASELINE_SIZE)
	if !done(r) || s.tree == {} || !under(s.roots[0].path, s.roots[1].path) ||
	   !root_at(WORKSPACE, s.roots[0]) || !root_at(STORE, s.roots[1]) || !root_at(PARENT, s.roots[4]) {
		return false
	}
	event(s, .Baseline_Decode, false)
	err: dd.Error
	s.baseline, err = local.baseline_decode(original, local.Release_Baseline_Roots{s.roots[0], s.roots[1], s.roots[2], s.roots[3]}, s.build, s.bundle)
	return error_result(s, .Baseline_Decode, err)
}

put_rows :: proc(w: ^Writer, rows: [dd.BUNDLE_MEMBER_COUNT]dd.Member) {
	put_number(w, len(rows), 4)
	for row in rows {
		put_text(w, row.name)
		put_number(w, u64(row.kind), 1)
		put_number(w, u64(row.role), 1)
		put_number(w, u64(row.mode), 2)
		put_number(w, row.length, 8)
		digest := row.digest
		put(w, digest[:])
	}
}
put_description :: proc(w: ^Writer, bundle: ^dd.Bundle) {
	put(w, bundle.build_digest[:])
	put_text(w, bundle.version)
	put_number(w, bundle.build_number, 8)
	put_rows(w, bundle.members)
	put(w, bundle.tree_digest[:])
}

inspect_native :: proc(s: ^Session, ws, store: ^local.Workspace) -> bool {
	event(s, .Workspace_Open, false)
	err: dd.Error
	ws^, err = local.workspace_open(WORKSPACE, s.roots[0].id)
	if !error_result(s, .Workspace_Open, err) do return false
	event(s, .Store_Open, false)
	store^, err = local.workspace_open(STORE, s.roots[1].id)
	if !error_result(s, .Store_Open, err) do return false
	event(s, .Bind, false)
	if !error_result(s, .Bind, local.workspace_bind_stage_metadata(ws, store)) do return false
	event(s, .Build_Inventory, false)
	build, build_out := local.inspect_build_baseline(ws, s.build, s.allocator)
	if !delivery_result(s, .Build_Inventory, build_out) do return false
	event(s, .Release_Inventory, false)
	roots := local.Release_Baseline_Roots{s.roots[0], s.roots[1], s.roots[2], s.roots[3]}
	observed, release_out := local.inspect_release_baseline(ws, roots, &build, s.bundle, s.allocator)
	if !delivery_result(s, .Release_Inventory, release_out) do return false
	event(s, .Baseline_Equal, false)
	equal := local.baseline_equal(&s.baseline, &observed)
	if !error_result(s, .Baseline_Equal, .None if equal else .Identity) do return false

	first, second: [local.RELEASE_BASELINE_SIZE]u8
	event(s, .Encode_Original, false)
	size, encoded := local.baseline_encode(first[:], &s.baseline)
	diagnostic(s, .Encode_Original, "encoded bytes", i64(size))
	if !error_result(s, .Encode_Original, encoded) || size != len(first) do return false
	event(s, .Encode_Observed, false)
	size, encoded = local.baseline_encode(second[:], &observed)
	diagnostic(s, .Encode_Observed, "encoded bytes", i64(size))
	if !error_result(s, .Encode_Observed, encoded) || size != len(second) do return false
	// Handshake has no suffix. Retain original bytes even across both kind-2 exchanges.
	original := s.inspect_wire[s.inspect_size-local.RELEASE_BASELINE_SIZE:s.inspect_size]
	event(s, .Inventory_Bytes, false)
	equal = slice.equal(first[:], original) && slice.equal(second[:], original)
	if !error_result(s, .Inventory_Bytes, .None if equal else .Record) do return false
	event(s, .Inventory_Ack, false)
	if !error_result(s, .Inventory_Ack, .None if ack(s, .Inspected, second[:]) else .IO) do return false
	event(s, .Inspect_Staged, false)
	out: dd.Outcome
	s.inspected, out = local.inspect_staged(ws, s.bundle, s.allocator)
	return delivery_result(s, .Inspect_Staged, out)
}

inspect :: proc(s: ^Session) -> bool {
	ws, store: local.Workspace
	admitted := inspect_native(s, &ws, &store)
	event(s, .Workspace_Close, false)
	ws_closed := error_result(s, .Workspace_Close, local.workspace_close(&ws))
	event(s, .Store_Close, false)
	store_closed := error_result(s, .Store_Close, local.workspace_close(&store))
	if !admitted || !ws_closed || !store_closed || s.inspected.tree_digest != s.tree ||
	   s.inspected.build_digest != s.build.digest ||
	   s.inspected.version != "2.4.7-rc.3+offline" || s.inspected.build_number != 93 {
		return false
	}
	for row in s.inspected.members {
		if row.kind != .Directory && (row.length == 0 || row.length > SHORT_FILE) do return false
	}
	body: [4096]u8
	w := Writer{bytes = body[:]}
	put_description(&w, &s.inspected)
	event(s, .Inspect_Ack, false)
	return error_result(s, .Inspect_Ack, .None if !w.bad && w.at == 645 && ack(s, .Inspected, body[:w.at]) else .IO)
}

projected_part :: proc(reply: Reader, offset, prior: int) -> ([]u8, int, bool) {
	r := reply
	total, echo := number(&r, 4), number(&r, 4)
	if offset < 0 || total == 0 || total > PROJECTED_LIMIT || u64(offset) >= total ||
	   echo != u64(offset) || (prior != 0 && total != u64(prior)) {
		return nil, 0, false
	}
	part := take(&r, min(CHUNK, int(total)-offset))
	if !done(r) do return nil, 0, false
	return part, int(total), true
}

read_projected :: proc(s: ^Session) -> Reader {
	total, offset: int
	for offset == 0 || offset < total {
		body: [4]u8
		w := Writer{bytes = body[:]}
		put_number(&w, u64(offset), 4)
		r, ok := exchange(s, .Projected, body[:])
		if !ok do return {bad = true}
		part, declared, valid := projected_part(r, offset, total)
		if !valid do return {bad = true}
		total = declared
		span := len(part)
		copy(s.projected[offset:offset+span], part)
		offset += span
		s.parts += 1
	}
	return {bytes = s.projected[:total]}
}

hex_id :: proc(id: dd.ID, dest: ^[32]u8) -> string {
	hex := "0123456789abcdef"
	for byte, i in id {
		dest[2*i], dest[2*i+1] = hex[byte >> 4], hex[byte & 15]
	}
	return string(dest[:])
}

derive_paths :: proc(s: ^Session) -> bool {
	attempt_hex, nonce_hex: [32]u8
	attempt := hex_id(s.attempt, &attempt_hex)
	nonce := hex_id(s.projection.grant.nonce, &nonce_hex)
	candidate: [n.MAX_TOOL_PATH]u8
	work: [n.MAX_TOOL_PATH]u8
	c := Writer{bytes = candidate[:]}
	w := Writer{bytes = work[:]}
	parent := transmute([]u8)s.roots[4].path
	put(&c, parent)
	put(&c, transmute([]u8)string("/candidate-"))
	put(&c, transmute([]u8)attempt)
	put(&w, parent)
	put(&w, transmute([]u8)string("/work-"))
	put(&w, transmute([]u8)nonce)
	if c.bad || w.bad do return false
	parts := [6]struct{ prefix: []u8, suffix: string }{
		{candidate[:c.at], "/SOURCE"},
		{candidate[:c.at], "/SOURCE/Noko.app"},
		{candidate[:c.at], s.projection.asset},
		{work[:w.at], "/archive.zip"},
		{work[:w.at], "/empty.plist"},
		{work[:w.at], "/mount"},
	}
	paths: [6]string
	for part, i in parts {
		path := Writer{bytes = s.paths[i][:]}
		put(&path, part.prefix)
		if i == 2 do put_number(&path, '/', 1)
		put(&path, transmute([]u8)part.suffix)
		paths[i] = string(path.bytes[:path.at])
		if path.bad || !canonical(paths[i]) do return false
	}
	for row in s.inspected.members {
		if len("SOURCE/Noko.app/")+len(row.name) > di.MAX_INVENTORY_PATH ||
		   len(paths[1])+1+len(row.name) > n.MAX_TOOL_PATH ||
		   len(paths[5])+len("/Noko.app/")+len(row.name) > n.MAX_TOOL_PATH {
			return false
		}
	}
	if len(paths[2])+len(n.ENGINE_CHECKSUM_SUFFIX) > n.MAX_TOOL_PATH ||
	   c.at+1+max(len(n.ENGINE_CASK_PATH), len(n.ENGINE_MANIFEST_NAME)) > n.MAX_TOOL_PATH {
		return false
	}
	s.input = {
		grant = s.projection.grant, authority = &s.projection.authority, stage = &s.inspected,
		source = &s.expected, policy = &s.projection.policy, signing_text = s.projection.signing_text,
		asset = s.projection.asset,
		paths = {
			source = paths[0], app = paths[1], dmg = paths[2], zip = paths[3],
			entitlements = paths[4], mountpoint = paths[5],
		},
		allocator = s.allocator,
	}
	return true
}

distinct_ids :: proc(ids: [6]dd.ID) -> bool {
	for id, i in ids {
		if id == {} do return false
		for j in 0..<i {
			if id == ids[j] do return false
		}
	}
	return true
}

project :: proc(s: ^Session) -> bool {
	r := read_projected(s)
	open_size := number(&r, 4)
	if open_size == 0 || open_size > FRAME_LIMIT do return false
	wire := take(&r, int(open_size))
	request_pin, policy_pin: dd.Digest
	copy(request_pin[:], take(&r, 32))
	copy(policy_pin[:], take(&r, 32))
	words: [7]string
	widths := [7]int{7, 7, 97, 8, 97, 9, 64}
	argv: [296]u8
	argv_size := 0
	for width, i in widths {
		words[i] = text(&r, width)
		if len(words[i]) != width do return false
		argv_size += copy(argv[argv_size:], words[i]) + 1
	}
	if !done(r) do return false
	event(s, .Open_Decode, false)
	o, decoded := n.approval_decode(n.Approval_Open, wire)
	if !error_result(s, .Open_Decode, decoded) do return false
	event(s, .Parse, false)
	command, parsed := di.parse_image_command(words[:])
	diagnostic(s, .Parse, "parsed", i64(parsed))
	if !error_result(s, .Parse, .None if parsed else .Invalid) do return false
	event(s, .Decide, false)
	decision := di.decide_image_command(command, false) // Environment rejected dry-run even when empty.
	diagnostic(s, .Decide, "command decision", i64(decision))
	if !error_result(s, .Decide, .None if decision == .Read_Authority else .Authority) do return false
	if command.verb != .Produce || command.build != s.build || command.bundle != s.bundle ||
	   o.grant.operation != .Produce || o.grant.namespace != .Release || o.grant.attempt != s.attempt ||
	   o.grant.request != request_pin || o.grant.policy != policy_pin ||
	   o.grant.workspace != s.roots[0].id || o.grant.metadata_owner != s.roots[1].id ||
	   o.grant.parent != s.roots[4].id || o.grant.review != {} || o.grant.manifest != {} ||
	   o.grant.destination != {} || o.grant.network != {.Timestamp, .Submit_App, .Submit_DMG, .Staple_App, .Staple_DMG} ||
	   o.argv != dd.digest_bytes(argv[:argv_size]) {
		return false
	}

	event(s, .Project, false)
	err: dd.Error
	s.projection, err = n.approval_project(&o, request_pin, policy_pin, &s.inspected, command, decision)
	if !error_result(s, .Project, err) do return false
	event(s, .Expected, false)
	s.expected, err = n.approval_source_expected(&s.projection)
	if !error_result(s, .Expected, err) do return false

	event(s, .Bind_Projection, false)
	request, decoded_request := n.approval_decode(n.Approval_Request, o.request_bytes)
	if decoded_request != .None do return error_result(s, .Bind_Projection, decoded_request)
	s.deadline = request.overall_deadline
	s.channel, s.child = o.channel, o.child
	size, grant_error := n.approval_encode(s.grant_wire[:], o.grant)
	diagnostic(s, .Bind_Projection, "grant encode error", i64(grant_error))
	diagnostic(s, .Bind_Projection, "grant encoded bytes", i64(size))
	now := sample_clock(s)
	bound := grant_error == .None && size == len(s.grant_wire) && s.projection.grant == o.grant &&
	         s.expected.workspace == s.roots[0] && s.expected.metadata_owner == s.roots[1] &&
	         s.expected.source == s.roots[2] && s.expected.toolchain == s.roots[3] &&
	         s.projection.parent == s.roots[4] && s.expected.build == s.build &&
	         s.expected.bundle == s.bundle && s.expected.tree == s.tree &&
	         !s.clock_failed && now < o.grant.deadline && o.grant.deadline <= s.deadline &&
	         s.deadline - o.grant.deadline == GRANT_MARGIN && s.deadline - now <= REQUEST_WINDOW &&
	         distinct_ids({o.grant.caller, o.grant.run, o.grant.nonce, s.attempt, o.channel, o.child}) &&
	         slice.equal(wire[73:328], s.grant_wire[:]) &&
	         derive_paths(s)
	if bound {
		s.grant_deadline = s.input.grant.deadline
		s.grant_digest = dd.digest_bytes(s.grant_wire[:])
	}
	return error_result(s, .Bind_Projection, .None if bound else .Authority)
}

// Pair indices here exclude the projected parts. Those are independently
// bounded by the size and contiguous offsets on kind 3.
planned_kind :: proc(pair, parts: int) -> Kind {
	if pair >= 4 && pair < 4+parts do return .Projected
	at := pair - parts if pair >= 4+parts else pair
	switch at {
	case 1: return .Inspect
	case 2, 3: return .Inspected
	case 4: return .Consume
	case 5..=11, 18..=24, 31..=183, 185..=224: return .Current
	case 12, 25, 184, 225: return .Observe
	case 13..=17, 26..=30, 226..=230: return .Bytes
	case 231..=263: return .Containment
	case 264: return .Final
	}
	return {}
}

clean_event :: proc(e: Event) -> bool {
	if !e.returned {
		return e.status == 0 && e.primary == 0 && e.cleanup == 0 && e.publication == 0 &&
		       e.after == 0 && e.owner_now == 0 && e.owner_result == {}
	}
	publication := u8(0)
	if e.call == .Build_Inventory || e.call == .Release_Inventory || e.call == .Inspect_Staged {
		publication = u8(dd.Publication.Unchanged)
	}
	if e.status != 1 || e.primary != 0 || e.cleanup != 0 || e.publication != publication do return false
	if e.call == .Current || e.call == .Direct_Current {
		return e.owner_now > 0 && e.after >= e.owner_now && e.owner_result == CLEAN
	}
	return e.after == 0 && e.owner_now == 0 && e.owner_result == {}
}

cut_ordinal :: proc(pair, index: int, e: Event) -> u32 {
	#partial switch e.call {
	case .Current:
		last: int
		switch pair {
		case 5..=11: last = pair-4
		case 18..=24: last = pair-11
		case 31..=183: last = pair-18
		case 185..=224: last = pair-20
		}
		direct := pair == 11 || pair == 24 || pair == 183 || pair == 224
		if e.returned && !direct do last -= 1
		if direct do last -= 1
		return u32(last)
	case .Direct_Current:
		switch pair {
		case 11, 18: return 1
		case 24, 31: return 2
		case 183, 185: return 3
		case 224, 231: return 4
		}
	case .Read:
		return 1 if pair <= 11 else 2
	case .Baseline_Matches, .Source_Observe:
		return 1 if pair == 18 else 2
	case .Containment:
		return u32(pair-231 if e.returned else pair-230)
	case .Descriptor_Close:
		return u32((index-4)/2+1)
	}
	return 1
}

// Signed markers specify entry/return positions in the frozen cuts. They
// validate actual events. Serialization always uses the recorded operands.
batch_matches :: proc(s: ^Session, pair: int) -> bool {
	events := s.events[:s.event_count]
	if pair == 4 {
		if len(events) != 45 do return false
		for e, i in events {
			if e.call != Call(i/2+1) || e.returned != (i%2 == 1) ||
			   e.ordinal != 1 || e.step != (.Produce_Grant if i == 44 else .None) || !clean_event(e) {
				return false
			}
		}
		return true
	}
	markers: []i8
	step := di.Effect.Private_Copy
	if pair >= 5 && pair <= 11 do step = .Build_Argv
	if pair >= 18 && pair <= 24 do step = .Source_Recheck
	switch pair {
	case 5: markers = {-23, 24, 32}
	case 18: markers = {-34, 35, 25, -25, -35, 24, 32}
	case 31: markers = {-34, 26, -26, 35, 25, -25, -35, 27, 32}
	case 185: markers = {-34, 36, -36, 28, 32}
	case 11, 24: markers = {-32, -24, 34}
	case 183: markers = {-32, -27, 34}
	case 224: markers = {-32, -28, 34}
	case 231: markers = {-34, 37, -37, 38, -38, 29, 33}
	case 232..=263: markers = {-33, 33}
	case 264: markers = {-33, -29, 30, -30, 31, -31, 31, -31, 31, -31}
	case: markers = {-32, 32}
	}
	if len(events) != len(markers) do return false
	for marker, i in markers {
		switch pair {
		case 5: step = .Produce_Grant if i == 0 else .Build_Argv
		case 18: step = .Build_Argv if i < 5 else .Source_Recheck
		case 31: step = .Source_Recheck if i < 7 else .Private_Copy
		}
		e := events[i]
		if e.call != Call(abs(int(marker))) || e.returned != (marker < 0) || e.step != step ||
		   e.ordinal != cut_ordinal(pair, i, e) || !clean_event(e) {
			return false
		}
	}
	return true
}

Owner_Reply :: struct {
	now: u64,
	outcome: n.Engine_Outcome,
	exact: bool,
}

owner_fields :: proc(s: ^Session, w: ^Writer, kind: Kind, before: u64) {
	put_number(w, u64(s.step), 1)
	if kind == .Consume {
		put(w, s.channel[:])
		put(w, s.child[:])
	}
	put(w, s.grant_wire[:])
	if kind == .Current do put_number(w, before, 8)
}

owner_reply :: proc(s: ^Session, reply: Reader, kind: Kind) -> Owner_Reply {
	r := reply
	bound := number(&r, 1) == u64(s.step)
	if kind == .Consume {
		channel := take(&r, 16)
		child := take(&r, 16)
		bound = bound && slice.equal(channel, s.channel[:]) && slice.equal(child, s.child[:])
	}
	grant := take(&r, GRANT_SIZE)
	bound = bound && slice.equal(grant, s.grant_wire[:])
	now: u64
	if kind == .Current do now = number(&r, 8)
	out := n.Engine_Outcome{
		n.Engine_Status(number(&r, 1)), dd.Error(number(&r, 1)), dd.Error(number(&r, 1)),
	}
	consistent := out.status >= .Complete && out.status <= .Unknown &&
	              out.primary <= .Timeout && out.cleanup <= .Timeout &&
	              (out == CLEAN if out.status == .Complete else
	               (out.primary != .None || (out.status == .Unknown && out.cleanup != .None))) &&
	              (out.cleanup == .None || out.status == .Unknown)
	return {now, out, done(r) && bound && consistent}
}

accept_batch :: proc(s: ^Session) {
	s.batches += 1
	s.records += s.event_count
	for e in s.events[:s.event_count] {
		if e.returned && (e.call == .Current || e.call == .Direct_Current) do s.extensions += 1
	}
	s.event_count = 0
}

owner_request :: proc(s: ^Session, kind: Kind, before: u64) -> (Owner_Reply, bool) {
	// On unwind, an independent owner can reject the actual failed prefix.
	// Never transmit a second request after an ambiguous transfer.
	if s.poisoned do return {}, false
	s.reply_late, s.received_after = false, 0
	pair := s.sequence + 1 - s.parts
	unwind := kind == .Containment && s.last != .Private_Copy
	if !unwind && !batch_matches(s, pair) {
		_, _ = wire_failure(s, "unexpected event batch")
		return {}, false
	}
	body: [1200]u8
	w := Writer{bytes = body[:]}
	put_events(s, &w)
	owner_fields(s, &w, kind, before)
	if w.bad || s.event_count == 0 do return {}, false
	r, exchanged := exchange(s, kind, body[:w.at])
	if !exchanged do return {}, false
	reply := owner_reply(s, r, kind)
	if !reply.exact {
		call := Call.Consume if kind == .Consume else (.Containment if kind == .Containment else .Current)
		diagnostic(s, call, "reply body bytes", i64(len(r.bytes)))
		diagnostic(s, call, "owner status", i64(reply.outcome.status))
		diagnostic(s, call, "owner primary", i64(reply.outcome.primary))
		diagnostic(s, call, "owner cleanup", i64(reply.outcome.cleanup))
		_, _ = wire_failure(s, "owner reply body")
		return reply, true
	}
	if !s.reply_late do accept_batch(s)
	return reply, true
}

owner_result :: proc(s: ^Session, reply: Owner_Reply, received: bool) -> n.Engine_Outcome {
	if !received do return IO_FAILED
	if !reply.exact || s.clock_failed do return REFUSED
	if s.reply_late do return {.Refused, .Timeout, .None}
	return reply.outcome
}

current_cut :: proc(before, now, after, previous, grant_end, request_end: u64) -> n.Engine_Outcome {
	if before == 0 || now < before || now < previous || after < now ||
	   grant_end > request_end {
		return REFUSED
	}
	if after >= grant_end || after >= request_end do return {.Refused, .Timeout, .None}
	return CLEAN
}

current :: proc(data: rawptr, boundary: n.Engine_Boundary) -> (n.Engine_Grant, u64, n.Engine_Outcome) {
	s := cast(^Session)data
	call := Call.Direct_Current if s.direct_current else .Current
	entry := s.records+s.event_count
	event(s, call, false)
	sequence := s.sequence+1
	before, after := u64(0), u64(0)
	reply: Owner_Reply
	out := REFUSED
	if s.consumed && !s.poisoned && !s.forward_failed && boundary.grant == s.input.grant &&
	   boundary.step == s.step && s.samples < s.sample_limit {
		s.samples += 1
		before = sample_clock(s)
		if !s.clock_failed && before < boundary.grant.deadline && before < s.deadline {
			received: bool
			reply, received = owner_request(s, .Current, before)
			after = s.received_after
			if after == 0 do after = sample_clock(s)
			out = owner_result(s, reply, received)
			if out == CLEAN {
				out = current_cut(before, reply.now, after, s.previous, boundary.grant.deadline, s.deadline)
			}
		} else if !s.clock_failed {
			out = {.Refused, .Timeout, .None}
		}
	}
	delivered: n.Engine_Grant
	delivered_now: u64
	if out == CLEAN {
		delivered, delivered_now = boundary.grant, reply.now
	}
	s.cut = {entry, sequence, s.step, s.ordinals[call], before, after, reply.now, reply.outcome, out, delivered_now}
	event(s, call, true, out, after, reply.now, reply.outcome)
	if out != CLEAN {
		s.forward_failed = true
		return {}, 0, out
	}
	// The delivered tuple is the checked boundary grant and echoed time.
	s.previous = reply.now
	return delivered, delivered_now, out
}

containment :: proc(data: rawptr, boundary: n.Engine_Boundary) -> n.Engine_Outcome {
	s := cast(^Session)data
	event(s, .Containment, false)
	out := REFUSED
	if s.consumed && !s.poisoned && boundary.grant == s.input.grant &&
	   boundary.step == .Private_Copy && s.step == .Private_Copy && s.contain_samples < 33 {
		s.contain_samples += 1
		reply, received := owner_request(s, .Containment, 0)
		out = owner_result(s, reply, received)
		if out != CLEAN do s.poisoned = true
	}
	event(s, .Containment, true, out)
	return out
}

view_bitmap :: proc(s: ^Session, rows: [dd.BUNDLE_MEMBER_COUNT]dd.Member, files: [dd.BUNDLE_MEMBER_COUNT][]u8) -> (u8, bool) {
	if rows != s.inspected.members do return 0, false
	bitmap: u8
	for row, i in rows {
		bytes := files[i]
		if row.kind == .Directory {
			if raw_data(bytes) != nil || len(bytes) != 0 do return 0, false
			bitmap |= 1 << uint(i)
		} else {
			if row.length == 0 || row.length > SHORT_FILE || row.length != u64(len(bytes)) ||
			   dd.digest_bytes(bytes) != row.digest {
				return 0, false
			}
			for j in 0..<i {
				if !disjoint(bytes, files[j]) do return 0, false
			}
		}
	}
	return bitmap, bitmap == 0x45
}

view_valid :: proc(s: ^Session, rows: [dd.BUNDLE_MEMBER_COUNT]dd.Member, files: [dd.BUNDLE_MEMBER_COUNT][]u8) -> bool {
	_, valid := view_bitmap(s, rows, files)
	return valid
}

stream :: proc(s: ^Session, view: u8, files: [dd.BUNDLE_MEMBER_COUNT][]u8) -> bool {
	for bytes, i in files {
		if len(bytes) == 0 do continue
		w := Writer{bytes = s.req}
		put_number(&w, u64(view), 1)
		put_number(&w, u64(i), 1)
		put_number(&w, 0, 8) // Case 1 requires one chunk per measured member.
		put(&w, bytes)
		if w.bad || !ack(s, .Bytes, w.bytes[:w.at]) do return false
	}
	return true
}

observe_source :: proc(s: ^Session, source: ^local.Release_Source, view: u8) -> bool {
	event(s, .Baseline_Matches, false)
	matched := local.baseline_matches(&s.baseline, source)
	diagnostic(s, .Baseline_Matches, "matched", i64(matched))
	if !error_result(s, .Baseline_Matches, .None if matched else .Identity) do return false
	bitmap, valid := view_bitmap(s, source.description.members, source.files)
	if source.build != s.build || source.bundle != s.bundle || source.description != s.inspected ||
	   string(source.revision[:]) != s.expected.revision || source.target != s.expected.target || !valid {
		return false
	}
	body: [4096]u8
	w := Writer{bytes = body[:]}
	put_number(&w, u64(view), 1)
	put(&w, source.build.generation[:])
	put(&w, source.build.digest[:])
	put(&w, source.bundle.generation[:])
	put(&w, source.bundle.digest[:])
	put(&w, source.revision[:])
	put_text(&w, source.target)
	put_description(&w, &source.description)
	put_number(&w, u64(bitmap), 1)
	return !w.bad && w.at == 799 && ack(s, .Observe, body[:w.at]) && stream(s, view, source.files)
}

disjoint :: proc(a, b: []u8) -> bool {
	if len(a) == 0 || len(b) == 0 do return true
	first, next := uintptr(raw_data(a)), uintptr(raw_data(b))
	return next-first >= uintptr(len(a)) if first <= next else first-next >= uintptr(len(b))
}

separate_views :: proc(a, b: [dd.BUNDLE_MEMBER_COUNT][]u8) -> bool {
	for first in a {
		for next in b {
			if !disjoint(first, next) do return false
		}
	}
	return true
}

snapshots_match :: proc(first, second: ^local.Release_Source) -> bool {
	if first == second || !separate_views(first.files, second.files) do return false
	for bytes, i in first.files {
		if !slice.equal(bytes, second.files[i]) do return false
	}
	return true
}

source_stable :: proc(source, saved: ^local.Release_Source) -> bool {
	if source.description != saved.description || source.build != saved.build ||
	   source.bundle != saved.bundle || source.revision != saved.revision || source.target != saved.target {
		return false
	}
	for bytes, i in source.files {
		if raw_data(bytes) != raw_data(saved.files[i]) || len(bytes) != len(saved.files[i]) do return false
	}
	return true
}

empty_walk :: proc(walk: n.Engine_Stage_Copy) -> bool {
	if walk.root != {} || walk.members != {} do return false
	for bytes in walk.files {
		if raw_data(bytes) != nil || len(bytes) != 0 do return false
	}
	return true
}

observe_walk :: proc(s: ^Session, walk: n.Engine_Stage_Copy, first, second: ^local.Release_Source) -> bool {
	bitmap, valid := view_bitmap(s, walk.members, walk.files)
	if walk.root.device != s.roots[4].id.device || walk.root.inode == 0 ||
	   walk.root == s.roots[4].id || !valid ||
	   !separate_views(walk.files, first.files) || !separate_views(walk.files, second.files) {
		return false
	}
	s.flags += {2}
	body: [4096]u8
	w := Writer{bytes = body[:]}
	put_number(&w, 3, 1)
	put_id(&w, walk.root)
	put_rows(&w, walk.members)
	put_number(&w, u64(bitmap), 1)
	return !w.bad && w.at == 569 && ack(s, .Observe, body[:w.at]) && stream(s, 3, walk.files)
}

next_boundary :: proc(s: ^Session, step: di.Effect, samples: int) -> n.Engine_Boundary {
	s.step, s.samples, s.sample_limit = step, 0, samples
	return {s.input.grant, step}
}

after_native :: proc(s: ^Session, boundary: n.Engine_Boundary) -> bool {
	if s.forward_failed || s.samples != s.sample_limit do return false
	s.sample_limit += 1
	s.direct_current = true
	defer s.direct_current = false
	_, _, out := current(s, boundary)
	return out == CLEAN
}

read_source :: proc(s: ^Session, step: di.Effect) -> (^local.Release_Source, bool) {
	b := next_boundary(s, step, 6)
	event(s, .Read, false)
	value, out := n.source_walk_read_source(&s.owner, b, &s.expected)
	event(s, .Read, true, out)
	s.results[1 if step == .Build_Argv else 2] = out
	if out != CLEAN {
		diagnostic(s, .Read, "unexpected nonnil refusal", i64(value != nil))
		return nil, false
	}
	return value, value != nil && after_native(s, b)
}

forward :: proc(s: ^Session) -> bool {
	// Only this grant can be consumed. Permission and all deep observations
	// are supplied by the independently planned fixture over the bound socket.
	s.step = .Produce_Grant
	event(s, .Consume, false)
	reply, received := owner_request(s, .Consume, 0)
	consumed := owner_result(s, reply, received)
	event(s, .Consume, true, consumed)
	if consumed != CLEAN do return false
	s.consumed = true
	s.consumed_count += 1
	s.last = .Produce_Grant

	first, first_ok := read_source(s, .Build_Argv)
	if !first_ok do return false
	event(s, .Source_Observe, false)
	if !error_result(s, .Source_Observe, .None if observe_source(s, first, 1) else .Record) do return false
	s.last = .Build_Argv
	first_saved := first^ // Borrowed snapshot, valid through explicit owner close.
	second, second_ok := read_source(s, .Source_Recheck)
	if !second_ok do return false
	event(s, .Continuity, false)
	continuity := local.release_source_same_continuity(first, second)
	diagnostic(s, .Continuity, "native continuity", i64(continuity))
	if continuity do s.flags += {1}
	same := continuity && snapshots_match(first, second)
	if !error_result(s, .Continuity, .None if same else .Identity) do return false
	event(s, .Source_Observe, false)
	if !error_result(s, .Source_Observe, .None if observe_source(s, second, 2) else .Record) do return false

	s.last = .Source_Recheck
	second_saved := second^ // Borrowed snapshot, valid through explicit owner close.
	b := next_boundary(s, .Private_Copy, 152)
	event(s, .Copy, false)
	out := n.source_walk_copy_source(&s.owner, b, second)
	event(s, .Copy, true, out)
	s.results[3] = out
	if out != CLEAN || !after_native(s, b) do return false
	event(s, .Disk_Observe, false)
	if !error_result(s, .Disk_Observe, .None if ack(s, .Observe, nil) else .Record) do return false

	b = next_boundary(s, .Private_Copy, 39)
	event(s, .Walk, false)
	walk, walked := n.source_walk_stage_copy(&s.owner, b)
	event(s, .Walk, true, walked)
	s.results[4] = walked
	if walked != CLEAN do diagnostic(s, .Walk, "unexpected nonempty refusal", i64(!empty_walk(walk)))
	if walked != CLEAN || !after_native(s, b) do return false
	event(s, .Files_Stable, false)
	intact := source_stable(first, &first_saved) && source_stable(second, &second_saved) &&
	          first.description == s.inspected && second.description == s.inspected &&
	          view_valid(s, first.description.members, first.files) &&
	          view_valid(s, second.description.members, second.files) && snapshots_match(first, second)
	if intact do s.flags += {0}
	if !error_result(s, .Files_Stable, .None if intact else .Record) do return false
	event(s, .Walk_Observe, false)
	if !error_result(s, .Walk_Observe, .None if observe_walk(s, walk, first, second) else .Record) do return false
	s.last = .Private_Copy
	return true
}

run :: proc(s: ^Session) -> bool {
	if !handshake(s) || !inspect(s) || !project(s) do return false
	// lifetime: projection, baseline, input, all backing buffers and session
	// remain fixed until explicit containment and close finish.
	event(s, .Walk_Open, false)
	opened := n.source_walk_open(&s.owner, WORKSPACE, STORE, PARENT, &s.projection, &s.baseline,
	                             &s.input, s, current, containment)
	event(s, .Walk_Open, true, opened)
	s.results[0] = opened
	completed := opened == CLEAN && forward(s)
	s.step = .Private_Copy
	event(s, .Contain, false)
	contained := n.source_walk_contain(&s.owner)
	event(s, .Contain, true, contained)
	s.results[5] = contained
	event(s, .Walk_Close, false)
	closed := n.source_walk_close(&s.owner)
	event(s, .Walk_Close, true, closed)
	s.results[6] = closed
	return completed && contained == CLEAN && closed == CLEAN && s.contain_samples == 33
}

end_stream :: proc(s: ^Session, t: ^testing.T) {
	if !testing.expect_value(t, posix.shutdown(CHANNEL, .WR), .OK) do return
	start := sample_clock(s)
	attempts := IO_ATTEMPTS
	byte: [1]u8
	eof := false
	for wait_ready(s, false, start, s.grant_deadline, &attempts) {
		count := read_socket(s, byte[:])
		if count == -1 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
		after := sample_clock(s)
		eof = count == 0 && !s.clock_failed && after - start < IO_WINDOW && after < s.grant_deadline
		break
	}
	testing.expect(t, eof, "peer EOF without data or rights")
}

Memory_Scope :: struct {
	tracker: mem.Tracking_Allocator,
	bad: bool,
	first_error: mem.Allocator_Error,
}

// The scope is synchronous and pinned. Reserve bookkeeping before wrapping
// the operation. Bound concurrent records below the reserved capacity.
scope_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
                   loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	scope := (^Memory_Scope)(data)
	if mode == .Free_All {
		scope.bad = true
		return nil, .Mode_Not_Implemented
	}
	if (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed) && old != nil {
		entry, live := scope.tracker.allocation_map[old]
		if !live || (old_size != 0 && old_size != entry.size) {
			scope.bad = true
			return nil, .Invalid_Pointer
		}
	}
	if len(scope.tracker.allocation_map) >= 128 && old == nil &&
	   (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		if scope.first_error == .None do scope.first_error = .Out_Of_Memory
		return nil, .Out_Of_Memory
	}
	bytes, err := mem.tracking_allocator_proc(&scope.tracker, mode, size, alignment, old, old_size, loc)
	if err != .None && scope.first_error == .None do scope.first_error = err
	if mode == .Free && err != .None do scope.bad = true
	return bytes, err
}

operate :: proc(s: ^Session) -> bool {
	// Also track implicit allocations made inside public native calls.
	context.allocator = s.allocator
	failed: mem.Allocator_Error
	s.rx, failed = make([]u8, FRAME_LIMIT, s.allocator)
	if failed != .None do return false
	s.projected, failed = make([]u8, PROJECTED_LIMIT, s.allocator)
	if failed != .None do return false
	s.req, failed = make([]u8, 10+SHORT_FILE, s.allocator)
	if failed != .None do return false
	return run(s)
}

release_buffers :: proc(s: ^Session) -> bool {
	// Clear every view that can borrow projected bytes or the owned version
	// after native close. Release each transport allocation exactly once.
	s.projection, s.expected, s.input = {}, {}, {}
	version := s.inspected.version
	s.inspected = {}
	version_free := delete(version, s.allocator)
	request_free := delete(s.req, s.allocator)
	projected_free := delete(s.projected, s.allocator)
	reply_free := delete(s.rx, s.allocator)
	s.req, s.projected, s.rx = nil, nil, nil
	return version_free == .None && request_free == .None && projected_free == .None && reply_free == .None
}

call_inventory :: proc(s: ^Session) -> (complete: bool, extra: u32) {
	complete = true
	for actual, call in s.ordinals {
		expected := u32(1)
		#partial switch call {
		case Call(0): expected = 0
		case .Read, .Baseline_Matches, .Source_Observe: expected = 2
		case .Descriptor_Close: expected = 3
		case .Current: expected = 203
		case .Containment: expected = 33
		case .Direct_Current: expected = 4
		}
		complete = complete && actual == expected && !s.active[call]
		if actual > expected do extra += actual - expected
	}
	return
}

put_report :: proc(w: ^Writer, s: ^Session, fixture: n.Engine_Outcome, before, after: int, bad: bool, leaked: u64, extra: u32) {
	for result in s.results do put_outcome(w, result)
	put_number(w, u64(s.consumed_count), 4)
	put_number(w, u64(extra), 4)
	put_number(w, u64(s.last), 1)
	put_number(w, u64(transmute(u8)s.flags), 1)
	put_number(w, u64(bad), 1)
	put_number(w, u64(before), 4)
	put_number(w, u64(after), 4)
	put_number(w, leaked, 8)
	put_outcome(w, fixture)
	put_number(w, u64(s.control+1), 4)
	put_number(w, u64(s.data), 4)
	put_number(w, u64(s.parts), 4)
	put_number(w, u64(s.contain_samples), 4)
	put_number(w, u64(s.consumed), 1)
}

close_fd :: proc(t: ^testing.T, owned: ^[4]bool, fd: posix.FD) -> (posix.result, c.int) {
	slot := int(fd-WORKSPACE)
	if !owned[slot] do return .FAIL, c.int(posix.Errno.EBADF)
	owned[slot] = false
	err := posix.close(fd)
	errno := c.int(0) if err == .OK else c.int(posix.errno())
	testing.expect(t, err == .OK, fmt.tprintf("close mapped fd %d returned %v (errno %d)", fd, err, errno))
	return err, errno
}

incomplete :: proc(t: ^testing.T, s: ^Session) {
	testing.expect(t, false, fmt.tprintf(
		"Case 1 incomplete at pair %d (control %d, data %d): wire %q; primary %v; cleanup %v; raw owner results %v; pending events %v; last current cut %v; grant digest %x; native observations %v",
		s.sequence, s.control, s.data, s.transport_error, s.primary, s.cleanup,
		s.results, s.events[:s.event_count], s.cut, s.grant_digest, s.diagnostics[:s.diagnostic_count]))
}

@(test)
private_copy_case :: proc(t: ^testing.T) {
	owned: [4]bool
	defer for fd in ([?]posix.FD{WORKSPACE, STORE, PARENT, CHANNEL}) {
		if owned[int(fd-WORKSPACE)] do close_fd(t, &owned, fd)
	}
	protected := true
	for fd in WORKSPACE..=STORE {
		flags := posix.fcntl(fd, .GETFD)
		owned[int(fd-WORKSPACE)] = flags >= 0
		if flags < 0 || posix.fcntl(fd, .SETFD, flags | 1) < 0 || posix.fcntl(fd, .GETFD) != flags | 1 {
			protected = false
		}
	}
	before, before_exact := exact_fds({0, 1, 2, 3, 4, 5, 6})
	path := posix.getenv("PATH")
	if !testing.expect(t, protected && before_exact && socket_ready() && path != nil &&
	                      string(path) == "" && posix.getenv("NOKO_PACKAGING_DRY_RUN") == nil,
	                   "private copy fixture descriptor map and environment") {
		return
	}

	scope: Memory_Scope
	mem.tracking_allocator_init(&scope.tracker, context.allocator, context.allocator)
	reserved := reserve(&scope.tracker.allocation_map, 256)
	s := Session{allocator = {scope_alloc, &scope}}
	completed := reserved == .None && operate(&s)
	diagnostic(&s, .Descriptor_Close, "pre-operation census", i64(before))
	after, after_exact := exact_fds({0, 1, 2, 3, 4, 5, 6})
	closed_all := true
	for fd in ([?]posix.FD{WORKSPACE, STORE, PARENT}) {
		event(&s, .Descriptor_Close, false)
		err, errno := close_fd(t, &owned, fd)
		diagnostic(&s, .Descriptor_Close, "errno", i64(errno))
		clean := error_result(&s, .Descriptor_Close, .None if err == .OK else .IO)
		closed_all = closed_all && clean
	}
	final_count, final_exact := exact_fds({0, 1, 2, 5})
	diagnostic(&s, .Descriptor_Close, "post-owner census", i64(after))
	diagnostic(&s, .Descriptor_Close, "post-directory census", i64(final_count))
	if before_exact && after_exact && closed_all && final_exact do s.flags += {4}

	freed := release_buffers(&s)
	leaked := scope.tracker.current_memory_allocated
	bad := scope.bad || len(scope.tracker.bad_free_array) != 0
	memory_clean := freed && !bad && leaked == 0 && len(scope.tracker.allocation_map) == 0
	map_free := delete(scope.tracker.allocation_map)
	bad_list_free := delete(scope.tracker.bad_free_array)
	scope.tracker.allocation_map, scope.tracker.bad_free_array = {}, {}
	testing.expect(t, memory_clean && map_free == .None && bad_list_free == .None && reserved == .None,
	               fmt.tprintf("operation memory: live bytes %d, bad %v, first allocator error %v, freed %v, bookkeeping %v/%v, reserve %v",
	                           leaked, bad, scope.first_error, freed, map_free, bad_list_free, reserved))

	inventory, extra := call_inventory(&s)
	if inventory && extra == 0 && s.last == .Private_Copy && s.data == 15 do s.flags += {3}
	fixture_ok := completed && !s.poisoned && memory_clean && reserved == .None &&
	              map_free == .None && bad_list_free == .None && s.flags == {0, 1, 2, 3, 4} &&
	              s.primary == .None && s.cleanup == .None && s.consumed_count == 1 && s.consumed &&
	              s.sequence == 263+s.parts && s.control == 248+s.parts && s.parts >= 1 && s.parts <= 5 &&
	              s.batches == 241 && s.records+s.event_count == 560 && s.extensions == 207 &&
	              batch_matches(&s, 264)
	for raw in s.results do fixture_ok = fixture_ok && raw == CLEAN
	if !fixture_ok {
		incomplete(t, &s)
		return
	}

	body: [179]u8
	w := Writer{bytes = body[:]}
	put_events(&s, &w)
	put_report(&w, &s, CLEAN, before, after, bad, u64(leaked), extra)
	// Only the bound empty ACK can be read after the operation allocator was
	// torn down. No reply alias points into the old heap buffer.
	final_rx: [25]u8
	s.rx = final_rx[:]
	if w.bad || w.at != len(body) || !ack(&s, .Final, body[:]) {
		incomplete(t, &s)
		return
	}
	accept_batch(&s)
	testing.expect(t, s.batches == 242 && s.records == 560 && s.event_count == 0 &&
	                  s.control == 249+s.parts && s.sequence == 264+s.parts, "final cut and frame counts")
	end_stream(&s, t)
	close_fd(t, &owned, CHANNEL)
}

// These offline vectors use fixed wire literals. They never open a socket
// or draw expected bytes from a fixture response.
@(test)
private_copy_wire_frames :: proc(t: ^testing.T) {
	attempt := dd.ID{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	initial := [?]u8{'N','O','K','O','C','P','T','1', 0,0,0,5, 0,0,0,1, 1}
	terminal := [?]u8{'N','O','K','O','C','P','T','1', 0,0,0,25, 0,0,1,9, 9,
	                  1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16, 0,0,0,1}
	header: [37]u8
	w := Writer{bytes = header[:]}
	testing.expect(t, request_header(&w, .Inspect, 1, 0, {}) && slice.equal(header[:w.at], initial[:]))
	w = {bytes = header[:]}
	testing.expect(t, request_header(&w, .Final, 265, 0, attempt) && slice.equal(header[:w.at], terminal[:]))
	variants := [?]struct{kind: Kind, seq, request, reply: int}{
		{.Inspected, 2, 7519, 37}, {.Inspected, 3, 682, 37}, {.Projected, 4, 41, 262189},
		{.Consume, 5, 821, 328}, {.Current, 6, 335, 304}, {.Current, 19, 398, 304},
		{.Current, 32, 420, 304}, {.Current, 186, 376, 304}, {.Current, 7, 343, 304},
		{.Current, 12, 354, 304}, {.Observe, 13, 836, 37}, {.Observe, 185, 37, 37},
		{.Observe, 226, 606, 37}, {.Bytes, 14, 50, 37}, {.Containment, 232, 390, 296},
		{.Containment, 233, 316, 296}, {.Final, 265, 216, 37},
	}
	for v in variants {
		w = {bytes = header[:]}
		testing.expect(t, request_header(&w, v.kind, v.seq, v.request-37, attempt))
		length := Reader{bytes = header[8:12]}
		testing.expect_value(t, int(number(&length, 4))+12, v.request)
		#partial switch v.kind {
		case .Consume, .Current, .Containment:
			s := Session{step = .Private_Copy}
			body: [292]u8
			body[0] = 8
			n := v.reply-37
			body[n-3] = 1
			testing.expect(t, owner_reply(&s, {bytes = body[:n]}, v.kind).exact)
			testing.expect(t, !owner_reply(&s, {bytes = body[:n-1]}, v.kind).exact)
			if n < len(body) do testing.expect(t, !owner_reply(&s, {bytes = body[:n+1]}, v.kind).exact)
		case:
		}
	}
	size, sized := reply_size(terminal[:12], 25)
	testing.expect(t, sized && size == 25)
	for i in 0..<12 {
		terminal[i] ~= 0x80
		_, valid := reply_size(terminal[:12], 25)
		testing.expect(t, !valid)
		terminal[i] ~= 0x80
	}
	_, truncated := reply_size(terminal[:11], 25)
	_, undersized := reply_size(terminal[:12], 24)
	testing.expect(t, !truncated && !undersized)
	payload := terminal[12:]
	r, ok := reply_body(payload, 265, .Final, &attempt)
	testing.expect(t, ok && done(r))
	with_suffix: [26]u8
	copy(with_suffix[:], payload)
	with_suffix[25] = 1
	surplus, bound := reply_body(with_suffix[:], 265, .Final, &attempt)
	testing.expect(t, bound && !done(surplus), "final ACK rejects a trailing byte")
	for i in 0..<len(payload) {
		payload[i] ~= 1
		_, valid := reply_body(payload, 265, .Final, &attempt)
		testing.expect(t, !valid, "every bound header byte is checked")
		payload[i] ~= 1
	}
	for i in 0..<len(payload) {
		_, valid := reply_body(payload[:i], 265, .Final, &attempt)
		testing.expect(t, !valid, "truncated binding")
	}
	_, initial_ok := reply_body(payload, 1, .Inspect, &attempt)
	testing.expect(t, !initial_ok)

	s := Session{step = .Produce_Grant}
	s.channel[0], s.child[0], s.grant_wire[0], s.grant_wire[254] = 21, 22, 1, 15
	body: [292]u8
	body[0], body[1], body[17], body[33], body[287], body[288] = 1, 21, 22, 1, 15, 1
	testing.expect(t, owner_reply(&s, {bytes = body[:291]}, .Consume).exact)
	w = {bytes = body[1:]}
	owner_fields(&s, &w, .Consume, 0)
	testing.expect_value(t, w.at, 288)
	testing.expect_value(t, body[1], u8(1))
	testing.expect_value(t, body[2], u8(21))
	testing.expect_value(t, body[18], u8(22))
	testing.expect_value(t, body[34], u8(1))
	testing.expect_value(t, body[288], u8(15))

	body = {}
	body[0], body[1], body[17], body[33], body[287], body[288] = 1, 21, 22, 1, 15, 1
	for i in 0..<291 {
		body[i] ~= 0x80
		testing.expect(t, !owner_reply(&s, {bytes = body[:291]}, .Consume).exact, "consume echo or outcome mutation")
		body[i] ~= 0x80
	}
	body[288], body[289], body[290] = 4, 0, 17
	testing.expect(t, owner_reply(&s, {bytes = body[:291]}, .Consume).exact, "preserve actual close-only uncertainty")
}

@(test)
private_copy_wire_projection_parts :: proc(t: ^testing.T) {
	buf, allocation := make([]u8, 1048577, context.allocator)
	if !testing.expect_value(t, allocation, .None) do return
	defer testing.expect_value(t, delete(buf, context.allocator), .None)
	controls := [?]struct{total, offset: [4]u8, at, prior, size: int}{
		{{0,4,0,0}, {0,0,0,0}, 0, 0, 262144},
		{{0,4,0,1}, {0,4,0,0}, 262144, 262145, 1},
		{{0,16,1,129}, {0,0,0,0}, 0, 0, 262144},
		{{0,16,1,129}, {0,4,0,0}, 262144, 1048961, 262144},
		{{0,16,1,129}, {0,8,0,0}, 524288, 1048961, 262144},
		{{0,16,1,129}, {0,12,0,0}, 786432, 1048961, 262144},
		{{0,16,1,129}, {0,16,0,0}, 1048576, 1048961, 385},
	}
	for v in controls {
		total, offset := v.total, v.offset
		copy(buf[:4], total[:])
		copy(buf[4:8], offset[:])
		part, _, valid := projected_part({bytes = buf[:8+v.size]}, v.at, v.prior)
		testing.expect(t, valid && len(part) == v.size)
		_, _, short := projected_part({bytes = buf[:7+v.size]}, v.at, v.prior)
		_, _, long := projected_part({bytes = buf[:9+v.size]}, v.at, v.prior)
		testing.expect(t, !short && !long)
		buf[7] ~= 1
		_, _, shifted := projected_part({bytes = buf[:8+v.size]}, v.at, v.prior)
		testing.expect(t, !shifted)
	}
	empty := [?]u8{0,0,0,0, 0,0,0,0}
	over := [?]u8{0,16,1,130, 0,0,0,0}
	sixth := [?]u8{0,16,1,129, 0,16,1,129}
	_, _, valid_zero := projected_part({bytes = empty[:]}, 0, 0)
	_, _, valid_over := projected_part({bytes = over[:]}, 0, 0)
	_, _, valid_six := projected_part({bytes = sixth[:]}, 1048961, 1048961)
	testing.expect(t, !valid_zero && !valid_over && !valid_six)
	testing.expect_value(t, 37+8+controls[0].size, 262189)
	testing.expect_value(t, 37+8+controls[1].size, 46)
	testing.expect_value(t, 37+8+controls[6].size, 430)

	// Independent limits for the public native decoders remain tighter
	// than the outer projected transport.
	for size in ([?]int{0, 524288, 524289}) {
		decoded, err := n.approval_decode(n.Approval_Request, buf[:size])
		testing.expect_value(t, err, .Bounds if size > 524288 else .Record)
		testing.expect_value(t, decoded, n.Approval_Request{})
	}
	for size in ([?]int{0, 262144, 262145}) {
		_, err := n.approval_decode(n.Approval_Policy, buf[:size])
		testing.expect_value(t, err, .Bounds if size > 262144 else .Record)
	}
	for size in ([?]int{0, 1048576, 1048577}) {
		_, err := n.approval_decode(n.Approval_Open, buf[:size])
		testing.expect_value(t, err, .Bounds if size > 1048576 else .Record)
	}

	s: Session
	s.roots[4].path = "/offline fixture/release parent"
	s.attempt = {0 = 0x12, 15 = 0xab}
	s.projection.grant.nonce = {0 = 0x34, 15 = 0xcd}
	s.projection.asset = "noko-app-2.4.7-rc.3+offline-darwin-arm64.dmg"
	s.inspected.members[0] = {name = "Contents/Info.plist", kind = .Plist, length = 32}
	if !testing.expect(t, derive_paths(&s)) do return

	candidate :: "/offline fixture/release parent/candidate-120000000000000000000000000000ab"
	work :: "/offline fixture/release parent/work-340000000000000000000000000000cd"
	testing.expect_value(t, s.input.paths.source, candidate + "/SOURCE")
	testing.expect_value(t, s.input.paths.app, candidate + "/SOURCE/Noko.app")
	testing.expect_value(t, s.input.paths.dmg, candidate + "/noko-app-2.4.7-rc.3+offline-darwin-arm64.dmg")
	testing.expect_value(t, s.input.paths.zip, work + "/archive.zip")
	testing.expect_value(t, s.input.paths.entitlements, work + "/empty.plist")
	testing.expect_value(t, s.input.paths.mountpoint, work + "/mount")
}

@(test)
private_copy_wire_event_cuts :: proc(t: ^testing.T) {
	// Each literal lists the actual record order, step and per-call ordinal
	// expected at one cut. Negative call codes are returns.
	Cut :: struct { pair, size: int, records: []struct{marker: i8, step: u8, ordinal: u32} }
	cuts := [?]Cut{
		{5, 34, {{-23,1,1}, {24,2,1}, {32,2,1}}},
		{6, 42, {{-32,2,1}, {32,2,2}}},
		{11, 53, {{-32,2,6}, {-24,2,1}, {34,2,1}}},
		{18, 97, {{-34,2,1}, {35,2,1}, {25,2,1}, {-25,2,1}, {-35,2,1}, {24,7,2}, {32,7,7}}},
		{24, 53, {{-32,7,12}, {-24,7,2}, {34,7,2}}},
		{31, 119, {{-34,7,2}, {26,7,1}, {-26,7,1}, {35,7,2}, {25,7,2}, {-25,7,2}, {-35,7,2}, {27,8,1}, {32,8,13}}},
		{183, 53, {{-32,8,164}, {-27,8,1}, {34,8,3}}},
		{185, 75, {{-34,8,3}, {36,8,1}, {-36,8,1}, {28,8,1}, {32,8,165}}},
		{224, 53, {{-32,8,203}, {-28,8,1}, {34,8,4}}},
		{231, 97, {{-34,8,4}, {37,8,1}, {-37,8,1}, {38,8,1}, {-38,8,1}, {29,8,1}, {33,8,1}}},
		{232, 23, {{-33,8,1}, {33,8,2}}},
		{264, 111, {{-33,8,33}, {-29,8,1}, {30,8,1}, {-30,8,1}, {31,8,1}, {-31,8,1},
		            {31,8,2}, {-31,8,2}, {31,8,3}, {-31,8,3}}},
	}
	s := Session{event_count = 45}
	for i in 0..<44 {
		s.events[i] = {call = Call(i/2+1), returned = i%2 == 1, ordinal = 1, status = u8(i%2)}
		if i == 9 || i == 11 || i == 23 do s.events[i].publication = 1
	}
	s.events[44] = {call = Call(23), step = di.Effect(1), ordinal = 1}
	bytes: [496]u8
	w := Writer{bytes = bytes[:]}
	put_events(&s, &w)
	testing.expect(t, batch_matches(&s, 4) && !w.bad && w.at == 496)
	testing.expect_value(t, bytes[0], u8(45))
	testing.expect_value(t, bytes[485], u8(23))
	testing.expect_value(t, bytes[487], u8(1))

	for cut in cuts {
		s.event_count = len(cut.records)
		for record, i in cut.records {
			e := Event{call = Call(abs(int(record.marker))), returned = record.marker < 0,
			           step = di.Effect(record.step), ordinal = record.ordinal, status = u8(record.marker < 0)}
			if record.marker == -32 || record.marker == -34 {
				e.after, e.owner_now, e.owner_result = 12, 11, {n.Engine_Status(1), dd.Error(0), dd.Error(0)}
			}
			s.events[i] = e
		}
		w = {bytes = bytes[:]}
		put_events(&s, &w)
		testing.expect(t, batch_matches(&s, cut.pair) && !w.bad && w.at == cut.size)
		for &e in s.events[:s.event_count] {
			e.ordinal += 1
			testing.expect(t, !batch_matches(&s, cut.pair))
			e.ordinal -= 1
			e.step = di.Effect(u8(e.step) ~ 1)
			testing.expect(t, !batch_matches(&s, cut.pair))
			e.step = di.Effect(u8(e.step) ~ 1)
			e.returned = !e.returned
			testing.expect(t, !batch_matches(&s, cut.pair))
			e.returned = !e.returned
		}
		s.events[0], s.events[1] = s.events[1], s.events[0]
		testing.expect(t, !batch_matches(&s, cut.pair))
		s.events[0], s.events[1] = s.events[1], s.events[0]
		s.event_count -= 1
		testing.expect(t, !batch_matches(&s, cut.pair))
	}
	// First direct return arriving at read 2 keeps step 2 and the full
	// nineteen-byte extension. The next call starts exactly at byte 31.
	evidence := [?]u8{1, 34,1,2, 0,0,0,1, 1,0,0,0,
	                  0,0,0,0,0,0,0,12, 0,0,0,0,0,0,0,11, 1,0,0}
	s.event_count = 1
	s.events[0] = {call = Call(34), returned = true, step = di.Effect(2), ordinal = 1, status = 1,
	               after = 12, owner_now = 11, owner_result = {n.Engine_Status(1), dd.Error(0), dd.Error(0)}}
	w = {bytes = bytes[:]}
	put_events(&s, &w)
	testing.expect(t, slice.equal(bytes[:w.at], evidence[:]))

	for parts in ([?]int{1, 5}) {
		counts: [Kind]int
		for pair in 1..=264+parts do counts[planned_kind(pair, parts)] += 1
		testing.expect_value(t, counts, [Kind]int{.Inspect=1, .Inspected=2, .Projected=parts, .Consume=1,
		                     .Current=207, .Observe=4, .Bytes=15, .Containment=33, .Final=1})
	}
}

@(test)
private_copy_wire_report_and_clock :: proc(t: ^testing.T) {
	s := Session{consumed = true, consumed_count = 1, last = .Private_Copy,
	             flags = {0, 1, 2, 3, 4}, control = 249, data = 15, parts = 1, contain_samples = 33}
	for &out in s.results do out = {n.Engine_Status(1), dd.Error(0), dd.Error(0)}
	want := [?]u8{
		1,0,0, 1,0,0, 1,0,0, 1,0,0, 1,0,0, 1,0,0, 1,0,0,
		0,0,0,1, 0,0,0,0, 8,31,0, 0,0,0,7, 0,0,0,7, 0,0,0,0,0,0,0,0,
		1,0,0, 0,0,0,250, 0,0,0,15, 0,0,0,1, 0,0,0,33, 1,
	}
	bytes: [68]u8
	w := Writer{bytes = bytes[:]}
	put_report(&w, &s, CLEAN, 7, 7, false, 0, 0)
	testing.expect(t, !w.bad && slice.equal(bytes[:w.at], want[:]))
	// Keep distinct raw return sites and big-endian resources even on
	// nonmatching report operands.
	s.results[6] = {.Unknown, .None, .IO}
	w = {bytes = bytes[:]}
	put_report(&w, &s, IO_FAILED, 7, 6, true, 257, 1)
	testing.expect(t, bytes[18] == 4 && bytes[19] == 0 && bytes[20] == 17 && bytes[28] == 1 &&
	                  bytes[31] == 1 && bytes[39] == 6 && bytes[46] == 1 && bytes[47] == 1 &&
	                  bytes[48] == 3 && bytes[49] == 17)
	testing.expect_value(t, current_cut(7, 8, 9, 7, 10, 11), CLEAN)
	testing.expect_value(t, current_cut(7, 7, 7, 7, 10, 10), CLEAN)
	testing.expect_value(t, current_cut(0, 8, 9, 7, 10, 11), REFUSED)
	testing.expect_value(t, current_cut(8, 7, 9, 7, 10, 11), REFUSED)
	testing.expect_value(t, current_cut(7, 8, 9, 9, 10, 11), REFUSED)
	testing.expect_value(t, current_cut(7, 9, 8, 7, 10, 11), REFUSED)
	testing.expect_value(t, current_cut(7, 8, 9, 7, 11, 10), REFUSED)
	testing.expect_value(t, current_cut(7, 8, 10, 7, 10, 11), n.Engine_Outcome{.Refused, .Timeout, .None})
	testing.expect_value(t, current_cut(7, 8, 10, 7, 10, 10), n.Engine_Outcome{.Refused, .Timeout, .None})
}

@(test)
private_copy_wire_operation_memory :: proc(t: ^testing.T) {
	scope: Memory_Scope
	mem.tracking_allocator_init(&scope.tracker, context.allocator, context.allocator)
	reserved := reserve(&scope.tracker.allocation_map, 256)
	defer testing.expect_value(t, delete(scope.tracker.allocation_map), .None)
	if !testing.expect_value(t, reserved, .None) do return
	allocator: mem.Allocator = {scope_alloc, &scope}
	bytes, allocated := make([]u8, 17, allocator)
	if !testing.expect_value(t, allocated, .None) do return
	testing.expect_value(t, scope.tracker.current_memory_allocated, i64(17))
	testing.expect_value(t, len(scope.tracker.allocation_map), 1)
	bad_free := delete(bytes[:16], allocator)
	if !testing.expect_value(t, bad_free, .Invalid_Pointer) do return
	testing.expect(t, scope.bad && scope.tracker.current_memory_allocated == 17)
	testing.expect_value(t, delete(bytes, allocator), .None)
	testing.expect_value(t, scope.tracker.current_memory_allocated, i64(0))
	testing.expect_value(t, len(scope.tracker.allocation_map), 0)
}
