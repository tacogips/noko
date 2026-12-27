package workerhost

import "core:crypto"
import "core:fmt"
import anydoc "../anydoc"
import placement "../placement"
import store "../placementstore"

@(private)
Lease_Controller :: struct {
	db: store.Lease_Store,
	identity: store.Lease_Identity,
	boot: placement.Lease_Id,
	grant: ^Lease_Bootstrap, // lifetime: borrowed from lease_command until shutdown
	links: [4]Lease_Link, // two enrolled peers and at most two pending handshakes
}

@(private)
lease_control_step :: proc(c: ^store.Lease_Control, ev: placement.Lease_Event) -> placement.Lease_Reply {
	reply := placement.lease_step(&c.state, ev)
	b := &c.state.tuple.binding
	if b.attempt == 0 || (reply.tuple == {} && ev.kind != .Stopped) {return reply}
	record := &c.history[b.attempt - 1]
	switch reply.effect {
	case .None:
	case .Assign: record^ = {tuple = reply.tuple, assign = true}
	case .Go: record.assign, record.charge, record.go = false, true, true
	case .Stop:
		record.assign, record.go, record.stop = false, false, c.state.batch.owner[0] == 0
	case .Ack: record.ack, record.go, record.stop = true, false, c.state.batch.owner[0] == 0
	}
	if ev.kind == .Ready && reply.decision == .Accepted {record.assign = false}
	if ev.kind == .Stopped && c.state.batch.owner[0] < 0 && reply.decision != .Fenced {
		record.released, record.stop = true, false
	}
	return reply
}

@(private)
lease_render_receipt :: proc(op: string, c: ^store.Lease_Control) -> int {
	job := &c.state.batch.jobs[0]
	if c.receipt.length == 0 || !lease_result_bytes(job.code, c.receipt.bytes[:c.receipt.length]) {
		return reject_line(op, "corrupt")
	}
	format, failure := code_names(job.code)
	hash := hex_digest(job.digest)
	id: [32]u8
	hex_into(id[:], c.state.tuple.input.job[:])
	buf: [512]u8
	line := fmt.bprintf(buf[:], "%s\"v\":1,\"op\":\"%s\",\"outcome\":\"complete\",\"job\":\"%s\",\"owner\":\"%s\",\"attempt\":%d,\"charges\":%d,\"publication_count\":1,\"format\":\"%v\",\"failure\":\"%v\",\"sha256\":\"%s\"%s\n",
		"{", op, string(id[:]), lease_peer_name(&c.state.tuple.peer), job.b.attempt, c.state.batch.charges, format, failure, string(hash[:]), "}")
	return 0 if write_all(1, transmute([]u8)line) else 1
}

@(private)
lease_result_bytes :: proc(code: u16, bytes: []u8) -> bool {
	if code >> 8 > u16(anydoc.Format.Pdf) {return false}
	format, failure := code_names(code)
	if format == .Unknown {
		if failure != .Unsupported {return false}
	} else if failure != .None {return false}
	buf: [64]u8
	canonical := fmt.bprintf(buf[:], "format=%v failure=%v", format, failure)
	return canonical == string(bytes)
}

@(private)
lease_controller :: proc(a: ^Lease_Args, grant: ^Lease_Bootstrap, fingerprint: placement.Digest) -> int {
	if !lease_listener(4) {return reject_line("resume", "denied")}
	defer _ = c_close(4)
	img, pinned := pin_image()
	if !pinned || img.sha != grant.image {return reject_line("resume", "denied")}
	for &key in grant.keys {
		key_id := lease_capability_id(grant.realm, &key)
		if crypto.compare_constant_time(key_id[:], grant.read_verifier[:]) == 1 ||
		   crypto.compare_constant_time(key_id[:], grant.operate_verifier[:]) == 1 {return reject_line("resume", "denied")}
	}
	private_umask()
	root := open_root(a.root)
	if root < 0 {return reject_line("resume", "denied")}
	defer _ = c_close(root)
	lock, fresh := lease_lock_root(root)
	if lock < 0 {return reject_line("resume", "busy-or-recovery-required")}
	defer _ = c_close(lock)
	identity, identified := lease_root_identity(root, fingerprint)
	boot, clock := lease_boot()
	if !identified || !clock {return reject_line("resume", "busy-or-recovery-required")}
	path: Lease_Path
	if e := lease_db_path(root, a.root, false, fresh, &path); e != .None {
		return reject_line("resume", lease_store_reason(e))
	}
	db, err := store.lease_open(string(path.canonical[:path.size]), .Create if fresh else .Write)
	if err != .None {return reject_line("resume", lease_store_reason(err))}
	ctl := Lease_Controller{db = db, identity = identity, boot = boot, grant = grant}
	e := lease_controller_start(&ctl, fresh)
	if e == .None {
		if fresh && c_fsync(root) != 0 {
			e = .Write_Failed
		} else {
			lease_install_signals()
			e = lease_controller_loop(&ctl)
		}
	}
	for &link in ctl.links {
		if !lease_link_close(&link) && e == .None {e = .Write_Failed}
	}
	close := store.lease_close(&ctl.db)
	if e == .None {e = close}
	if e != .None {return reject_line("resume", lease_store_reason(e))}
	return lease_line("resume", "complete", "", 0)
}

@(private)
lease_controller_start :: proc(ctl: ^Lease_Controller, fresh: bool) -> store.Error {
	db := &ctl.db
	c: store.Lease_Control
	if e := store.lease_begin(db, true); e != .None {return e}
	now := now_ms()
	if fresh {
		g := ctl.grant
		c.identity = ctl.identity
		c.authority = {g.read_verifier, g.operate_verifier, g.read_scope, g.operate_scope}
		config := placement.Lease_Config{
			realm = g.realm, boot = ctl.boot,
			peers = {{g.ids[0], g.native[0]}, {g.ids[1], g.native[1]}},
			policy = g.policy, policy_digest = g.policy_digest, image = g.image,
			attempt_cap = g.attempt_cap, charge_cap = g.charge_cap,
		}
		c.heartbeat = now
		if r := lease_control_step(&c, {kind = .Open, config = config, boot = ctl.boot, now = now, epoch = 1}); r.decision != .Opened {
			return .Invalid
		}
		if e := store.lease_init_control(db, &c); e != .None {return e}
	} else {
		if e := store.lease_load_control(db, &c); e != .None {return e}
		if c.identity != ctl.identity || c.state.config.boot != ctl.boot || now < c.state.now ||
		   c.state.batch.epoch == max(u32) {return .Corrupt}
		takeover := placement.Lease_Event{kind = .Takeover, boot = ctl.boot, now = now, epoch = c.state.batch.epoch + 1}
		if r := lease_control_step(&c, takeover); r.decision != .Epoch_Advanced {return .Corrupt}
		if c.request_state == .Pending {c.request_state = .Fenced}
		c.heartbeat = now
		if e := store.lease_save_control(db, &c, c.revision); e != .None {return e}
	}
	return store.lease_end(db, true)
}

@(private)
lease_controller_loop :: proc(ctl: ^Lease_Controller) -> store.Error {
	db := &ctl.db
	for {
		if err := store.lease_begin(db, true); err != .None {
			if err != .Busy || lease_stopping() {return err}
			_ = c_usleep(LEASE_LOOP_MS * 1000)
			continue
		}
		c: store.Lease_Control
		if e := store.lease_load_control(db, &c); e != .None {return e}
		if c.identity != ctl.identity {return .Corrupt}
		now := now_ms()
		if now < c.state.now || now > u64(max(i64)) {return .Corrupt}
		if lease_stopping() {
			if c.request_state == .Pending {c.request_state = .Fenced}
			for &peer in c.state.peers {peer.session = {}}
			c.state.challenge, c.state.drain_challenges = {}, {}
			_ = lease_control_step(&c, {kind = .Lose, boot = ctl.boot, now = now, tuple = c.state.tuple})
			c.heartbeat = 0
			if e := store.lease_save_control(db, &c, c.revision); e != .None {return e}
			return store.lease_end(db, true)
		}
		before := c
		_ = lease_control_step(&c, {kind = .Tick, boot = ctl.boot, now = now})
		if lease_elapsed(c.heartbeat, now, LEASE_HEARTBEAT_MS) {c.heartbeat = now}
		lease_admit_request(&c, now)
		lease_accept_link(ctl, c.state.batch.epoch, now)
		for &link in ctl.links {
			if link.phase == .Free {continue}
			ev := link.transcript.evidence
			if link.out_kind == .Go || link.out_kind == .Assign {
				job := &c.state.batch.jobs[0]
				sent_at := now_ms()
				if c.state.batch.cancel || c.state.tuple.peer != ev.peer || c.state.batch.epoch != ev.epoch ||
				   !lease_link_current(&c, &link, sent_at) ||
				   sent_at < now || sent_at >= job.b.deadline || !placement.active(job.phase) {
					lease_drop_controller_link(&c, &link, now)
					continue
				}
			}
			// Bytes that can cause work come from a previous committed turn.
			if !lease_flush(&link, now) {
				lease_drop_controller_link(&c, &link, now)
				continue
			}
			frame, good := lease_receive(&link, now)
			if !good {
				lease_drop_controller_link(&c, &link, now)
				continue
			}
			if len(frame) == 0 {continue}
			received_at := now_ms()
			if received_at < now || received_at > u64(max(i64)) {return .Corrupt}
			if !lease_controller_frame(ctl, &c, &link, frame, received_at) {
				lease_drop_controller_link(&c, &link, received_at)
				continue
			}
			lease_consume(&link, received_at)
		}
		now = now_ms()
		if now < c.state.now {return .Corrupt}
		for &link in ctl.links {
			if link.phase == .Active && link.out_len == 0 {
				lease_prepare_send(&c, &link, now)
			}
		}
		// The monotonic value is persisted with effects and heartbeats. Idle polls
		// do not churn the SQLite journal or interfere with a read-only observation.
		prior_clock := before.state.now
		new_clock := c.state.now
		c.state.now = prior_clock
		changed := c != before
		c.state.now = new_clock
		if changed {
			if e := store.lease_save_control(db, &c, c.revision); e != .None {return e}
		}
		if e := store.lease_end(db, changed); e != .None {
			if e != .Busy {return e}
			// The turn rolled back. Discard queued frames and sequence state
			// before accepting any peer traffic against the durable snapshot.
			for &link in ctl.links {
				if !lease_link_close(&link) {return .Write_Failed}
			}
		}
		_ = c_usleep(LEASE_LOOP_MS * 1000)
	}
}

@(private)
lease_admit_request :: proc(c: ^store.Lease_Control, now: u64) {
	if c.request_state != .Pending {return}
	req := &c.request
	if req.epoch != c.state.batch.epoch || req.generation != c.state.batch.next_gen || c.state.batch.cancel {
		c.request_state = .Fenced
		return
	}
	input, ok := store.lease_work_input(&c.work)
	if !ok {
		c.request_state = .Fenced
		return
	}
	r := lease_control_step(c, {kind = .Reserve, boot = c.state.config.boot, now = now,
		peer = req.peer, input = input, native_consent = true})
	#partial switch r.decision {
	case .Reserved: c.request_state = .Admitted
	case .Refused_Limit: c.request_state = .Budget
	case: c.request_state = .Unavailable
	}
}

@(private)
lease_accept_link :: proc(ctl: ^Lease_Controller, epoch: u32, now: u64) {
	pending := 0
	for link in ctl.links {
		if link.phase == .Proof || link.phase == .Confirm {pending += 1}
	}
	if pending >= 2 {return}
	for &link in ctl.links {
		if link.phase != .Free {continue}
		addr: Lease_Address
		size := u32(size_of(addr))
		fd := lease_accept(4, &addr, &size)
		if fd < 0 {return}
		if size != size_of(addr) || addr.family != 2 || addr.ip != {127, 0, 0, 1} || !lease_nonblocking(fd) {
			_ = c_close(fd)
			return
		}
		link.fd, link.phase, link.opened, link.contact = fd, .Proof, now, now
		link.transcript.realm = ctl.grant.realm
		link.transcript.evidence.epoch = epoch
		random_bytes(link.transcript.controller_nonce[:])
		hello: [22]u8
		hello[0], hello[1] = 1, 1
		copy(hello[2:18], link.transcript.controller_nonce[:])
		lease_encode_uint(hello[18:], u64(epoch))
		if link.transcript.controller_nonce == {} || !lease_queue_raw(&link, hello[:], now) {_ = lease_link_close(&link)}
		return
	}
}

@(private)
lease_drop_controller_link :: proc(c: ^store.Lease_Control, link: ^Lease_Link, now: u64) {
	if link.phase == .Active {
		_ = lease_control_step(c, {kind = .Disconnect, boot = c.state.config.boot, now = now, evidence = link.transcript.evidence})
	}
	_ = lease_link_close(link)
}

@(private)
lease_controller_frame :: proc(ctl: ^Lease_Controller, c: ^store.Lease_Control, link: ^Lease_Link, frame: []u8, now: u64) -> bool {
	if link.phase == .Proof {return lease_controller_proof(ctl, link, frame[4:], now)}
	kind, payload, ok := lease_unseal(&link.session, frame)
	if !ok {return false}
	e := link.transcript.evidence
	boot := c.state.config.boot
	if link.phase == .Confirm {
		if kind != .Heartbeat || len(payload) != 0 {return false}
		r := lease_control_step(c, {kind = .Join, boot = boot, now = now, evidence = e})
		if r.decision != .Accepted {return false}
		link.phase = .Active
		return true
	}
	if link.phase != .Active {return false}
	if kind == .Heartbeat && len(payload) != 0 {return false}
	if r := lease_control_step(c, {kind = .Contact, boot = boot, now = now, evidence = e}); r.decision != .Accepted {return false}
	if kind == .Heartbeat {return true}
	if kind == .Drained {
		challenge: placement.Lease_Id
		if len(payload) != len(challenge) {return false}
		copy(challenge[:], payload)
		if link.out_len != 0 {return true}
		r := lease_control_step(c, {kind = .Drained, boot = boot, now = now, evidence = e, challenge = challenge})
		if r.decision != .Accepted {return false}
		// Persist stopped before the confirmation can be written.
		return lease_queue(link, .Ack, challenge[:], now)
	}
	length :: placement.LEASE_TUPLE_BYTES
	if len(payload) < length {return false}
	tuple, valid := placement.lease_decode_tuple(payload[:length])
	if !valid || tuple.peer != e.peer || tuple.instance != e.instance || tuple.realm != c.state.config.realm {return false}
	rest := payload[length:]
	current := c.state.tuple == tuple
	if !current {
		old := &c.history[tuple.binding.attempt - 1]
		if tuple != old.tuple {return false}
		if kind == .Result && lease_read_result(rest) != {} {
			if link.out_len == 0 {return lease_queue(link, .Fenced, payload[:length], now)}
			return true
		}
		return false
	}
	ev := placement.Lease_Event{boot = boot, now = now, evidence = e, tuple = tuple}
	record := &c.history[tuple.binding.attempt - 1]
	#partial switch kind {
	case .Ready:
		if len(rest) != 0 {return false}
		ev.kind = .Ready
		if r := lease_control_step(c, ev); r.decision == .Accepted || r.decision == .Duplicate {
			ev.kind = .Authorize
			_ = lease_control_step(c, ev)
		}
		return true
	case .Failure:
		if len(rest) != 0 {return false}
		ev.kind = .Lose
		_ = lease_control_step(c, ev)
		return true
	case .Result:
		result := lease_read_result(rest)
		if result.length == 0 {return false}
		ev.kind, ev.code, ev.digest = .Result, result.code, result.digest
		if c.state.batch.jobs[0].phase == .Done &&
		   (c.receipt.length != result.length || c.receipt.bytes != result.bytes) {return false}
		reply := lease_control_step(c, ev)
		if reply.decision == .Published {c.receipt = {length = result.length, bytes = result.bytes}}
		if reply.effect == .Ack {
			record.ack = true
		} else if (reply.decision == .Refused_Late || reply.decision == .Fenced || reply.decision == .Refused_Cancelled ||
		           c.state.batch.jobs[0].phase == .Lost) && link.out_len == 0 {
			return lease_queue(link, .Fenced, payload[:length], now)
		}
		return true
	case .Received:
		if len(rest) != 0 {return false}
		if c.state.batch.jobs[0].phase == .Done {record.ack = false}
		return true
	case .Stopped:
		if len(rest) != len(ev.challenge) {return false}
		copy(ev.challenge[:], rest)
		ev.kind = .Stopped
		_ = lease_control_step(c, ev)
		return true
	}
	return false
}

@(private)
lease_controller_proof :: proc(ctl: ^Lease_Controller, link: ^Lease_Link, body: []u8, now: u64) -> bool {
	if len(body) != 2 + LEASE_TRANSCRIPT_BYTES + LEASE_TAG_LEN || body[0] != 1 || body[1] != 2 {return false}
	t, valid := lease_decode_transcript(body[2:][:LEASE_TRANSCRIPT_BYTES])
	g := ctl.grant
	if !valid || t.realm != g.realm || t.controller_nonce != link.transcript.controller_nonce ||
	   t.evidence.epoch != link.transcript.evidence.epoch || t.evidence.policy != g.policy ||
	   t.evidence.policy_digest != g.policy_digest || t.evidence.image != g.image {return false}
	index := -1
	for id, i in g.ids {
		if id == t.evidence.peer {index = i}
	}
	if index < 0 {return false}
	key := &g.keys[index]
	expected := lease_proof(key, .To_Controller, &t)
	if crypto.compare_constant_time(expected[:], body[2 + LEASE_TRANSCRIPT_BYTES:]) != 1 {return false}
	proof := lease_proof(key, .To_Peer, &t)
	response: [2 + LEASE_TAG_LEN]u8
	response[0], response[1] = 1, 3
	copy(response[2:], proof[:])
	if !lease_queue_raw(link, response[:], now) {return false}
	link.session = lease_session(key, &t, true)
	t.evidence.session = link.session.id
	link.transcript, link.phase = t, .Confirm
	return true
}

@(private)
lease_link_current :: proc(c: ^store.Lease_Control, link: ^Lease_Link, now: u64) -> bool {
	e := &link.transcript.evidence
	for enrollment, index in c.state.config.peers {
		if enrollment.id != e.peer {continue}
		peer := &c.state.peers[index]
		return e.epoch == c.state.batch.epoch && e.instance == peer.instance && e.session == peer.session &&
		       !peer.stopped && !lease_elapsed(peer.contact, now, placement.LEASE_SILENCE_MS)
	}
	return false
}

@(private)
lease_prepare_send :: proc(c: ^store.Lease_Control, link: ^Lease_Link, now: u64) {
	if !lease_elapsed(link.last_send, now, LEASE_HEARTBEAT_MS) {return}
	e := link.transcript.evidence
	boot := c.state.config.boot
	for &peer, index in c.state.peers {
		if c.state.config.peers[index].id != e.peer {continue}
		if !lease_link_current(c, link, now) {return}
		if peer.draining && !(c.state.batch.owner[0] == 0 && c.state.tuple.peer == e.peer) {
			challenge := c.state.drain_challenges[index]
			if challenge == {} {
				random_bytes(challenge[:])
				r := lease_control_step(c, {kind = .Challenge, boot = boot, now = now, evidence = e, challenge = challenge})
				if r.decision != .Accepted {return}
			}
			_ = lease_queue(link, .Drain, challenge[:], now)
			return
		}
	}
	tuple := &c.state.tuple
	if tuple.binding.attempt == 0 || tuple.peer != e.peer {
		_ = lease_queue(link, .Heartbeat, nil, now)
		return
	}
	record := &c.history[tuple.binding.attempt - 1]
	binding := placement.lease_encode_tuple(tuple)
	if record.ack {
		_ = lease_queue(link, .Ack, binding[:], now)
	} else if record.stop {
		challenge := c.state.challenge
		if challenge == {} {
			random_bytes(challenge[:])
			r := lease_control_step(c, {kind = .Challenge, boot = boot, now = now, evidence = e, tuple = tuple^, challenge = challenge})
			if r.decision != .Accepted {return}
		}
		body: [placement.LEASE_TUPLE_BYTES + 16]u8
		copy(body[:], binding[:])
		copy(body[len(binding):], challenge[:])
		_ = lease_queue(link, .Stop, body[:], now)
	} else if !c.state.batch.cancel && tuple.binding.epoch == c.state.batch.epoch && now < tuple.binding.deadline {
		if record.assign {
			body: [placement.LEASE_TUPLE_BYTES + MAX_NAME + MAX_HEAD]u8
			n := copy(body[:], binding[:])
			n += copy(body[n:], c.work.name[:c.work.name_len])
			n += copy(body[n:], c.work.head[:c.work.head_len])
			_ = lease_queue(link, .Assign, body[:n], now)
		} else if record.go {
			_ = lease_queue(link, .Go, binding[:], now)
		} else {
			_ = lease_queue(link, .Heartbeat, nil, now)
		}
	} else {
		_ = lease_queue(link, .Heartbeat, nil, now)
	}
}

@(private)
Lease_Result :: struct {
	length, code: u16,
	digest: placement.Digest,
	bytes: [MAX_RESULT]u8,
}

@(private)
lease_read_result :: proc(body: []u8) -> Lease_Result {
	result: Lease_Result
	d := Lease_Decoder{bytes = body}
	result.code = u16(lease_decode_uint(&d, 2))
	result.length = u16(lease_decode_uint(&d, 2))
	lease_decode_bytes(&d, result.digest[:])
	if d.bad || result.length < 1 || result.length > MAX_RESULT || len(body) - d.at != int(result.length) {return {}}
	bytes := body[d.at:]
	if sha256(bytes) != result.digest || !lease_result_bytes(result.code, bytes) {return {}}
	copy(result.bytes[:], bytes)
	return result
}
