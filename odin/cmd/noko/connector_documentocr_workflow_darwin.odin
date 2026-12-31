package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "../../approot"
import "../../catalog"
import "../../catalog/clispec"
import auth "../../connectors/auth"
import codec "../../connectors/documentocr/codec"
import intent "../../connectors/documentocr/intent"
import policy "../../connectors/documentocr/policy"
import spec "../../connectors/documentocr/spec"
import gcs "../../connectors/gcsreader/spec"
import google "../../connectors/google"
import transport "../../connectors/transport"
import fp "../../flowplan"
import "../../flowrun"
import "../../operator"
import rh "../../runhost"

@(private)
ocr_service_help :: proc(args: []string) -> (int, bool) {
	if len(args) == 2 && args[0] == "--help" && args[1] == "--operations" {
		flowrun.native_ignore_sigpipe()
		for i in 0..<operator.service_count() {
			entry, found := operator.service_at(i)
			if !found {return 1, true}
			if !strings.has_prefix(entry.id, "noko.connector." + spec.FAMILY + ".") {continue}
			if help_write(entry.id) != 0 || help_write("\n") != 0 ||
			   help_write(entry.syntax) != 0 || help_write("\n") != 0 {return 1, true}
		}
		return 0, true
	}
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operation" {
		flowrun.native_ignore_sigpipe()
		row := spec.resolve(.V1beta3, args[0])
		if row.id == .Invalid || args[0] != row.operation {return ocr_error("invalid_arguments", 2), true}
		id, err := strings.concatenate({"noko.connector." + spec.FAMILY + ".", row.operation}, context.temp_allocator)
		if err != nil {return 1, true}
		buffer: [8192]u8
		text, fits := operator.render_service(id, buffer[:])
		if !fits {return 1, true}
		return help_write(string(text)), true
	}
	return 0, false
}

@(private)
OCR_Snapshot_Options :: struct {
	snapshot, step: string,
	grant: rh.DocumentOCR_Grant,
}

// Snapshot options name rights and a selected step. The checked node supplies
// every operand. Standalone invocations keep their existing parser.
@(private)
ocr_snapshot_command :: proc(args: []string) -> (int, bool) {
	snapshot := false
	for arg in args {
		if arg == "--snapshot" || arg == "--step" {snapshot = true; break}
	}
	if !snapshot {return 0, false}
	sel, parsed := ocr_snapshot_options(args)
	if !parsed {return ocr_error("invalid_arguments", 2), true}
	flowrun.native_ignore_sigpipe()
	posix.signal(.SIGINT, service_stop)
	posix.signal(.SIGTERM, service_stop)
	// lifetime: selection and argv are borrowed by the synchronous visitor.
	return with_service_step(sel.snapshot, sel.step, &sel, ocr_snapshot_visit), true
}

@(private)
ocr_snapshot_options :: proc(args: []string) -> (OCR_Snapshot_Options, bool) {
	if len(args) == 0 {return {}, false}
	sel := OCR_Snapshot_Options{grant = {version = .V1}}
	canonical: string
	planned, has_version: bool
	for i := 1; i < len(args); i += 1 {
		flag := args[i]
		switch flag {
		case "--plan":
			if planned {return {}, false}
			planned = true
			continue
		case "--allow-paid":
			if sel.grant.paid {return {}, false}
			sel.grant.paid = true
			continue
		}
		i += 1
		if i >= len(args) || args[i] == "" || strings.has_prefix(args[i], "--") {return {}, false}
		value := args[i]
		entry: ^string
		switch flag {
		case "--snapshot": entry = &sel.snapshot
		case "--step": entry = &sel.step
		case "--account": entry = &sel.grant.account
		case "--grant": entry = &canonical
		case "--ocr-reader": entry = &sel.grant.reader_account
		case "--reader-grant": entry = &sel.grant.reader_grant
		case "--storage-account": entry = &sel.grant.storage_account
		case "--version":
			if has_version {return {}, false}
			has_version = true
			sel.grant.version = spec.version_parse(value)
			if sel.grant.version == .Invalid {return {}, false}
			continue
		case "--storage-grant":
			for name, slot in gcs.NAMES {
				if value == name {entry = &sel.grant.storage_grants[int(slot)]; break}
			}
		}
		if entry == nil || entry^ != "" {return {}, false}
		entry^ = value
	}
	row := spec.resolve(sel.grant.version, args[0])
	if !planned || row.id == .Invalid || row.role == .Reader || canonical != row.operation ||
	   !spec.account_valid(sel.grant.account) || sel.grant.paid != (row.role == .Writer) ||
	   sel.snapshot == "" || sel.step == "" {return {}, false}
	sel.grant.operation = row.id
	return sel, true
}

@(private)
ocr_snapshot_visit :: proc(ctx: rawptr, pinned: rh.Native_Connector_Preview, op: fp.Native_Op, typed: fp.Native_View) -> int {
	view, ok := typed.(fp.DocumentOCR_View)
	grant := &(^OCR_Snapshot_Options)(ctx).grant
	if op != .DocumentOCR || !ok || !rh.documentocr_rights(view, grant) {
		return ocr_error("snapshot_operation_or_rights_mismatch", 3)
	}
	home := os.get_env("HOME", context.temp_allocator)
	owner, bound := ocr_preview_owner(home)
	if !bound {return ocr_error("account_unavailable", 3)}
	live := OCR_Preview_Live{coord = pinned.snapshot, deadline = time.tick_add(time.tick_now(), 30*time.Second),
	                        home = home, owner = owner}
	// lifetime: the synchronous connector joins its HTTP guards before this
	// preview state and the borrowed catalog coordinate go out of scope.
	return ocr_workflow_plan(view, pinned, {&live, ocr_preview_live})
}

@(private)
OCR_Preview_Live :: struct {
	coord: rh.Catalog_Coord,
	deadline: time.Tick,
	home: string,
	owner: policy.Owner,
	head_lock: sync.Mutex,
}

@(private)
ocr_preview_owner :: proc(home: string) -> (policy.Owner, bool) {
	root, opened := approot.open(home, .App, false)
	if opened != .Ready {return {}, false}
	owner, found := policy.owner_at(posix.FD(root))
	closed := posix.close(posix.FD(root))
	return owner, found && closed == .OK
}

@(private)
ocr_preview_live :: proc(ctx: rawptr) -> bool {
	live := (^OCR_Preview_Live)(ctx)
	if transport.cancelled(&service_cancel) || time.tick_diff(time.tick_now(), live.deadline) <= 0 {return false}
	// The deadline guard and the request thread can both enter here.
	// Catalog open takes nonblocking exclusive locks on separate descriptors.
	// Serialize this preview's reads so they cannot refuse each other.
	sync.mutex_lock(&live.head_lock)
	defer sync.mutex_unlock(&live.head_lock)
	if transport.cancelled(&service_cancel) || time.tick_diff(time.tick_now(), live.deadline) <= 0 {return false}
	owner_now, owned := ocr_preview_owner(live.home)
	if !owned || owner_now != live.owner {return false}
	root, bound := catalog_read_root()
	if !bound {return false}
	coord := live.coord
	state := Catalog_Run_State{
		root = root,
		expected = catalog.Snapshot{authority = coord.authority, id = coord.id, sequence = coord.sequence},
	}
	// Check the active head under the same local catalog reader as selection.
	// The coordinate identifies an immutable revision.
	rights := clispec.rights_of(.Export)
	caller := catalog.Caller{principal = rh.NATIVE_CATALOG_OWNER, read = rights.read, source = rights.source}
	a := context.allocator
	owner, opened := catalog.open(root, .Existing, a)
	status := rh.Catalog_Status.Io
	if opened == .None {
		state.owner = owner
		owner = {}
		status = catalog_run_current_head(&state.owner, caller, state.expected, a)
		if !catalog_run_close_owner(&state) {status = .Io}
	}
	if state.retained {return false}
	closed := catalog_close_root_checked(root)
	return status == .Ok && closed && !transport.cancelled(&service_cancel) &&
	       time.tick_diff(time.tick_now(), live.deadline) > 0
}

@(private)
ocr_workflow_plan :: proc(view: fp.DocumentOCR_View, preview: rh.Native_Connector_Preview, live: transport.Live_Admission) -> int {
	s := view.selection
	digest, valid := rh.documentocr_preview_digest(preview)
	if !valid || live.allowed == nil || !live.allowed(live.ctx) ||
	   spec.get(s.id).role == .Reader || s.mode != .Plan {return ocr_error("snapshot_unavailable", 3)}
	output, err := make([]u8, spec.MAX_JSON)
	if err != nil {return 1}
	defer {
		mem.zero_explicit(raw_data(output), len(output))
		delete(output)
	}
	work := OCR_Work{binding = intent.Digest(digest), deadline = time.tick_add(time.tick_now(), 30*time.Second),
	                 cancel = &service_cancel, live = live, output = output}
	code := ocr_execute(s, os.get_env("HOME", context.temp_allocator), &work)
	if code != 0 || work.size <= 0 {return ocr_error("workflow_preview_unavailable", code if code != 0 else 1)}
	return help_write(string(output[:work.size]))
}

@(private)
ocr_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if dispatch == nil || dispatch.grant == nil || dispatch.op != .DocumentOCR {return 0, .Refused}
	view, typed := dispatch.view.(fp.DocumentOCR_View)
	grant, authorized := dispatch.grant.service.(rh.DocumentOCR_Grant)
	if !typed || !authorized || grant.input_read != "" {return 0, .Refused}
	return rh.documentocr_work({invoke = ocr_workflow_dispatch}, view, &grant, dispatch, out, allocator)
}

@(private)
ocr_workflow_dispatch :: proc(_: rawptr, job: ^rh.DocumentOCR_Work, output: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if job == nil || job.dispatch == nil || job.dispatch.cancel == nil || job.preview == {} || job.ticket == {} ||
	   !rh.documentocr_grant(job.view, job.grant) {return 0, .Refused}
	s := job.view.selection
	if spec.get(s.id).role != .Reader {
		s.mode, s.intent, s.confirmation = .Apply, job.grant.apply, job.grant.confirmation
	}
	d := job.dispatch
	work := OCR_Work{binding = intent.Digest(job.preview), ticket = intent.Digest(job.ticket),
	                 deadline = d.deadline, cancel = (^transport.Cancel)(d.cancel),
	                 live = {d.live_ctx, d.live}, active = {d.live_ctx, d.active}, output = output}
	context.allocator = allocator
	code := ocr_execute(s, os.get_env("HOME", context.temp_allocator), &work)
	if code == 0 && work.size > 0 {return work.size, .Ok}
	// The signed pending receipt retains the operation name. A missing
	// receipt after the exclusive claim records uncertain delivery.
	if work.claimed || code == 4 || code == 5 {return 0, .Lost}
	if !ocr_work_active(&work) {return 0, .Stopped}
	if work.refused {return 0, .Refused}
	return 0, .Failed
}

@(private)
ocr_workflow_bind :: proc(view: fp.DocumentOCR_View, grant: ^rh.DocumentOCR_Grant,
                          preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	return ocr_workflow_identity(view, grant, preview, fresh)
}

// Reopen the approved intent without retrieving a bearer token. The caller
// uses its confirmation as one component of the live identity.
@(private)
ocr_workflow_approval :: proc(view: fp.DocumentOCR_View, grant: ^rh.DocumentOCR_Grant,
                              preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	if !rh.documentocr_grant(view, grant) || spec.get(view.selection.id).role == .Reader {return {}, false}
	digest, built := rh.documentocr_preview_digest(preview)
	if !built {return {}, false}
	home := os.get_env("HOME", context.temp_allocator)
	app, opened := approot.open(home, .App, false)
	if opened != .Ready {return {}, false}
	owner, valid := policy.owner_at(posix.FD(app))
	p: intent.Plan
	accepted := valid && ocr_approval_at(posix.FD(app), owner, view.selection, grant, digest, fresh, &p)
	closed := posix.close(posix.FD(app))
	if !accepted || closed != .OK {return {}, false}
	return ([32]u8)(p.confirmation), true
}

@(private)
ocr_approval_at :: proc(root: posix.FD, owner: policy.Owner, s: spec.Selection, grant: ^rh.DocumentOCR_Grant,
                        preview: [32]u8, fresh: bool, approved: ^intent.Plan) -> bool {
	id: intent.ID
	confirmation: intent.Digest
	if !intent.unhex(grant.apply, id[:]) || !intent.unhex(grant.confirmation, confirmation[:]) {return false}
	dir := intent.open_at(root, false)
	if dir < 0 {return false}
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	p: intent.Plan
	verified := intent.signing_key(dir, false, &key) && intent.load_plan(dir, id, &key, &p) &&
	            p.operation == s.id && p.api == s.version && intent.text_view(&p.account) == s.account &&
	            p.workflow == intent.Digest(preview) && intent.equal(p.confirmation, confirmation) &&
	            p.owner_uid == u64be(owner.uid) && p.owner_device == u64be(owner.device) &&
	            p.owner_inode == u64be(owner.inode)
	usable := false
	if verified {
		present, valid_claim := intent.consumed(dir, &p, &key)
		usable = !present || !fresh && valid_claim
	}
	closed := posix.close(dir)
	now := ocr_now(nil)
	if !usable || closed != .OK || now < i64(p.issued) || fresh && now >= i64(p.expires) {return false}
	approved^ = p
	return true
}

@(private)
ocr_workflow_identity :: proc(view: fp.DocumentOCR_View, grant: ^rh.DocumentOCR_Grant,
                              preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	if !rh.documentocr_grant(view, grant) || grant.input_read != "" {return {}, false}
	pinned, built := rh.documentocr_preview_digest(preview)
	if !built {return {}, false}
	scratch: codec.Scratch
	if !codec.scratch_open(&scratch, 8*mem.Megabyte) {return {}, false}
	defer codec.scratch_close(&scratch)
	a := codec.scratch_allocator(&scratch)
	context.temp_allocator = a
	home := os.get_env("HOME", a)
	root, opened := approot.open(home, .App, false)
	if opened != .Ready {return {}, false}
	defer posix.close(posix.FD(root))
	owner, owned := policy.owner_at(posix.FD(root))
	if !owned {return {}, false}
	account_store, available := ocr_auth_open(home, a)
	if !available {return {}, false}
	defer auth.close(&account_store)
	env := google.Env{store = &account_store, policy_owner = owner, now = ocr_now,
	                  deadline = time.tick_add(time.tick_now(), 30*time.Second)}
	s := view.selection
	row := spec.get(s.id)
	main_profile: OCR_Profile
	batch: OCR_Batch
	defer ocr_cleanup(&main_profile)
	defer ocr_cleanup(&batch.input)
	defer ocr_cleanup(&batch.read)
	if !ocr_inspect(&main_profile, &env, nil, s.account, ocr_need(row.role), a) ||
	   !policy.allows(main_profile.policy, s) {return {}, false}
	rights := grant^
	if spec.is_process(s.id) {rights.input_read = main_profile.policy.file}

	path, path_ok := codec.path(s, a)
	if !path_ok {return {}, false}
	approval: [32]u8
	reader_ref, storage_ref: intent.Reference
	if row.role != .Reader {
		plan: intent.Plan
		if !ocr_approval_at(posix.FD(root), owner, s, grant, pinned, fresh, &plan) ||
		   intent.text_view(&plan.path) != path ||
		   intent.text_view(&plan.origin) != main_profile.policy.origin || plan.writer != intent.ref(main_profile.binding) {
			return {}, false
		}
		approval = ([32]u8)(plan.confirmation)
		if spec.is_batch(s.id) {
			// An expired processing window cannot launch. It can still
			// identify the original run under the same indexed profiles.
			until := i64(plan.protect_until) if fresh else 0
			if !ocr_batch_prepare(&batch, &env, nil, &main_profile, s, until, a) {return {}, false}
			reader_ref, storage_ref = intent.ref(batch.read.binding), intent.ref(batch.input.binding)
		} else if s.reader_account != "" {
			if !ocr_read_link(&batch.read, &main_profile, s, a) {return {}, false}
			reader_ref = intent.ref(batch.read.binding)
		}
		if reader_ref != plan.reader || storage_ref != plan.storage {return {}, false}
	}
	if !ocr_pinned(&main_profile) || reader_ref != {} && !ocr_pinned(&batch.read) ||
	   storage_ref != {} && !ocr_pinned(&batch.input) {return {}, false}

	h: sha2.Context_256
	sha2.init_256(&h)
	for text in ([?]string{
		"noko/document-ocr/workflow-binding/v1", row.operation, spec.version_text(s.version), s.account,
		main_profile.policy.origin, path, s.page_token, s.body, s.documents, rights.input_read, s.mime,
		s.gcs_input, s.gcs_output, rights.reader_account, rights.reader_grant, rights.storage_account,
		rights.storage_grants[0], rights.storage_grants[1], rights.storage_grants[2], rights.apply,
	}) {ocr_identity_frame(&h, text)}
	for n in ([?]u64{owner.uid, owner.device, owner.inode, u64(s.page_size), u64(s.page_limit),
	                 u64(s.all_pages), s.generation, u64(rights.paid)}) {ocr_identity_number(&h, n)}
	main_ref := intent.ref(main_profile.binding)
	for ref in ([3]^intent.Reference{&main_ref, &reader_ref, &storage_ref}) {
		sha2.update(&h, ref.login[:])
		ocr_identity_number(&h, u64(ref.generation))
		sha2.update(&h, ref.policy[:])
	}
	sha2.update(&h, pinned[:])
	sha2.update(&h, approval[:])
	id: [32]u8
	sha2.final(&h, id[:])
	return id, id != {}
}

@(private)
ocr_identity_frame :: proc(h: ^sha2.Context_256, text: string) {
	ocr_identity_number(h, u64(len(text)))
	sha2.update(h, transmute([]u8)text)
}

@(private)
ocr_identity_number :: proc(h: ^sha2.Context_256, value: u64) {
	encoded := u64be(value)
	sha2.update(h, (cast(^[8]u8)&encoded)[:])
}
