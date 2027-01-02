package workerhost

import "core:crypto"
import "core:crypto/hmac"
import "core:mem"
import placement "../placement"

LEASE_BOOTSTRAP_MAX :: 4096
LEASE_FRAME_MAX :: 16 * 1024
LEASE_FRAME_HEADER :: 28 // v:u8, direction:u8, kind:u8, zero:u8, session:16, sequence:u64
LEASE_TAG_LEN :: 32

@(private)
Lease_Record :: enum u8 {Invalid, Controller, Peer, Read, Operate}

@(private)
Lease_Bootstrap :: struct {
	role: Lease_Record,
	realm: placement.Lease_Id,
	ids: [2]placement.Lease_Peer_Id,
	keys: [2]placement.Digest,
	native: [2]bool,
	policy: u32,
	policy_digest, image: placement.Digest,
	attempt_cap, charge_cap: u8,
	read_scope, operate_scope: u8,
	read_verifier, operate_verifier: placement.Digest,
	port: u16,
	capability: placement.Digest,
}

@(private)
Lease_Decoder :: struct {
	bytes: []u8,
	at: int,
	bad: bool,
}

@(private)
lease_decode_bytes :: proc(d: ^Lease_Decoder, out: []u8) {
	if len(out) > len(d.bytes) - d.at {
		d.bad = true
		return
	}
	copy(out, d.bytes[d.at:][:len(out)])
	d.at += len(out)
}

@(private)
lease_decode_uint :: proc(d: ^Lease_Decoder, width: int) -> u64 {
	if width > len(d.bytes) - d.at {
		d.bad = true
		return 0
	}
	value: u64
	for byte in d.bytes[d.at:][:width] {value = value << 8 | u64(byte)}
	d.at += width
	return value
}

@(private)
lease_encode_uint :: proc(out: []u8, value: u64) {
	for i in 0 ..< len(out) {out[len(out) - i - 1] = u8(value >> uint(8 * i))}
}

@(private)
lease_decode_bool :: proc(d: ^Lease_Decoder) -> bool {
	value := lease_decode_uint(d, 1)
	if value > 1 {d.bad = true}
	return value == 1
}

// Payload after the four-byte BE length: version:u8, role:u8, realm:16.
// Controller adds two (id:32,key:32,native:u8), policy:u32, policyDigest:32,
// image:32, capacity:u8, attemptCap:u8, chargeCap:u8, then (scope:u8,verifier:32)
// for Read and Operate. Scope bits 0 and 1 identify the enrollment positions.
// Peer adds id:32, key:32, policy:u32, policyDigest:32, image:32, port:u16.
// Clients add only capability:32. IDs are NUL padded. Integers are big endian.
@(private)
lease_decode_bootstrap :: proc(bytes: []u8, role: Lease_Record, out: ^Lease_Bootstrap) -> bool {
	out^ = {}
	if len(bytes) > LEASE_BOOTSTRAP_MAX {return false}
	d := Lease_Decoder{bytes = bytes}
	if lease_decode_uint(&d, 1) != 1 || lease_decode_uint(&d, 1) != u64(role) {return false}
	record := Lease_Bootstrap{role = role}
	defer mem.zero_explicit(&record, size_of(record))
	lease_decode_bytes(&d, record.realm[:])
	if record.realm == {} {return false}
	switch role {
	case .Invalid: return false
	case .Controller:
		for index in 0 ..< len(record.ids) {
			lease_decode_bytes(&d, record.ids[index][:])
			lease_decode_bytes(&d, record.keys[index][:])
			record.native[index] = lease_decode_bool(&d)
			if !placement.lease_peer_id_valid(record.ids[index]) || crypto.is_zero_constant_time(record.keys[index][:]) == 1 {return false}
		}
		if record.ids[0] == record.ids[1] || crypto.compare_constant_time(record.keys[0][:], record.keys[1][:]) == 1 {return false}
		record.policy = u32(lease_decode_uint(&d, 4))
		lease_decode_bytes(&d, record.policy_digest[:])
		lease_decode_bytes(&d, record.image[:])
		if lease_decode_uint(&d, 1) != 1 {return false}
		record.attempt_cap = u8(lease_decode_uint(&d, 1))
		record.charge_cap = u8(lease_decode_uint(&d, 1))
		record.read_scope = u8(lease_decode_uint(&d, 1))
		lease_decode_bytes(&d, record.read_verifier[:])
		record.operate_scope = u8(lease_decode_uint(&d, 1))
		lease_decode_bytes(&d, record.operate_verifier[:])
		if record.attempt_cap < 1 || record.attempt_cap > 2 || record.charge_cap < 1 || record.charge_cap > 2 ||
		   record.read_scope < 1 || record.read_scope > 3 || record.operate_scope < 1 || record.operate_scope > 3 ||
		   crypto.is_zero_constant_time(record.read_verifier[:]) == 1 ||
		   crypto.is_zero_constant_time(record.operate_verifier[:]) == 1 ||
		   crypto.compare_constant_time(record.read_verifier[:], record.operate_verifier[:]) == 1 {return false}
	case .Peer:
		lease_decode_bytes(&d, record.ids[0][:])
		lease_decode_bytes(&d, record.keys[0][:])
		if !placement.lease_peer_id_valid(record.ids[0]) || crypto.is_zero_constant_time(record.keys[0][:]) == 1 {return false}
		record.policy = u32(lease_decode_uint(&d, 4))
		lease_decode_bytes(&d, record.policy_digest[:])
		lease_decode_bytes(&d, record.image[:])
		record.port = u16(lease_decode_uint(&d, 2))
		if record.port == 0 {return false}
	case .Read, .Operate:
		lease_decode_bytes(&d, record.capability[:])
		if crypto.is_zero_constant_time(record.capability[:]) == 1 {return false}
	}
	if (role == .Controller || role == .Peer) && (record.policy == 0 || record.policy_digest == {} || record.image == {}) {return false}
	if d.bad || d.at != len(bytes) {return false}
	out^ = record
	return true
}

// The launcher sends the identity hashes, which lets provisioning reject
// raw capabilities that alias each other or a peer key. Clients present the
// original capabilities. The scoped verifier separates role, realm and scope.
@(private)
lease_capability_id :: proc(realm: placement.Lease_Id, secret: ^placement.Digest) -> placement.Digest {
	domain :: "noko-worker-lease/capability/v1"
	msg: [len(domain) + 16 + 32]u8
	defer mem.zero_explicit(&msg, size_of(msg))
	at := copy(msg[:], domain)
	bound_realm := realm
	at += copy(msg[at:], bound_realm[:])
	copy(msg[at:], secret[:])
	return sha256(msg[:])
}

@(private)
lease_scoped_verifier :: proc(role: Lease_Record, scope: u8, realm: placement.Lease_Id, id: ^placement.Digest) -> placement.Digest {
	domain :: "noko-worker-lease/scoped-verifier/v1"
	msg: [len(domain) + 2 + 16 + 32]u8
	defer mem.zero_explicit(&msg, size_of(msg))
	at := copy(msg[:], domain)
	msg[at], msg[at + 1] = u8(role), scope
	at += 2
	bound_realm := realm
	at += copy(msg[at:], bound_realm[:])
	copy(msg[at:], id[:])
	return sha256(msg[:])
}

@(private)
Lease_Direction :: enum u8 {Invalid, To_Controller, To_Peer}

@(private)
Lease_Message :: enum u8 {
	Invalid, Heartbeat, Assign, Ready, Go, Result, Ack, Stop, Stopped, Fenced, Drain, Drained, Received, Failure,
}

@(private)
Lease_Transcript :: struct {
	realm, controller_nonce, peer_nonce: placement.Lease_Id,
	evidence: placement.Lease_Evidence,
}

// Transcript: realm:16, controller nonce:16, peer nonce:16, ID:32, instance:16,
// epoch:u32, policy:u32, policyDigest:32, image:32, capacity:u8, native:u8.
LEASE_TRANSCRIPT_BYTES :: 170

@(private)
lease_encode_transcript :: proc(t: ^Lease_Transcript) -> [LEASE_TRANSCRIPT_BYTES]u8 {
	out: [LEASE_TRANSCRIPT_BYTES]u8
	copy(out[0:16], t.realm[:])
	copy(out[16:32], t.controller_nonce[:])
	copy(out[32:48], t.peer_nonce[:])
	copy(out[48:80], t.evidence.peer[:])
	copy(out[80:96], t.evidence.instance[:])
	lease_encode_uint(out[96:100], u64(t.evidence.epoch))
	lease_encode_uint(out[100:104], u64(t.evidence.policy))
	copy(out[104:136], t.evidence.policy_digest[:])
	copy(out[136:168], t.evidence.image[:])
	out[168] = t.evidence.capacity
	out[169] = u8(t.evidence.native)
	return out
}

@(private)
lease_decode_transcript :: proc(bytes: []u8) -> (Lease_Transcript, bool) {
	t: Lease_Transcript
	d := Lease_Decoder{bytes = bytes}
	lease_decode_bytes(&d, t.realm[:])
	lease_decode_bytes(&d, t.controller_nonce[:])
	lease_decode_bytes(&d, t.peer_nonce[:])
	lease_decode_bytes(&d, t.evidence.peer[:])
	lease_decode_bytes(&d, t.evidence.instance[:])
	t.evidence.epoch = u32(lease_decode_uint(&d, 4))
	t.evidence.policy = u32(lease_decode_uint(&d, 4))
	lease_decode_bytes(&d, t.evidence.policy_digest[:])
	lease_decode_bytes(&d, t.evidence.image[:])
	t.evidence.capacity = u8(lease_decode_uint(&d, 1))
	t.evidence.native = lease_decode_bool(&d)
	if d.bad || d.at != len(bytes) || t.realm == {} || t.controller_nonce == {} || t.peer_nonce == {} ||
	   t.controller_nonce == t.peer_nonce || !placement.lease_peer_id_valid(t.evidence.peer) ||
	   t.evidence.instance == {} || t.evidence.epoch == 0 || t.evidence.policy == 0 ||
	   t.evidence.policy_digest == {} || t.evidence.image == {} || t.evidence.capacity != 1 {return {}, false}
	return t, true
}

@(private)
lease_mac :: proc(key: ^placement.Digest, domain: string, bytes: []u8) -> placement.Digest {
	ctx: hmac.Context
	tag: placement.Digest
	hmac.init(&ctx, .SHA256, key[:])
	hmac.update(&ctx, transmute([]u8)domain)
	hmac.update(&ctx, bytes)
	hmac.final(&ctx, tag[:])
	mem.zero_explicit(&ctx, size_of(ctx))
	return tag
}

@(private)
lease_proof :: proc(key: ^placement.Digest, dir: Lease_Direction, transcript: ^Lease_Transcript) -> placement.Digest {
	bytes := lease_encode_transcript(transcript)
	switch dir {
	case .To_Controller: return lease_mac(key, "noko-worker-lease/v1/handshake/peer", bytes[:])
	case .To_Peer: return lease_mac(key, "noko-worker-lease/v1/handshake/controller", bytes[:])
	case .Invalid: return {}
	}
	return {}
}

@(private)
Lease_Session :: struct {
	id: placement.Lease_Id,
	send_key, receive_key: placement.Digest,
	send_direction, receive_direction: Lease_Direction,
	sent, received: u64,
}

// Only the transport calls this after checking both possession proofs and
// the echoed local nonce against the current handshake.
@(private)
lease_session :: proc(key: ^placement.Digest, transcript: ^Lease_Transcript, controller: bool) -> Lease_Session {
	s: Lease_Session
	bytes := lease_encode_transcript(transcript)
	id := sha256(bytes[:])
	copy(s.id[:], id[:16])
	peer_key := lease_mac(key, "noko-worker-lease/v1/frames/to-peer", bytes[:])
	controller_key := lease_mac(key, "noko-worker-lease/v1/frames/to-controller", bytes[:])
	defer mem.zero_explicit(&peer_key, size_of(peer_key))
	defer mem.zero_explicit(&controller_key, size_of(controller_key))
	if controller {
		s.send_key, s.receive_key = peer_key, controller_key
		s.send_direction, s.receive_direction = .To_Peer, .To_Controller
	} else {
		s.send_key, s.receive_key = controller_key, peer_key
		s.send_direction, s.receive_direction = .To_Controller, .To_Peer
	}
	return s
}

@(private)
lease_message_valid :: proc(kind: Lease_Message, direction: Lease_Direction) -> bool {
	switch kind {
	case .Invalid: return false
	case .Heartbeat: return direction == .To_Controller || direction == .To_Peer
	case .Assign, .Go, .Ack, .Stop, .Fenced, .Drain: return direction == .To_Peer
	case .Ready, .Result, .Stopped, .Drained, .Received, .Failure: return direction == .To_Controller
	}
	return false
}

// Length includes the authenticated header, payload and tag. The caller queues
// the returned frame exactly once or discards the entire session on failure.
@(private)
lease_seal :: proc(s: ^Lease_Session, kind: Lease_Message, payload, out: []u8) -> int {
	if s.id == {} || s.sent == max(u64) || !lease_message_valid(kind, s.send_direction) ||
	   len(payload) > LEASE_FRAME_MAX - LEASE_FRAME_HEADER - LEASE_TAG_LEN {return 0}
	size := LEASE_FRAME_HEADER + len(payload) + LEASE_TAG_LEN
	if len(out) < size + 4 {return 0}
	lease_encode_uint(out[:4], u64(size))
	out[4], out[5], out[6], out[7] = 1, u8(s.send_direction), u8(kind), 0
	copy(out[8:24], s.id[:])
	lease_encode_uint(out[24:32], s.sent + 1)
	copy(out[32:][:len(payload)], payload)
	body_end := size + 4 - LEASE_TAG_LEN
	tag := lease_mac(&s.send_key, "noko-worker-lease/v1/frame", out[:body_end])
	copy(out[body_end:], tag[:])
	s.sent += 1
	return size + 4
}

// Payload borrows the immutable frame until its caller finishes handling it.
// Failed verification never advances sequence or returns a payload.
@(private)
lease_unseal :: proc(s: ^Lease_Session, frame: []u8) -> (Lease_Message, []u8, bool) {
	if s.id == {} || s.received == max(u64) || len(frame) < 4 + LEASE_FRAME_HEADER + LEASE_TAG_LEN ||
	   len(frame) > 4 + LEASE_FRAME_MAX {return .Invalid, nil, false}
	d := Lease_Decoder{bytes = frame}
	size := lease_decode_uint(&d, 4)
	if size != u64(len(frame) - 4) || frame[4] != 1 || frame[5] != u8(s.receive_direction) ||
	   frame[7] != 0 || frame[6] > u8(Lease_Message.Failure) {return .Invalid, nil, false}
	kind := Lease_Message(frame[6])
	if !lease_message_valid(kind, s.receive_direction) || crypto.compare_constant_time(s.id[:], frame[8:24]) != 1 {
		return .Invalid, nil, false
	}
	d.at = 24
	if lease_decode_uint(&d, 8) != s.received + 1 {return .Invalid, nil, false}
	body_end := len(frame) - LEASE_TAG_LEN
	tag := lease_mac(&s.receive_key, "noko-worker-lease/v1/frame", frame[:body_end])
	if crypto.compare_constant_time(tag[:], frame[body_end:]) != 1 {return .Invalid, nil, false}
	s.received += 1
	return kind, frame[32:body_end], true
}
