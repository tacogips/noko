#+build darwin
package runhost

import "core:mem"
import "core:time"
import px "core:sys/posix"
import fp "../flowplan"
import fr "../flowrun"
import sg "../stepgrant"
import media "../mediacustody"

// Composition supplies fresh operator policy and the two external boundaries.
// Resolve may allocate in scratch; its results borrow that allocator. Workers
// borrow the adapter through the physical join.
Media_Adapter :: struct {
	version: u32,
	ctx: rawptr,
	resolve: proc(ctx: rawptr, selector: string, scratch: mem.Allocator) -> (Media_Config, bool),
	renew: proc(ctx: rawptr, selector: string, expected: [32]u8, scratch: mem.Allocator) -> bool,
	run: proc(ctx: rawptr, work: ^Media_Work, out: []u8, a: mem.Allocator) -> (int, Media_Outcome),
	stop: proc(ctx: rawptr, cancel: ^Media_Cancel),
}

Media_Config :: struct {
	workflow, input_dir, speech_selector: string,
	source, identity: [32]u8,
	operations: sg.Media_Needs,
	rows: [media.MAX_INPUTS]media.Input_Leaf,
	n_rows: int,
}

Media_Cancel :: distinct [8]u64

Media_Outcome :: enum u8 {Refused, Ok, Failed, Stopped, Uncertain}

// The scope and verified snapshot borrow the job slot through run. emit
// consumes one complete product synchronously and records its commitment.
Media_Work :: struct {
	view: fp.Media_View,
	selector: string,
	config_identity: [32]u8,
	input: []u8,
	deadline: time.Tick,
	cancel: ^Media_Cancel,
	ctx: rawptr,
	live: proc(ctx: rawptr) -> bool,
	emit: proc(ctx: rawptr, role: media.Product_Role, start_ms, end_ms: u32, data: []u8) -> bool,
}

@(private)
Media_Session :: struct {
	selected, live: bool,
	need: sg.Media_Needs,
	manifest: media.Manifest,
	manifest_digest: [32]u8,
	buffer: [media.MAX_MANIFEST_SIZE]u8,
	arena: mem.Dynamic_Arena,
	config: Media_Config,
}

@(private)
media_owner :: proc() -> [32]u8 {
	tag := "noko-media-owner-1"
	bytes: [len("noko-media-owner-1") + 8]u8
	copy(bytes[:], tag)
	put_le(bytes[len(tag):], u64(px.geteuid()))
	return sha256(bytes[:])
}

@(private)
media_config_id :: proc(selector: string, id: [32]u8) -> [32]u8 {
	buffer: [media.MAX_NAME + 32]u8
	n := copy(buffer[:], selector)
	id := id
	n += copy(buffer[n:], id[:])
	return sha256(buffer[:n])
}

@(private)
media_context :: proc(s: ^Session, config: [32]u8) -> media.Context {
	return {device = s.device, inode = s.inode, run_id = s.req.run_id,
	        owner = media_owner(), revision = s.admitted.revision, instance = s.admitted.instance,
	        configuration = config}
}

@(private)
media_config_ok :: proc(s: ^Session, cfg: ^Media_Config, source: [32]u8) -> bool {
	summary, ok := fp.summary(&s.admitted.handle)
	if !ok || summary.id != cfg.workflow || cfg.source != source || cfg.identity == {} ||
	   !sg.admit_media(s.media.need, cfg.operations, cfg.operations) ||
	   cfg.n_rows < 0 || cfg.n_rows > len(cfg.rows) {return false}
	rows: [media.MAX_INPUTS]media.Input
	for leaf, i in cfg.rows[:cfg.n_rows] {
		if !media.valid_leaf(leaf.leaf) {return false}
		rows[i] = leaf.input
	}
	return media_rows_match(s, rows[:cfg.n_rows], cfg.speech_selector)
}

@(private)
media_rows_match :: proc(s: ^Session, rows: []media.Input, speech_selector: string, validate_selector := true) -> bool {
	if !media.valid_inputs(rows) {return false}
	plan := &s.admitted.handle
	summary, known := fp.summary(plan)
	if !known {return false}
	used := 0
	for i in 0 ..< summary.nodes {
		view, typed := fp.media(plan, fp.Node_Index(i))
		if !typed {continue}
		node, _ := fp.node(plan, fp.Node_Index(i))
		count := 0
		role: media.Role = .Audio
		if view.op == .Video_Frames {role = .Video}
		for row in rows {
			if row.node != node.id {continue}
			if row.role != role {return false}
			count += 1
		}
		used += count
		switch view.op {
		case .Invalid: return false
		case .Text_To_Speech:
			if count != 0 || validate_selector && view.provider != "" && view.provider != speech_selector {return false}
		case .Video_Frames:
			if count != 1 {return false}
		case .Audio_Segments, .Speech_To_Text:
			if view.from_product {
				if count != 0 {return false}
			} else if view.attachment_index >= u32(count) {return false}
		}
	}
	return used == len(rows)
}

@(private)
media_resolve :: proc(s: ^Session, source: [32]u8) -> bool {
	adapter := s.platform.media
	if s.req.media_grant == "" || adapter.version != MEDIA_ADAPTER_VERSION ||
	   adapter.resolve == nil || adapter.run == nil || adapter.stop == nil {return false}
	need, valid := media_required(&s.admitted.handle, s.plan)
	if !valid {return false}
	s.media.need = need
	mem.dynamic_arena_init(&s.media.arena, s.a, s.a)
	cfg, resolved := adapter.resolve(adapter.ctx, s.req.media_grant, mem.dynamic_arena_allocator(&s.media.arena))
	if !resolved || !media_config_ok(s, &cfg, source) {return false}
	s.media.config = cfg
	return true
}

@(private)
media_input_dir :: proc(s: ^Session) -> (px.FD, bool) {
	if s.media.config.n_rows == 0 {return -1, true}
	fd, _, _, result := walk_root(s.media.config.input_dir)
	return px.FD(fd), result == .None
}

@(private)
media_preflight :: proc(s: ^Session) -> bool {
	if !media_resolve(s, sha256(s.source)) {return false}
	input, opened := media_input_dir(s)
	if !opened {return false}
	status := media.preflight(input, s.media.config.rows[:s.media.config.n_rows])
	closed := input < 0 || px.close(input) == .OK
	return status == .Ok && closed
}

@(private)
media_stage :: proc(s: ^Session, legacy: [32]u8) -> ([32]u8, bool) {
	input, opened := media_input_dir(s)
	if !opened {return {}, false}
	scope := media_context(s, media_config_id(s.req.media_grant, s.media.config.identity))
	digest, staged := media.stage(px.FD(s.host_fd), input, scope, s.media.config.rows[:s.media.config.n_rows])
	closed := input < 0 || px.close(input) == .OK
	if staged != .Ok || !closed {return {}, false}
	m, observed, read := media.verify(px.FD(s.host_fd), s.device, s.media.buffer[:])
	if read != .Ok || observed != digest || m.scope != scope {return {}, false}
	s.media.manifest, s.media.manifest_digest = m, digest
	s.media.live = true
	return media_seal_session(s, legacy)
}

@(private)
media_seal_session :: proc(s: ^Session, legacy: [32]u8) -> ([32]u8, bool) {
	identity := s.media.manifest.scope.configuration
	return sg.media_seal(legacy, s.media.manifest_digest, s.media.need, string(identity[:]))
}

// Manifest presence is only classification. The source, scope and fingerprint
// are independently checked before the journal is rebuilt.
@(private)
media_load_manifest :: proc(s: ^Session, info: Binding_Info, derived: bool) -> bool {
	exists, uncertain := entry_exists(s.host_fd, string(media.INPUTS))
	if uncertain {return false}
	if !exists {return s.req.media_grant == ""}
	if info.kind != .Ordinary || info.version != .Plan_1 || !info.header.commands ||
	   info.header.dynamic_items || s.is_catalog || derived || s.calls.frame != nil ||
	   s.typed != nil || s.guard != nil {return false}
	m, digest, read := media.verify(px.FD(s.host_fd), s.device, s.media.buffer[:])
	if read != .Ok {return false}
	s.media.selected = true
	s.media.manifest, s.media.manifest_digest = m, digest
	return true
}

@(private)
media_binding_ok :: proc(s: ^Session, fingerprint: [32]u8) -> bool {
	if !s.media.selected {return true}
	need, ok := media_required(&s.admitted.handle, s.plan)
	if !ok {return false}
	s.media.need = need
	m := &s.media.manifest
	expected := media_context(s, m.scope.configuration)
	if expected != m.scope || !media_rows_match(s, m.rows[:m.count], "", false) {return false}
	legacy, sealed := sg.seal(&sg.Grant{})
	if !sealed {return false}
	digest, matching := media_seal_session(s, legacy)
	return matching && digest == fingerprint
}

@(private)
media_renew :: proc(adapter: Media_Adapter, selector: string, expected: [32]u8, a: mem.Allocator) -> bool {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	if adapter.renew != nil {return adapter.renew(adapter.ctx, selector, expected, scratch)}
	configuration, resolved := adapter.resolve(adapter.ctx, selector, scratch)
	return resolved && configuration.identity == expected
}

@(private)
media_reopen_grant :: proc(s: ^Session) -> bool {
	if !media_resolve(s, s.identity.definition) {return false}
	cfg := &s.media.config
	m := &s.media.manifest
	if media_config_id(s.req.media_grant, cfg.identity) != m.scope.configuration || cfg.n_rows != m.count {
		return false
	}
	for row, i in m.rows[:m.count] {
		if row != cfg.rows[i].input {return false}
	}
	return true
}

// Media's typed local entry shares the ordinary coordinator and journal. The
// adapter is required for selected execution and has no ambient authority.
media_execute :: proc(req: Request, platform: Platform, a: mem.Allocator, out: ^Report) -> int {
	if (req.op == .Run || req.op == .Resume) && req.media_grant == "" {
		out^ = {verb = req.verb, op = req.op}
		report_error(out, "usage")
		return 2
	}
	return execute_with(req, platform, a, out, nil, true)
}

// The local CLI enters here only for a selected durable FILE invocation.
media_main :: proc(verb: string, tail: []string, adapter: Media_Adapter, completed: ^bool = nil) -> int {
	fr.native_ignore_sigpipe()
	req, parsed := parse_request(verb, tail)
	platform := native_platform()
	if parsed != .Ok || req.media_grant == "" {
		out := Report{verb = verb, op = req.op}
		report_error(&out, "usage")
		_ = write_error_line(&out, platform)
		return 2
	}
	platform.media = adapter
	trace: Trace
	trace_open(&trace, req, &platform)
	out: Report
	when RUNHOST_DRIVER {driver_evidence_begin()}
	_ = media_execute(req, platform, context.allocator, &out)
	code := render_report(&out, platform, context.allocator)
	when RUNHOST_DRIVER {driver_evidence_end()}
	trace_close(&trace, &out, platform)
	publish_completion(completed, &out)
	return code
}
