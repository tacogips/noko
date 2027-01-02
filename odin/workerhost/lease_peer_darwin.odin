package workerhost

import "core:crypto"
import "core:fmt"
import "core:sys/posix"
import anydoc "../anydoc"
import placement "../placement"
import store "../placementstore"

@(private)
Lease_Peer_Host :: struct {
	db: store.Lease_Store,
	state: store.Lease_Peer_Store,
	grant: ^Lease_Bootstrap, // lifetime: leased from lease_command until shutdown
	image: Image,
	dir: i32,
	link: Lease_Link,
	child: Child,
	fail: placement.Lease_Tuple,
	drain: placement.Lease_Id,
	confirmed, poisoned: bool,
}

@(private)
lease_peer_main :: proc(a: ^Lease_Args, grant: ^Lease_Bootstrap, fingerprint: placement.Digest) -> int {
	img, pinned := pin_image()
	if !pinned || img.sha != grant.image {return reject_line("resume", "denied")}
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
	if e := lease_db_path(root, a.root, true, fresh, &path); e != .None {return reject_line("resume", lease_store_reason(e))}
	dir := open_private_dir(root, "execution", fresh)
	if dir < 0 {return reject_line("resume", "corrupt")}
	defer _ = c_close(dir)
	if fresh {
		life := open_lifetime(dir, true)
		if life < 0 {return reject_line("resume", "corrupt")}
		synced := c_fsync(life) == 0
		closed := c_close(life) == 0
		if !synced || !closed || c_fsync(dir) != 0 {return reject_line("resume", "corrupt")}
	}
	db, err := store.lease_open(string(path.canonical[:path.size]), .Create if fresh else .Write)
	if err != .None {return reject_line("resume", lease_store_reason(err))}
	p := Lease_Peer_Host{db = db, image = img, dir = dir, grant = grant}
	e := lease_peer_start(&p, identity, boot, fresh)
	if e == .None {
		if fresh && c_fsync(root) != 0 {
			e = .Write_Failed
		} else {
			lease_install_signals()
			e = lease_peer_loop(&p)
		}
	}
	child_stopped := lease_shutdown_child(&p)
	link_closed := lease_link_close(&p.link)
	closed := store.lease_close(&p.db)
	if e == .None {e = closed}
	if !child_stopped || !link_closed {return reject_line("resume", "busy-or-recovery-required")}
	if e != .None {return reject_line("resume", lease_store_reason(e))}
	if !p.confirmed {return lease_line("resume", "blocked", "unavailable", 1)}
	return lease_line("resume", "complete", "", 0)
}

@(private)
lease_peer_start :: proc(p: ^Lease_Peer_Host, identity: store.Lease_Identity, boot: placement.Lease_Id, fresh: bool) -> store.Error {
	if e := store.lease_begin(&p.db, true); e != .None {return e}
	now := now_ms()
	if fresh {
		p.state = {identity = identity, realm = p.grant.realm, boot = boot, id = p.grant.ids[0], now = now}
		random_bytes(p.state.instance[:])
		if e := store.lease_init_peer(&p.db, &p.state); e != .None {return e}
	} else {
		if e := store.lease_load_peer(&p.db, &p.state); e != .None {return e}
		if p.state.identity != identity || p.state.boot != boot || now < p.state.now {return .Corrupt}
	}
	return store.lease_end(&p.db, fresh)
}

@(private)
lease_peer_commit :: proc(p: ^Lease_Peer_Host, now: u64) -> bool {
	if now < p.state.now || now > u64(max(i64)) {return false}
	p.state.now = now
	if e := store.lease_begin(&p.db, true); e != .None {return false}
	if e := store.lease_save_peer(&p.db, &p.state, p.state.revision); e != .None {return false}
	if e := store.lease_end(&p.db, true); e != .None {return false}
	p.state.revision += 1
	return true
}

@(private)
lease_peer_loop :: proc(p: ^Lease_Peer_Host) -> store.Error {
	last_dial: u64
	start := now_ms()
	link := &p.link
	for !p.confirmed && !lease_stopping() {
		now := now_ms()
		if now < p.state.now {return .Corrupt}
		if !lease_peer_child_turn(p, now) || p.poisoned {return .Write_Failed}
		if p.drain != {} && link.phase == .Free {return .Busy}
		if p.state.epoch == 0 && lease_elapsed(start, now, 8000) {return .Busy}
		if link.phase == .Free && lease_elapsed(last_dial, now, LEASE_HEARTBEAT_MS) {
			last_dial = now
			_ = lease_dial(link, p.grant.port, now)
		}
		if link.phase == .Connecting &&
		   (lease_elapsed(link.opened, now, placement.LEASE_SILENCE_MS) || !lease_dial_check(link)) {
			if !lease_link_close(link) {return .Write_Failed}
		}
		if link.phase != .Free && link.phase != .Connecting {
			if !lease_flush(link, now) {
				if !lease_link_close(link) {return .Write_Failed}
				continue
			}
			frame, good := lease_receive(link, now)
			if !good {
				if !lease_link_close(link) {return .Write_Failed}
				continue
			}
			if len(frame) != 0 {
				action := lease_peer_frame(p, frame, now)
				switch action {
				case .Bad_Link:
					if !lease_link_close(link) {return .Write_Failed}
					continue
				case .Bad_Store: return .Write_Failed
				case .Accepted: lease_consume(link, now)
				}
			}
			if link.phase == .Active && link.out_len == 0 && lease_elapsed(link.last_send, now, LEASE_HEARTBEAT_MS) {
				lease_peer_send(p, now)
			}
		}
		_ = c_usleep(LEASE_LOOP_MS * 1000)
	}
	return .None
}

@(private)
Lease_Peer_Frame :: enum u8 {Bad_Link, Bad_Store, Accepted}

@(private)
lease_peer_frame :: proc(p: ^Lease_Peer_Host, frame: []u8, now: u64) -> Lease_Peer_Frame {
	link := &p.link
	if link.phase == .Challenge {
		return .Accepted if lease_peer_proof(p, frame[4:], now) else .Bad_Link
	}
	if link.phase == .Proof {
		body := frame[4:]
		if len(body) != 2 + LEASE_TAG_LEN || body[0] != 1 || body[1] != 3 {return .Bad_Link}
		key := &p.grant.keys[0]
		expected := lease_proof(key, .To_Peer, &link.transcript)
		if crypto.compare_constant_time(expected[:], body[2:]) != 1 {return .Bad_Link}
		p.state.epoch = link.transcript.evidence.epoch
		p.state.stopped = false
		if !lease_peer_commit(p, now) {return .Bad_Store}
		link.session = lease_session(key, &link.transcript, false)
		link.phase = .Active
		return .Accepted if lease_queue(link, .Heartbeat, nil, now) else .Bad_Link
	}
	if link.phase != .Active {return .Bad_Link}
	kind, payload, valid := lease_unseal(&link.session, frame)
	if !valid {return .Bad_Link}
	if kind == .Heartbeat {return .Accepted if len(payload) == 0 else .Bad_Link}
	if kind == .Drain {
		if len(payload) != len(p.drain) || p.child.active {return .Bad_Link}
		for a in p.state.attempts {
			if a.phase != .Stopped && a.phase != .None {return .Bad_Link}
		}
		copy(p.drain[:], payload)
		if p.drain == {} {return .Bad_Link}
		p.state.stopped = true
		return .Accepted if lease_peer_commit(p, now) else .Bad_Store
	}
	if kind == .Ack && p.drain != {} && len(payload) == len(p.drain) {
		if crypto.compare_constant_time(p.drain[:], payload) != 1 {return .Bad_Link}
		p.confirmed = true
		return .Accepted
	}
	if len(payload) < placement.LEASE_TUPLE_BYTES {return .Bad_Link}
	tuple, ok := placement.lease_decode_tuple(payload[:placement.LEASE_TUPLE_BYTES])
	if !ok || !lease_peer_tuple(p, &tuple) {return .Bad_Link}
	tail := payload[placement.LEASE_TUPLE_BYTES:]
	a := &p.state.attempts[tuple.binding.gen - 1]
	if a.phase != .None && a.tuple != tuple {return .Bad_Link}
	#partial switch kind {
	case .Assign: return lease_peer_assign(p, &tuple, tail, now)
	case .Go:
		if len(tail) != 0 {return .Bad_Link}
		return lease_peer_go(p, &tuple, now)
	case .Ack, .Fenced:
		if len(tail) != 0 || a.phase == .None || a.result.length == 0 {return .Bad_Link}
		acknowledged := kind == .Ack
		if a.disposed {return .Accepted if a.acknowledged == acknowledged else .Bad_Link}
		a.disposed, a.acknowledged = true, acknowledged
		return .Accepted if lease_peer_commit(p, now) else .Bad_Store
	case .Stop:
		if len(tail) != 16 {return .Bad_Link}
		challenge: placement.Lease_Id
		copy(challenge[:], tail)
		if challenge == {} {return .Bad_Link}
		stopped, stored := lease_peer_exclude(p, &tuple, now)
		if !stored {return .Bad_Store}
		if stopped && link.out_len == 0 {
			out: [placement.LEASE_TUPLE_BYTES + 16]u8
			copy(out[:], payload)
			if !lease_queue(link, .Stopped, out[:], now_ms()) {return .Bad_Link}
		}
		return .Accepted
	}
	return .Bad_Link
}

@(private)
lease_peer_proof :: proc(p: ^Lease_Peer_Host, body: []u8, now: u64) -> bool {
	if len(body) != 22 || body[0] != 1 || body[1] != 1 {return false}
	link := &p.link
	t := &link.transcript
	g := p.grant
	d := Lease_Decoder{bytes = body, at = 2}
	lease_decode_bytes(&d, t.controller_nonce[:])
	epoch := u32(lease_decode_uint(&d, 4))
	if epoch == 0 || epoch < p.state.epoch || t.controller_nonce == {} {return false}
	t.realm = g.realm
	random_bytes(t.peer_nonce[:])
	if t.peer_nonce == {} || t.peer_nonce == t.controller_nonce {return false}
	t.evidence = {peer = p.state.id, instance = p.state.instance, epoch = epoch,
		policy = g.policy, policy_digest = g.policy_digest, image = g.image, capacity = 1, native = true}
	transcript := lease_encode_transcript(t)
	proof := lease_proof(&g.keys[0], .To_Controller, t)
	out: [2 + LEASE_TRANSCRIPT_BYTES + LEASE_TAG_LEN]u8
	out[0], out[1] = 1, 2
	copy(out[2:], transcript[:])
	copy(out[2 + LEASE_TRANSCRIPT_BYTES:], proof[:])
	if !lease_queue_raw(link, out[:], now) {return false}
	link.phase = .Proof
	return true
}

@(private)
lease_peer_tuple :: proc(p: ^Lease_Peer_Host, t: ^placement.Lease_Tuple) -> bool {
	return t.peer == p.state.id && t.realm == p.state.realm && t.instance == p.state.instance &&
	       t.binding.epoch <= p.state.epoch && t.policy == p.grant.policy &&
	       t.policy_digest == p.grant.policy_digest && t.image == p.image.sha
}

@(private)
lease_peer_assign :: proc(p: ^Lease_Peer_Host, t: ^placement.Lease_Tuple, bytes: []u8, now: u64) -> Lease_Peer_Frame {
	gen := t.binding.gen
	if int(t.input.name_len) + int(t.input.head_len) != len(bytes) {return .Bad_Link}
	work := store.Lease_Work{id = t.input.job, name_len = t.input.name_len, head_len = t.input.head_len}
	copy(work.name[:], bytes[:t.input.name_len])
	copy(work.head[:], bytes[t.input.name_len:])
	input, ok := store.lease_work_input(&work)
	if !ok || input != t.input {
		p.fail = t^
		return .Accepted
	}
	a := &p.state.attempts[gen - 1]
	if a.phase != .None {return .Accepted} // the same tuple and bytes replay their recorded phase
	if gen <= p.state.high_water || t.binding.epoch != p.state.epoch ||
	   now >= t.binding.deadline || p.state.stopped || p.child.active {return .Accepted}
	for old in p.state.attempts {
		if old.phase != .None && old.phase != .Stopped {return .Accepted}
	}
	life := open_lifetime(p.dir, false)
	if life < 0 {
		p.fail = t^
		return .Accepted
	}
	info: posix.stat_t
	identified := posix.fstat(posix.FD(life), &info) == .OK && info.st_ino != 0 && u64(info.st_ino) <= u64(max(i64))
	if c_close(life) != 0 || !identified {return .Bad_Store}
	dirname: [48]u8
	dir := open_private_dir(p.dir, attempt_dir("in", t.binding, dirname[:]), true)
	if dir < 0 {return .Bad_Store}
	got: [MAX_HEAD]u8
	xfer := read_file_at(dir, "input", int(work.head_len), t.input.head_digest, got[:])
	if xfer == .Missing {
		wrote := write_file_at(dir, "input", ".tmp-input", work.head[:work.head_len])
		if wrote == .Ok {xfer = read_file_at(dir, "input", int(work.head_len), t.input.head_digest, got[:])}
	}
	closed := c_close(dir) == 0
	if !closed || xfer != .Ok || got != work.head || c_fsync(p.dir) != 0 {
		p.fail = t^
		return .Accepted
	}
	a^ = {tuple = t^, phase = .Ready, name = work.name, device = i64(u32(info.st_dev)), inode = i64(info.st_ino)}
	p.state.high_water = gen
	return .Accepted if lease_peer_commit(p, now_ms()) else .Bad_Store
}

@(private)
lease_peer_go :: proc(p: ^Lease_Peer_Host, t: ^placement.Lease_Tuple, now: u64) -> Lease_Peer_Frame {
	a := &p.state.attempts[t.binding.gen - 1]
	if a.phase != .Ready || t.binding.epoch != p.state.epoch || t.binding.gen != p.state.high_water ||
	   now >= t.binding.deadline || p.state.stopped || p.child.active {return .Accepted}
	life := lease_attempt_lock(p, a)
	if life < 0 {
		p.fail = t^
		return .Accepted
	}
	dirname: [48]u8
	dir := open_private_dir(p.dir, attempt_dir("in", t.binding, dirname[:]), false)
	work := store.Lease_Work{id = t.input.job, name = a.name, name_len = t.input.name_len, head_len = t.input.head_len}
	staged := dir >= 0 && read_file_at(dir, "input", int(t.input.head_len), t.input.head_digest, work.head[:]) == .Ok
	if dir >= 0 && c_close(dir) != 0 {staged = false}
	input, ok := store.lease_work_input(&work)
	if !staged || !ok || input != t.input {
		_ = c_close(life)
		p.fail = t^
		return .Accepted
	}
	if !lease_consume_go(p, a, now_ms()) {
		_ = c_close(life)
		return .Bad_Store
	}
	start := now_ms()
	current_image, pinned := pin_image()
	start = now_ms()
	if start < now || start >= t.binding.deadline || !pinned || current_image != p.image {
		_ = c_close(life)
		p.fail = t^
		return .Accepted
	}
	spawned, started := spawn_child(&p.image, p.dir, life)
	closed := c_close(life) == 0
	if !started {
		p.fail = t^
		return .Accepted if closed else .Bad_Store
	}
	child := &p.child
	child^ = {active = true, sp = spawned, r = {fd = spawned.from_child}, b = t.binding, launched = start}
	if !closed {return .Bad_Store}
	random_bytes(child.nonce[:])
	random_bytes(child.inc[:])
	nonce: [32]u8
	hex_into(nonce[:], child.nonce[:])
	image := hex_digest(p.image.sha)
	buf: [512]u8
	hello := fmt.bprintf(buf[:], "HELLO nonce=%s slot=%d epoch=%d image=%s parent=%d",
		string(nonce[:]), t.binding.slot, t.binding.epoch, string(image[:]), c_getpid())
	if !send_frame(spawned.to_child, transmute([]u8)hello) {
		p.fail = t^
		if !lease_shutdown_child(p) {return .Bad_Store}
	}
	return .Accepted
}

@(private)
lease_consume_go :: proc(p: ^Lease_Peer_Host, a: ^store.Lease_Peer_Attempt, now: u64) -> bool {
	if a.phase != .Ready {return false}
	a.phase = .Consumed
	return lease_peer_commit(p, now)
}

@(private)
lease_attempt_lock :: proc(p: ^Lease_Peer_Host, a: ^store.Lease_Peer_Attempt) -> i32 {
	life := open_lifetime(p.dir, false)
	if life < 0 {return -1}
	st: posix.stat_t
	if posix.fstat(posix.FD(life), &st) != .OK || a.inode <= 0 ||
	   i64(u32(st.st_dev)) != a.device || u64(st.st_ino) != u64(a.inode) || !try_lock(life) {
		_ = c_close(life)
		return -1
	}
	return life
}

@(private)
lease_peer_exclude :: proc(p: ^Lease_Peer_Host, t: ^placement.Lease_Tuple, now: u64) -> (stopped, stored: bool) {
	a := &p.state.attempts[t.binding.gen - 1]
	if a.phase == .Stopped {return true, true}
	if a.phase == .None {
		// Unseen offers have no child. Persist the no-start tombstone before proof.
		if t.binding.gen < p.state.high_water {return false, true}
		for old in p.state.attempts {
			if old.phase != .Stopped && old.phase != .None {return false, true}
		}
		a^ = {tuple = t^, phase = .Stopped}
		p.state.high_water = t.binding.gen
		stopped = lease_peer_commit(p, now)
		return stopped, stopped
	}
	if p.child.active && p.child.b == t.binding && !lease_shutdown_child(p) {return false, false}
	life := lease_attempt_lock(p, a)
	if life < 0 {return false, true}
	a.phase = .Stopped
	stopped = lease_peer_commit(p, now_ms())
	closed := c_close(life) == 0
	return stopped && closed, stopped && closed
}

@(private)
lease_shutdown_child :: proc(p: ^Lease_Peer_Host) -> bool {
	child := &p.child
	if !child.active {return true}
	closed_in := true
	if child.sp.to_child >= 0 {
		closed_in = c_close(child.sp.to_child) == 0
		child.sp.to_child = -1
	}
	if !stop_and_reap(child.sp.pid) {return false}
	closed_out := c_close(child.sp.from_child) == 0
	child^ = {}
	return closed_in && closed_out
}

@(private)
lease_peer_child_turn :: proc(p: ^Lease_Peer_Host, now: u64) -> bool {
	child := &p.child
	if p.state.high_water == 0 {return true}
	a := &p.state.attempts[p.state.high_water - 1]
	if a.phase != .None && a.phase != .Stopped && now >= a.tuple.binding.deadline {
		_, ok := lease_peer_exclude(p, &a.tuple, now)
		return ok
	}
	if !child.active {
		if a.phase == .Consumed {p.fail = a.tuple}
		return true
	}
	if child.b != a.tuple.binding {return false}
	frame: [MAX_FRAME]u8
	_ = pump(&child.r, 0)
	length, status := reader_take(&child.r, frame[:])
	if status == .Frame && !lease_child_frame(p, a, frame[:length]) {
		p.fail = a.tuple
		return lease_shutdown_child(p)
	}
	if status == .Bad {
		p.fail = a.tuple
		return lease_shutdown_child(p)
	}
	if child.active && reap_now(child.sp.pid) {
		in_closed := c_close(child.sp.to_child) == 0
		out_closed := c_close(child.sp.from_child) == 0
		child^ = {}
		if a.phase != .Result {p.fail = a.tuple}
		return in_closed && out_closed
	}
	return true
}

@(private)
lease_child_frame :: proc(p: ^Lease_Peer_Host, a: ^store.Lease_Peer_Attempt, frame: []u8) -> bool {
	child := &p.child
	head, tokens := words(frame)
	#partial switch child.stage {
	case .Hello:
		if head != "HI" {return false}
		_, why := verify_child_hello(&tokens, child.nonce, child.sp.pid, p.image.sha)
		if why != "" {return false}
		t := &a.tuple
		d := Dispatch{batch_len = 32, b = t.binding, name = a.name, name_len = int(t.input.name_len),
			length = int(t.input.head_len), sha = t.input.head_digest, inc = child.inc, image = t.image}
		hex_into(d.batch[:], t.input.job[:])
		buf: [MAX_FRAME]u8
		child.stage = .Dispatched
		return send_frame(child.sp.to_child, encode_dispatch(&d, buf[:]))
	case .Dispatched:
		gen, attempt, ok := ids_of(frame, "READY")
		now := now_ms()
		if !ok || gen != child.b.gen || attempt != child.b.attempt || now < child.launched ||
		   now >= child.b.deadline || p.link.phase != .Active || p.state.epoch != child.b.epoch {return false}
		buf: [64]u8
		go := fmt.bprintf(buf[:], "GO gen=%d attempt=%d", gen, attempt)
		child.stage = .Go
		return send_frame(child.sp.to_child, transmute([]u8)go)
	case .Go:
		if head != "RESULT" || a.phase != .Consumed {return false}
		raw_gen, g := next_pair(&tokens, "gen")
		raw_attempt, at := next_pair(&tokens, "attempt")
		raw_size, n := next_pair(&tokens, "len")
		raw_sha, h := next_pair(&tokens, "sha")
		gen, gok := number(raw_gen, u64(max(u32)))
		attempt, aok := number(raw_attempt, placement.MAX_ATTEMPTS)
		size, nok := number(raw_size, MAX_RESULT)
		digest: placement.Digest
		if !(g && at && n && h && gok && aok && nok) || tokens.pos != len(tokens.text) ||
		   gen != u64(child.b.gen) || attempt != u64(child.b.attempt) || size == 0 ||
		   !unhex(transmute([]u8)raw_sha, digest[:]) {return false}
		name: [48]u8
		dir := open_private_dir(p.dir, attempt_dir("out", child.b, name[:]), false)
		if dir < 0 {return false}
		result := store.Lease_Receipt{length = u16(size)}
		read := read_file_at(dir, "result", int(size), digest, result.bytes[:])
		if c_close(dir) != 0 || read != .Ok {return false}
		code, valid := lease_child_result_code(result.bytes[:size])
		if !valid {return false}
		a.result, a.code, a.digest, a.phase = result, code, digest, .Result
		if !lease_peer_commit(p, now_ms()) {
			p.poisoned = true
			return false
		}
		child.stage = .Stopping
		return true
	}
	return false
}

@(private)
lease_child_result_code :: proc(bytes: []u8) -> (u16, bool) {
	for fmt_code in u16(1) ..= u16(anydoc.Format.Pdf) {
		code := fmt_code << 8
		if lease_result_bytes(code, bytes) {return code, true}
	}
	unsupported := u16(anydoc.Failure.Unsupported)
	return unsupported, lease_result_bytes(unsupported, bytes)
}

@(private)
lease_peer_send :: proc(p: ^Lease_Peer_Host, now: u64) {
	link := &p.link
	if p.drain != {} {
		_ = lease_queue(link, .Drained, p.drain[:], now)
		return
	}
	for &a in p.state.attempts {
		if a.result.length == 0 || a.disposed {continue}
		tuple := placement.lease_encode_tuple(&a.tuple)
		out: [placement.LEASE_TUPLE_BYTES + 36 + MAX_RESULT]u8
		n := copy(out[:], tuple[:])
		lease_encode_uint(out[n:n + 2], u64(a.code))
		lease_encode_uint(out[n + 2:n + 4], u64(a.result.length))
		n += 4
		n += copy(out[n:], a.digest[:])
		n += copy(out[n:], a.result.bytes[:a.result.length])
		_ = lease_queue(link, .Result, out[:n], now)
		return
	}
	if p.fail != {} && p.fail.binding.epoch == p.state.epoch {
		tuple := placement.lease_encode_tuple(&p.fail)
		_ = lease_queue(link, .Failure, tuple[:], now)
		p.fail = {}
		return
	}
	if p.state.high_water != 0 {
		a := &p.state.attempts[p.state.high_water - 1]
		if a.phase == .Ready && a.tuple.binding.epoch == p.state.epoch && now < a.tuple.binding.deadline {
			tuple := placement.lease_encode_tuple(&a.tuple)
			_ = lease_queue(link, .Ready, tuple[:], now)
			return
		}
		if a.acknowledged {
			tuple := placement.lease_encode_tuple(&a.tuple)
			_ = lease_queue(link, .Received, tuple[:], now)
			return
		}
	}
	_ = lease_queue(link, .Heartbeat, nil, now)
}
