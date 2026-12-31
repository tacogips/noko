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
Session :: struct {
	t: ^testing.T,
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
	deadline, previous, owner_now: u64,
	owner_result: n.Engine_Outcome,
	sequence, control, data, parts: int,
	poisoned, consumed, direct_current, forward_failed: bool,
	step: di.Effect,
	samples, sample_limit, contain_samples: int,
	events: [64]Event,
	event_count: int,
	ordinals: [Call]u32,
}

clock :: proc() -> u64 { return raw_clock(4) } // Darwin CLOCK_MONOTONIC_RAW.

wait_ready :: proc(writing: bool, start: u64) -> bool {
	event := posix.pollfd{fd = CHANNEL, events = {.OUT} if writing else {.IN}}
	for {
		now := clock()
		if start == 0 || now < start || now - start >= IO_WINDOW do return false
		ms := (IO_WINDOW - (now - start) + 999_999) / 1_000_000
		count := posix.poll(&event, 1, c.int(ms))
		if count < 0 && posix.errno() == .EINTR do continue
		return count == 1 && event.revents & {.ERR, .NVAL} == {} &&
		       (event.revents & event.events != {} || (!writing && .HUP in event.revents))
	}
}

// With no ancillary buffer Darwin disposes of received rights. CTRUNC poisons
// the stream, including on EOF. Never receive or adopt an unexpected FD.
read_socket :: proc(dest: []u8) -> int {
	iov := posix.iovec{iov_base = raw_data(dest), iov_len = c.size_t(len(dest))}
	msg := posix.msghdr{msg_iov = &iov, msg_iovlen = 1}
	count := posix.recvmsg(CHANNEL, &msg, {})
	if .CTRUNC in msg.msg_flags || .TRUNC in msg.msg_flags do return -2
	return int(count)
}
transfer :: proc(bytes: []u8, writing: bool, start: u64) -> bool {
	for at := 0; at < len(bytes); {
		if !wait_ready(writing, start) do return false
		part := bytes[at:]
		count: int
		if writing {
			count = int(posix.write(CHANNEL, raw_data(part), uint(len(part))))
		} else {
			count = read_socket(part)
		}
		if count == -1 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
		if count <= 0 || count > len(part) do return false
		at += count
	}
	return true
}

// Returned body borrows rx until the next exchange. Persistent handshake and
// projected bytes must be copied into their own storage before another call.
exchange :: proc(s: ^Session, kind: Kind, body: []u8) -> (Reader, bool) {
	if s.poisoned do return {}, false
	complete := false
	defer if !complete { s.poisoned = true }
	data := s.data + int(kind == .Bytes)
	control := s.control + int(kind != .Bytes)
	seq := s.sequence + 1
	initial := kind == .Inspect
	binding_size := 0 if initial else 20
	if seq > PAIR_LIMIT || data > DATA_LIMIT || control > CONTROL_LIMIT ||
	   initial != (seq == 1) || len(body) > FRAME_LIMIT-5-binding_size ||
	   (initial && len(body) != 0) {
		return {}, false
	}
	header: [37]u8
	w := Writer{bytes = header[:]}
	put(&w, transmute([]u8)string(MAGIC))
	put_number(&w, u64(5+binding_size+len(body)), 4)
	put_number(&w, u64(seq), 4)
	put_number(&w, u64(kind), 1)
	if !initial {
		put(&w, s.attempt[:])
		put_number(&w, CASE, 4)
	}
	start := clock()
	if !transfer(header[:w.at], true, start) || !transfer(body, true, start) ||
	   !transfer(header[:12], false, start) || string(header[:8]) != MAGIC {
		return {}, false
	}
	r := Reader{bytes = header[8:12]}
	size := number(&r, 4)
	if size < 25 || size > FRAME_LIMIT || !transfer(s.rx[:int(size)], false, start) do return {}, false
	r = {bytes = s.rx[:int(size)]}
	if number(&r, 4) != u64(seq) || number(&r, 1) != u64(kind) do return {}, false
	attempt: dd.ID
	copy(attempt[:], take(&r, len(attempt)))
	if attempt == {} || (!initial && attempt != s.attempt) || number(&r, 4) != CASE do return {}, false
	s.attempt = attempt
	s.sequence, s.data, s.control = seq, data, control
	complete = true
	return r, true
}

ack :: proc(s: ^Session, kind: Kind, body: []u8) -> bool {
	reply, exchanged := exchange(s, kind, body)
	if !exchanged || !done(reply) {
		s.poisoned = true
		return false
	}
	return true
}

event :: proc(s: ^Session, call: Call, returned: bool, outcome := n.Engine_Outcome{}, publication := u8(0),
                   after := u64(0), owner_now := u64(0), owner_result := n.Engine_Outcome{}) {
	if !returned do s.ordinals[call] += 1
	e := Event{call, returned, s.step, s.ordinals[call], u8(outcome.status), u8(outcome.primary), u8(outcome.cleanup), publication, after, owner_now, owner_result}
	if s.event_count < len(s.events) {
		s.events[s.event_count] = e
		s.event_count += 1
	} else {
		s.poisoned = true
	}
	if returned && (outcome.primary != .None || outcome.cleanup != .None) {
		testing.expect(s.t, false, fmt.tprintf("%v at %v/%d: status %d, primary %v, cleanup %v",
		                                    call, s.step, e.ordinal, e.status, outcome.primary, outcome.cleanup))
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
	event(s, call, true, {n.Engine_Status(out.decision), out.primary, out.cleanup}, u8(out.publication))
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

exact_fds :: proc() -> bool {
	// PROC_PIDLISTFDS (flavor 1), proc_fdinfo is two 32-bit fields. Space
	// for one excess entry makes a truncated listing a refusal as well.
	entries: [8][2]c.int
	size := pid_info(c.int(posix.getpid()), 1, 0, &entries, size_of(entries))
	if size != 7*size_of(entries[0]) do return false
	seen: bit_set[0..=6]
	for entry in entries[:7] {
		fd := entry[0]
		if fd < 0 || fd > 6 || int(fd) in seen do return false
		seen += {int(fd)}
	}
	return true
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
	if !error_result(s, .Encode_Original, encoded) || size != len(first) do return false
	event(s, .Encode_Observed, false)
	size, encoded = local.baseline_encode(second[:], &observed)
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
	return error_result(s, .Inspect_Ack, .None if !w.bad && ack(s, .Inspected, body[:w.at]) else .IO)
}

read_projected :: proc(s: ^Session) -> Reader {
	total, offset: int
	for offset == 0 || offset < total {
		body: [4]u8
		w := Writer{bytes = body[:]}
		put_number(&w, u64(offset), 4)
		r, ok := exchange(s, .Projected, body[:])
		if !ok do return {bad = true}
		size, at := number(&r, 4), number(&r, 4)
		if size == 0 || size > PROJECTED_LIMIT || at != u64(offset) ||
		   (total != 0 && size != u64(total)) {
			return {bad = true}
		}
		total = int(size)
		span := min(CHUNK, total-offset)
		part := take(&r, span)
		if !done(r) do return {bad = true}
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
		asset = s.projection.asset, paths = {paths[0], paths[1], paths[2], paths[3], paths[4], paths[5]},
		allocator = s.allocator,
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
	if !error_result(s, .Parse, .None if parsed else .Invalid) do return false
	event(s, .Decide, false)
	decision := di.decide_image_command(command, false) // Environment rejected dry-run even when empty.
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
	now := clock()
	bound := grant_error == .None && size == len(s.grant_wire) && s.projection.grant == o.grant &&
	         s.expected.workspace == s.roots[0] && s.expected.metadata_owner == s.roots[1] &&
	         s.expected.source == s.roots[2] && s.expected.toolchain == s.roots[3] &&
	         s.projection.parent == s.roots[4] && s.expected.build == s.build &&
	         s.expected.bundle == s.bundle && s.expected.tree == s.tree &&
	         now > 0 && now < o.grant.deadline && o.grant.deadline <= s.deadline &&
	         derive_paths(s)
	return error_result(s, .Bind_Projection, .None if bound else .Authority)
}

// These buffers are bounded by the frozen Case 1 plan. The companion accepts
// only the independently frozen channel, child, grant, step and owner verdict.
owner_request :: proc(s: ^Session, kind: Kind, before: u64) -> (u64, n.Engine_Outcome) {
	body: [1200]u8
	w := Writer{bytes = body[:]}
	put_events(s, &w)
	if kind == .Consume {
		put(&w, s.channel[:])
		put(&w, s.child[:])
	} else {
		put_number(&w, u64(s.step), 1)
	}
	put(&w, s.grant_wire[:])
	if kind == .Current do put_number(&w, before, 8)
	if w.bad do return 0, IO_FAILED
	reply, exchanged := exchange(s, kind, body[:w.at])
	after := clock()
	if !exchanged do return after, IO_FAILED
	s.event_count = 0
	if kind == .Consume &&
	   (!slice.equal(take(&reply, 16), s.channel[:]) || !slice.equal(take(&reply, 16), s.child[:])) {
		s.poisoned = true
		return after, REFUSED
	}
	if kind != .Consume && number(&reply, 1) != u64(s.step) {
		s.poisoned = true
		return after, REFUSED
	}
	if !slice.equal(take(&reply, GRANT_SIZE), s.grant_wire[:]) {
		s.poisoned = true
		return after, REFUSED
	}
	now: u64
	if kind == .Current do now = number(&reply, 8)
	out := n.Engine_Outcome{
		n.Engine_Status(number(&reply, 1)), dd.Error(number(&reply, 1)), dd.Error(number(&reply, 1)),
	}
	if !done(reply) || out.status < .Complete || out.status > .Unknown ||
	   out.primary > .Timeout || out.cleanup > .Timeout ||
	   (out != CLEAN if out.status == .Complete else out.primary == .None) {
		s.poisoned = true
		return after, REFUSED
	}
	if kind == .Current {
		s.owner_now = now
		s.owner_result = out
		if out == CLEAN {
			if before == 0 || now < before || now < s.previous || after < now do return after, REFUSED
			if after >= s.input.grant.deadline || s.input.grant.deadline > s.deadline do return after, {.Refused, .Timeout, .None}
			s.previous = now
		}
	}
	return after, out
}

current :: proc(data: rawptr, boundary: n.Engine_Boundary) -> (n.Engine_Grant, u64, n.Engine_Outcome) {
	s := cast(^Session)data
	accepted := false
	defer if !accepted { s.forward_failed = true }
	call := Call.Direct_Current if s.direct_current else .Current
	event(s, call, false)
	if !s.consumed || s.poisoned || s.forward_failed || boundary.grant != s.input.grant ||
	   boundary.step != s.step || s.samples >= s.sample_limit {
		event(s, call, true, REFUSED)
		return {}, 0, REFUSED
	}
	s.samples += 1
	before := clock()
	s.owner_now, s.owner_result = 0, {}
	if before == 0 || before < s.previous || before >= s.input.grant.deadline {
		event(s, call, true, REFUSED)
		return {}, 0, REFUSED
	}
	after, out := owner_request(s, .Current, before)
	event(s, call, true, out, after = after, owner_now = s.owner_now, owner_result = s.owner_result)
	if out != CLEAN do return {}, 0, out
	accepted = true
	return boundary.grant, s.owner_now, out
}

containment :: proc(data: rawptr, boundary: n.Engine_Boundary) -> n.Engine_Outcome {
	s := cast(^Session)data
	event(s, .Containment, false)
	if !s.consumed || s.poisoned || boundary.grant != s.input.grant ||
	   boundary.step != .Private_Copy || s.step != .Private_Copy || s.contain_samples >= 33 {
		event(s, .Containment, true, REFUSED)
		return REFUSED
	}
	s.contain_samples += 1
	_, out := owner_request(s, .Containment, 0)
	event(s, .Containment, true, out)
	return out
}

view_valid :: proc(s: ^Session, rows: [dd.BUNDLE_MEMBER_COUNT]dd.Member, files: [dd.BUNDLE_MEMBER_COUNT][]u8) -> bool {
	if rows != s.inspected.members do return false
	bitmap: u8
	for row, i in rows {
		bytes := files[i]
		if row.kind == .Directory {
			if raw_data(bytes) != nil || len(bytes) != 0 do return false
			bitmap |= 1 << uint(i)
		} else if row.length == 0 || row.length > SHORT_FILE ||
		          row.length != u64(len(bytes)) || dd.digest_bytes(bytes) != row.digest {
			return false
		}
	}
	return bitmap == 0b01000101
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
	if !error_result(s, .Baseline_Matches, .None if matched else .Identity) do return false
	if source.build != s.build || source.bundle != s.bundle || source.description != s.inspected ||
	   string(source.revision[:]) != s.expected.revision || source.target != s.expected.target ||
	   !view_valid(s, source.description.members, source.files) {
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
	put_number(&w, 0b01000101, 1)
	return !w.bad && ack(s, .Observe, body[:w.at]) && stream(s, view, source.files)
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

observe_walk :: proc(s: ^Session, walk: n.Engine_Stage_Copy, first, second: ^local.Release_Source) -> bool {
	if walk.root.device != s.roots[4].id.device || walk.root.inode == 0 ||
	   !view_valid(s, walk.members, walk.files) ||
	   !separate_views(walk.files, first.files) || !separate_views(walk.files, second.files) {
		return false
	}
	body: [4096]u8
	w := Writer{bytes = body[:]}
	put_number(&w, 3, 1)
	put_id(&w, walk.root)
	put_rows(&w, walk.members)
	put_number(&w, 0b01000101, 1)
	return !w.bad && ack(s, .Observe, body[:w.at]) && stream(s, 3, walk.files)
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
	return value, out == CLEAN && value != nil && after_native(s, b)
}

forward :: proc(s: ^Session) -> bool {
	// Only this grant can be consumed. Permission and all deep observations
	// are supplied by the independently planned fixture over the bound socket.
	s.step = .Produce_Grant
	event(s, .Consume, false)
	_, consumed := owner_request(s, .Consume, 0)
	event(s, .Consume, true, consumed)
	if consumed != CLEAN do return false
	s.consumed = true

	first, first_ok := read_source(s, .Build_Argv)
	if !first_ok do return false
	event(s, .Source_Observe, false)
	if !error_result(s, .Source_Observe, .None if observe_source(s, first, 1) else .Record) do return false
	second, second_ok := read_source(s, .Source_Recheck)
	if !second_ok do return false
	event(s, .Continuity, false)
	same := first != second && local.release_source_same_continuity(first, second) &&
	        separate_views(first.files, second.files)
	for bytes, i in first.files do same = same && slice.equal(bytes, second.files[i])
	if !error_result(s, .Continuity, .None if same else .Identity) do return false
	event(s, .Source_Observe, false)
	if !error_result(s, .Source_Observe, .None if observe_source(s, second, 2) else .Record) do return false

	b := next_boundary(s, .Private_Copy, 152)
	event(s, .Copy, false)
	out := n.source_walk_copy_source(&s.owner, b, second)
	event(s, .Copy, true, out)
	if out != CLEAN || !after_native(s, b) do return false
	event(s, .Disk_Observe, false)
	if !error_result(s, .Disk_Observe, .None if ack(s, .Observe, nil) else .Record) do return false

	b = next_boundary(s, .Private_Copy, 39)
	event(s, .Walk, false)
	walk, walked := n.source_walk_stage_copy(&s.owner, b)
	event(s, .Walk, true, walked)
	if walked != CLEAN || !after_native(s, b) do return false
	event(s, .Files_Stable, false)
	intact := view_valid(s, first.description.members, first.files) &&
	          view_valid(s, second.description.members, second.files)
	if !error_result(s, .Files_Stable, .None if intact else .Record) do return false
	event(s, .Walk_Observe, false)
	return error_result(s, .Walk_Observe, .None if observe_walk(s, walk, first, second) else .Record)
}

run :: proc(s: ^Session) -> bool {
	if !handshake(s) || !inspect(s) || !project(s) do return false
	// lifetime: projection, baseline, input, all backing buffers and session
	// remain fixed until explicit containment and close finish.
	event(s, .Walk_Open, false)
	opened := n.source_walk_open(&s.owner, WORKSPACE, STORE, PARENT, &s.projection, &s.baseline,
	                             &s.input, s, current, containment)
	event(s, .Walk_Open, true, opened)
	completed := opened == CLEAN && forward(s)
	s.step = .Private_Copy
	event(s, .Contain, false)
	contained := n.source_walk_contain(&s.owner)
	event(s, .Contain, true, contained)
	event(s, .Walk_Close, false)
	closed := n.source_walk_close(&s.owner)
	event(s, .Walk_Close, true, closed)
	return completed && contained == CLEAN && closed == CLEAN && s.contain_samples == 33
}

end_stream :: proc() -> bool {
	if posix.shutdown(CHANNEL, .WR) != .OK do return false
	start := clock()
	byte: [1]u8
	for wait_ready(false, start) {
		count := read_socket(byte[:])
		if count == -1 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) do continue
		return count == 0
	}
	return false
}

@(test)
private_copy_case :: proc(t: ^testing.T) {
	owned: [4]bool
	defer for open, i in owned {
		if open do testing.expect_value(t, posix.close(posix.FD(3+i)), .OK)
	}
	protected := true
	for fd in WORKSPACE..=STORE {
		flags := posix.fcntl(fd, .GETFD)
		owned[int(fd-WORKSPACE)] = flags >= 0
		if flags < 0 || posix.fcntl(fd, .SETFD, flags | 1) < 0 do protected = false
	}
	path := posix.getenv("PATH")
	if !testing.expect(t, protected && exact_fds() && socket_ready() && path != nil &&
	                      string(path) == "" && posix.getenv("NOKO_PACKAGING_DRY_RUN") == nil,
	                   "private copy fixture descriptor map and environment") {
		return
	}
	s := Session{t = t, allocator = context.allocator}
	allocation: mem.Allocator_Error
	s.rx, allocation = make([]u8, FRAME_LIMIT, s.allocator)
	if !testing.expect_value(t, allocation, nil) do return
	defer delete(s.rx, s.allocator)
	s.projected, allocation = make([]u8, PROJECTED_LIMIT, s.allocator)
	if !testing.expect_value(t, allocation, nil) do return
	defer delete(s.projected, s.allocator)
	s.req, allocation = make([]u8, 10+SHORT_FILE, s.allocator)
	if !testing.expect_value(t, allocation, nil) do return
	defer delete(s.req, s.allocator)
	defer if s.inspected.version != "" { delete(s.inspected.version, s.allocator) }

	completed := run(&s)
	for fd in ([?]posix.FD{WORKSPACE, STORE, PARENT}) {
		event(&s, .Descriptor_Close, false)
		closed := posix.close(fd)
		owned[int(fd-WORKSPACE)] = false
		clean := error_result(&s, .Descriptor_Close, .None if closed == .OK else .IO)
		completed = completed && clean
	}
	completed = completed && s.consumed && s.data == 15 && s.control == 248+s.parts && s.parts > 0
	if !testing.expect(t, completed && !s.poisoned,
	                   fmt.tprintf("Case 1 incomplete at pair %d (control %d, data %d); pending events %v",
	                               s.sequence, s.control, s.data, s.events[:s.event_count])) {
		return
	}

	body: [2048]u8
	w := Writer{bytes = body[:]}
	put_events(&s, &w)
	put_outcome(&w, CLEAN)
	put_number(&w, u64(s.control+1), 4)
	put_number(&w, u64(s.data), 4)
	put_number(&w, u64(s.parts), 4)
	put_number(&w, u64(s.contain_samples), 4)
	put_number(&w, u64(s.consumed), 1)
	if !testing.expect(t, !w.bad && ack(&s, .Final, body[:w.at]) && end_stream(), "final acknowledgement and EOF") do return
	closed := posix.close(CHANNEL)
	owned[int(CHANNEL-WORKSPACE)] = false
	testing.expect_value(t, closed, .OK)
}
