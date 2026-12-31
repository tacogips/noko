package main

import "core:crypto"
import "core:crypto/cert_store"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../../approot"
import "../../flowrun"
import fp "../../flowplan"
import rh "../../runhost"
import "../../guides"
import "../../connectors/auth"
import "../../connectors/google"
import "../../connectors/transport"
import codec "../../connectors/documentocr/codec"
import deleter "../../connectors/documentocr/deleter"
import intent "../../connectors/documentocr/intent"
import policy "../../connectors/documentocr/policy"
import poll "../../connectors/documentocr/poll"
import reader "../../connectors/documentocr/reader"
import result "../../connectors/documentocr/result"
import spec "../../connectors/documentocr/spec"
import writer "../../connectors/documentocr/writer"
import gcs "../../connectors/gcsreader/spec"
import storage "../../connectors/gcsreader/reader"

@(init)
register_documentocr_cli :: proc "contextless" () {
	connector_cli_add({spec.FAMILY, ocr_family_help, ocr_family_run})
}

@(private)
ocr_family_help :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != spec.FAMILY {return 0, false}
	s, ok := spec.parse(args[1:])
	if !ok || s.mode != .Help {return 0, false}
	buffer: [8192]u8
	message, fits := guides.documentocr_help(buffer[:], s.id)
	if !fits {return 1, true}
	return help_write(message), true
}

@(private)
ocr_family_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != spec.FAMILY {return 0, false}
	s, ok := spec.parse(args[1:])
	if !ok {return ocr_error("invalid_arguments", 2), true}
	flowrun.native_ignore_sigpipe()
	if s.mode == .Help {return ocr_family_help(args)}
	if s.mode == .Discovery {return help_write(spec.discovery(s.version)), true}
	posix.signal(.SIGINT, service_stop)
	posix.signal(.SIGTERM, service_stop)
	home := os.get_env("HOME", context.temp_allocator)
	return ocr_execute(s, home, nil), true
}

// The optional workflow caller owns this view and its output buffer through
// physical return. A pending effect is reported as an unsettled call.
@(private)
OCR_Work :: struct {
	binding, ticket: intent.Digest,
	deadline: time.Tick,
	cancel: ^transport.Cancel,
	live: transport.Live_Admission,
	output: []u8,
	size: int,
}

@(private)
OCR_Profile :: struct {
	env: ^google.Env,
	work: ^OCR_Work,
	account: string,
	need: google.Need,
	summary: auth.Summary,
	policy: policy.Policy,
	binding: auth.Policy_Binding,
	lease: auth.Lease,
	fresh: auth.Summary,
	client: transport.Client,
	conn: codec.Connection,
	until, since: i64,
}

@(private)
ocr_error :: proc(msg: string, code: int) -> int {
	line := strings.concatenate({"{\"error\":\"", msg, "\"}\n"}, context.temp_allocator) or_else ""
	return service_error(line, code)
}

@(private)
ocr_fail :: proc(work: ^OCR_Work, msg: string, code: int) -> int {
	return code if work != nil else ocr_error(msg, code)
}

@(private)
ocr_output :: proc(work: ^OCR_Work, text: string) -> int {
	if work == nil {return help_write(text)}
	if len(text) > len(work.output) {return 1}
	work.size = copy(work.output, text)
	return 0
}

@(private)
ocr_dump_state :: proc(work: ^OCR_Work, state: intent.State, operation: string, a: mem.Allocator) -> int {
	b := codec.open(4096, a)
	codec.write(&b, "{\"state\":")
	codec.quote(&b, intent.state_text(state))
	if operation != "" {
		codec.write(&b, ",\"operation\":")
		codec.quote(&b, operation)
	}
	codec.write(&b, "}\n")
	text, ok := codec.value(&b)
	if !ok {return 1}
	if code := ocr_output(work, text); code != 0 {return code}
	#partial switch state {
	case .Succeeded: return 0
	case .Pending: return 4
	case .Authentication: return 3
	case .Unknown: return 5
	}
	return 1
}

@(private)
ocr_need :: proc(role: spec.Role) -> google.Need {
	switch role {
	case .Reader: return {.Document_OCR, .Reader}
	case .Writer: return {.Document_OCR, .Writer}
	case .Deleter: return {.Document_OCR, .Deleter}
	case .Invalid: return {}
	}
	return {}
}

@(private)
ocr_inspect :: proc(p: ^OCR_Profile, env: ^google.Env, work: ^OCR_Work, account: string, need: google.Need, a: mem.Allocator) -> bool {
	p.env, p.work, p.account, p.need = env, work, account, need
	st: google.Status
	p.summary, p.policy, st = google.policy_inspect(env, account, need, a)
	if st != .Ok {return false}
	p.binding = google.policy_binding(p.summary)
	return ocr_pinned(p)
}

@(private)
ocr_cleanup :: proc(p: ^OCR_Profile) {
	transport.client_close(&p.client)
	auth.summary_destroy(&p.summary)
	auth.summary_destroy(&p.fresh)
	auth.lease_destroy(&p.lease)
}

@(private)
ocr_pinned :: proc(ctx: rawptr) -> bool {
	p := (^OCR_Profile)(ctx)
	if transport.cancelled(p.env.cancel) || time.tick_diff(time.tick_now(), p.env.deadline) <= 0 ||
	   p.work != nil && (p.work.live.allowed == nil || !p.work.live.allowed(p.work.live.ctx)) {return false}
	now := p.env.now(p.env.ctx)
	if now <= 0 || p.since != 0 && now < p.since || p.until != 0 && now >= p.until {return false}
	sum, st := auth.inspect_indexed(p.env.store, google.SERVICE, p.account, p.binding.subject)
	defer auth.summary_destroy(&sum)
	return st == .Ok && auth.matches_policy_binding(p.binding, sum) && sum.scopes == p.summary.scopes &&
	       (p.lease.access == nil || sum.expires_at == p.lease.expires_at && sum.expires_at > now)
}

@(private)
OCR_OFFLINE_FIXTURE :: #config(DOCUMENT_OCR_OFFLINE_FIXTURE, false)

@(private)
ocr_now :: proc(_: rawptr) -> i64 {
	when OCR_OFFLINE_FIXTURE {
		s := os.get_env("NOKO_OCR_TEST_NOW", context.temp_allocator)
		n, ok := spec.decimal(s)
		if ok && n > 0 && n <= u64(max(i64)) {return i64(n)}
	}
	return time.time_to_unix(time.now())
}

@(private)
OCR_Client_Options :: struct {
	hosts: [1]string,
	test: transport.Test_Setup,
	grant: transport.Test_Grant,
	roots: cert_store.Store,
	has_roots: bool,
}

@(private)
ocr_transport_close :: proc(options: ^OCR_Client_Options) {
	if options.has_roots {
		cert_store.destroy(&options.roots)
		options.has_roots = false
	}
}

@(private)
ocr_transport_open :: proc(client: ^transport.Client, options: ^OCR_Client_Options) -> bool {
	when OCR_OFFLINE_FIXTURE {
		host := options.hosts[0]
		name, root_name := "NOKO_OCR_TEST_API_PORT", "NOKO_OCR_TEST_API_CA"
		if host == gcs.HOST {name, root_name = "NOKO_OCR_TEST_STORAGE_PORT", "NOKO_OCR_TEST_STORAGE_CA"}
		if host == "oauth2.googleapis.com" {name, root_name = "NOKO_OCR_TEST_OAUTH_PORT", "NOKO_OCR_TEST_OAUTH_CA"}
		port, ok := spec.decimal(os.get_env(name, context.temp_allocator))
		if !ok || port == 0 || port > u64(max(u16)) {return false}
		ca_path := os.get_env(root_name, context.temp_allocator)
		pem, err := os.read_entire_file(ca_path, context.allocator)
		if err != nil {return false}
		defer delete(pem)
		cert_store.init(&options.roots)
		options.has_roots = true
		if cert_store.append_pem(&options.roots, pem) != nil {return false}
		options.grant = {host, {127, 0, 0, 1}, u16(port), false}
		options.test = {grants = mem.slice_ptr(&options.grant, 1), roots = &options.roots,
		                resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}
		return transport.client_open(client, {hosts = options.hosts[:], test = &options.test}) == .None
	}
	return transport.client_open(client, {hosts = options.hosts[:]}) == .None
}

@(private)
ocr_connect :: proc(p: ^OCR_Profile, options: ^OCR_Client_Options) -> bool {
	if !ocr_pinned(p) || !strings.has_prefix(p.policy.origin, "https://") {return false}
	p.env.admission = {p, ocr_pinned}
	st: google.Status
	p.lease, p.fresh, st = google.policy_lease(p.env, p.account, p.need, p.binding)
	p.env.admission = {}
	if st != .Ok || !ocr_pinned(p) {return false}
	host := p.policy.origin[8:]
	options.hosts[0] = host
	if !ocr_transport_open(&p.client, options) {return false}
	p.conn = {&p.client, host, p.lease.access, p.env.deadline, p.env.cancel, {p, ocr_pinned}}
	return true
}

@(private)
ocr_preview :: proc(work: ^OCR_Work, p: ^intent.Plan, s: spec.Selection, mime, body: string, a: mem.Allocator) -> int {
	b := codec.open(spec.MAX_JSON, a)
	id_buf: [32]u8
	digest_buf, content_buf: [64]u8
	n: [24]u8
	codec.write(&b, "{\"state\":\"planned\",\"id\":")
	codec.quote(&b, intent.hex(p.id[:], id_buf[:]))
	codec.write(&b, ",\"confirm\":")
	codec.quote(&b, intent.hex(p.confirmation[:], digest_buf[:]))
	codec.write(&b, ",\"role\":")
	codec.quote(&b, spec.role_text(spec.get(s.id).role))
	codec.write(&b, ",\"target\":")
	codec.quote(&b, intent.text_view(&p.path))
	codec.write(&b, ",\"origin\":")
	codec.quote(&b, intent.text_view(&p.origin))
	codec.write(&b, ",\"expiresAt\":", strconv.write_int(n[:], i64(p.expires), 10))
	codec.write(&b, ",\"count\":", strconv.write_uint(n[:], u64(p.count), 10))
	if spec.get(s.id).role == .Writer {
		codec.write(&b, ",\"byteCount\":", strconv.write_uint(n[:], u64(p.input_size), 10))
		codec.write(&b, ",\"mimeType\":")
		codec.quote(&b, mime)
		codec.write(&b, ",\"contentDigest\":")
		codec.quote(&b, intent.hex(p.content[:], content_buf[:]))
		codec.write(&b, ",\"price\":\"unknown\"")
		if spec.is_batch(s.id) {
			codec.write(&b, ",\"destination\":")
			codec.quote(&b, s.gcs_output)
			codec.write(&b, ",\"protectionDeadline\":", strconv.write_int(n[:], i64(p.protect_until), 10))
			codec.write(&b, ",\"processorAccess\":\"owner provisions input read and destination write\"")
		}
	} else {
		codec.write(&b, ",\"setDigest\":")
		codec.quote(&b, intent.hex(p.request[:], digest_buf[:]))
		codec.write(&b, ",\"request\":", body)
	}
	codec.write(&b, "}\n")
	out, ok := codec.value(&b)
	if !ok {return 1}
	return ocr_output(work, out)
}

@(private)
OCR_Batch :: struct {
	input, read: OCR_Profile,
	input_opts, read_opts: OCR_Client_Options,
	scope: storage.Scope,
}

@(private)
ocr_batch_prepare :: proc(b: ^OCR_Batch, env: ^google.Env, work: ^OCR_Work, writer_profile: ^OCR_Profile, s: spec.Selection, until: i64, a: mem.Allocator) -> bool {
	if !ocr_inspect(&b.input, env, work, s.storage_account, {.Storage, .Reader}, a) ||
	   !ocr_inspect(&b.read, env, work, s.reader_account, {.Document_OCR, .Reader}, a) {return false}
	g, r := &b.input.policy, &b.read.policy
	if g.storage_grants != gcs.ALL || g.input_uri != s.gcs_input || g.output_uri != s.gcs_output ||
	   g.generation != s.generation || g.reader_account != s.reader_account || g.storage_account != writer_profile.account ||
	   r.api != s.version || r.project != s.project || r.location != s.location || r.origin != writer_profile.policy.origin ||
	   r.limits[.Operation_Get].bytes == 0 {return false}
	now := env.now(env.ctx)
	if now <= 0 || g.protection_seconds > u64(max(i64)-now) {return false}
	deadline := until
	if deadline == 0 {deadline = now + i64(g.protection_seconds)}
	if now >= deadline || deadline > now + i64(g.protection_seconds) {return false}
	input, input_ok := gcs.parse(s.gcs_input, false)
	output, output_ok := gcs.parse(s.gcs_output, true)
	if !input_ok || !output_ok || input.bucket == output.bucket && strings.has_prefix(input.key, output.key) {return false}
	b.scope = {
		input = input, output = output, generation = s.generation, mime = g.mime, protect_until = deadline,
		limits = {g.storage_limits[.Bucket].bytes, g.storage_limits[.Object].bytes,
		          g.storage_limits[.List].bytes, int(g.storage_limits[.List].pages), int(g.storage_limits[.List].count)},
	}
	b.input.until, b.read.until = deadline, deadline
	return true
}

@(private)
ocr_execute :: proc(selection: spec.Selection, home: string, work: ^OCR_Work) -> int {
	s := selection
	memory: codec.Scratch
	if !codec.scratch_open(&memory, 128*mem.Megabyte) {return 1}
	defer codec.scratch_close(&memory)
	a := codec.scratch_allocator(&memory)
	// Validate closed JSON operands before opening the account store.
	if spec.is_process(s.id) && s.mode != .Status {
		if _, ok := writer.process_options(s.body, a); !ok {return ocr_fail(work, "invalid_process_body", 2)}
	}
	if s.id == .Documents_Delete && s.mode != .Status {
		if _, _, ok := deleter.body(s.documents, spec.MAX_DELETE, a); !ok {return ocr_fail(work, "invalid_delete_set", 2)}
	}
	if spec.get(s.id).role == .Reader && s.id != .Operation_Get {
		if _, ok := reader.parameters(s, 100, a); !ok {return ocr_fail(work, "invalid_list_parameters", 2)}
	}
	root, root_status, _ := approot.open_explained(home, .App, false)
	if root_status != .Ready {return ocr_fail(work, "account_unavailable", 3)}
	defer posix.close(posix.FD(root))
	owner, owned := policy.owner_at(posix.FD(root))
	if !owned {return ocr_fail(work, "account_unavailable", 3)}
	root_buf: [approot.MAX_PATH]u8
	root_path, located := approot.locate(home, .App, root_buf[:])
	if !located {return ocr_fail(work, "account_unavailable", 3)}
	credentials, err := strings.concatenate({root_path, "/credentials"}, a)
	if err != nil {return 1}
	store, open_status := auth.open(credentials, false)
	if open_status != .Ok {return ocr_fail(work, "account_unavailable", 3)}
	defer auth.close(&store)
	oauth_options := OCR_Client_Options{hosts = {"oauth2.googleapis.com"}}
	oauth: transport.Client
	defer ocr_transport_close(&oauth_options)
	if !ocr_transport_open(&oauth, &oauth_options) {return 1}
	defer transport.client_close(&oauth)
	env := google.Env{store = &store, client = &oauth, policy_owner = owner, cancel = &service_cancel,
	                  deadline = time.tick_add(time.tick_now(), 30 * time.Second), now = ocr_now}
	when OCR_OFFLINE_FIXTURE {
		wait := 10 * time.Second
		n, valid := spec.decimal(os.get_env("NOKO_OCR_TEST_WAIT_MS", context.temp_allocator))
		if valid && n > 0 && n <= 30000 {wait = time.Duration(n) * time.Millisecond}
		env.deadline = time.tick_add(time.tick_now(), wait)
	}
	if work != nil {
		if time.tick_diff(work.deadline, env.deadline) > 0 {env.deadline = work.deadline}
		env.cancel = work.cancel
	}
	main_profile: OCR_Profile
	defer ocr_cleanup(&main_profile)
	row := spec.get(s.id)
	if !ocr_inspect(&main_profile, &env, work, s.account, ocr_need(row.role), a) ||
	   !policy.allows(main_profile.policy, s) {return ocr_fail(work, "account_or_policy_denied", 3)}
	limit := main_profile.policy.limits[s.id]
	opts: OCR_Client_Options
	defer ocr_transport_close(&opts)
	if s.mode == .Read {
		if s.all_pages && s.page_limit == 0 {s.page_limit = int(limit.pages)}
		if !ocr_connect(&main_profile, &opts) {return ocr_fail(work, "account_or_policy_denied", 3)}
		text, ok := reader.execute(&main_profile.conn, s, limit.bytes, limit.count, a)
		if !ok || !ocr_pinned(&main_profile) {return ocr_fail(work, "read_unavailable", 1)}
		return ocr_output(work, text)
	}
	dir := intent.open_at(posix.FD(root), s.mode == .Plan)
	if dir < 0 {return ocr_fail(work, "intent_unavailable", 1)}
	defer posix.close(dir)
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	if !intent.signing_key(dir, s.mode == .Plan, &key) {return ocr_fail(work, "intent_unavailable", 1)}
	return ocr_effect(&main_profile, s, dir, &key, &opts, a)
}

@(private)
ocr_effect :: proc(profile: ^OCR_Profile, selection: spec.Selection, dir: posix.FD, key: ^intent.Key, opts: ^OCR_Client_Options, a: mem.Allocator) -> int {
	s := selection
	env, work := profile.env, profile.work
	limit := profile.policy.limits[s.id]
	now := env.now(env.ctx)
	if now <= 0 || now > max(i64)-intent.TTL {return 1}
	p := intent.Plan{
		schema = 1, operation = s.id, api = s.version, issued = i64be(now), expires = i64be(now + intent.TTL),
		owner_uid = u64be(env.policy_owner.uid), owner_device = u64be(env.policy_owner.device), owner_inode = u64be(env.policy_owner.inode),
		writer = intent.ref(profile.binding),
	}
	if work != nil {p.workflow = work.binding}
	if !intent.text_set(&p.account, s.account) || !intent.text_set(&p.origin, profile.policy.origin) {return 1}
	previous: intent.Plan
	if s.mode != .Plan {
		if !intent.unhex(s.intent, p.id[:]) || !intent.load_plan(dir, p.id, key, &previous) ||
		   previous.operation != p.operation || previous.api != p.api || previous.account != p.account ||
		   previous.origin != p.origin || previous.writer != p.writer ||
		   s.mode != .Status && previous.workflow != p.workflow ||
		   previous.owner_uid != p.owner_uid || previous.owner_device != p.owner_device ||
		   previous.owner_inode != p.owner_inode || now < i64(previous.issued) {return ocr_fail(work, "intent_binding_mismatch", 3)}
		p.issued, p.expires = previous.issued, previous.expires
		if s.mode == .Apply {
			supplied: intent.Digest
			present, _ := intent.consumed(dir, &previous, key)
			if present || now >= i64(p.expires) || !intent.unhex(s.confirmation, supplied[:]) ||
			   !intent.equal(supplied, previous.confirmation) {return ocr_fail(work, "intent_unavailable", 1)}
			profile.until, profile.since = i64(p.expires), i64(p.issued)
		}
	} else {
		crypto.rand_bytes(p.id[:])
		if p.id == {} {return 1}
	}
	batch: OCR_Batch
	defer ocr_transport_close(&batch.input_opts)
	defer ocr_transport_close(&batch.read_opts)
	defer ocr_cleanup(&batch.input)
	defer ocr_cleanup(&batch.read)
	if s.mode == .Status {return ocr_status(profile, s, dir, key, &previous, &batch, a)}
	endpoint, built := codec.path(s, a)
	if !built || !intent.text_set(&p.path, endpoint) {return ocr_fail(work, "invalid_target", 2)}
	body: string
	mime := s.mime
	if spec.is_process(s.id) {
		raw, stamp, read := policy.read_file(s.file, min(int(limit.bytes), spec.MAX_FILE), context.allocator)
		if !read {return ocr_fail(work, "input_unavailable", 2)}
		defer {
			mem.zero_explicit(raw_data(raw), len(raw))
			delete(raw)
		}
		p.content, p.input_size, p.count = intent.sha(string(raw)), u64be(len(raw)), 1
		p.file_identity = {u64be(stamp.device), u64be(stamp.inode), u64be(stamp.parent_device), u64be(stamp.parent_inode)}
		body, built = writer.process_body(s.body, raw, s.mime, a)
	} else if spec.is_batch(s.id) {
		if !ocr_batch_prepare(&batch, env, work, profile, s, i64(previous.protect_until), a) {
			return ocr_fail(work, "batch_policy_denied", 3)
		}
		p.reader, p.storage = intent.ref(batch.read.binding), intent.ref(batch.input.binding)
		p.protect_until = i64be(batch.scope.protect_until)
		if s.mode == .Apply && (p.reader != previous.reader || p.storage != previous.storage) {
			return ocr_fail(work, "intent_binding_mismatch", 3)
		}
		if !ocr_connect(&batch.input, &batch.input_opts) {return ocr_fail(work, "storage_authority_denied", 3)}
		if !ocr_connect(&batch.read, &batch.read_opts) {return ocr_fail(work, "reader_policy_denied", 3)}
		facts, protected := storage.input_facts(&batch.input.conn, batch.scope, env.now(env.ctx), a)
		if !protected || facts.object.size > limit.bytes {return ocr_fail(work, "batch_input_unprotected", 1)}
		if _, empty := storage.list(&batch.input.conn, batch.scope, batch.scope.output.key, true, a); !empty {
			return ocr_fail(work, "batch_output_unavailable", 1)
		}
		p.content, p.input_size, p.count = intent.Digest(facts.content), u64be(facts.object.size), 1
		p.observed = poll.fingerprint(facts, a)
		if p.observed == {} {return 1}
		mime = batch.scope.mime
		body, built = writer.batch_body(s.gcs_input, s.gcs_output, mime, a)
	} else if s.id == .Documents_Delete {
		count: int
		body, count, built = deleter.body(s.documents, limit.count, a)
		if s.reader_account != "" {
			if !ocr_read_link(&batch.read, profile, s, a) || !ocr_connect(&batch.read, &batch.read_opts) {
				return ocr_fail(work, "reader_policy_denied", 3)
			}
			p.reader = intent.ref(batch.read.binding)
		}
		p.count = u16be(count)
		if u64(len(body)) > limit.bytes {built = false}
	}
	if !built || body == "" {return ocr_fail(work, "invalid_request_body", 2)}
	p.request = intent.sha(body)
	if s.mode == .Plan {
		if !ocr_pinned(profile) || profile.summary.expires_at <= env.now(env.ctx) ||
		   p.reader != {} && !ocr_pinned(&batch.read) || p.storage != {} && !ocr_pinned(&batch.input) ||
		   !intent.save_plan(dir, &p, key) {return ocr_fail(work, "plan_unavailable", 1)}
		return ocr_preview(work, &p, s, mime, body, a)
	}
	if !intent.equal(intent.sign(&p, key), previous.confirmation) {
		return ocr_fail(work, "intent_inputs_changed", 1)
	}
	if !ocr_connect(profile, opts) {return ocr_fail(work, "account_or_policy_denied", 3)}
	if spec.is_batch(s.id) {
		if !ocr_pinned(&batch.read) || !ocr_pinned(&batch.input) ||
		   (env.now(env.ctx) >= batch.scope.protect_until) {return ocr_fail(work, "batch_authority_changed", 3)}
		if _, empty := storage.list(&batch.input.conn, batch.scope, batch.scope.output.key, true, a); !empty {
			return ocr_fail(work, "batch_output_unavailable", 1)
		}
		if !intent.reserve_prefix(dir, &previous, s.gcs_output) {
			return ocr_fail(work, "batch_output_unavailable", 1)
		}
	}
	execution := work.ticket if work != nil else intent.Digest{}
	if !ocr_pinned(profile) || !intent.consume(dir, &previous, key, execution) {return ocr_fail(work, "intent_unavailable", 1)}
	return ocr_dispatch(profile, s, &batch, dir, key, &previous, body, a)
}

@(private)
OCR_Launch :: struct {profile: ^OCR_Profile, batch: ^OCR_Batch, verify_batch: bool}

@(private)
ocr_launch_live :: proc(ctx: rawptr) -> bool {
	launch := (^OCR_Launch)(ctx)
	return ocr_pinned(launch.profile) &&
	       (launch.batch.read.env == nil || ocr_pinned(&launch.batch.read)) &&
	       (!launch.verify_batch || ocr_pinned(&launch.batch.input) && ocr_pinned(&launch.batch.read))
}

@(private)
ocr_dispatch :: proc(profile: ^OCR_Profile, s: spec.Selection, batch: ^OCR_Batch, dir: posix.FD, key: ^intent.Key, p: ^intent.Plan, body: string, a: mem.Allocator) -> int {
	work := profile.work
	launch := OCR_Launch{profile, batch, spec.is_batch(s.id)}
	profile.conn.admission = {&launch, ocr_launch_live}
	defer profile.conn.admission = {profile, ocr_pinned}
	response: transport.Response
	fault: transport.Failure
	if s.id == .Documents_Delete {
		response, fault = deleter.execute(&profile.conn, s, body, profile.policy.limits[s.id].bytes, a)
	} else {
		response, fault = writer.execute(&profile.conn, s, body, profile.policy.limits[s.id].bytes, a)
	}
	defer transport.response_destroy(&response)
	state := intent.State.Unknown
	op, text := "", ""
	if fault.code != .None {
		if fault.delivery == .Not_Sent {state = .Not_Sent}
	} else if ocr_launch_live(&launch) {
		switch response.status {
		case 200, 201, 202:
			if spec.is_process(s.id) {
				if response.status != 200 {break}
				out, valid := result.process_response(string(response.body), int(profile.policy.limits[s.id].bytes), a)
				if valid && codec.clean(&profile.conn, out, a) {state, text = .Succeeded, out}
			} else {
				operation, decoded := poll.decode(string(response.body), s.version, s.project, s.location, "", a)
				if decoded && codec.clean(&profile.conn, operation.name, a) {
					op = operation.name
					state = .Failed if operation.state == .Failed else .Pending
					if operation.state == .Succeeded && s.id == .Documents_Delete {
						state = deleter.completed(operation.metadata, operation.response, p.request, int(p.count), a)
					}
				}
			}
		case 401, 403: state = .Authentication
		case 400, 404, 409, 412, 422, 429: state = .Rejected
		}
	}
	// Expiry restricts launch. Post-launch publication still requires the same
	// live authority, with the operation receipt kept if stdout subsequently fails.
	profile.since, profile.until = 0, 0
	if state != .Unknown && ocr_launch_live(&launch) && intent.save_receipt(dir, p, key, state, op) {
		if state == .Succeeded && text != "" {
			if !ocr_launch_live(&launch) {return ocr_fail(work, "result_unavailable", 1)}
			return ocr_output(work, text)
		}
		return ocr_dump_state(work, state, op, a)
	}
	return ocr_dump_state(work, .Unknown, "", a)
}

@(private)
ocr_status :: proc(profile: ^OCR_Profile, selection: spec.Selection, dir: posix.FD, key: ^intent.Key, p: ^intent.Plan, batch: ^OCR_Batch, a: mem.Allocator) -> int {
	s := selection
	env, work := profile.env, profile.work
	receipt, exists := intent.load_receipt(dir, p, key)
	if !exists {
		present, _ := intent.consumed(dir, p, key)
		if !present {return ocr_fail(work, "intent_not_applied", 1)}
		return ocr_dump_state(work, .Unknown, "", a)
	}
	if !ocr_pinned(profile) || profile.summary.expires_at <= env.now(env.ctx) {return ocr_fail(work, "account_or_policy_denied", 3)}
	op := intent.text_view(&receipt.operation)
	if receipt.state != .Pending {return ocr_dump_state(work, receipt.state, op, a)}
	if s.id == .Documents_Delete {
		if p.reader == {} {return ocr_dump_state(work, .Pending, op, a)}
		return ocr_delete_status(profile, s, dir, key, p, op, batch, a)
	}
	if !spec.is_batch(s.id) {return ocr_dump_state(work, receipt.state, op, a)}
	approved := profile.policy
	s.project, s.location = approved.project, approved.location
	s.gcs_input, s.gcs_output, s.generation = approved.input_uri, approved.output_uri, approved.generation
	s.storage_account, s.reader_account = approved.storage_account, approved.reader_account
	if !ocr_batch_prepare(batch, env, work, profile, s, i64(p.protect_until), a) ||
	   intent.ref(batch.read.binding) != p.reader || intent.ref(batch.input.binding) != p.storage ||
	   !ocr_connect(&batch.read, &batch.read_opts) || !ocr_connect(&batch.input, &batch.input_opts) {
		return ocr_dump_state(work, .Pending, op, a)
	}
	reconciled := poll.batch(&batch.read.conn, &batch.input.conn, s, op, batch.scope, p.content, p.observed,
	                         batch.read.policy.limits[.Operation_Get].bytes, profile.policy.limits[s.id].bytes,
	                         {env.now, env.ctx, 500*time.Millisecond}, a)
	if reconciled.state != .Pending {
		if !ocr_pinned(profile) || !ocr_pinned(&batch.read) || !ocr_pinned(&batch.input) ||
		   !intent.save_receipt(dir, p, key, reconciled.state, op) {
			return ocr_dump_state(work, .Unknown, "", a)
		}
		if reconciled.state == .Succeeded && ocr_pinned(profile) && ocr_pinned(&batch.input) && ocr_pinned(&batch.read) {
			return ocr_output(work, reconciled.output)
		}
	}
	return ocr_dump_state(work, reconciled.state, op, a)
}

@(private)
ocr_read_link :: proc(secondary, primary: ^OCR_Profile, s: spec.Selection, a: mem.Allocator) -> bool {
	if !ocr_inspect(secondary, primary.env, primary.work, s.reader_account, {.Document_OCR, .Reader}, a) {return false}
	p := &secondary.policy
	return p.api == s.version && p.project == s.project && p.location == s.location &&
	       p.origin == primary.policy.origin && p.limits[.Operation_Get].bytes > 0
}

@(private)
ocr_delete_status :: proc(profile: ^OCR_Profile, selection: spec.Selection, dir: posix.FD, key: ^intent.Key,
                          p: ^intent.Plan, name: string, batch: ^OCR_Batch, a: mem.Allocator) -> int {
	s := selection
	s.project, s.location, s.reader_account = profile.policy.project, profile.policy.location, profile.policy.reader_account
	pending := intent.State.Pending
	work := profile.work
	if !ocr_read_link(&batch.read, profile, s, a) || intent.ref(batch.read.binding) != p.reader ||
	   !ocr_connect(&batch.read, &batch.read_opts) {return ocr_dump_state(work, pending, name, a)}
	conn := &batch.read.conn
	target, path_ok := codec.path({id = .Operation_Get, version = s.version, project = s.project, location = s.location,
	                               operation_id = name[strings.last_index_byte(name, '/')+1:]}, a)
	if !path_ok {return ocr_dump_state(work, pending, name, a)}
	response, failure := codec.send(conn, target, "", false, batch.read.policy.limits[.Operation_Get].bytes, a)
	defer transport.response_destroy(&response)
	if failure.code != .None || response.status != 200 || !ocr_pinned(&batch.read) {return ocr_dump_state(work, pending, name, a)}
	op, matched := poll.decode(string(response.body), s.version, s.project, s.location, name, a)
	if !matched {return ocr_dump_state(work, pending, name, a)}
	state := op.state
	if state == .Succeeded {state = deleter.completed(op.metadata, op.response, p.request, int(p.count), a)}
	if state == .Unknown || state == .Pending {return ocr_dump_state(work, pending, name, a)}
	if !ocr_pinned(profile) || !ocr_pinned(&batch.read) || !intent.save_receipt(dir, p, key, state, name) {
		return ocr_dump_state(work, .Unknown, "", a)
	}
	return ocr_dump_state(work, state, name, a)
}

// Family entry for the catalog owner after it validates the active snapshot
// and selects the typed OCR node. Preview and dispatch share ocr_execute.
@(private)
ocr_workflow_plan :: proc(view: fp.DocumentOCR_View, preview: rh.Native_Connector_Preview, live: transport.Live_Admission) -> int {
	s := view.selection
	digest, valid := rh.documentocr_preview_digest(preview)
	if !valid || live.allowed == nil || !live.allowed(live.ctx) ||
	   spec.get(s.id).role == .Reader || s.mode != .Plan {return 2}
	output, err := make([]u8, spec.MAX_JSON)
	if err != nil {return 1}
	defer {
		mem.zero_explicit(raw_data(output), len(output))
		delete(output)
	}
	work := OCR_Work{binding = intent.Digest(digest), deadline = time.tick_add(time.tick_now(), 30*time.Second),
	                 cancel = &service_cancel, live = live, output = output}
	code := ocr_execute(s, os.get_env("HOME", context.temp_allocator), &work)
	if code != 0 || work.size <= 0 {return ocr_error("workflow_preview_unavailable", 1)}
	return help_write(string(output[:work.size]))
}

@(private)
ocr_workflow_dispatch :: proc(_: rawptr, job: ^rh.DocumentOCR_Work, output: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if job == nil || job.dispatch == nil || job.dispatch.cancel == nil || !rh.documentocr_grant(job.view, job.grant) {
		return 0, .Refused
	}
	s := job.view.selection
	if spec.get(s.id).role != .Reader {
		if job.preview == {} || job.ticket == {} {return 0, .Refused}
		s.mode, s.intent, s.confirmation = .Apply, job.grant.apply, job.grant.confirmation
	}
	d := job.dispatch
	work := OCR_Work{binding = intent.Digest(job.preview), ticket = intent.Digest(job.ticket),
	                 deadline = d.deadline, cancel = (^transport.Cancel)(d.cancel),
	                 live = {d.live_ctx, d.live}, output = output}
	context.allocator = allocator
	code := ocr_execute(s, os.get_env("HOME", context.temp_allocator), &work)
	switch code {
	case 0: if work.size > 0 {return work.size, .Ok}
	case 4, 5: return 0, .Lost
	case 130: return 0, .Stopped
	}
	return 0, .Failed
}

// Reopens the exact workflow preview before its authorization is sealed into
// a run. The physical dispatch independently reconstructs the request.
@(private)
ocr_workflow_approval :: proc(view: fp.DocumentOCR_View, grant: ^rh.DocumentOCR_Grant,
                              preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	if !rh.documentocr_grant(view, grant) || spec.get(view.selection.id).role == .Reader {return {}, false}
	digest, built := rh.documentocr_preview_digest(preview)
	if !built {return {}, false}
	id: intent.ID
	confirmation: intent.Digest
	if !intent.unhex(grant.apply, id[:]) || !intent.unhex(grant.confirmation, confirmation[:]) {return {}, false}
	home := os.get_env("HOME", context.temp_allocator)
	app, opened := approot.open(home, .App, false)
	if opened != .Ready {return {}, false}
	defer posix.close(posix.FD(app))
	owner, valid := policy.owner_at(posix.FD(app))
	if !valid {return {}, false}
	dir := intent.open_at(posix.FD(app), false)
	if dir < 0 {return {}, false}
	defer posix.close(dir)
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	p: intent.Plan
	s := view.selection
	if !intent.signing_key(dir, false, &key) || !intent.load_plan(dir, id, &key, &p) ||
	   p.operation != s.id || p.api != s.version || intent.text_view(&p.account) != s.account ||
	   p.workflow != intent.Digest(digest) || !intent.equal(p.confirmation, confirmation) ||
	   p.owner_uid != u64be(owner.uid) || p.owner_device != u64be(owner.device) ||
	   p.owner_inode != u64be(owner.inode) {return {}, false}
	present, _ := intent.consumed(dir, &p, &key)
	now := ocr_now(nil)
	if fresh && (present || now < i64(p.issued) || now >= i64(p.expires)) {return {}, false}
	return ([32]u8)(p.confirmation), true
}
