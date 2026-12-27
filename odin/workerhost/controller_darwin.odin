package workerhost

import "core:fmt"
import "core:sys/posix"
import placement "../placement"
import store "../placementstore"

// The offline controller. It owns processes, clocks, pipes, staging and cleanup.
// Authority stays in the placement store. Every decision comes from the
// production placement `step` applied inside one store transaction. The
// controller holds one lock for its whole run.

@(private)
STARTUP_MS :: placement.ATTEMPT_MS - 500

@(private)
SLOT_DIRS := [placement.SLOTS]cstring{"slot-0", "slot-1"}

@(private)
Stage :: enum u8 {
	Hello,
	Dispatched,
	Ready,
	Go,
	Stopping,
}

@(private)
Child :: struct {
	active:   bool,
	sp:       Spawned,
	r:        Reader,
	b:        placement.Binding,
	stage:    Stage,
	nonce:    [16]u8,
	inc:      [8]u8,
	launched: u64,
}

// What the parent verified about one launched child.
Evidence :: struct {
	slot, idx, attempt: u8,
	facts:              Facts,
}

Outcome :: enum u8 {
	Complete,
	Cancelled,
	Failed,
	Blocked,
	Rejected,
}

@(private)
Ctl :: struct {
	db:         store.Store,
	root:       i32,
	img:        Image,
	slot_fd:    [placement.SLOTS]i32,
	lifetime:   [placement.SLOTS]i32,
	child:      [placement.SLOTS]Child,
	start:      u64,
	blocked:    bool,
	reason:     string,
	evidence:   [placement.MAX_LAUNCHES]Evidence,
	n_evidence: int,
	peak:       int,
	batch:      [32]u8,
	batch_len:  int,
	// The cause of the latest lost attempt and the wait status of the latest reaped
	// child. They only explain a failed batch and never decide anything.
	loss:        string,
	loss_status: int,
	reason_buf:  [128]u8,
}

@(private)
block :: proc(c: ^Ctl, reason: string) {
	c.blocked = true
	if c.reason == "" {c.reason = reason}
}

// Applies one event under the store lock. After an uncertain commit the controller
// stops and the next resume rereads the stored state before any retry.
@(private)
decide :: proc(c: ^Ctl, ev: placement.Event, bytes: []u8) -> (placement.Decision, placement.Effect, placement.Binding) {
	d, e, b, err := store.apply(&c.db, ev, bytes, -1)
	if err != .None {
		if err == .Busy {block(c, "store busy")} else {block(c, "store write failed")}
		return .Invalid, .None, {}
	}
	return d, e, b
}

@(private)
snapshot :: proc(c: ^Ctl) -> (store.Snapshot, bool) {
	snap, err := store.snapshot(&c.db)
	if err != .None {
		block(c, "stored state unreadable")
		return {}, false
	}
	return snap, true
}

@(private)
slot_dir :: proc(c: ^Ctl, slot: int) -> i32 {
	if c.slot_fd[slot] < 0 {c.slot_fd[slot] = open_private_dir(c.root, SLOT_DIRS[slot], true)}
	return c.slot_fd[slot]
}

// The lifetime file of a slot. Created with the batch, never at launch or recovery.
@(private)
open_lifetime :: proc(dir: i32, create: bool) -> i32 {
	fd: i32
	if create {
		fd = i32(posix.openat(posix.FD(dir), "lifetime", {.CREAT, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	} else {
		fd = i32(posix.openat(posix.FD(dir), "lifetime", {.NOFOLLOW, .CLOEXEC}, {}))
	}
	if fd < 0 {return -1}
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !private_file(st) {
		_ = c_close(fd)
		return -1
	}
	return fd
}

// Makes both lifetime files durable before any reservation can commit. A held slot
// without its file then means lost evidence, not an interrupted launch.
@(private)
prepare_slots :: proc(c: ^Ctl) -> bool {
	for k in 0 ..< placement.SLOTS {
		dir := slot_dir(c, k)
		if dir < 0 {return false}
		life := open_lifetime(dir, true)
		if life < 0 {return false}
		synced := c_fsync(life) == 0 && c_fsync(dir) == 0
		_ = c_close(life)
		if !synced {return false}
	}
	return c_fsync(c.root) == 0
}

@(private)
live_children :: proc(c: ^Ctl) -> int {
	n := 0
	for k in 0 ..< placement.SLOTS {
		if c.child[k].active {n += 1}
	}
	return n
}

// Brings a worker to a verified stop and tells the store. Only a reaped process counts.
@(private)
finish_stop :: proc(c: ^Ctl, k: int) {
	ch := &c.child[k]
	if !ch.active {return}
	ch.stage = .Stopping
	_ = send_frame(ch.sp.to_child, transmute([]u8)string("STOP"))
	_ = c_close(ch.sp.to_child)
	ch.sp.to_child = -1
	if !stop_and_reap(ch.sp.pid) {
		block(c, "worker stop is not verified")
		return
	}
	_ = c_close(ch.sp.from_child)
	c.loss_status = last_wait_status
	b := ch.b
	ch.active = false
	dir: [48]u8
	remove_attempt(slot_dir(c, k), attempt_dir("in", b, dir[:]))
	remove_attempt(slot_dir(c, k), attempt_dir("out", b, dir[:]))
	_, _, _ = decide(c, placement.Event{kind = .Stopped, b = b}, nil)
}

// Work whose outcome is unknown. The store keeps the slot owned until the stop is verified.
@(private)
lose :: proc(c: ^Ctl, k: int, why := "attempt lost") {
	ch := &c.child[k]
	if !ch.active {return}
	c.loss = why
	_, _, _ = decide(c, placement.Event{kind = .Lost, b = ch.b}, nil)
	finish_stop(c, k)
}

// Stages the immutable input and starts the pinned image for a reserved binding.
@(private)
launch :: proc(c: ^Ctl, b: placement.Binding) {
	k := int(b.slot)
	ch := &c.child[k]
	ch^ = {}
	ch.b = b
	dir := slot_dir(c, k)
	if dir < 0 {
		block(c, "slot directory is not private")
		return
	}
	// The slot lock is taken before spawn. A busy slot blocks replacement.
	life := open_lifetime(dir, false)
	if life < 0 {
		block(c, "slot evidence is missing")
		return
	}
	if !try_lock(life) {
		_ = c_close(life)
		block(c, "slot lifetime lock is busy")
		return
	}
	name: [MAX_NAME]u8
	head: [MAX_HEAD]u8
	name_len, head_len, sha, ierr := store.input(&c.db, int(b.idx), name[:], head[:])
	if ierr != .None {
		_ = c_close(life)
		block(c, "stored input unreadable")
		return
	}
	dname: [48]u8
	in_dir := open_private_dir(dir, attempt_dir("in", b, dname[:]), true)
	if in_dir < 0 || write_file_at(in_dir, "input", ".tmp-input", head[:head_len]) != .Ok {
		if in_dir >= 0 {_ = c_close(in_dir)}
		_ = c_close(life)
		_, _, _ = decide(c, placement.Event{kind = .Lost, b = b}, nil)
		_, _, _ = decide(c, placement.Event{kind = .Stopped, b = b}, nil)
		return
	}
	_ = c_close(in_dir)
	sp, spawned := spawn_child(&c.img, dir, life)
	// The parent copy is dropped without unlocking. The child keeps the description.
	_ = c_close(life)
	if !spawned {
		c.loss = "spawn failed"
		_, _, _ = decide(c, placement.Event{kind = .Lost, b = b}, nil)
		_, _, _ = decide(c, placement.Event{kind = .Stopped, b = b}, nil)
		return
	}
	ch.active = true
	ch.sp = sp
	ch.r = Reader {
		fd = sp.from_child,
	}
	ch.launched = now_ms()
	random_bytes(ch.nonce[:])
	random_bytes(ch.inc[:])
	_ = name_len
	_ = sha
	if live_children(c) > c.peak {c.peak = live_children(c)}
	nonce := [32]u8{}
	hex_into(nonce[:], ch.nonce[:])
	image := hex_digest(c.img.sha)
	buf: [512]u8
	hello := fmt.bprintf(buf[:], "HELLO nonce=%s slot=%d epoch=%d image=%s parent=%d", string(nonce[:]), b.slot, b.epoch, string(image[:]), c_getpid())
	if !send_frame(sp.to_child, transmute([]u8)hello) {lose(c, k)}
}

// Sends the canonical dispatch after the child proved its identity and limits.
@(private)
dispatch :: proc(c: ^Ctl, k: int) -> bool {
	ch := &c.child[k]
	d := Dispatch {
		batch_len = c.batch_len,
		b         = ch.b,
		inc       = ch.inc,
		image     = c.img.sha,
	}
	copy(d.batch[:], c.batch[:c.batch_len])
	name: [MAX_NAME]u8
	head: [MAX_HEAD]u8
	name_len, head_len, sha, err := store.input(&c.db, int(ch.b.idx), name[:], head[:])
	if err != .None {return false}
	copy(d.name[:], name[:name_len])
	d.name_len = name_len
	d.length = head_len
	d.sha = sha
	buf: [MAX_FRAME]u8
	return send_frame(ch.sp.to_child, encode_dispatch(&d, buf[:]))
}

@(private)
words :: proc(frame: []u8) -> (head: string, t: Tokens) {
	t = Tokens {
		text = string(frame),
	}
	for t.pos < len(t.text) && t.text[t.pos] != ' ' {t.pos += 1}
	head = t.text[:t.pos]
	if t.pos < len(t.text) {t.pos += 1}
	return head, t
}

// Checks the identity report of a child against the launch it belongs to.
@(private)
accept_hello :: proc(c: ^Ctl, k: int, t: ^Tokens) -> (why: string) {
	ch := &c.child[k]
	f, refusal := verify_child_hello(t, ch.nonce, ch.sp.pid, c.img.sha)
	if refusal != "" {return refusal}
	if c.n_evidence < len(c.evidence) {
		c.evidence[c.n_evidence] = Evidence {
			slot    = ch.b.slot,
			idx     = ch.b.idx,
			attempt = ch.b.attempt,
			facts   = f,
		}
		c.n_evidence += 1
	}
	return ""
}

@(private)
verify_child_hello :: proc(t: ^Tokens, expected_nonce: [16]u8, expected_pid: i32, expected_image: placement.Digest) -> (Facts, string) {
	nonce_text, o1 := next_pair(t, "nonce")
	pid_text, o2 := next_pair(t, "pid")
	ppid_text, o3 := next_pair(t, "ppid")
	env_text, o4 := next_pair(t, "env")
	cpu_text, o5 := next_pair(t, "cpu")
	nofile_text, o6 := next_pair(t, "nofile")
	fsize_text, o7 := next_pair(t, "fsize")
	core_text, o8 := next_pair(t, "core")
	image_text, o9 := next_pair(t, "image")
	fds_text, o10 := next_pair(t, "fds")
	if !(o1 && o2 && o3 && o4 && o5 && o6 && o7 && o8 && o9 && o10) || t.pos < len(t.text) {return {}, "identity report is malformed"}
	nonce: [16]u8
	image: placement.Digest
	pid, p1 := number(pid_text, u64(max(i32)))
	ppid, p2 := number(ppid_text, u64(max(i32)))
	env, p3 := number(env_text, 4096)
	cpu, p4 := number(cpu_text, max(u64))
	nofile, p5 := number(nofile_text, max(u64))
	fsize, p6 := number(fsize_text, max(u64))
	core, p7 := number(core_text, max(u64))
	if !(p1 && p2 && p3 && p4 && p5 && p6 && p7) || len(fds_text) != 64 {return {}, "identity report has bad numbers"}
	if !unhex(transmute([]u8)nonce_text, nonce[:]) || !unhex(transmute([]u8)image_text, image[:]) {return {}, "identity report has bad digests"}
	if nonce != expected_nonce {return {}, "identity report answers another challenge"}
	if i32(pid) != expected_pid || i32(ppid) != i32(c_getpid()) {return {}, "identity report names another process"}
	if image != expected_image {return {}, "identity report names another image"}
	f := Facts {
		pid    = i32(pid),
		ppid   = i32(ppid),
		env    = int(env),
		cpu    = cpu,
		nofile = nofile,
		fsize  = fsize,
		core   = core,
		image  = image,
	}
	for i in 0 ..< 64 {
		if fds_text[i] != '0' && fds_text[i] != '1' {return {}, "identity report has bad descriptors"}
		f.fds[i] = fds_text[i] == '1'
	}
	if reason := facts_reason(&f); reason != "" {return {}, reason}
	return f, ""
}

// A staged result, checked from the opened file, validated against the original
// input and committed once. The acknowledgement follows the durable receipt.
@(private)
accept_result :: proc(c: ^Ctl, k: int, t: ^Tokens) {
	ch := &c.child[k]
	len_text, o1 := next_pair(t, "len")
	sha_text, o2 := next_pair(t, "sha")
	size, o3 := number(len_text, MAX_RESULT)
	sha: placement.Digest
	if !(o1 && o2 && o3) || t.pos < len(t.text) || size == 0 || !unhex(transmute([]u8)sha_text, sha[:]) {
		lose(c, k)
		return
	}
	dir := slot_dir(c, k)
	dname: [48]u8
	out_dir := open_private_dir(dir, attempt_dir("out", ch.b, dname[:]), false)
	if out_dir < 0 {
		lose(c, k)
		return
	}
	got: [MAX_RESULT]u8
	xfer := read_file_at(out_dir, "result", int(size), sha, got[:])
	_ = c_close(out_dir)
	if xfer != .Ok {
		lose(c, k)
		return
	}
	name: [MAX_NAME]u8
	head: [MAX_HEAD]u8
	name_len, head_len, _, err := store.input(&c.db, int(ch.b.idx), name[:], head[:])
	if err != .None {
		block(c, "stored input unreadable")
		return
	}
	want_buf: [MAX_RESULT]u8
	want, code := classify(name[:name_len], head[:head_len], want_buf[:])
	if string(want) != string(got[:size]) {
		lose(c, k)
		return
	}
	ev := placement.Event {
		kind   = .Result,
		b      = ch.b,
		now    = now_ms(),
		code   = code,
		digest = sha,
	}
	d, _, _ := decide(c, ev, got[:size])
	#partial switch d {
	case .Published, .Duplicate:
		buf: [64]u8
		ack := fmt.bprintf(buf[:], "ACK gen=%d attempt=%d", ch.b.gen, ch.b.attempt)
		entry := store.Outbox_Entry {
			idx     = ch.b.idx,
			attempt = ch.b.attempt,
			gen     = ch.b.gen,
			kind    = .Ack,
		}
		// The owed acknowledgement is disposed only after the frame left. A failed
		// send stays pending and the next resume fences it.
		if send_frame(ch.sp.to_child, transmute([]u8)ack) {
			if store.outbox_sent(&c.db, entry) != .None || store.outbox_dispose(&c.db, entry) != .None {
				block(c, "store write failed")
			}
		}
		finish_stop(c, k)
	case .Rejected_Cancelled:
		finish_stop(c, k)
	case .Invalid:
	case:
		// Late, fenced, conflicting or out of phase. The work is not trusted.
		lose(c, k)
	}
}

@(private)
handle_frame :: proc(c: ^Ctl, k: int, frame: []u8) {
	ch := &c.child[k]
	head, t := words(frame)
	switch head {
	case "HI":
		if ch.stage != .Hello {
			lose(c, k, "identity report out of phase")
			return
		}
		if why := accept_hello(c, k, &t); why != "" {
			lose(c, k, why)
			return
		}
		if !dispatch(c, k) {
			lose(c, k, "dispatch could not be sent")
			return
		}
		ch.stage = .Dispatched
	case "READY":
		gen, attempt, ok := ids_of(frame, "READY")
		if !ok || ch.stage != .Dispatched || gen != ch.b.gen || attempt != ch.b.attempt {
			lose(c, k)
			return
		}
		d, _, _ := decide(c, placement.Event{kind = .Ready, b = ch.b}, nil)
		if d != .Accepted && d != .Duplicate {
			lose(c, k)
			return
		}
		ch.stage = .Ready
	case "RESULT":
		gen, attempt, ok := take_ids(&t)
		if !ok || ch.stage != .Go || gen != ch.b.gen || attempt != ch.b.attempt {
			lose(c, k)
			return
		}
		accept_result(c, k, &t)
	case "BYE":
	case:
		lose(c, k)
	}
}

// "RESULT gen=G attempt=A ..." leaves the token stream after the attempt.
@(private)
take_ids :: proc(t: ^Tokens) -> (gen: u32, attempt: u8, ok: bool) {
	v, good := next_pair(t, "gen")
	g, gok := number(v, u64(max(u32)))
	if !good || !gok {return 0, 0, false}
	v, good = next_pair(t, "attempt")
	a, aok := number(v, placement.MAX_ATTEMPTS)
	if !good || !aok {return 0, 0, false}
	return u32(g), u8(a), true
}

// Charges every worker that is ready once nobody is still starting, then sends go.
// The charge is durable before go leaves the controller.
@(private)
authorize_ready :: proc(c: ^Ctl) {
	for k in 0 ..< placement.SLOTS {
		if c.child[k].active && (c.child[k].stage == .Hello || c.child[k].stage == .Dispatched) {return}
	}
	for k in 0 ..< placement.SLOTS {
		ch := &c.child[k]
		if !ch.active || ch.stage != .Ready {continue}
		d, _, _ := decide(c, placement.Event{kind = .Authorize, b = ch.b, now = now_ms()}, nil)
		if d != .Authorized {
			// Cancellation, expiry or a fence. No charge was made and the worker stops.
			finish_stop(c, k)
			continue
		}
		buf: [64]u8
		go := fmt.bprintf(buf[:], "GO gen=%d attempt=%d", ch.b.gen, ch.b.attempt)
		ch.stage = .Go
		if !send_frame(ch.sp.to_child, transmute([]u8)go) {lose(c, k)}
	}
}

// The takeover of a store left by an earlier controller. Old traffic is fenced by the
// epoch. A slot is reused only after its lifetime lock proves no worker holds it.
@(private)
recover :: proc(c: ^Ctl) -> bool {
	snap, ok := snapshot(c)
	if !ok {return false}
	d, _, _ := decide(c, placement.Event{kind = .Takeover, epoch = snap.state.epoch + 1}, nil)
	if d != .Epoch_Advanced {return false}
	snap, ok = snapshot(c)
	if !ok {return false}
	for k in 0 ..< placement.SLOTS {
		owner := snap.state.owner[k]
		if owner < 0 {continue}
		b := snap.state.jobs[owner].b
		dir := slot_dir(c, k)
		life := open_lifetime(dir, false) if dir >= 0 else i32(-1)
		if life < 0 {
			block(c, "slot evidence is missing")
			return false
		}
		if !try_lock(life) {
			_ = c_close(life)
			block(c, "slot lifetime lock is busy")
			return false
		}
		// No process holds the description, so the recorded incarnation is gone.
		dname: [48]u8
		remove_attempt(dir, attempt_dir("in", b, dname[:]))
		remove_attempt(dir, attempt_dir("out", b, dname[:]))
		_ = c_close(life)
		_, _, _ = decide(c, placement.Event{kind = .Stopped, b = b}, nil)
		if c.blocked {return false}
	}
	// Acknowledgements owed to workers that no longer exist are fenced, not replayed.
	pending: [2 * store.MAX_OUTBOX]store.Outbox_Entry
	n, err := store.outbox_pending(&c.db, pending[:])
	if err != .None {
		block(c, "outbox unreadable")
		return false
	}
	for i in 0 ..< n {
		if pending[i].kind == .Ack {_ = store.outbox_dispose(&c.db, pending[i])}
	}
	return true
}

// The scheduling loop. Returns when every job has a terminal row and no slot is held,
// when the controller deadline has passed or when recovery is blocked.
@(private)
run_loop :: proc(c: ^Ctl) {
	frame: [MAX_FRAME]u8
	for !c.blocked {
		snap, ok := snapshot(c)
		if !ok {break}
		if placement.settled(&snap.state) {break}
		now := now_ms()
		if now - c.start > CONTROLLER_MS {
			block(c, "controller deadline reached")
			break
		}
		// Cancellation is read first and outranks any result handled in this turn.
		if snap.state.cancel {
			for k in 0 ..< placement.SLOTS {
				if c.child[k].active {finish_stop(c, k)}
			}
			if live_children(c) == 0 {
				// Cancelled or stopped work is final. Anything left queued was cancelled by the store.
				snap2, ok2 := snapshot(c)
				if ok2 && placement.settled(&snap2.state) {break}
				if ok2 && !c.blocked {block(c, "no progress after cancellation")}
			}
			continue
		}
		scheduled := false
		for {
			d, _, b := decide(c, placement.Event{kind = .Schedule, now = now_ms()}, nil)
			if d != .Reserved {break}
			launch(c, b)
			scheduled = true
		}
		progressed := scheduled
		for k in 0 ..< placement.SLOTS {
			ch := &c.child[k]
			if !ch.active {continue}
			status := pump(&ch.r, 0)
			if status == .Frame {progressed = true}
			for ch.active {
				n, st := reader_take(&ch.r, frame[:])
				if st == .Bad {
					lose(c, k)
					break
				}
				if st != .Frame {break}
				progressed = true
				handle_frame(c, k, frame[:n])
			}
			if ch.active && (status == .Eof || status == .Bad) {
				lose(c, k, "worker closed its reply pipe")
				progressed = true
				continue
			}
			if !ch.active {continue}
			// Per attempt time bounds on the continuous clock. Startup has its own short bound.
			late := now_ms() >= ch.b.deadline + 500
			// The child hashes its whole image before it answers. An unoptimized image
			// needs more than two seconds, so the bound follows the attempt window.
			slow := ch.stage == .Hello && now_ms() - ch.launched > STARTUP_MS
			if late || slow {
				lose(c, k, "worker startup timed out" if slow else "attempt deadline passed")
				progressed = true
			}
		}
		authorize_ready(c)
		if live_children(c) == 0 && !scheduled && !progressed {
			snap2, ok2 := snapshot(c)
			if ok2 && !placement.settled(&snap2.state) {block(c, "no progress")}
			continue
		}
		if !progressed {_ = c_usleep(2000)}
	}
	// Whatever happens, no worker survives the controller.
	for k in 0 ..< placement.SLOTS {
		if c.child[k].active {finish_stop(c, k)}
	}
}

@(private)
init_ctl :: proc(c: ^Ctl) {
	c^ = {}
	c.slot_fd = {-1, -1}
	c.root = -1
}

@(private)
close_ctl :: proc(c: ^Ctl) {
	for k in 0 ..< placement.SLOTS {
		if c.slot_fd[k] >= 0 {_ = c_close(c.slot_fd[k])}
	}
	if c.root >= 0 {_ = c_close(c.root)}
	store.close(&c.db)
}

// One controller lock per root, held through the whole run.
@(private)
take_controller_lock :: proc(root: i32, create: bool) -> i32 {
	fd: i32
	if create {
		fd = i32(posix.openat(posix.FD(root), "controller.lock", {.CREAT, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	} else {
		fd = i32(posix.openat(posix.FD(root), "controller.lock", {.NOFOLLOW, .CLOEXEC}, {}))
	}
	if fd < 0 {return -1}
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !private_file(st) || !try_lock(fd) {
		_ = c_close(fd)
		return -1
	}
	return fd
}

@(private)
outcome_of :: proc(c: ^Ctl) -> Outcome {
	if c.blocked {return .Blocked}
	snap, err := store.snapshot(&c.db)
	if err != .None {return .Blocked}
	cancelled, exhausted := false, false
	for i in 0 ..< int(snap.state.n) {
		#partial switch snap.state.jobs[i].phase {
		case .Cancelled:
			cancelled = true
		case .Exhausted:
			exhausted = true
		}
	}
	if !placement.settled(&snap.state) {return .Blocked}
	if cancelled {return .Cancelled}
	if exhausted {return .Failed}
	return .Complete
}

// Runs recovery when asked and then the scheduling loop on an opened batch root.
@(private)
drive :: proc(c: ^Ctl, resume: bool) -> Outcome {
	snap, ok := snapshot(c)
	if !ok {return .Blocked}
	if snap.meta.id_len > len(c.batch) {
		block(c, "stored batch identity is not ours")
		return .Blocked
	}
	copy(c.batch[:], snap.meta.id[:snap.meta.id_len])
	c.batch_len = snap.meta.id_len
	if snap.meta.image != c.img.sha {
		block(c, "worker image changed")
		return .Blocked
	}
	c.start = now_ms()
	if resume && !recover(c) {return .Blocked}
	run_loop(c)
	outcome := outcome_of(c)
	if outcome == .Failed && c.reason == "" && c.loss != "" {
		c.reason = fmt.bprintf(c.reason_buf[:], "attempts exhausted, last cause %s, wait status %d", c.loss, c.loss_status)
	}
	return outcome
}
