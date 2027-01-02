#+build darwin
package runhost

import "core:mem"
import "core:sys/posix"
import aa "../agentaccess"
import fp "../flowplan"
import fr "../flowrun"
import lv "../launchvalues"
import st "../runstore"
import rs "../runstate"

@(private)
EFFECTIVE_NAME :: "launch-values"
@(private)
EFFECTIVE_MAGIC :: "NKOLVAL1"
@(private)
EFFECTIVE_MAX :: 2 * lv.MAX_BYTES + 1024

// One immutable owner. The file snapshot is optional on reopen. The Value
// views in input borrow these documents, while strings borrow the record.
Effective_Launch :: struct {
	allocator: mem.Allocator,
	record: []u8,
	used: int,
	source: fr.Snapshot,
	variables, patches: lv.Document,
	input: fp.Effective_Input,
	workflow_identity, grant_seal: [32]u8,
}

effective_release :: proc(e: ^Effective_Launch) {
	if e == nil {return}
	a := e.allocator
	launch_snapshot_free(e.source, a)
	lv.release(&e.variables)
	lv.release(&e.patches)
	mem.zero_slice(e.record)
	delete(e.record, a)
	e^ = {}
}

@(private)
effective_write_number :: proc(w: ^lv.Writer, n: u64) -> bool {
	bytes: [8]u8
	for i in 0..<len(bytes) {bytes[i] = u8(n >> uint(8 * (len(bytes) - 1 - i)))}
	return lv.write(w, string(bytes[:]))
}

@(private)
effective_write_text :: proc(w: ^lv.Writer, value: string) -> bool {
	return effective_write_number(w, u64(len(value))) && lv.write(w, value)
}

@(private)
effective_write_object :: proc(w: ^lv.Writer, value: lv.Value) -> bool {
	if lv.kind(value) == .Absent {return effective_write_number(w, 0)}
	start := w.used
	if !effective_write_number(w, 0) || !lv.write_value(w, value) {return false}
	frame := lv.Writer{buffer = w.buffer[start:][:8]}
	return effective_write_number(&frame, u64(w.used - start - 8))
}

@(private)
effective_encode :: proc(
	input: ^fp.Effective_Input, dst: []u8, workflow_identity: [32]u8 = {}, grant_seal: [32]u8 = {},
) -> int {
	w := lv.Writer{buffer = dst}
	opt := input.options
	disable, has_disable := opt.disable_guard.?
	guard := 0 if !has_disable else 2 if disable else 1
	if !lv.write(&w, EFFECTIVE_MAGIC) || !lv.write(&w, string(input.executable_digest[:])) {return 0}
	for n in ([?]u64{u64(opt.concurrency), u64(opt.max_steps), u64(opt.loop_iterations), u64(guard),
	                 opt.step_timeout_ms, opt.deadline_ms, u64(input.sandbox_ceiling),
	                 u64(input.host_steps), u64(input.host_width)}) {
		if !effective_write_number(&w, n) {return 0}
	}
	for s in ([?]string{opt.entry, input.backend, input.model, input.effort}) {
		if !effective_write_text(&w, s) {return 0}
	}
	if !effective_write_object(&w, opt.variables) || !effective_write_object(&w, opt.patches) {return 0}
	identity, seal := workflow_identity, grant_seal
	if !lv.write(&w, string(identity[:])) || !lv.write(&w, string(seal[:])) {return 0}
	return w.used
}

@(private)
Effective_Reader :: struct {
	bytes: []u8,
	cursor: int,
}

@(private)
effective_number :: proc(r: ^Effective_Reader) -> (u64, bool) {
	if len(r.bytes) - r.cursor < 8 {return 0, false}
	n: u64
	for b in r.bytes[r.cursor:][:8] {n = (n << 8) | u64(b)}
	r.cursor += 8
	return n, true
}

@(private)
effective_frame :: proc(r: ^Effective_Reader, limit: int) -> ([]u8, bool) {
	n, ok := effective_number(r)
	if !ok {return nil, false}
	if n > u64(limit) || n > u64(len(r.bytes) - r.cursor) {return nil, false}
	value := r.bytes[r.cursor:][:int(n)]
	r.cursor += int(n)
	return value, true
}

@(private)
effective_decode :: proc(e: ^Effective_Launch) -> bool {
	bytes := e.record[:e.used]
	if len(bytes) < len(EFFECTIVE_MAGIC) + 32 || string(bytes[:len(EFFECTIVE_MAGIC)]) != EFFECTIVE_MAGIC {return false}
	digest: [32]u8
	copy(digest[:], bytes[len(EFFECTIVE_MAGIC):][:32])
	r := Effective_Reader{bytes = bytes, cursor = len(EFFECTIVE_MAGIC) + 32}
	width := effective_number(&r) or_return
	max_steps := effective_number(&r) or_return
	loops := effective_number(&r) or_return
	guard := effective_number(&r) or_return
	timeout := effective_number(&r) or_return
	deadline := effective_number(&r) or_return
	sandbox := effective_number(&r) or_return
	host_steps := effective_number(&r) or_return
	host_width := effective_number(&r) or_return
	if host_steps == 0 || host_steps > fr.MAX_BUDGET || host_width == 0 || host_width > fr.MAX_CONCURRENCY ||
	   width > host_width || max_steps > host_steps || loops > host_steps || guard > 2 ||
	   timeout > fr.MAX_DEADLINE_MS || deadline == 0 || deadline > fr.MAX_DEADLINE_MS ||
	   sandbox > u64(aa.Level.Danger_Full_Access) {return false}
	entry := effective_frame(&r, 128) or_return
	backend := effective_frame(&r, 32) or_return
	model := effective_frame(&r, 256) or_return
	effort := effective_frame(&r, 32) or_return
	variables := effective_frame(&r, lv.MAX_BYTES) or_return
	patches := effective_frame(&r, lv.MAX_BYTES) or_return
	if len(bytes) - r.cursor != 64 {return false}
	copy(e.workflow_identity[:], bytes[r.cursor:][:32])
	copy(e.grant_seal[:], bytes[r.cursor + 32:])
	e.input = {
		options = {
			entry = string(entry), concurrency = u32(width), max_steps = u32(max_steps),
			loop_iterations = u32(loops), step_timeout_ms = timeout, deadline_ms = deadline,
		},
		host_steps = u32(host_steps), host_width = u32(host_width), sandbox_ceiling = aa.Level(sandbox),
		backend = string(backend), model = string(model), effort = string(effort), executable_digest = digest,
	}
	if guard != 0 {e.input.options.disable_guard = guard == 2}
	if len(variables) != 0 {
		doc, err := lv.parse(variables, e.allocator)
		if err != .None {return false}
		e.variables = doc
		e.input.options.variables = lv.root(&e.variables)
	}
	if len(patches) != 0 {
		doc, err := lv.parse(patches, e.allocator)
		if err != .None {return false}
		e.patches = doc
		e.input.options.patches = lv.root(&e.patches)
	}
	return true
}

@(private)
effective_canonical :: proc(e: ^Effective_Launch) -> bool {
	bytes, err := make([]u8, e.used, e.allocator)
	if err != nil {return false}
	defer {
		mem.zero_slice(bytes)
		delete(bytes, e.allocator)
	}
	n := effective_encode(&e.input, bytes, e.workflow_identity, e.grant_seal)
	return n == e.used && string(bytes[:n]) == string(e.record[:e.used])
}

@(private)
effective_request_ok :: proc(req: Request) -> bool {
	// Only the ordinary file route has all of these bindings. A child, typed
	// turn, profile or window cannot inherit authority from this option set.
	return req.op == .Run && !req.has_snapshot && !req.durable_window && !req.profile_mode &&
	       req.allow_model == "" && !req.progress.enabled && !req.pause_uncertain &&
	       !req.workflows && !req.commands && req.prompt == {}
}

@(private)
effective_build :: proc(e: ^Effective_Launch, req: Request, options: lv.Options, a: mem.Allocator) -> string {
	if !effective_request_ok(req) {return "unsupported"}
	if len(options.entry) > 128 || options.concurrency > fr.MAX_CONCURRENCY ||
	   options.deadline_ms != req.deadline_ms || options.step_timeout_ms > fr.MAX_DEADLINE_MS ||
	   (options.max_steps != 0 && options.max_steps != req.max_steps) {return "invalid_input"}
	for value in ([?]lv.Value{options.variables, options.patches}) {
		if lv.kind(value) != .Absent && (lv.kind(value) != .Object || lv.validate(value) != .None) {
			return "invalid_input"
		}
	}
	input := fp.Effective_Input{options = options, host_steps = fr.MAX_BUDGET, host_width = fr.MAX_CONCURRENCY}
	if req.has_grant {
		digest, ok := hash_executable(req.grant.executable)
		if !ok {return "denied"}
		input.executable_digest = digest
		input.backend = fr.route_name(req.grant.route)
		input.model = req.grant.model
		if req.grant.effort_medium {input.effort = "medium"}
		for level in ([?]aa.Level{.Read_Only, .Workspace_Write, .Danger_Full_Access}) {
			if fr.route_expresses(req.grant.route, level) {input.sandbox_ceiling = level}
		}
	}
	e.allocator = a
	bytes, err := make([]u8, EFFECTIVE_MAX, a)
	if err != nil {return "out_of_memory"}
	e.record = bytes
	e.used = effective_encode(&input, bytes)
	if e.used == 0 || !effective_decode(e) {return "invalid_input"}
	return ""
}

@(private)
admit_effective :: proc(source: []u8, e: ^Effective_Launch, agent: bool, a: mem.Allocator) -> (Admitted, string) {
	if len(source) > fr.MAX_INPUT_BYTES {return {}, "limit"}
	caps := source_run_caps(agent, false)
	// The bound route has no command or descendant timing and authority bridge.
	caps.kinds = {}
	handle, d := fp.compile_effective(source, &e.input, a)
	if d.code != .None {return {}, admit_input_code_text(d)}
	if d = fp.admit(&handle, caps); d.code != .None {
		fp.release(&handle)
		return {}, admit_code_text(d.code)
	}
	return admit_finish(handle, caps, a)
}

@(private)
effective_open :: proc(s: ^Session) -> (bool, st.Reason) {
	exists, uncertain := entry_exists(s.host_fd, EFFECTIVE_NAME)
	if uncertain {return false, .Policy}
	if !exists {return false, .None}
	e := &s.reopened_effective
	e.allocator = s.a
	bytes, err := make([]u8, EFFECTIVE_MAX, s.a)
	if err != nil {return false, .IO}
	e.record = bytes
	fd, n, reason := open_private_file(s.host_fd, EFFECTIVE_NAME, bytes, 0, s.device)
	if reason != .None {return false, reason}
	if posix.close(posix.FD(fd)) != .OK {return false, .IO}
	e.used = n
	if !effective_decode(e) || !effective_canonical(e) {return false, .Corrupt}
	s.effective_values = e
	return true, .None
}

@(private)
effective_record_matches :: proc(s: ^Session) -> bool {
	return effective_record_matches_at(s.host_fd, s.device, s.effective_values, s.a) &&
	       (s.effective_values == nil || effective_identity_matches(s))
}

@(private)
effective_record_matches_at :: proc(host: i32, device: u64, e: ^Effective_Launch, a: mem.Allocator) -> bool {
	if e == nil {
		exists, uncertain := entry_exists(host, EFFECTIVE_NAME)
		return !exists && !uncertain
	}
	bytes, err := make([]u8, e.used, a)
	if err != nil {return false}
	defer {
		mem.zero_slice(bytes)
		delete(bytes, a)
	}
	fd, n, reason := open_private_file(host, EFFECTIVE_NAME, bytes, e.used, device)
	if reason != .None {return false}
	return posix.close(posix.FD(fd)) == .OK && n == e.used && string(bytes) == string(e.record[:e.used])
}

// Effective compilation has already applied the explicit limit and every
// ceiling. Applying the argv limit again would mask a wrong compiled budget.
@(private)
launch_issue_limit :: proc "contextless" (requested, admitted: u32, legacy, bound: bool) -> u32 {
	if bound {return admitted}
	return requested if legacy else min(requested, admitted)
}

// Bind the compilation bytes to the opened file rather than relying on just
// the path's two metadata reads. The direct route retains normal symlink
// resolution; the service has already established private source authority.
@(private)
effective_source_snapshot :: proc(
	path: string, device, inode, size: u64, private_source: bool, a: mem.Allocator, no_follow := false,
) -> fr.Snapshot {
	if size > fr.MAX_INPUT_BYTES {return {status = .Limit}}
	raw: [4096]u8
	if len(path) == 0 || len(path) >= len(raw) || !no_nul(path) {return {status = .Io}}
	copy(raw[:], path)
	flags: posix.O_Flags = {.CLOEXEC, .NONBLOCK}
	if private_source || no_follow {flags += {.NOFOLLOW}}
	fd: i32 = -1
	for _ in 0..=16 {
		fd = i32(posix.open(cstring(raw_data(raw[:])), flags))
		if fd >= 0 || rh_errno()^ != EINTR {break}
	}
	if fd < 0 {return {status = .Io}}
	open := true
	defer if open {close_fd(fd)}
	d, i, links, n, uid, mode, measured := fd_meta(fd)
	if !measured || d != device || i != inode || n != size || mode & 0o170000 != 0o100000 ||
	   (private_source && (links != 1 || uid != u32(posix.geteuid()) || mode != 0o100600)) {return {status = .Io}}
	bytes, err := make([]u8, int(size), a)
	if err != nil {return {status = .Out_Of_Memory}}
	published := false
	defer if !published {
		mem.zero_slice(bytes)
		delete(bytes, a)
	}
	got, read_ok := read_exact_fd(fd, bytes)
	if !read_ok || got != len(bytes) {return {status = .Io}}
	extra: [1]u8
	more, eof := read_exact_fd(fd, extra[:])
	if !eof || more != 0 {return {status = .Io}}
	d2, i2, links2, n2, uid2, mode2, measured2 := fd_meta(fd)
	if !measured2 || d2 != d || i2 != i || n2 != n || links2 != links || uid2 != uid || mode2 != mode {
		return {status = .Io}
	}
	released := posix.close(posix.FD(fd)) == .OK
	open = false
	if !released {return {status = .Io}}
	published = true
	return {status = .Ok, bytes = bytes, backing = bytes}
}

@(private)
launch_revalidate :: proc(l: ^Launch_Run, device, inode: u64) -> bool {
	if device != l.intent.device || inode != l.intent.inode {return false}
	if l.intent.bound_values != nil {
		fd, current_device, current_inode, reason := walk_root(l.intent.req.root)
		if reason != .None {return false}
		defer close_fd(fd)
		if current_device != device || current_inode != inode {return false}
	}
	return launch_file_unchanged(l) && launch_grant_unchanged(l) && launch_identity_free(l)
}

@(private)
effective_prelock :: proc(s: ^Session) -> bool {
	l := (^Launch_Run)(s.platform.ctx)
	if l == nil || l.intent == nil || l.intent.bound_values != s.effective_values {return false}
	return s.admitted.instance == l.intent.plan_instance && s.admitted.revision == l.intent.plan_revision &&
	       s.header.limit == l.intent.effective && !launch_signalled(l) &&
	       launch_ids_absent(s.root_fd, s.req.run_id) && launch_revalidate(l, s.device, s.inode)
}

// The ordinary policy commits these two digests in its grant-fingerprint
// field. Keeping the typed identity outside the graph instance lets direct
// and executeWorkflow pin the same definition and effective graph.
@(private)
effective_fingerprint :: proc(e: ^Effective_Launch) -> [32]u8 {
	domain :: "noko-effective-authority-1"
	bytes: [len(domain) + 64]u8
	copy(bytes[:], domain)
	copy(bytes[len(domain):][:32], e.workflow_identity[:])
	copy(bytes[len(domain) + 32:], e.grant_seal[:])
	return sha256(bytes[:])
}

@(private)
effective_seal_authority :: proc(s: ^Session, grant_seal: [32]u8) -> [32]u8 {
	e := s.effective_values
	e.grant_seal = grant_seal
	launch := (^Launch_Run)(s.platform.ctx)
	if launch.intent.identified {e.workflow_identity = sha256(launch.intent.identity[:])}
	copy(e.record[e.used - 64:][:32], e.workflow_identity[:])
	copy(e.record[e.used - 32:e.used], e.grant_seal[:])
	return effective_fingerprint(e)
}

@(private)
effective_identity_matches :: proc(s: ^Session) -> bool {
	e := s.effective_values
	if e.workflow_identity == ([32]u8{}) {
		exists, uncertain := entry_exists(s.host_fd, IDENTITY_NAME)
		return !exists && !uncertain
	}
	record: Identity_Record
	n, reason := read_private_file(s.host_fd, IDENTITY_NAME, record[:], len(record), s.device)
	return reason == .None && n == len(record) && sha256(record[:]) == e.workflow_identity &&
	       string(s.identity.definition[:]) == string(record[len(record) - 32:]) &&
	       identity_matches(s.req.root, s.req.run_id, &record)
}

@(private)
effective_confirm :: proc(intent: ^Launch_Intent, view: ^View, receipt: ^Receipt_Data) -> bool {
	info, ok := decode_binding_info(receipt.binding[:])
	if !ok || info.fingerprint != effective_fingerprint(intent.bound_values) ||
	   info.header.limit != intent.effective || info.header.deadline_ms != intent.req.deadline_ms ||
	   view.plan_instance != intent.plan_instance || view.plan_revision != intent.plan_revision {return false}
	root, device, inode, reason := walk_root(intent.req.root)
	if reason != .None {return false}
	defer close_fd(root)
	if device != intent.device || inode != intent.inode {return false}
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(intent.req.run_id)
	copy(name[2:], hex[:])
	host, opened := open_named_dir(root, string(name[:]))
	if opened != .None {return false}
	defer close_fd(host)
	pin, read := read_instance_pin(host, device)
	if read != .None || pin != intent.plan_instance {return false}
	return effective_record_matches_at(host, device, intent.bound_values, intent.bound_values.allocator)
}

effective_main :: proc(intent: ^Launch_Intent, a: mem.Allocator, completed: ^bool = nil) -> int {
	if intent == nil || intent.bound_values == nil {return 2}
	fr.native_ignore_sigpipe()
	run := Launch_Run{intent = intent, a = a}
	platform := launch_platform(&run)
	trace: Trace
	trace_open(&trace, intent.req, &platform)
	out: Report
	when RUNHOST_DRIVER {driver_evidence_begin()}
	_ = execute_with_host(intent.req, platform, nil, a, &out, nil, effective = intent.bound_values)
	code := render_report(&out, platform, a)
	when RUNHOST_DRIVER {driver_evidence_end()}
	trace_close(&trace, &out, platform)
	publish_completion(completed, &out)
	return code
}

@(private)
effective_owner_required :: proc(s: ^Session) -> bool {
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(s.req.run_id)
	copy(name[2:], hex[:])
	host, reason := open_named_dir(s.root_fd, string(name[:]))
	if reason != .None {return reason != .Missing}
	defer close_fd(host)
	exists, uncertain := entry_exists(host, EFFECTIVE_NAME)
	return exists || uncertain
}

// Borrows immutable options through the caller's launch owner.
effective_options :: proc(e: ^Effective_Launch) -> lv.Options {
	return e.input.options
}

@(private)
effective_configure_pool :: proc(s: ^Session) {
	e := s.effective_values
	s.pool.default_step_ms = e.input.options.step_timeout_ms
	for i in 0..<s.plan.n_steps {
		s.pool.step_timeouts_ms[i] = fp.step_timeout_ms(&s.admitted.handle, fp.Step_Index(i))
	}
}

// Check the actual grant the slot will copy, including executable bytes. The
// normal durable policy separately commits the full original grant.
@(private)
effective_grant_matches :: proc(e: ^Effective_Launch, grant: ^fr.Grant) -> bool {
	if e == nil {return true}
	if grant == nil || !fr.grant_valid(grant) {return false}
	expected := &e.input
	effort := "medium" if grant.effort_medium else ""
	if fr.route_name(grant.route) != expected.backend || grant.model != expected.model ||
	   effort != expected.effort {return false}
	digest, ok := hash_executable(grant.executable)
	return ok && digest == expected.executable_digest
}

// Called only after the physical join. A deadline is a definite failure
// only when the adapter proves cleanup and reports no unknown tool effects.
@(private)
effective_timeout_outcome :: proc(s: ^Session, job: ^fr.Job) -> rs.Outcome {
	if s.effective_values == nil || job.eff.kind != .Agent || job.status != .Timed_Out {return .None}
	j := job.scalars
	if job.nonlaunch || (j.valid && j.reason == .Timed_Out && !j.unknown_outcome && !j.tools_ran &&
	   (j.cleanup == .Succeeded || j.cleanup == .Unnecessary)) {return .Timeout}
	return .None
}
