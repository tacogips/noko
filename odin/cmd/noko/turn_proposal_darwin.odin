#+build darwin
package main

import approot "../../approot"
import catalog "../../catalog"
import delegate "../../delegate"
import dstore "../../delegate/store"
import flowrun "../../flowrun"
import tp "../../topics"
import topiccli "../../topiccli"
import topics "../../topics/store"
import turn "../../turnproposal"
import wb "../../workboard"
import board "../../workboard/store"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:time"

TURN_USAGE :: "usage: noko send --turn-proposal preview S -- MESSAGE --local --topic TOPIC [SEND OPTIONS]\n" +
	"       noko send --turn-proposal show --store BOARD --proposal ID\n" +
	"       noko send --turn-proposal confirm|dismiss|continue S --proposal ID --review DIGEST\n" +
	"       S: --store BOARD --topic TOPIC --task ID --expected VERSION --if-revision REVISION\n" +
	"          --profile local --target local --operation noko.turn.VERB --write\n"

Turn_Verb :: enum {Invalid, Preview, Show, Confirm, Dismiss, Continue}
TURN_OPERATIONS := [Turn_Verb]string{.Invalid = "", .Show = "", .Preview = "noko.turn.preview", .Confirm = "noko.turn.confirm", .Dismiss = "noko.turn.dismiss", .Continue = "noko.turn.continue"}

Turn_Option :: enum {Store, Topic, Task, Version, Revision, Profile, Target, Operation, Write, Proposal, Review}
TURN_OPTIONS := [Turn_Option]string{
	.Store = "--store", .Topic = "--topic", .Task = "--task", .Version = "--expected",
	.Revision = "--if-revision", .Profile = "--profile", .Target = "--target", .Operation = "--operation",
	.Write = "--write", .Proposal = "--proposal", .Review = "--review",
}
TURN_SCOPE :: bit_set[Turn_Option]{.Store, .Topic, .Task, .Version, .Revision, .Profile, .Target, .Operation, .Write}

Turn_Scope :: struct {
	verb: Turn_Verb,
	store, proposal, review, message: string,
	topic: wb.Topic_ID,
	task: wb.Task_ID,
	version, revision: u64,
}

Turn_Call :: struct {
	scope: Turn_Scope,
	preflight, admission: turn.Digest,
	preflight_now: i64,
	drone: [36]u8,
	auth_owner: wb.Key,
	service_expiry: i64,
	service_data: rawptr,
	service_live: proc(rawptr) -> bool,
	result: board.Turn_Record,
	delivery: board.Turn_Delivery,
	err: wb.Proposal_Error,
}

turn_parse :: proc(args: []string) -> (Turn_Scope, []string, bool) {
	if len(args) == 0 {return {}, nil, false}
	sc: Turn_Scope
	switch args[0] {
	case "preview": sc.verb = .Preview
	case "show": sc.verb = .Show
	case "confirm": sc.verb = .Confirm
	case "dismiss": sc.verb = .Dismiss
	case "continue": sc.verb = .Continue
	case: return {}, nil, false
	}
	seen: bit_set[Turn_Option]
	tail: []string
	for i := 1; i < len(args); {
		arg := args[i]
		i += 1
		if arg == "--" {
			tail = args[i:]
			if sc.verb != .Preview || len(tail) == 0 {return {}, nil, false}
			break
		}
		matched := false
		for option in Turn_Option {
			if arg != TURN_OPTIONS[option] {continue}
			if option in seen {return {}, nil, false}
			seen += {option}
			matched = true
			if option == .Write {break}
			if i == len(args) || args[i] == "" || strings.has_prefix(args[i], "--") {return {}, nil, false}
			value := args[i]
			i += 1
			switch option {
			case .Store: sc.store = value
			case .Topic:
				topic, ok := wb.topic_make(value)
				if !ok {return {}, nil, false}
				sc.topic = topic
			case .Task, .Version, .Revision:
				n, ok := turn.positive_counter(value)
				if !ok {return {}, nil, false}
				#partial switch option {
				case .Task: sc.task = wb.Task_ID(n)
				case .Version: sc.version = u64(n)
				case .Revision: sc.revision = u64(n)
				case:
				}
			case .Profile, .Target:
				if value != "local" {return {}, nil, false}
			case .Operation:
				if value != TURN_OPERATIONS[sc.verb] {return {}, nil, false}
			case .Review:
				digest: turn.Digest
				if !turn.hex_decode(digest[:], value) || digest == {} {return {}, nil, false}
				sc.review = value
			case .Proposal:
				if !turn.id_valid(value) {return {}, nil, false}
				sc.proposal = value
			case .Write:
			}
			break
		}
		if !matched {return {}, nil, false}
	}
	switch sc.verb {
	case .Show: return sc, nil, seen == {.Store, .Proposal}
	case .Preview: return sc, tail, seen == TURN_SCOPE && len(tail) != 0
	case .Confirm, .Dismiss, .Continue: return sc, nil, seen == TURN_SCOPE + {.Proposal, .Review}
	case .Invalid: return {}, nil, false
	}
	return {}, nil, false
}

turn_main :: proc(args: []string) -> int {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		_ = out_line(TURN_USAGE)
		return 0
	}
	sc, tail, ok := turn_parse(args)
	if !ok {return usage_failure(TURN_USAGE)}
	call := Turn_Call{scope = sc}
	switch sc.verb {
	case .Preview:
		command, usage, unsupported := delegate.parse_send(tail)
		q, launch_request := command.(delegate.Launch_Request)
		if !launch_request || usage != .None || unsupported != .None || !q.local || q.detach || q.topic != sc.topic {
			return usage_failure(TURN_USAGE)
		}
		explicit_topic := false
		for word in tail[1:] {if word == "--topic" {explicit_topic = true}}
		if !explicit_topic {return usage_failure(TURN_USAGE)}
		call.scope.message = q.text
		turn_with_live(&call, true)
		if call.err != .None {return turn_failure(call.err)}
		return launch(q, &call)
	case .Show:
		row, why := turn_local_read(sc.store, sc.proposal)
		if why != .None {return turn_failure(why)}
		call.result = row
	case .Confirm, .Dismiss, .Continue:
		turn_apply(&call)
		if call.err != .None {return turn_failure(call.err)}
	case .Invalid: return usage_failure(TURN_USAGE)
	}
	return turn_print(&call)
}

turn_failure :: proc(why: wb.Proposal_Error) -> int {
	err_line("noko: turn proposal: ", fmt.tprintf("%v", why))
	return 1
}

turn_print :: proc(call: ^Turn_Call) -> int {
	b := call.result.binding
	if !out_line(fmt.tprintf("proposal %s review %s status %v\n", b.id, b.review, call.result.proposal.status)) {return 1}
	if call.scope.verb == .Preview || call.scope.verb == .Show {
		if !out_line(b.preview) {return 1}
	}
	if call.result.decision_id != "" && !out_line(fmt.tprintf("decision %s\n",call.result.decision_id)) {return 1}
	if call.scope.verb == .Continue {
		d := call.delivery
		if !out_line(fmt.tprintf("commit %d version %d revision %d\n", d.commit, d.version, d.revision)) {return 1}
	}
	return 0
}

Turn_Files :: struct {
	app, topics, fixed, explicit: i32,
	app_id, topic_id, board_id: delegate.Topic_File,
	app_path: [approot.MAX_PATH]u8,
	app_path_len: int,
}

turn_file_id :: proc(fd: i32) -> (delegate.Topic_File, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return {}, false}
	return {u64(u32(st.st_dev)), u64(st.st_ino)}, true
}

turn_open_files :: proc(f: ^Turn_Files, store_path: string) -> bool {
	f^ = {app = -1, topics = -1, fixed = -1, explicit = -1}
	app, status := approot.open(process_home(), .App, false)
	f.app = app
	if status != .Ready || !topics.private_directory(app) {return false}
	fixed := posix.openat(posix.FD(app), "turn-board", {.DIRECTORY,.CLOEXEC,.NOFOLLOW})
	f.fixed = i32(fixed)
	if fixed < 0 {return false}
	f.explicit = catalog_directory(store_path)
	fixed_id, fixed_ok := turn_file_id(f.fixed)
	explicit_id, explicit_ok := turn_file_id(f.explicit)
	if !fixed_ok || !explicit_ok || fixed_id != explicit_id || !topics.private_directory(f.fixed) {return false}
	f.topics = i32(posix.openat(posix.FD(app), "topics", {.DIRECTORY,.CLOEXEC,.NOFOLLOW}))
	if f.topics < 0 || !topics.private_directory(f.topics) {return false}
	app_id, app_ok := turn_file_id(f.app)
	topic_id, topic_ok := turn_file_id(f.topics)
	if !app_ok || !topic_ok || app_id == topic_id || app_id == fixed_id || topic_id == fixed_id {return false}
	path, located := approot.locate(process_home(), .App, f.app_path[:])
	if !located {return false}
	f.app_id, f.topic_id, f.board_id, f.app_path_len = app_id, topic_id, fixed_id, len(path)
	return true
}

turn_close_files :: proc(f: Turn_Files) -> bool {
	ok := true
	for fd in ([]i32{f.explicit, f.fixed, f.topics, f.app}) {
		if fd >= 0 {ok = posix.close(posix.FD(fd)) == .OK && ok}
	}
	return ok
}

turn_names_match :: proc(held: ^Turn_Files, path: string) -> bool {
	named: Turn_Files
	ok := turn_open_files(&named, path)
	closed := turn_close_files(named)
	return ok && closed && named.app_id == held.app_id && named.topic_id == held.topic_id && named.board_id == held.board_id
}

turn_local_read :: proc(store_path, id: string) -> (board.Turn_Record, wb.Proposal_Error) {
	files: Turn_Files
	valid := turn_open_files(&files, store_path)
	row: board.Turn_Record
	err: wb.Proposal_Error = .Unsafe_Store
	if valid {row, err = turn_read_in_app(string(files.app_path[:files.app_path_len]),id)}
	if !turn_close_files(files) {return {}, .IO}
	return row,err
}

turn_read_in_app :: proc(app,id: string) -> (row: board.Turn_Record,err: wb.Proposal_Error) {
	tx := board.turn_open(app) or_return
	found, why := board.turn_read(&tx,id)
	board.turn_close(&tx) or_return
	return found,why
}

turn_apply :: proc(call: ^Turn_Call) {
	sc := &call.scope
	row, why := turn_local_read(sc.store, sc.proposal)
	call.err = why
	if why != .None {return}
	call.err = .Invalid_Proposal
	if row.binding.review != sc.review || row.binding.topic != wb.topic_string(&sc.topic) ||
	   row.binding.task != fmt.tprintf("%d", u64(sc.task)) ||
	   row.binding.board_version != fmt.tprintf("%d", sc.version) ||
	   row.binding.task_revision != fmt.tprintf("%d", sc.revision) {return}
	if call.auth_owner != {} {
		key: wb.Key
		if !turn.hex_decode(key[:], row.binding.owner_key) || key != call.auth_owner {return}
	}
	call.result = row
	if sc.verb == .Continue {
		if !turn_reconcile(call) || call.err != .None {return}
	}
	turn_with_live(call, false)
}

Turn_Live :: struct {
	call: ^Turn_Call,
	files: ^Turn_Files,
	store: ^board.Store,
	policy: wb.Policy_Facts,
	preflight: bool,
}

turn_with_live :: proc(call: ^Turn_Call, preflight: bool) {
	call.err = .Unsafe_Store
	files: Turn_Files
	ok := turn_open_files(&files, call.scope.store)
	defer if !turn_close_files(files) {call.err = .IO}
	if !ok {return}
	store, opened := board.open(files.fixed)
	if opened != .None {return}
	defer board.close(store)
	bot, parsed := turn.positive(topiccli.LOCAL_BOT)
	if !parsed {return}
	live := Turn_Live{call = call, files = &files, store = store, preflight = preflight}
	why := topics.with_policy(files.topics, tp.MainBot_ID(bot), call.scope.topic, &live, turn_policy_locked)
	if why != .None {call.err = .Invalid_Proposal if why != .Busy else .Busy}
}

turn_policy_locked :: proc(data: rawptr, policy: topics.Scoped_Policy) {
	live := (^Turn_Live)(data)
	live.call.err = .Invalid_Proposal
	if policy.life != .Active || !topic_policy_eligible(policy) ||
	   live.files.topic_id != (delegate.Topic_File{policy.device, policy.inode}) {return}
	bot, ok := turn.positive(topiccli.LOCAL_BOT)
	if !ok {return}
	live.policy = {policy.device, policy.inode, u64(bot), u64(policy.revision), true}
	if why := board.locked_state(live.store, live, turn_board_locked); why != .None {
		live.call.err = .Busy if why == .Busy else .IO
	}
}

topic_policy_eligible :: proc(scoped: topics.Scoped_Policy) -> bool {
	policy := scoped.policy
	return tp.placement(&policy, tp.Candidate{local = true}) == .Eligible
}

turn_now :: proc() -> i64 {
	return time.time_to_unix(time.now())
}

turn_claim_wire :: proc(claim: ^wb.Turn_Claim, files: ^Turn_Files, message: turn.Digest, buf: []u8) -> ([]u8,bool) {
	msg := message
	wire := turn.Wire{bytes = buf}
	a := &claim.assignment
	turn.wire_text(&wire,"noko.turn.claim.v1")
	for n in ([]u64{files.app_id.device, files.app_id.inode, a.topic_device, a.topic_inode, a.device, a.inode,
	               a.bot, a.policy, u64(a.task), claim.version, claim.revision, a.generation, a.attempt,
	               claim.epoch, claim.deadline, a.issued_at}) {
		turn.wire_number(&wire,n)
	}
	turn.wire_text(&wire, wb.topic_string(&a.topic))
	turn.wire_text(&wire, wb.name_string(&claim.name))
	for bytes in ([][]u8{a.nonce[:],a.owner[:],a.worker[:],a.signed_entry[:],claim.head[:],claim.snapshot[:],msg[:]}) {
		turn.wire_bytes(&wire,bytes)
	}
	return wire.bytes[:wire.used], !wire.failed
}

turn_board_locked :: proc(data: rawptr, state: ^wb.State) {
	live := (^Turn_Live)(data)
	call := live.call
	now := turn_now()
	if now <= 0 {return}
	sc := &call.scope
	claim, why := wb.turn_claim(state, sc.task, sc.topic, sc.version, sc.revision, u64(now), live.policy)
	if why != .None || claim.deadline > u64(max(i64)) || claim.assignment.issued_at > u64(max(i64)) {return}
	if call.auth_owner != {} && call.auth_owner != claim.assignment.owner {return}
	message := string(claim.assignment.input)
	grant, valid := turn.decode(message)
	if !valid || !turn.live_at(now, i64(claim.assignment.issued_at), i64(claim.deadline), grant.expires, call.service_expiry, false) {return}
	claim_buf: [768]u8
	canonical_claim, encoded := turn_claim_wire(&claim,live.files,turn.message_digest(message),claim_buf[:])
	if !encoded {return}
	root, found := catalog_read_root()
	if !found {return}
	defer if !catalog_close_root_checked(root) {call.err = .IO}
	project := catalog_project_directory()
	if project < 0 {return}
	defer if posix.close(posix.FD(project)) != .OK {call.err = .IO}
	project_id, identified := turn_file_id(project)
	if !identified {return}
	owner, opened := catalog.open(root, .Existing, context.allocator)
	if opened != .None {return}
	defer if catalog.close(&owner) != .None {call.err = .IO}
	if owner.root.authority != grant.authority {return}
	preflight := turn.digest_begin("noko.turn.preflight.v1")
	turn.digest_bytes(&preflight,canonical_claim)
	turn.digest_number(&preflight, project_id.device)
	turn.digest_number(&preflight, project_id.inode)
	pinned := turn.digest_end(&preflight)
	if live.preflight {
		if message != sc.message || !turn_names_match(live.files, sc.store) {return}
		call.preflight = pinned
		call.preflight_now = now
		call.err = .None
		return
	}
	if sc.verb == .Preview && (call.preflight != pinned || now < call.preflight_now) {return}
	turn_catalog_locked(live, &claim, &grant, canonical_claim, &owner, project_id, now)
}

turn_definition_request :: proc(g: ^turn.Grant, proposal: string) -> catalog.Definition_Request {
	return {
		action = .Update, id = string(g.workflow[:g.workflow_len]),
		version = g.version, revision = g.revision,
		node = string(g.node[:g.node_len]), text = string(g.text[:g.text_len]),
		reason = "Apply reviewed turn update", actor = "local-owner", actor_kind = "Human", evidence = proposal,
	}
}

turn_hex_text :: proc(bytes: []u8) -> (string, bool) {
	if len(bytes) > turn.MAX_MESSAGE {return "", false}
	out, e := make([]u8, len(bytes) * 2, context.temp_allocator)
	if e != nil || !turn.hex_encode(out, bytes) {return "", false}
	return string(out), true
}

turn_authority_binding :: proc(a: ^wb.Turn_Assignment, app, project: delegate.Topic_File, authority: [16]u8) -> turn.Digest {
	hash := turn.digest_begin("noko.turn.authority.v1")
	key := authority
	turn.digest_bytes(&hash,key[:])
	turn.digest_bytes(&hash,a.signed_entry[:])
	for n in ([]u64{app.device,app.inode,project.device,project.inode,a.device,a.inode,a.topic_device,a.topic_inode}) {
		turn.digest_number(&hash,n)
	}
	return turn.digest_end(&hash)
}

turn_make_binding :: proc(app: delegate.Topic_File, claim: ^wb.Turn_Claim, g: ^turn.Grant, canonical_claim: []u8, owner: ^catalog.Owner,
                          project: delegate.Topic_File, drone: string, drone_file: delegate.Topic_File, admission_digest: turn.Digest) -> (board.Turn_Binding, bool) {
	admission := admission_digest
	a := &claim.assignment
	attempt_hash := turn.digest_begin("noko.turn.attempt.v1")
	turn.digest_bytes(&attempt_hash, a.owner[:])
	turn.digest_bytes(&attempt_hash, a.nonce[:])
	turn.digest_number(&attempt_hash, u64(a.task))
	turn.digest_number(&attempt_hash, a.attempt)
	attempt := turn.digest_end(&attempt_hash)
	proposal_hash := turn.digest_begin("noko.turn.proposal.v1")
	turn.digest_bytes(&proposal_hash, attempt[:])
	turn.digest_bytes(&proposal_hash, g.id[:])
	turn.digest_text(&proposal_hash, drone)
	proposal := turn.digest_end(&proposal_hash)
	encoded_id, id_ok := turn_hex_text(proposal[:])
	if !id_ok {return {}, false}
	id, e := strings.concatenate({turn.ID_PREFIX, encoded_id}, context.temp_allocator)
	if e != nil {return {}, false}
	req := turn_definition_request(g, id)
	caller := catalog.Caller{principal = id, read = true, author = true}
	current, read_err := catalog.current_definition(owner,caller,req.id,context.allocator)
	defer catalog.release_definition_result(&current)
	if read_err != .None || current.version != req.version || current.revision != req.revision {return {},false}
	preview, why := catalog.preview_definition(owner, caller, req, context.allocator)
	if why != .None {return {}, false}
	defer catalog.release_definition_result(&preview)
	if req.revision == max(i64) || preview.version != req.revision + 1 ||
	   preview.revision != req.revision + 1 {return {},false}

	// %q renders control bytes and quotes visibly in a single review line.
	preview_buf: [32768]u8
	view := fmt.bprintf(preview_buf[:], "Update workflow %q node %q from version %d revision %d to version %d revision %d\nNew literal text %q\n",
		req.id, req.node, req.version, req.revision, preview.version, preview.revision, req.text)
	if len(view) == 0 || len(view) >= len(preview_buf) {return {}, false}
	preview_text, pe := strings.clone(view, context.temp_allocator)
	if pe != nil {return {}, false}
	preview_digest := turn.preview_digest(preview_text)

	message := string(a.input)
	h := turn.message_digest(message)
	review_buf: [2048]u8
	review_wire := turn.Wire{bytes = review_buf[:]}
	turn.wire_text(&review_wire,"noko.turn.review.v1")
	turn.wire_bytes(&review_wire,canonical_claim)
	for bytes in ([][]u8{g.id[:],admission[:],h[:],g.authority[:],preview_digest[:]}) {
		turn.wire_bytes(&review_wire,bytes)
	}
	for n in ([]u64{drone_file.device,drone_file.inode,project.device,project.inode,u64(g.expires),u64(req.version),u64(req.revision)}) {
		turn.wire_number(&review_wire,n)
	}
	for value in ([]string{drone,id,"Update",req.id,req.node}) {turn.wire_text(&review_wire,value)}
	if review_wire.failed {return {},false}
	r := wb.sha256(review_buf[:review_wire.used])
	canonical_review, wire_ok := turn_hex_text(review_buf[:review_wire.used])
	digest, h_ok := turn_hex_text(h[:])
	grant, g_ok := turn_hex_text(g.id[:])
	attempt_key, a_ok := turn_hex_text(attempt[:])
	review, r_ok := turn_hex_text(r[:])
	admission_text, ad_ok := turn_hex_text(admission[:])
	owner_key, o_ok := turn_hex_text(a.owner[:])
	authority := turn_authority_binding(a,app,project,g.authority)
	authority_text, authority_ok := turn_hex_text(authority[:])
	if !(h_ok && g_ok && a_ok && r_ok && ad_ok && o_ok && authority_ok && wire_ok) {return {}, false}
	// Input is borrowed from the board snapshot and used only while it is locked.
	return {
		id = id, drone = drone, digest = digest, preview = preview_text, grant = grant, attempt = attempt_key,
		topic = wb.topic_string(&a.topic), task = fmt.tprintf("%d", u64(a.task)),
		board_version = fmt.tprintf("%d", claim.version), task_revision = fmt.tprintf("%d", claim.revision),
		owner_key = owner_key, message = message, admission = admission_text, review = review, authority_binding = authority_text, review_wire = canonical_review,
	}, true
}

turn_catalog_locked :: proc(live: ^Turn_Live, claim: ^wb.Turn_Claim, g: ^turn.Grant,
                            canonical_claim: []u8, owner: ^catalog.Owner, project: delegate.Topic_File, sampled: i64) {
	call := live.call
	sc := &call.scope
	drone := call.result.binding.drone
	if sc.verb == .Preview {
		drone = string(call.drone[:])
		if sc.message != string(claim.assignment.input) {return}
	}
	h, drones_opened := open_home(false)
	if drones_opened != .Ok {return}
	defer close_home(&h)
	drones, store_opened := dstore.open(h.fd, h.path, .Read)
	if store_opened != .Ok {return}
	defer dstore.close(&drones)
	drone_file, drone_ok := turn_file_id(h.fd)
	if !drone_ok {return}
	a := &claim.assignment
	topic := wb.topic_string(&a.topic)
	record, got := dstore.get(&drones, drone)
	if got != .Ok || record.state != .Completed || record.cancel_requested || record.topic != topic {return}
	message, read := dstore.message(&drones, drone)
	if read != .Ok || message != string(a.input) {return}
	expected := delegate.Topic_Binding{live.files.app_id, live.files.topic_id, a.bot, a.policy, .Bound}
	admission, admitted := dstore.completed_admission(&drones, drone, topic, message, expected)
	if !admitted || (sc.verb == .Preview && turn.Digest(admission) != call.admission) {return}
	binding, bound := turn_make_binding(live.files.app_id,claim,g,canonical_claim,owner,project,drone,drone_file,turn.Digest(admission))
	if !bound {return}
	app := string(live.files.app_path[:live.files.app_path_len])
	if sc.verb == .Preview {
		check := Turn_Fresh_Check{live = live, claim = claim, grant = g, project = project, since = i64(a.issued_at), sampled = sampled,
		                          catalog_root = owner.root, drones = &drones, drone_id = drone, drone_file = drone_file,
		                          admission = admission, topic_binding = expected}
		call.err = board.turn_create(app,binding,&check,turn_fresh_clock)
		if call.err == .None {
			// The binding contains borrowed board bytes. Render a readback.
			row, err := turn_local_read(sc.store,binding.id)
			call.result, call.err = row, err
		}
		return
	}
	if binding != call.result.binding || binding.review != sc.review {return}
	tx, why := board.turn_open(app)
	call.err = why
	if why != .None {return}
	defer if close_err := board.turn_close(&tx); close_err != .None {call.err = close_err}
	row, loaded := board.turn_read(&tx, binding.id)
	call.err = loaded
	if loaded != .None {return}
	call.err = .Invalid_Proposal
	if binding != row.binding {return}
	check := Turn_Fresh_Check{live = live, claim = claim, grant = g, project = project, since = row.proposal.created_at, sampled = sampled,
	                          catalog_root = owner.root, drones = &drones, drone_id = drone, drone_file = drone_file,
	                          admission = admission, topic_binding = expected}
	if sc.verb == .Continue {
		turn_dispatch(&check,app,&tx,row,owner)
		return
	}
	now, allowed := turn_fresh_clock(&check)
	if !allowed {return}
	choice: wb.Proposal_Decision = .Approve if sc.verb == .Confirm else .Reject
	call.err = board.turn_decide(&tx,binding,choice,now)
	if call.err == .None {
		result, read_err := board.turn_read(&tx,binding.id)
		call.err = read_err
		if read_err == .None {
			_, still_live := turn_fresh_clock(&check)
			if !still_live {call.err = .Invalid_Proposal; return}
			call.err = board.turn_commit(&tx,app)
			if call.err == .IO {
				// The final SQLite error does not say whether the decision
				// committed. Only the same randomly named decision settles it.
				if e := board.turn_close(&tx); e != .None {return}
				reopened, e := turn_read_in_app(app,binding.id)
				if e == .None && reopened == result && turn_names_match(live.files,sc.store) {
					call.err = .None
				}
			}
			if call.err == .None {call.result = result}
		}
	}
}

Turn_Fresh_Check :: struct {
	live: ^Turn_Live,
	claim: ^wb.Turn_Claim,
	grant: ^turn.Grant,
	project: delegate.Topic_File,
	since, sampled: i64,
	dispatch: bool,
	catalog_root: catalog.Verified_Root,
	drones: ^dstore.Store,
	drone_id: string,
	drone_file: delegate.Topic_File,
	admission: wb.Digest,
	topic_binding: delegate.Topic_Binding,
}

turn_fresh_clock :: proc(data: rawptr) -> (i64, bool) {
	fresh := (^Turn_Fresh_Check)(data)
	call := fresh.live.call
	if !turn_names_match(fresh.live.files,call.scope.store) {return 0, false}
	project := catalog_project_directory()
	if project < 0 {return 0, false}
	identity, ok := turn_file_id(project)
	closed := posix.close(posix.FD(project)) == .OK
	if !ok || !closed || identity != fresh.project {return 0, false}
	root, catalog_ok := catalog_read_root()
	if !catalog_ok {return 0, false}
	released := catalog_close_root_checked(root)
	expected := fresh.catalog_root
	if !released || root.device != expected.device || root.inode != expected.inode ||
	   root.config_device != expected.config_device || root.config_inode != expected.config_inode {return 0,false}
	fd := posix.openat(posix.FD(fresh.live.files.app),"drones",{.DIRECTORY,.CLOEXEC,.NOFOLLOW})
	if fd < 0 {return 0,false}
	drone_file, drone_ok := turn_file_id(i32(fd))
	drone_closed := posix.close(fd) == .OK
	if !drone_ok || !drone_closed || drone_file != fresh.drone_file {return 0,false}
	a := &fresh.claim.assignment
	admission, admitted := dstore.completed_admission(fresh.drones,fresh.drone_id,wb.topic_string(&a.topic),
		string(a.input),fresh.topic_binding)
	if !admitted || admission != fresh.admission {return 0,false}
	now := turn_now()
	if now < fresh.sampled || now < i64(fresh.claim.assignment.issued_at) ||
	   !turn.live_at(now,fresh.since,i64(fresh.claim.deadline),fresh.grant.expires,call.service_expiry,fresh.dispatch) {
		return 0, false
	}
	if call.service_live != nil && !call.service_live(call.service_data) {return 0, false}
	if call.scope.verb == .Preview && flowrun.darwin_cancelled(nil) {return 0,false}
	fresh.sampled = now
	return now, true
}

turn_request :: proc(row: board.Turn_Record, g: ^turn.Grant) -> (req: catalog.Definition_Request, caller: catalog.Caller, d: board.Turn_Delivery, ok: bool) {
	req = turn_definition_request(g,row.binding.id)
	caller = {principal = row.binding.id, read = true, author = true}
	hash := turn.digest_begin("noko.turn.delivery.v1")
	review: turn.Digest
	token: [16]u8
	if !turn.hex_decode(review[:],row.binding.review) || !turn.hex_decode(token[:],row.token) {return}
	turn.digest_bytes(&hash,review[:])
	turn.digest_bytes(&hash,token[:])
	turn.digest_text(&hash,row.command)
	full := turn.digest_end(&hash)
	copy(req.request[:],full[:len(req.request)])
	if req.request == {} {return}
	key, encoded := turn_hex_text(req.request[:])
	if !encoded {return}
	authority, encoded_authority := turn_hex_text(g.authority[:])
	if !encoded_authority {return}
	workflow, e := strings.clone(req.id,context.temp_allocator)
	if e != nil {return}
	d = {principal = caller.principal, request = key, review = row.binding.review,
	     authority = authority, workflow = workflow}
	ok = true
	return
}

turn_delivery_matches :: proc(actual, expected: board.Turn_Delivery) -> bool {
	return actual.principal == expected.principal && actual.request == expected.request &&
	       actual.review == expected.review && actual.authority == expected.authority && actual.workflow == expected.workflow
}

// Lookup omission is meaningful only while the same catalog writer is held.
turn_receipt :: proc(owner: ^catalog.Owner, req: catalog.Definition_Request, caller: catalog.Caller) -> (i64, catalog.Error) {
	reply, why := catalog.read(owner, caller, {kind = .Lookup, request = req.request}, context.allocator)
	if why != .None {return 0, why}
	defer catalog.release_reply(&reply)
	r := &reply.receipt
	if r.key != req.request || r.action != .Update || r.commit <= 0 || len(r.items) != 1 ||
	   req.revision == max(i64) {return 0, .Corrupt}
	item := r.items[0]
	if !item.live || item.key.authority != owner.root.authority || item.key.id != req.id ||
	   item.key.sequence != req.revision + 1 {return 0, .Corrupt}
	return r.commit, .None
}

// A previously prepared request is never reissued from reconciliation. Only
// the authoritative missing case can proceed to the fresh lock hierarchy.
turn_reconcile :: proc(call: ^Turn_Call) -> bool {
	call.err = .Invalid_Proposal
	files: Turn_Files
	ok := turn_open_files(&files,call.scope.store)
	defer if !turn_close_files(files) {call.err = .IO}
	if !ok {return false}
	app := string(files.app_path[:files.app_path_len])
	row := call.result
	if row.proposal.status != .Approved {return false}
	d, why := turn_peek_delivery(app,row)
	if why == .Not_Found {call.err = .None; return true}
	if why != .None {call.err = why; return false}
	g, decoded := turn.decode(row.binding.message)
	if !decoded || !turn_recovery_owner(&files,call,g.authority) {return false}
	root, located := catalog_read_root()
	if !located {return false}
	defer if !catalog_close_root_checked(root) {call.err = .IO}
	owner, opened := catalog.open(root,.Existing,context.allocator)
	if opened != .None {call.err = .IO; return false}
	defer if catalog.close(&owner) != .None {call.err = .IO}
	if owner.root.authority != g.authority {return false}
	tx, tx_err := board.turn_open(app)
	if tx_err != .None {call.err = tx_err; return false}
	defer if close_err := board.turn_close(&tx); close_err != .None {call.err = close_err}
	current, rerr := board.turn_read(&tx,row.binding.id)
	if rerr != .None {call.err = rerr; return false}
	if current != row {return false}
	current_delivery, derr := board.turn_read_delivery(&tx,row.command)
	if derr != .None {call.err = derr; return false}
	req, caller, expected, planned := turn_request(row,&g)
	if !planned || !turn_delivery_matches(current_delivery,expected) ||
	   !turn_delivery_matches(d,expected) {return false}
	command_err := board.turn_check_command(&tx,row,false)
	if command_err != .None {call.err = command_err; return false}
	commit, receipt_err := turn_receipt(&owner,req,caller)
	observed := turn_observation(receipt_err)
	switch turn.receipt_action(true,current_delivery.commit != 0,observed) {
	case .Unresolved: call.err = .IO; return false
	case .Revalidate: call.err = .None; return true
	case .Reconcile:
	}
	if current_delivery.commit != 0 {
		if current_delivery.commit != commit || current_delivery.version != req.revision + 1 ||
		   current_delivery.revision != req.revision + 1 || !turn_names_match(&files,call.scope.store) {
			call.err = .Corrupt
			return false
		}
		call.delivery, call.err = current_delivery, .None
		return false
	}
	result, replay_err := catalog.edit_definition(&owner,caller,req,context.allocator)
	defer catalog.release_definition_result(&result)
	if replay_err != .None || !result.replayed || result.version != req.revision + 1 ||
	   result.revision != req.revision + 1 || !turn_names_match(&files,call.scope.store) {
		call.err = .IO
		return false
	}
	expected.commit, expected.version, expected.revision = commit,result.version,result.revision
	call.err = board.turn_acknowledge(&tx,row,expected)
	if call.err == .None {call.err = board.turn_commit(&tx,app)}
	if call.err != .None {return false}
	call.delivery, call.err = expected,.None
	return false
}

turn_peek_delivery :: proc(app: string, row: board.Turn_Record) -> (out: board.Turn_Delivery, err: wb.Proposal_Error) {
	tx := board.turn_open(app) or_return
	current, why := board.turn_read(&tx,row.binding.id)
	result, status := board.Turn_Delivery{}, why
	if why == .None {
		if current != row {status = .Invalid_Proposal}
		else {result,status = board.turn_read_delivery(&tx,row.command)}
	}
	board.turn_close(&tx) or_return
	return result,status
}

Turn_Recovery_Owner :: struct {
	call: ^Turn_Call,
	app, topic_dir, project: delegate.Topic_File,
	authority: [16]u8,
	matched: bool,
}

turn_recovery_owner :: proc(files: ^Turn_Files, call: ^Turn_Call, authority: [16]u8) -> bool {
	fd := catalog_project_directory()
	if fd < 0 {return false}
	project, ok := turn_file_id(fd)
	if posix.close(posix.FD(fd)) != .OK || !ok {return false}
	store, opened := board.open(files.fixed)
	if opened != .None {return false}
	defer board.close(store)
	check := Turn_Recovery_Owner{call = call, app = files.app_id, topic_dir = files.topic_id, project = project, authority = authority}
	why := board.locked_state(store,&check,proc(data: rawptr,state: ^wb.State) {
		value := (^Turn_Recovery_Owner)(data)
		scope := &value.call.scope
		binding := &value.call.result.binding
		a, verified := wb.turn_assignment(state,scope.task,scope.topic)
		key: wb.Key
		if verified != .None || a.topic_device != value.topic_dir.device || a.topic_inode != value.topic_dir.inode ||
		   !turn.hex_decode(key[:],binding.owner_key) || key != a.owner ||
		   string(a.input) != binding.message {return}
		hash: turn.Digest
		if !turn.hex_decode(hash[:],binding.authority_binding) {return}
		value.matched = hash == turn_authority_binding(&a,value.app,value.project,value.authority)
	})
	return why == .None && check.matched
}

turn_dispatch :: proc(check: ^Turn_Fresh_Check, app: string, tx: ^board.Turn_Transaction,
                      row: board.Turn_Record, owner: ^catalog.Owner) {
	call := check.live.call
	req, caller, expected, planned := turn_request(row,check.grant)
	if !planned {return}
	call.err = board.turn_check_command(tx,row,true)
	if call.err != .None {return}
	existing, why := board.turn_read_delivery(tx,row.command)
	if why == .Not_Found {
		_, fresh := turn_fresh_clock(check)
		if !fresh {call.err = .Invalid_Proposal; return}
		call.err = board.turn_prepare_delivery(tx,row.command,expected)
		if call.err == .None {call.err = board.turn_commit(tx,app)}
		if call.err != .None {return}
		call.err = board.turn_close(tx)
		if call.err != .None {return}
		tx^, call.err = board.turn_open(app)
		if call.err != .None {return}
	} else if why != .None || !turn_delivery_matches(existing,expected) || existing.commit != 0 {
		call.err = .Invalid_Proposal
		return
	}
	current, row_err := board.turn_read(tx,row.binding.id)
	if row_err != .None || current != row {call.err = .Invalid_Proposal; return}
	d, derr := board.turn_read_delivery(tx,row.command)
	if derr != .None || d != expected {call.err = .Invalid_Proposal; return}
	call.err = board.turn_check_command(tx,row,true)
	if call.err != .None {return}
	_, lookup := turn_receipt(owner,req,caller)
	if lookup != .Missing {call.err = .IO; return}
	check.dispatch = true
	_, fresh := turn_fresh_clock(check)
	if !turn.dispatch_allowed(d.commit == 0,row.proposal.status == .Approved,true,fresh,turn_observation(lookup)) {
		call.err = .Invalid_Proposal
		return
	}
	result, edit_err := catalog.edit_definition(owner,caller,req,context.allocator)
	defer catalog.release_definition_result(&result)
	if edit_err != .None || result.replayed {call.err = .IO; return}
	commit, receipt_err := turn_receipt(owner,req,caller)
	if receipt_err != .None || result.version != req.revision + 1 ||
	   result.revision != req.revision + 1 || !turn_names_match(check.live.files,call.scope.store) {
		call.err = .IO
		return
	}
	expected.commit, expected.version, expected.revision = commit,result.version,result.revision
	call.err = board.turn_acknowledge(tx,row,expected)
	if call.err == .None {call.err = board.turn_commit(tx,app)}
	if call.err == .None {call.delivery = expected}
}

turn_observation :: proc(why: catalog.Error) -> turn.Receipt_Observation {
	#partial switch why {
	case .None: return .Exact
	case .Missing: return .Missing
	}
	return .Unknown
}
