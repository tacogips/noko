#+build darwin
package runhost

// `noko workflow git-finalize` and its status form. One explicitly named
// confirmed successful generation may advance one existing local branch
// once. Pure decisions live in odin/gitfinalize. This file composes the
// confirmed receipt, the rebuilt journal head, the pinned repository, the
// durable operation record and a fenced native `git update-ref` transaction
// under the existing exclusive store owner.

import fr "../flowrun"
import gf "../gitfinalize"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:sys/posix"

@(private)
GF_DRIVER :: #config(GF_DRIVER, false)

// Test-only crash cut and hold barrier. Release builds compile this to nothing.
// A held process stops itself so a test can change evidence and continue it.
@(private)
gf_cut :: proc(name: string) {
	when GF_DRIVER {
		point := posix.getenv("GF_CRASH_POINT")
		if point != nil && string(point) == name {
			posix._exit(42)
		}
		hold := posix.getenv("GF_HOLD_POINT")
		if hold != nil && string(hold) == name {
			_ = posix.raise(posix.Signal(posix.SIGSTOP))
		}
	}
}

// Test-only failed persistence of one record. Release builds always say false.
@(private)
gf_fault :: proc(name: string) -> (hit: bool) {
	_ = name
	when GF_DRIVER {
		point := posix.getenv("GF_FAULT_POINT")
		hit = point != nil && string(point) == name
	}
	return
}

// Test-only failed lookup of the target at a live guard. Release builds pass nil.
@(private)
gf_target_stat :: proc() -> Gf_Stat {
	if gf_fault("gf-target") {
		return proc(ctx: rawptr, dir: i32, name: cstring, out: ^posix.stat_t) -> i32 {
			return 5 // EIO
		}
	}
	return nil
}

// The marker scan's visit limit. A driver build can force it to overflow at one
// named scan, or give every scan one small limit (GF_VISIT_LIMIT); release
// builds always say the cap.
@(private)
gf_visit_limit :: proc(point: string) -> int {
	if gf_fault(point) {return 0}
	when GF_DRIVER {
		if text := posix.getenv("GF_VISIT_LIMIT"); text != nil {
			// Decimal digits of a small fixture limit.
			limit := 0
			for digit in string(text) {limit = limit * 10 + int(digit - '0')}
			return limit
		}
	}
	return GF_VISIT_CAP
}

@(private)
Gf_Args :: struct {
	status:   bool,
	root:     string,
	id:       u64,
	revision: u64,
	digest:   [32]u8,
	repo:     string,
	req:      gf.Request, // w is filled after the repository is pinned
	child_seams: Gf_Seams, // tests only; the zero value is the real calls
	write:       Gf_Write, // tests only; nil is native standard output
	write_ctx:   rawptr,
}

// Takes the one JSON line of a result. ctx is the test's and outlives the call.
@(private)
Gf_Write :: #type proc(ctx: rawptr, line: string) -> bool

// What a test observes or replaces in one command; the zero value is the real one.
@(private)
Gf_Command_Seams :: struct {
	release: st.Release_Probe,
	child:   Gf_Seams,
	write:   Gf_Write,
	ctx:     rawptr, // of write
}

@(private)
gf_hex32 :: proc(s: string) -> (v: [32]u8, ok: bool) {
	if len(s) != 64 {return {}, false}
	for i in 0 ..< 32 {
		hi, lo := gf_nibble(s[2 * i]), gf_nibble(s[2 * i + 1])
		if hi > 15 || lo > 15 {return {}, false}
		v[i] = hi << 4 | lo
	}
	return v, true
}

@(private)
gf_nibble :: proc(b: u8) -> u8 {
	if b >= '0' && b <= '9' {return b - '0'}
	if b >= 'a' && b <= 'f' {return b - 'a' + 10}
	return 255
}

// Prefix test on path component boundaries.
@(private)
gf_within :: proc(path, root: string) -> bool {
	if len(path) < len(root) || path[:len(root)] != root {return false}
	return len(path) == len(root) || path[len(root)] == '/'
}

// Exactly the documented forms, each operand once and in order.
@(private)
gf_parse :: proc(args: []string) -> (a: Gf_Args, ok: bool) {
	if len(args) >= 1 && args[0] == "status" {
		rest := args[1:]
		if len(rest) != 8 || rest[0] != "--store" || rest[2] != "--run-id" || rest[4] != "--revision" || rest[6] != "--digest" {return {}, false}
		a.status = true
		return gf_parse_common(&a, rest[1], rest[3], rest[5], rest[7])
	}
	if len(args) != 16 || args[0] != "--store" || args[2] != "--run-id" || args[4] != "--revision" || args[6] != "--digest" ||
	   args[8] != "--authorize-local-repo" || args[10] != "--ref" || args[12] != "--predecessor" || args[14] != "--commit" {
		return {}, false
	}
	a2, ok2 := gf_parse_common(&a, args[1], args[3], args[5], args[7])
	if !ok2 {return {}, false}
	a = a2
	repo, ref, p, c := args[9], args[11], args[13], args[15]
	if !root_spelling_ok(repo) || gf_within(repo, a.root) || gf_within(a.root, repo) {return {}, false}
	if !gf.ref_valid(ref) || !gf.oid_valid(p) || !gf.oid_valid(c) || p == c {return {}, false}
	a.repo = repo
	a.req.ref_len = len(ref)
	copy(a.req.ref[:], ref)
	copy(a.req.p[:], p)
	copy(a.req.c[:], c)
	return a, true
}

@(private)
gf_parse_common :: proc(a: ^Gf_Args, root, id, revision, digest: string) -> (Gf_Args, bool) {
	rid, ok := canonical_run_id(id)
	rev, rok := canonical_run_id(revision)
	dig, dok := gf_hex32(digest)
	if !ok || !rok || !dok || !root_spelling_ok(root) || rev > rs.MAX_REVISION {return {}, false}
	a.root, a.id, a.revision, a.digest = root, rid, rev, dig
	return a^, true
}

@(private)
gf_reason_name :: proc(r: gf.Reason) -> string {
	switch r {
	case .None: return "none"
	case .Usage: return "usage"
	case .Sink: return "sink"
	case .Namespace: return "namespace"
	case .Lineage: return "lineage"
	case .Missing_Evidence: return "missing_evidence"
	case .Identity: return "identity"
	case .Workspace: return "workspace"
	case .Claim: return "claim"
	case .Revoked: return "revoked"
	case .Cancelled: return "cancelled"
	case .Stale_Owner: return "stale_owner"
	case .Exhausted: return "exhausted"
	case .No_Intent: return "no_intent"
	case .Unchanged: return "unchanged"
	case .Divergent: return "divergent"
	case .Drift: return "drift"
	case .Conflict: return "conflict"
	case .Done: return "done"
	case .Unknown: return "unknown"
	case .Grant: return "grant"
	case .Unsupported_Policy: return "unsupported_policy"
	}
	return "unknown"
}

@(private)
gf_fail :: proc(r: gf.Reason) -> int {
	buf: [128]u8
	b := Builder{buf = buf[:], ok = true}
	bput(&b, "noko workflow git-finalize: error: ")
	bput(&b, gf_reason_name(r))
	bput(&b, "\n")
	_ = fr.native_write(.Err, string(buf[:b.n]))
	return 1
}

// One JSON line: phase plus the recorded request. Only bounded identity data.
@(private)
gf_report :: proc(a: ^Gf_Args, phase: string, rec: ^gf.Record) -> int {
	storage: [1024]u8
	b := Builder{buf = storage[:], ok = true}
	bput(&b, "{\"gitFinalize\":{\"runId\":\"")
	bput_u64(&b, a.id)
	bput(&b, "\",\"revision\":\"")
	bput_u64(&b, a.revision)
	bput(&b, "\",\"digest\":\"")
	bput_hex32(&b, a.digest)
	bput(&b, "\",\"phase\":\"")
	bput(&b, phase)
	bput(&b, "\"")
	if rec != nil {
		bput(&b, ",\"ref\":\"")
		bput(&b, string(rec.claim.ref[:rec.claim.ref_len]))
		bput(&b, "\",\"predecessor\":\"")
		bput(&b, string(rec.claim.p[:]))
		bput(&b, "\",\"commit\":\"")
		bput(&b, string(rec.claim.c[:]))
		bput(&b, "\"")
	}
	bput(&b, "}}\n")
	line := string(storage[:b.n])
	if !b.ok || !(a.write(a.write_ctx, line) if a.write != nil else fr.native_write(.Out, line)) {
		_ = fr.native_write(.Err, "noko workflow git-finalize: error: write failed\n")
		return 1
	}
	return 0
}

@(private)
gf_new_session :: proc(a: mem.Allocator) -> ^Session {
	s, err := new(Session, a)
	if err != nil || s == nil {return nil}
	s.a = a
	s.root_fd, s.host_fd, s.lock_fd = -1, -1, -1
	s.result_ctx.host_fd = -1
	return s
}

// Shared open: store root, owner, host directory and binding. Fails closed.
// A read-only caller takes only an owner lock that already exists.
@(private)
gf_open_host :: proc(s: ^Session, root: string, id: u64, existing_lock := false) -> st.Reason {
	root_fd, device, inode, wreason := walk_root(root)
	if wreason != .None {return wreason}
	s.root_fd, s.device, s.inode = root_fd, device, inode
	ist := acquire_existing_owner(s) if existing_lock else acquire_owner(s)
	if ist.reason != .None {return ist.reason}
	idname := id_hex(id)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	copy(hname_arr[2:], idname[:])
	host_fd, hreason := open_named_dir(s.root_fd, string(hname_arr[:]))
	if hreason != .None {return hreason}
	s.host_fd = host_fd
	return .None
}

// Rebuild the confirmed head exactly as the existing reopen path does. A derived
// child is reviewed against its source first and replayed with its own seed.
// Ordinary runs report every failure as missing evidence.
@(private)
gf_rebuild :: proc(s: ^Session, id: u64, revision: u64, digest: [32]u8, d: ^Gf_Derived) -> gf.Reason {
	binding_buf: [BINDING_BYTES]u8
	n, breason := read_private_file(s.host_fd, "binding", binding_buf[:], BINDING_BYTES, s.device)
	if breason != .None || n != BINDING_BYTES {return .Missing_Evidence}
	// The magic selects exactly one verifier. A failed derived check is final.
	derived := binding_is_derived(binding_buf[:])
	info, pin, vreason := verify_binding_any(s.host_fd, s.device, &binding_buf)
	if vreason != .None {return .Missing_Evidence}
	// Monitored runs are not finalized by this reader; refuse before any state.
	if info.kind == .Monitored {return .Missing_Evidence}
	header, boot, fp := info.header, info.boot, info.fingerprint
	s.rule = info.rule
	if header.identity.run_id != id {return .Missing_Evidence}
	if stored, has := pin.?; has {
		s.has_pin = true
		s.pin = stored
	}
	s.boot, s.binding_fp, s.binding_bytes, s.identity, s.header = boot, fp, binding_buf, header.identity, header
	s.result_ctx = {host_fd = s.host_fd, device = s.device, identity = s.identity}
	if binding_is_v2(binding_buf[:]) {
		if model_open(s, fp) != .None {return .Missing_Evidence}
	}
	if binding_is_v3(binding_buf[:]) {
		if profile_open(s, fp) != .None {return .Missing_Evidence}
	}
	summary, ist := st.inspect(&s.owner, s.token, s.identity, revision, st.Digest(digest))
	if ist.reason != .None {return .Missing_Evidence}
	if summary.identity != s.identity || summary.revision != revision || summary.digest != st.Digest(digest) {return .Missing_Evidence}
	s.summary = summary
	source_buf, serr := make([]u8, fr.MAX_INPUT_BYTES, s.a)
	if serr != nil {return .Missing_Evidence}
	sn, sreason := read_private_file(s.host_fd, "source", source_buf, 0, s.device)
	if sreason != .None {
		mem.zero_explicit(raw_data(source_buf), len(source_buf))
		delete(source_buf, s.a)
		return .Missing_Evidence
	}
	if sha256(source_buf[:sn]) != s.identity.definition {
		mem.zero_explicit(raw_data(source_buf), len(source_buf))
		delete(source_buf, s.a)
		return .Missing_Evidence
	}
	ad, qplan, acode := admit_or_question(source_buf[:sn], true, s.a, info.version)
	mem.zero_explicit(raw_data(source_buf), len(source_buf))
	delete(source_buf, s.a)
	if len(acode) != 0 {return .Missing_Evidence}
	s.admitted = ad
	s.qplan = qplan
	if qplan != nil && derived {return .Unsupported_Policy}
	if qplan != nil && (info.version != .Legacy || s.has_pin) {return .Missing_Evidence}
	if info.version == .Plan_1 && header.limit > s.admitted.max_issues {return .Missing_Evidence}
	if check_admitted_pin(info, pin, &s.admitted) != .None {return .Missing_Evidence}
	plan := qplan if qplan != nil else admitted_plan(&s.admitted)
	s.plan = plan
	if !recheck_plan_material(s) {return .Missing_Evidence}
	s.binding = {plan = plan, identity = s.identity}
	head: ^rs.Workspace
	stamp: st.Stamp
	rst: st.Status
	if derived {
		if r := gf_derived_admit(s, d); r != .None {return r}
		head, stamp, rst = derived_rebuild(s, header, summary)
	} else {
		head, stamp, rst = st.rebuild(
			&s.owner, s.token, header, s.binding, summary.revision, summary.digest,
			result_reader, &s.result_ctx, s.ws_a, s.ws_b,
		)
	}
	if rst.reason != .None {return .Missing_Evidence}
	s.head, s.stamp = head, stamp
	return .None
}

// Everything the last publication boundary re-observes, from live state.
@(private)
Gf_Final :: struct {
	args:    ^Gf_Args,
	repo:    ^Gf_Repo,
	intent:  [GF_RECORD_BYTES]u8,
	epoch:   u64,
	receipt: [RECEIPT_BYTES]u8,
	binding: [BINDING_BYTES]u8,
	derived: ^Gf_Derived,
}

// settled selects the expected tip. Before the update the prepared ref holds
// its own lock and the tip is P. After it the lock is gone and the tip is C.
@(private)
gf_guards :: proc(s: ^Session, f: ^Gf_Final, settled: bool) -> gf.Guards {
	g: gf.Guards
	pid := i32(posix.getpid())
	g.owner_valid = s.owner_live && s.owner.pid == pid && s.token != 0
	g.cursor_valid = st.cursor_current(&s.owner, s.token, pid, s.stamp, s.head)
	summary, ist := st.inspect(&s.owner, s.token, s.identity, f.args.revision, st.Digest(f.args.digest))
	g.generation_ok = ist.reason == .None && summary.identity == s.identity && summary.revision == f.args.revision && summary.digest == st.Digest(f.args.digest)
	g.root_ok = getpath_equals(s.root_fd, f.args.root)
	hname_arr: [18]u8
	copy(hname_arr[:2], "h-")
	idname := id_hex(f.args.id)
	copy(hname_arr[2:], idname[:])
	g.host_ok = host_dir_ok(s.root_fd, s.host_fd, string(hname_arr[:]), s.device)
	binding: [BINDING_BYTES]u8
	bn, br := read_private_file(s.host_fd, "binding", binding[:], BINDING_BYTES, s.device)
	g.binding_ok = br == .None && bn == BINDING_BYTES && binding == f.binding && recheck_plan_material(s)
	receipt: [RECEIPT_BYTES]u8
	rn, rr := read_private_file(s.host_fd, "receipt", receipt[:], RECEIPT_BYTES, s.device)
	g.receipt_ok = rr == .None && rn == RECEIPT_BYTES && receipt == f.receipt
	repo_ok := gf_repo_still_pinned(f.args.repo, f.repo)
	w_ok := false
	if repo_ok {
		w, wok := gf_encode_workspace(f.args.repo, f.repo.dev, f.repo.ino, f.repo.gdev, f.repo.gino)
		w_ok = wok && w == f.repo.w
	}
	g.workspace_ok = repo_ok && w_ok
	ref := string(f.args.req.ref[:f.args.req.ref_len])
	want_tip := gf.Tip.Is_C if settled else gf.Tip.Is_P
	g.ref_direct = gf_tip(f.repo, ref, f.args.req.p, f.args.req.c) == want_tip && gf_layout_ok(f.repo, ref, settled, true, gf_target_stat())
	state := gf_read_state(s.host_fd, s.device)
	epoch, eok := gf_epoch(s.host_fd, s.device, gf_visit_limit("gf-guard-visits"))
	g.claim_exact = state.valid && state.present && state.phase == .Pending && state.bytes == f.intent && eok && epoch == f.epoch
	revoke_exists, revoke_uncertain := entry_exists(s.host_fd, GF_REVOKE)
	g.revoked = revoke_exists || revoke_uncertain
	g.cancelled = marker_present(s.host_fd, s.device)
	return g
}

// The one decision of both boundaries. A derived child repeats its evidence
// first, so owner, repository, claim, revocation and cancellation are observed
// last with nothing between them and the caller.
@(private)
gf_gate :: proc(s: ^Session, f: ^Gf_Final, settled: bool) -> gf.Reason {
	d := f.derived
	if !d.active {return gf.publish_allowed(gf_guards(s, f, settled))}
	gf_derived_observe(s, d, f.args.revision, f.args.digest)
	guards := gf_guards(s, f, settled)
	r := gf.derived_publish_allowed(d.expected, d.observed, d.approval, guards)
	// A live authority denial keeps its own reason.
	if gf.publish_allowed(guards) != .None {return r}
	return gf_derived_cause(d, r)
}

// Publish with one fenced transaction. The commit line is sent at most once
// and only after the last guard passes with the prepared ref still locked.
@(private)
gf_publish :: proc(s: ^Session, f: ^Gf_Final) -> (reason: gf.Reason, sent: bool) {
	req := &f.args.req
	ref := string(req.ref[:req.ref_len])
	argv: Gf_Argv
	if !gf_argv_base(&argv, f.args.repo) || !gf_argv_push(&argv, "update-ref") || !gf_argv_push(&argv, "--no-deref") || !gf_argv_push(&argv, "--stdin") {
		return .Unknown, false
	}
	child, cerr := new(Gf_Child, s.a)
	if cerr != nil {return .Unknown, false}
	defer gf_child_free(&child, s.a)
	child.seams = f.args.child_seams
	if !gf_spawn(child, &argv, true) {return .Unknown, false}
	if !gf_send(child, "start\n") || !gf_expect(child, "start: ok\n") {return .Unknown, false}
	// Consume the acknowledgement and keep only later bytes.
	child.n = 0
	line: [gf.MAX_REF + 2 * gf.OID_LEN + 32]u8
	lb := Builder{buf = line[:], ok = true}
	bput(&lb, "update ")
	bput(&lb, ref)
	bput(&lb, " ")
	bput(&lb, string(req.c[:]))
	bput(&lb, " ")
	bput(&lb, string(req.p[:]))
	bput(&lb, "\nprepare\n")
	if !lb.ok || !gf_send(child, string(line[:lb.n])) || !gf_expect(child, "prepare: ok\n") {
		// The lock may be held although the answer did not arrive.
		gf_abort(child)
		return .Unknown, false
	}
	child.n = 0
	gf_cut("prepared")
	// The last boundary. Nothing runs between approval and the commit line.
	reason, sent = gf_conclude(child, gf_gate(s, f, false))
	if reason == .None {gf_cut("cas")}
	return reason, sent
}

// What follows prepare: the commit line when the guard passed, or its denial.
// Without a commit byte sent the transaction is aborted.
@(private)
gf_conclude :: proc(child: ^Gf_Child, denied: gf.Reason) -> (reason: gf.Reason, sent: bool) {
	reason = denied
	if denied == .None {reason, sent = gf_commit(child)}
	if !sent {gf_abort(child)}
	return reason, sent
}

// Sends the commit line once. Once a byte of it reached the pipe the ref may
// have moved, so every later failure is Unknown with sent set. Success is the
// one acknowledgement, nothing else up to end of file and a clean exit.
@(private)
gf_commit :: proc(child: ^Gf_Child) -> (reason: gf.Reason, sent: bool) {
	ACK :: "commit: ok\n"
	wrote, ok := gf_write(child, "commit\n")
	if !ok {return .Unknown, wrote > 0}
	if !gf_expect(child, ACK) || !gf_child_finish(child) || string(child.buf[:child.n]) != ACK {return .Unknown, true}
	return .None, true
}

// `rev-list --parents -n 1 C` prints C and then each of its parents. Only one
// line naming exactly C and one parent counts.
@(private)
gf_single_parent :: proc(out: string, c: gf.Oid) -> (parent: gf.Oid, ok: bool) {
	child := c
	if len(out) != 2 * gf.OID_LEN + 2 || out[:gf.OID_LEN] != string(child[:]) || out[gf.OID_LEN] != ' ' || out[len(out) - 1] != '\n' {
		return {}, false
	}
	copy(parent[:], out[gf.OID_LEN + 1:2 * gf.OID_LEN + 1])
	return parent, true
}

@(private)
gf_git_lineage :: proc(a: ^Gf_Args) -> gf.Reason {
	child, cerr := new(Gf_Child)
	if cerr != nil {return .Unknown}
	defer gf_child_free(&child, context.allocator)
	child.seams = a.child_seams
	p_ok, c_ok := false, false
	oids := [2]gf.Oid{a.req.p, a.req.c}
	for i in 0 ..< 2 {
		argv: Gf_Argv
		if !gf_argv_base(&argv, a.repo) || !gf_argv_push(&argv, "cat-file") || !gf_argv_push(&argv, "-t") || !gf_argv_push(&argv, string(oids[i][:])) {
			return .Unknown
		}
		if !gf_run(child, &argv) {return .Lineage}
		is_commit := string(child.buf[:child.n]) == "commit\n"
		if i == 0 {p_ok = is_commit} else {c_ok = is_commit}
	}
	argv: Gf_Argv
	if !gf_argv_base(&argv, a.repo) || !gf_argv_push(&argv, "rev-list") || !gf_argv_push(&argv, "--parents") ||
	   !gf_argv_push(&argv, "-n") || !gf_argv_push(&argv, "1") || !gf_argv_push(&argv, string(a.req.c[:])) {
		return .Unknown
	}
	if !gf_run(child, &argv) {return .Lineage}
	parent, single := gf_single_parent(string(child.buf[:child.n]), a.req.c)
	return gf.lineage(p_ok, c_ok, 1 if single else 0, parent, a.req.p)
}

// Entry point for `noko workflow git-finalize ...`. args follow the verb.
git_finalize_main :: proc(args: []string) -> int {
	return git_finalize_command(args, {})
}

@(private)
git_finalize_command :: proc(args: []string, seams: Gf_Command_Seams) -> int {
	fr.native_ignore_sigpipe()
	a, ok := gf_parse(args)
	if !ok {
		_ = fr.native_write(.Err, "noko workflow git-finalize: error: usage\n")
		return 2
	}
	// The confirmed receipt must be the exact selected generation.
	receipt, rreason := session_read(a.root, a.id)
	if rreason != .None || receipt.revision != a.revision || receipt.chain != a.digest || receipt.terminal.cause != .Succeeded {
		return gf_fail(.Missing_Evidence)
	}
	a.child_seams, a.write, a.write_ctx = seams.child, seams.write, seams.ctx
	s := gf_new_session(context.allocator)
	if s == nil {return gf_fail(.Unknown)}
	s.platform.release_probe = seams.release
	code := gf_run_session(s, &a, receipt)
	// A failed release turns only a success into a failure.
	if !cleanup_session(s) && code == 0 {
		_ = fr.native_write(.Err, "noko workflow git-finalize: error: cleanup_failed\n")
		code = 1
	}
	return code
}

// The command under the live session, which the caller releases.
@(private)
gf_run_session :: proc(s: ^Session, a: ^Gf_Args, receipt: Receipt_Data) -> int {
	// Status writes nothing, not even a missing owner lock.
	if r := gf_open_host(s, a.root, a.id, a.status); r != .None {return gf_fail(.Missing_Evidence)}
	state := gf_read_state(s.host_fd, s.device)
	if a.status {
		if r := gf_status_bound(s, receipt, &state); r != .None {return gf_fail(r)}
		if !state.present {return gf_report(a, "absent", nil)}
		names := [gf.Phase]string{.Absent = "absent", .Pending = "pending", .Conflict = "conflict", .Done = "done"}
		return gf_report(a, names[state.phase], &state.intent)
	}
	if !state.valid {return gf_fail(.Unknown)}
	return gf_finalize(s, a, receipt, &state)
}

// The receipt was read before ownership: the owned store must hold that same
// receipt and binding, and a recorded phase must name the generation it
// confirms. Reads only.
@(private)
gf_status_bound :: proc(s: ^Session, receipt: Receipt_Data, state: ^Gf_State) -> gf.Reason {
	if !state.valid {return .Unknown}
	binding: [BINDING_BYTES]u8
	bn, br := read_private_file(s.host_fd, "binding", binding[:], BINDING_BYTES, s.device)
	if br != .None || bn != BINDING_BYTES {return .Missing_Evidence}
	owned: [RECEIPT_BYTES]u8
	if !gf_owned_receipt(s, receipt, &owned) {return .Missing_Evidence}
	if binding != receipt.binding {return .Identity}
	if state.present && state.intent.claim.generation != gf_generation(receipt.terminal, receipt.chain) {return .Identity}
	return .None
}

// Reads the receipt under the held host directory; true when it is the given one.
@(private)
gf_owned_receipt :: proc(s: ^Session, receipt: Receipt_Data, bytes: ^[RECEIPT_BYTES]u8) -> bool {
	n, reason := read_private_file(s.host_fd, "receipt", bytes[:], RECEIPT_BYTES, s.device)
	if reason != .None || n != RECEIPT_BYTES {return false}
	decoded, ok := decode_receipt(bytes[:])
	return ok && decoded == receipt
}

@(private)
gf_finalize :: proc(s: ^Session, a: ^Gf_Args, receipt: Receipt_Data, state: ^Gf_State) -> int {
	s.ws_a = new(rs.Workspace, s.a)
	s.ws_b = new(rs.Workspace, s.a)
	if s.ws_a == nil || s.ws_b == nil {return gf_fail(.Unknown)}
	derived, derr := new(Gf_Derived, s.a)
	if derr != nil {return gf_fail(.Unknown)}
	defer {
		mem.zero_explicit(derived, size_of(Gf_Derived))
		free(derived, s.a)
	}
	derived.root = a.root
	if r := gf_rebuild(s, a.id, a.revision, a.digest, derived); r != .None {return gf_fail(r)}
	// The receipt was read before ownership. Its binding must be the owned one.
	if s.binding_bytes != receipt.binding {return gf_fail(.Identity)}
	term, text, tok := rs.terminal_result(s.head)
	if !tok || term != receipt.terminal || term.cause != .Succeeded || term.uncertain_count != 0 || term.sink != ref_of(transmute([]u8)text) {
		return gf_fail(.Missing_Evidence)
	}
	sink, sreason := gf.sink_parse(text)
	if sreason != .None {return gf_fail(sreason)}
	repo: Gf_Repo
	if !gf_pin_repo(a.repo, &repo) {return gf_fail(.Workspace)}
	defer gf_repo_close(&repo)
	whex: [64]u8
	_ = hex_lower(whex[:], repo.w[:])
	a.req.w = whex
	expected := gf.Generation{
		run_id = a.id, revision = a.revision, definition = s.identity.definition, policy = s.identity.policy, digest = a.digest,
		ticket = {receipt.terminal.decisive.ticket.serial, receipt.terminal.decisive.ticket.step, receipt.terminal.decisive.ticket.wave, receipt.terminal.decisive.ticket.item},
		attempt = receipt.terminal.decisive.attempt,
	}
	observed := gf.Generation{
		run_id = term.identity.run_id, revision = term.revision, definition = term.identity.definition, policy = term.identity.policy,
		digest = s.summary.digest,
		ticket = {term.decisive.ticket.serial, term.decisive.ticket.step, term.decisive.ticket.wave, term.decisive.ticket.item},
		attempt = term.decisive.attempt,
	}
	if r := gf.select(sink, a.req, expected, observed, true, false, false); r != .None {return gf_fail(r)}
	if derived.active {
		// The persisted policy of the child must be the recomputed derived one.
		derived.expected.generation, derived.observed.generation = expected, gf_generation(term, s.summary.digest)
		derived.expected.generation.policy = rs.derived_policy(derived.expected.lineage, derived.lineage.grant, derived.lineage.commitment, s.rule == .Node_Access_V2)
		if r := gf.derived_eligible(derived.expected, derived.observed, derived.approval); r != .None {return gf_fail(r)}
	}
	ref := string(a.req.ref[:a.req.ref_len])
	if !gf_layout_ok(&repo, ref, true, false) {return gf_fail(.Workspace)}
	if r := gf_git_lineage(a); r != .None {return gf_fail(r)}
	claim := gf.Claim{
		generation = expected, workspace = a.req.w, ref = a.req.ref, ref_len = a.req.ref_len, p = a.req.p, c = a.req.c, epoch = 1,
	}
	want := gf.Record{phase = .Pending, claim = claim}
	tip := gf_tip(&repo, ref, a.req.p, a.req.c)
	decision := gf.observe(state.present, state.phase, tip)
	f := Gf_Final{args = a, repo = &repo, intent = gf_encode(want), epoch = 1, derived = derived}
	if !gf_owned_receipt(s, receipt, &f.receipt) {return gf_fail(.Missing_Evidence)}
	f.binding = s.binding_bytes
	// A recorded intent must be the exact request. A foreign intent is never adopted.
	if state.present && !gf.request_matches(state.intent, claim) {return gf_fail(.Identity)}
	// Evidence is read again before any intent or adoption is recorded.
	#partial switch decision.action {
	case .Start_Intent, .Send_Cas, .Settle_Done:
		gf_cut("admit")
		if derived.active {
			gf_derived_observe(s, derived, a.revision, a.digest)
			if r := gf.derived_eligible(derived.expected, derived.observed, derived.approval); r != .None {return gf_fail(gf_derived_cause(derived, r))}
		}
	}
	switch decision.action {
	case .Deny, .Report_Unknown:
		return gf_fail(decision.reason)
	case .Report_Unchanged:
		return gf_fail(.Unchanged)
	case .Report_Divergence:
		return gf_fail(decision.reason)
	case .Return_Done:
		return gf_report(a, "done", &state.intent)
	case .Record_Conflict:
		conflict := state.intent
		conflict.phase = .Conflict
		if r := gf_write_phase(s.host_fd, s.device, GF_CONFLICT, conflict); r != .None {return gf_fail(.Unknown)}
		return gf_fail(.Divergent)
	case .Start_Intent:
		if r := gf_write_phase(s.host_fd, s.device, GF_INTENT, want); r != .None {return gf_fail(.Unknown)}
		gf_cut("intent")
	case .Send_Cas, .Settle_Done:
		// A malformed history is refused as it stands.
		limit, visits := gf_visit_limit("gf-visits"), 0
		epoch, eok := gf_epoch(s.host_fd, s.device, limit, &visits)
		if !eok {return gf_fail(.Claim)}
		if epoch >= GF_EPOCH_CAP {return gf_fail(.Exhausted)}
		// The marker adds one entry, which every later scan counts. Without room
		// for it the next guard would refuse the history this writes.
		if visits >= limit {return gf_fail(.Claim)}
		cur := state.intent
		cur.claim.epoch = epoch
		next, ar := gf.adopt(cur, claim)
		if ar != .None {return gf_fail(ar)}
		if r := gf_write_adopt(s.host_fd, s.device, next); r != .None {return gf_fail(.Unknown)}
		f.epoch = next
		gf_cut("adopt")
	}
	if decision.action == .Settle_Done {
		return gf_settle(s, &f, want)
	}
	reason, sent := gf_publish(s, &f)
	if reason != .None {
		_ = sent
		return gf_fail(reason)
	}
	// Reconcile with the actual ref before settling. A child exit alone proves nothing.
	if gf_tip(&repo, ref, a.req.p, a.req.c) != .Is_C {return gf_fail(.Unknown)}
	return gf_settle(s, &f, want)
}

@(private)
gf_settle :: proc(s: ^Session, f: ^Gf_Final, want: gf.Record) -> int {
	if denied := gf_gate(s, f, true); denied != .None {
		// Authority was lost after the update. The next owner reconciles.
		return gf_fail(denied)
	}
	done := want
	done.phase = .Done
	if r := gf_write_phase(s.host_fd, s.device, GF_DONE, done); r != .None {return gf_fail(.Unknown)}
	gf_cut("done")
	return gf_report(f.args, "done", &done)
}
