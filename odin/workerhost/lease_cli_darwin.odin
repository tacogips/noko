package workerhost

import "core:c"
import "core:crypto"
import "core:mem"
import "core:sys/posix"
import placement "../placement"
import store "../placementstore"

LEASE_USAGE :: `  resume   --root DIR --controller      run a private controller on an inherited IPv4 loopback listener (fd 4)
  resume   --root DIR --peer ID --allow-native
                                       run one enrolled native peer in a separate private root
  classify --root DIR --remote-only ID --isolation native --allow-native
                                       assign one header to the selected peer under a five-second lease
  resume   --root DIR --remote-only ID --isolation native --allow-native
                                       retry stored work after verified stop of the previous attempt
  cancel   --root DIR --remote-only ID  record a cancellation veto for selected work
  cancel   --root DIR --stop-peer ID   withdraw the peer and request verified shutdown
  inspect  --root DIR --peer ID        read the selected peer and lease from the controller store
  Lease forms take a role-specific bootstrap on fd 3. Inspection uses a read grant.
  Submission, retry, cancel and shutdown use a separate operate grant.
  Two enrolled peers on one host and boot, one job per root, up to two attempts.
`

@(private)
Lease_Option :: enum u8 {Root, Native, Controller, Peer, Remote, Isolation, Stop_Peer}

@(private)
Lease_Args :: struct {
	root, isolation: string,
	peer: placement.Lease_Peer_Id,
	role: Lease_Record,
	kind: Lease_Option,
	native: bool,
}

@(private)
lease_option :: proc(arg: string) -> (Lease_Option, bool, bool) {
	switch arg {
	case "--root": return .Root, true, true
	case "--allow-native": return .Native, true, false
	case "--controller": return .Controller, true, false
	case "--peer": return .Peer, true, true
	case "--remote-only": return .Remote, true, true
	case "--isolation": return .Isolation, true, true
	case "--stop-peer": return .Stop_Peer, true, true
	}
	return .Root, false, false
}

@(private)
lease_selected :: proc(tail: []string) -> bool {
	for i := 0; i < len(tail); i += 1 {
		opt, known, takes_value := lease_option(tail[i])
		if known && opt != .Root && opt != .Native {return true}
		if takes_value {i += 1}
	}
	return false
}

@(private)
lease_parse_args :: proc(op: string, tail: []string) -> (Lease_Args, bool) {
	a: Lease_Args
	seen: bit_set[Lease_Option]
	for i := 0; i < len(tail); i += 1 {
		opt, known, takes_value := lease_option(tail[i])
		if !known || opt in seen {return {}, false}
		seen += {opt}
		value: string
		if takes_value {
			i += 1
			if i >= len(tail) || len(tail[i]) == 0 {return {}, false}
			value = tail[i]
		}
		switch opt {
		case .Root: a.root = value
		case .Native: a.native = true
		case .Controller:
		case .Isolation:
			selector: placement.Lease_Peer_Id
			if len(value) > len(selector) || value[len(value) - 1] == 0 {return {}, false}
			copy(selector[:], value)
			if !placement.lease_peer_id_valid(selector) {return {}, false}
			a.isolation = value
		case .Peer, .Remote, .Stop_Peer:
			if len(value) > len(a.peer) || value[len(value) - 1] == 0 {return {}, false}
			copy(a.peer[:], value)
			if !placement.lease_peer_id_valid(a.peer) {return {}, false}
			a.kind = opt
		}
	}
	if .Native in seen {seen -= {.Native}}
	switch seen {
	case {.Root, .Controller}:
		if op == "resume" && !a.native {a.role, a.kind = .Controller, .Controller}
	case {.Root, .Peer}:
		if op == "inspect" && !a.native {a.role = .Read}
		if op == "resume" {a.role = .Peer}
	case {.Root, .Remote, .Isolation}:
		if op == "classify" || op == "resume" {a.role = .Operate}
	case {.Root, .Remote}, {.Root, .Stop_Peer}:
		if op == "cancel" && !a.native {a.role = .Operate}
	}
	return a, a.role != .Invalid
}

@(private)
lease_store_reason :: proc(e: store.Error) -> string {
	#partial switch e {
	case .Missing: return "missing"
	case .Busy, .Stale, .Write_Failed: return "busy-or-recovery-required"
	case .Version: return "unsupported-version"
	}
	return "corrupt"
}

@(private)
lease_access :: proc(db: ^store.Lease_Store, grant: ^Lease_Bootstrap) -> (u8, string) {
	if grant.role != .Read && grant.role != .Operate {return 0, "denied"}
	auth, realm, err := store.lease_authority(db)
	if err != .None {return 0, lease_store_reason(err)}
	scope := auth.read_scope
	stored := &auth.read_verifier
	if grant.role == .Operate {
		scope = auth.operate_scope
		stored = &auth.operate_verifier
	}
	presented := lease_capability_id(realm, &grant.capability)
	defer mem.zero_explicit(&presented, size_of(presented))
	want := lease_scoped_verifier(grant.role, scope, realm, stored)
	got := lease_scoped_verifier(grant.role, scope, realm, &presented)
	match := crypto.compare_constant_time(want[:], got[:])
	if match != 1 || grant.realm != realm {return 0, "denied"}
	return scope, ""
}

@(private)
lease_access_peer :: proc(c: ^store.Lease_Control, id: placement.Lease_Peer_Id, scope: u8) -> (int, string) {
	for enrollment, index in c.state.config.peers {
		if enrollment.id == id {
			if scope & (u8(1) << uint(index)) == 0 {return -1, "denied"}
			return index, ""
		}
	}
	return -1, "unknown-peer"
}

@(private)
lease_render_view :: proc(c: ^store.Lease_Control, index: int, now: u64) -> int {
	e := &c.state.config.peers[index]
	view, ok := placement.lease_view(&c.state, e.id, now, c.heartbeat)
	if !ok {return reject_line("inspect", "busy-or-recovery-required")}
	if !view.has_attempt {
		for i := int(c.state.batch.launches) - 1; i >= 0; i -= 1 {
			attempt := &c.history[i]
			if attempt.tuple.peer != e.id {continue}
			view.has_attempt, view.tuple, view.phase = true, attempt.tuple, .Lost
			view.expired = now >= attempt.tuple.binding.deadline
			for prior in c.history[:i + 1] {view.charges += u8(prior.charge)}
			break
		}
	}
	o: Out
	put(&o, `{"v":1,"op":"inspect","outcome":"complete","peer":"`)
	put(&o, lease_peer_name(&e.id))
	put(&o, `","capabilities":{"native":`)
	put_bool(&o, e.native)
	put(&o, `,"classify_header":true},"policy_generation":`)
	put_int(&o, i64(c.state.config.policy))
	put(&o, `,"capacity":1,"occupied":`)
	put_int(&o, i64(view.occupied))
	put(&o, `,"controller_epoch":`)
	put_int(&o, i64(view.epoch))
	put(&o, `,"last_contact":`)
	put_int(&o, i64(view.contact))
	put(&o, `,"liveness":"`)
	switch view.liveness {
	case .Disconnected: put(&o, "disconnected")
	case .Connected: put(&o, "connected")
	case .Stopped: put(&o, "stopped")
	}
	put(&o, `","lease":`)
	if view.has_attempt {
		job: [32]u8
		hex_into(job[:], view.tuple.input.job[:])
		b := view.tuple.binding
		put(&o, `{"job":"`)
		put(&o, string(job[:]))
		put(&o, `","owner":"`)
		put(&o, lease_peer_name(&e.id))
		put(&o, `","epoch":`)
		put_int(&o, i64(b.epoch))
		put(&o, `,"generation":`)
		put_int(&o, i64(b.gen))
		put(&o, `,"attempt":`)
		put_int(&o, i64(b.attempt))
		put(&o, `,"deadline":`)
		put_int(&o, i64(b.deadline))
		put(&o, `,"phase":"`)
		put(&o, phase_text(view.phase))
		put(&o, `","expired":`)
		put_bool(&o, view.expired)
		put(&o, `,"charges":`)
		put_int(&o, i64(view.charges))
		put(&o, `,"publication_count":`)
		put_int(&o, i64(view.publications))
		put(&o, `,"stop_pending":`)
		put_bool(&o, view.stop_pending)
		put(&o, "}")
	} else {
		put(&o, "null")
	}
	put(&o, "}\n")
	return 0 if !o.over && write_all(1, o.buf[:o.n]) else 1
}

@(private)
lease_peer_name :: proc(id: ^placement.Lease_Peer_Id) -> string {
	n := 0
	for n < len(id) && id[n] != 0 {n += 1}
	return string(id[:n])
}

@(private)
lease_line :: proc(op, outcome, reason: string, code: int) -> int {
	o: Out
	put(&o, `{"v":1,"op":"`)
	put(&o, op)
	put(&o, `","outcome":"`)
	put(&o, outcome)
	put(&o, `","reason":"`)
	put(&o, reason)
	put(&o, "\"}\n")
	return code if !o.over && write_all(1, o.buf[:o.n]) else 1
}

@(private)
lease_read_control :: proc(path: string, grant: ^Lease_Bootstrap, out: ^store.Lease_Control) -> (u8, string) {
	db, err := store.lease_open(path, .Read)
	if err != .None {return 0, lease_store_reason(err)}
	scope, reason := lease_snapshot(&db, grant, out)
	close_err := store.lease_close(&db)
	if close_err != .None {return 0, lease_store_reason(close_err)}
	return scope, reason
}

@(private)
lease_snapshot :: proc(db: ^store.Lease_Store, grant: ^Lease_Bootstrap, out: ^store.Lease_Control) -> (u8, string) {
	if e := store.lease_begin(db, false); e != .None {return 0, lease_store_reason(e)}
	scope, reason := lease_access(db, grant)
	if reason == "" {
		if err := store.lease_load_control(db, out); err != .None {reason = lease_store_reason(err)}
	}
	if err := store.lease_end(db, reason == ""); err != .None {return 0, lease_store_reason(err)}
	return scope, reason
}

@(private)
lease_read_input :: proc(buf: []u8) -> (int, bool) {
	flags := posix.fcntl(0, .GETFL)
	if flags < 0 || posix.fcntl(0, .SETFL, flags | c.int(4)) < 0 {return 0, false}
	start := now_ms()
	length := 0
	complete := false
	for length < len(buf) && !lease_elapsed(start, now_ms(), 5000) {
		if !lease_poll(0, POLLIN, LEASE_LOOP_MS) {continue}
		remaining: int = len(buf) - length
		got := c_read(0, raw_data(buf[length:]), uint(remaining))
		if got == 0 {
			complete = true
			break
		}
		if got > 0 {
			length += got
			continue
		}
		if c_errno()^ != EINTR && c_errno()^ != LEASE_AGAIN {break}
	}
	restored := posix.fcntl(0, .SETFL, flags) >= 0
	return length, complete && restored
}

@(private)
lease_client :: proc(op: string, a: ^Lease_Args, grant: ^Lease_Bootstrap) -> int {
	root := open_root(a.root)
	if root < 0 {return reject_line(op, "denied")}
	defer _ = c_close(root)
	identity, identified := lease_root_identity(root, {})
	if !identified {return reject_line(op, "corrupt")}
	path_buf: Lease_Path
	if e := lease_db_path(root, a.root, false, false, &path_buf); e != .None {return reject_line(op, lease_store_reason(e))}
	path := string(path_buf.canonical[:path_buf.size])
	c: store.Lease_Control
	scope, reason := lease_read_control(path, grant, &c)
	if reason != "" {return reject_line(op, reason)}
	boot, clock := lease_boot()
	now := now_ms()
	if !clock || boot != c.state.config.boot || c.identity.device != identity.device ||
	   c.identity.inode != identity.inode || now < c.state.now {return reject_line(op, "busy-or-recovery-required")}
	index, denied := lease_access_peer(&c, a.peer, scope)
	if denied != "" {return reject_line(op, denied)}
	if a.role == .Read {return lease_render_view(&c, index, now)}
	if a.isolation != "" && a.isolation != "native" {return reject_line(op, "unsupported-isolation")}
	if op != "cancel" && (!a.native || !c.state.config.peers[index].native) {
		return reject_line(op, "missing-native-authorization")
	}
	work: store.Lease_Work
	if op == "classify" {
		buf: [MAX_STDIN + 1]u8
		items: Items
		length, read := lease_read_input(buf[:])
		if !read || parse_items(buf[:length], &items) != .None || items.n != 1 {return reject_line(op, "usage")}
		item := &items.item[0]
		random_bytes(work.id[:])
		work.origin_peer = a.peer
		work.name_len, work.head_len = u16(item.name_len), u16(item.head_len)
		copy(work.name[:], item.name[:item.name_len])
		copy(work.head[:], item.head[:item.head_len])
	}
	private_umask()
	started := now_ms()
	for {
		e, why := lease_client_write(path, op, a, grant, identity, boot, &work)
		if e == .None {break}
		if e != .Busy || lease_elapsed(started, now_ms(), 1000) {return reject_line(op, why)}
		_ = c_usleep(10_000)
	}
	if op == "cancel" {return lease_line(op, "complete", "", 0)}
	return lease_wait_client(path, op, grant, a.peer, boot)
}

@(private)
lease_client_write :: proc(path, op: string, a: ^Lease_Args, grant: ^Lease_Bootstrap, identity: store.Lease_Identity,
                           boot: placement.Lease_Id, work: ^store.Lease_Work) -> (store.Error, string) {
	db, err := store.lease_open(path, .Write)
	if err != .None {return err, lease_store_reason(err)}
	write_err, reason := lease_request_write(&db, op, a, grant, identity, boot, work)
	close := store.lease_close(&db)
	if close != .None {return close, lease_store_reason(close)}
	return write_err, reason
}

@(private)
lease_request_write :: proc(db: ^store.Lease_Store, op: string, a: ^Lease_Args, grant: ^Lease_Bootstrap,
                            identity: store.Lease_Identity, boot: placement.Lease_Id, work: ^store.Lease_Work) -> (store.Error, string) {
	if e := store.lease_begin(db, true); e != .None {return e, lease_store_reason(e)}
	scope, reason := lease_access(db, grant)
	if reason != "" {return .Invalid, reason}
	c: store.Lease_Control
	if e := store.lease_load_control(db, &c); e != .None {return e, lease_store_reason(e)}
	if c.identity.device != identity.device || c.identity.inode != identity.inode || c.state.config.boot != boot {
		return .Invalid, "busy-or-recovery-required"
	}
	index, denied := lease_access_peer(&c, a.peer, scope)
	if denied != "" {return .Invalid, denied}
	now := now_ms()
	if now < c.state.now || now > u64(max(i64)) {return .Invalid, "busy-or-recovery-required"}
	if op == "cancel" {
		kind: placement.Lease_Kind = .Cancel
		if a.kind == .Stop_Peer {
			kind = .Drain
		} else if c.work.id == {} || (c.state.tuple == {} && c.request.peer != a.peer) {
			return .Invalid, "conflict"
		}
		reply := lease_control_step(&c, {kind = kind, boot = boot, now = now, peer = a.peer})
		if reply.decision == .Fenced || reply.decision == .Invalid {return .Invalid, "conflict"}
		if kind == .Cancel && c.request_state == .Pending {c.request_state = .Fenced}
	} else {
		if a.isolation != "native" {return .Invalid, "unsupported-isolation"}
		if !a.native || !c.state.config.peers[index].native {return .Invalid, "missing-native-authorization"}
		generation := c.state.batch.next_gen
		phase := c.state.batch.jobs[0].phase
		if op == "classify" && c.work.id != {} {
			work.id = c.work.id
			if c.work != work^ {return .Invalid, "conflict"}
			if e := store.lease_end(db, false); e != .None {return e, lease_store_reason(e)}
			return .None, ""
		}
		if op == "resume" && (c.work.id == {} || phase == .Done || c.state.batch.cancel) {
			return .Invalid, "conflict"
		}
		if c.state.batch.owner[0] >= 0 {return .Invalid, "capacity"}
		if c.state.batch.launches >= c.state.config.attempt_cap || c.state.batch.charges >= c.state.config.charge_cap {
			return .Invalid, "budget"
		}
		if c.request_state == .Pending {return .Invalid, "capacity"}
		view, ok := placement.lease_view(&c.state, a.peer, now, c.heartbeat)
		peer := &c.state.peers[index]
		if !ok || view.liveness != .Connected || peer.draining {return .Invalid, "unavailable"}
		if !peer.native {return .Invalid, "missing-native-authorization"}
		if op == "classify" {c.work = work^}
		c.request = {peer = a.peer, epoch = c.state.batch.epoch, generation = generation, retry = op == "resume"}
		c.request_state = .Pending
		c.state.now = now
	}
	if e := store.lease_save_control(db, &c, c.revision); e != .None {return e, lease_store_reason(e)}
	if e := store.lease_end(db, true); e != .None {return e, lease_store_reason(e)}
	return .None, ""
}

@(private)
lease_wait_client :: proc(path, op: string, grant: ^Lease_Bootstrap, peer: placement.Lease_Peer_Id, boot: placement.Lease_Id) -> int {
	start := now_ms()
	for !lease_elapsed(start, now_ms(), 8000) {
		c: store.Lease_Control
		_, why := lease_read_control(path, grant, &c)
		if why == "busy-or-recovery-required" {
			_ = c_usleep(20_000)
			continue
		}
		if why != "" {return reject_line(op, why)}
		if c.state.config.boot != boot {return lease_line(op, "blocked", "busy-or-recovery-required", 1)}
		job := &c.state.batch.jobs[0]
		if job.phase == .Done {
			return lease_render_receipt(op, &c)
		}
		if c.state.batch.cancel {return lease_line(op, "cancelled", "", 1)}
		if c.request.peer == peer {
			#partial switch c.request_state {
			case .Fenced: return lease_line(op, "blocked", "unavailable", 1)
			case .Unavailable: return reject_line(op, "unavailable")
			case .Budget: return reject_line(op, "budget")
			case .Capacity: return reject_line(op, "capacity")
			}
		}
		if job.phase == .Lost || job.phase == .Exhausted {
			return lease_line(op, "blocked", "busy-or-recovery-required", 1)
		}
		_ = c_usleep(20_000)
	}
	return lease_line(op, "blocked", "unavailable", 1)
}

@(private)
lease_command :: proc(op: string, tail: []string) -> int {
	a, ok := lease_parse_args(op, tail)
	if !ok {return reject_line(op, "usage")}
	grant: Lease_Bootstrap
	defer mem.zero_explicit(&grant, size_of(grant))
	fingerprint, valid := lease_read_bootstrap(a.role, &grant)
	if !valid {return reject_line(op, "denied")}
	switch a.role {
	case .Invalid: return reject_line(op, "usage")
	case .Controller: return lease_controller(&a, &grant, fingerprint)
	case .Peer:
		if !a.native {return reject_line(op, "missing-native-authorization")}
		if a.peer != grant.ids[0] {return reject_line(op, "denied")}
		return lease_peer_main(&a, &grant, fingerprint)
	case .Read, .Operate: return lease_client(op, &a, &grant)
	}
	return reject_line(op, "usage")
}

@(private)
classify_command :: proc(tail: []string) -> int {
	if lease_selected(tail) {return lease_command("classify", tail)}
	return local_classify_command(tail)
}

@(private)
resume_command :: proc(tail: []string) -> int {
	if lease_selected(tail) {return lease_command("resume", tail)}
	return local_resume_command(tail)
}

@(private)
cancel_command :: proc(tail: []string) -> int {
	if lease_selected(tail) {return lease_command("cancel", tail)}
	return local_cancel_command(tail)
}

@(private)
inspect_command :: proc(tail: []string) -> int {
	if lease_selected(tail) {return lease_command("inspect", tail)}
	return local_inspect_command(tail)
}
