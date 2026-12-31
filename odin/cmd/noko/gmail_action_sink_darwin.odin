#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:sys/posix"
import gmail "../../connectors/gmail"
import ga "../../connectors/gmail/spec"
import gw "../../connectors/gmailwrite"
import hex "../../connectors/gmailwrite/intent"
import files "../../connectors/intentstore"
import review "../../connectors/productivityreview"

@(private)
Gmail_Action_Sink :: struct {
	parent: posix.FD,
	leaf: string,
	identity: [2]u64be,
}

@(private)
gmail_action_sink_open :: proc(path: string, absent: bool) -> (Gmail_Action_Sink, bool) {
	if !ga.save_path(path) {return {}, false}
	dir := posix.open("/", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if dir < 0 {return {}, false}
	ready := false
	defer if !ready {_ = posix.close(dir)}
	rest := path[1:]
	leaf: string
	for {
		part, sep, tail := strings.partition(rest, "/")
		if sep == "" {leaf = part; break}
		z: [256]u8
		copy(z[:], part)
		next := posix.openat(dir, cstring(&z[0]), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
		if next < 0 {return {}, false}
		closed := posix.close(dir) == .OK
		dir = next
		if !closed {return {}, false}
		info: posix.stat_t
		if posix.fstat(dir, &info) != .OK || (info.st_uid != posix.geteuid() && info.st_uid != 0) {return {}, false}
		mode := u32(transmute(posix._mode_t)info.st_mode)
		if mode & 0o022 != 0 && !(info.st_uid == 0 && mode & 0o1000 != 0) {return {}, false}
		rest = tail
	}
	identity := gmail_action_storage(dir)
	if identity == {} {return {}, false}
	if absent {
		z: [256]u8
		copy(z[:], leaf)
		if !gmail_action_absent(dir, cstring(&z[0])) {return {}, false}
	}
	ready = true
	return {dir, leaf, identity}, true
}

@(private)
Gmail_Action_Sink_Gate :: struct {
	session: ^Gmail_Action_Session,
	env: ^gmail.Env,
	parent: [2]u64be,
	path: string,
	claimed: bool,
}

@(private)
gmail_action_sink_claim :: proc(ctx: rawptr, dir: i32) -> bool {
	gate := (^Gmail_Action_Sink_Gate)(ctx)
	s := gate.session
	if gate.claimed || s.dispatch == nil || !gmail_action_env_lease_live(gate.env) ||
	   gmail_action_storage(posix.FD(dir)) != gate.parent {return false}
	target, ok := gmail_action_sink_open(gate.path, true)
	if !ok {return false}
	closed := posix.close(target.parent) == .OK
	if !closed || gate.parent != target.identity {return false}
	evidence := gmail_action_review_open(s.store.app, true)
	if evidence < 0 {return false}
	physical := gmail_action_physical(s.dispatch)
	leaf: [80]u8
	name := gmail_action_sink_leaf(physical, "", &leaf)
	key: Gmail_Action_Key
	defer mem.zero_explicit(&key, size_of(key))
	linked := gmail_action_review_linked(s.store.app, evidence)
	valid := linked && gmail_action_review_key(evidence, true, &key)
	record := Gmail_Action_Claim{physical = physical}
	if valid {
		record.tag = gmail_action_sink_tag(&key, gate, physical)
		gate.claimed = files.create_once(evidence, name, (cast(^[size_of(record)]u8)&record)[:]) == .Durable
	}
	closed = posix.close(evidence) == .OK
	return gate.claimed && closed && gmail_action_env_lease_live(gate.env)
}

// The leaf identifies the step in this run across serials, so a reopen never
// acquires a second publication claim. The authenticated body binds the serial.
@(private)
gmail_action_sink_leaf :: proc(physical: review.Physical, suffix: string, leaf: ^[80]u8) -> cstring {
	stable := physical
	stable.serial = 0
	sum := gw.saved_hash((cast(^[size_of(review.Physical)]u8)&stable)[:])
	leaf^ = {}
	n := copy(leaf[:], "sink-")
	_ = hex.hex_encode(sum[:], leaf[n:n+64])
	copy(leaf[n+64:], suffix)
	return cstring(&leaf[0])
}

@(private)
gmail_action_sink_tag :: proc(key: ^Gmail_Action_Key, gate: ^Gmail_Action_Sink_Gate, physical: review.Physical) -> review.Digest {
	ticket := physical
	return gmail_action_mac(key, "sink", transmute([]u8)gate.path, (cast(^[16]u8)&gate.parent)[:],
		(cast(^[size_of(review.Physical)]u8)&ticket)[:])
}

@(private)
gmail_action_sink_finish :: proc(gate: ^Gmail_Action_Sink_Gate, receipt: review.Receipt) -> bool {
	app := gate.session.store.app
	dir := gmail_action_review_open(app, false)
	if dir < 0 {return false}
	key: Gmail_Action_Key
	defer mem.zero_explicit(&key, size_of(key))
	p := gmail_action_physical(gate.session.dispatch)
	leaf: [80]u8
	c: Gmail_Action_Claim
	verified := gmail_action_review_key(dir, false, &key) &&
	            files.read(dir, gmail_action_sink_leaf(p, "", &leaf), (cast(^[size_of(c)]u8)&c)[:]) &&
	            c.physical == p && gmail_action_equal(c.tag, gmail_action_sink_tag(&key, gate, p))
	written := false
	if verified && gmail_action_review_linked(app, dir) {
		e := Gmail_Action_Evidence{receipt = receipt}
		e.tag = gmail_action_mac(&key, "sink-receipt", c.tag[:], (cast(^[size_of(review.Receipt)]u8)&e.receipt)[:])
		written = files.publish(dir, gmail_action_sink_leaf(p, ".receipt", &leaf), (cast(^[size_of(e)]u8)&e)[:])
	}
	closed := posix.close(dir) == .OK
	return written && closed
}
