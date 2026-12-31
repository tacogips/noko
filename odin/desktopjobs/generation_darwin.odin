#+build darwin
package desktopjobs

import "core:sync"
import "core:strings"
import "core:sys/posix"
import app "../appmodel"
import as "../appservice"
import wh "../workerhost"

// Fixed-size projections of the independently decoded delivery records. The
// composition boundary copies these from the owner and the read-only status
// adapter. No installer, wire decoder, descriptor ownership or UI lives here.
Generation_Bundle :: struct {
	generation: [16]u8,
	digest: [32]u8,
}

Generation_Receipt :: struct {
	root: wh.Desktop_File,
	sequence: u64,
	current, previous: Generation_Bundle,
	transaction: [16]u8,
}

Generation_Member_Kind :: enum u8 {
	Invalid, Contents, Plist, MacOS, CLI, App, Storage, Resources, Icon,
}

Generation_Member :: struct {
	kind: Generation_Member_Kind,
	mode: u16,
	length: u64,
	digest: [32]u8,
}

Generation_Tree :: struct {
	file: wh.Desktop_File,
	contents, macos: wh.Desktop_File,
	digest: [32]u8,
	members: [8]Generation_Member,
}

Generation_Status_Result :: enum u8 {Unavailable, Clean, Interrupted}
Generation_Status :: struct {
	result: Generation_Status_Result,
	// Publish Clean from the installer only after the final snapshot. Cleanup
	// and the stage records for all occupied slots are separate observations.
	cleanup_ok, sidecars_ok: bool,
	receipt: Generation_Receipt,
	current, previous: Generation_Tree,
}

Generation_Roots :: struct {run, workspace, install, home: wh.Desktop_File}
Generation_Process :: struct {pid: i32, birth: u64}
Generation_Owner :: struct {
	parent: Generation_Process,
	caller, run_id: [16]u8,
	uid: u32,
}
Generation_Session :: [32]u8

// Access time changes during hashing. Compare the other stable Darwin fields
// without comparing stat's padding or retaining a borrowed string.
Generation_Metadata :: struct {
	size, modified_sec, modified_nsec, changed_sec, changed_nsec, born_sec, born_nsec: i64,
	uid, gid, links, flags, generation: u32,
	mode: u16,
}

Generation_File :: struct {
	id: wh.Desktop_File,
	metadata: Generation_Metadata,
}

generation_file :: proc(st: posix.stat_t) -> Generation_File {
	return {
		{u64(st.st_dev), u64(st.st_ino)},
		{
			size = i64(st.st_size), mode = transmute(u16)st.st_mode,
			modified_sec = i64(st.st_mtim.tv_sec), modified_nsec = i64(st.st_mtim.tv_nsec),
			changed_sec = i64(st.st_ctim.tv_sec), changed_nsec = i64(st.st_ctim.tv_nsec),
			born_sec = i64(st.st_birthtimespec.tv_sec), born_nsec = i64(st.st_birthtimespec.tv_nsec),
			uid = u32(st.st_uid), gid = u32(st.st_gid), links = u32(st.st_nlink),
			flags = u32(st.st_flags), generation = u32(st.st_gen),
		},
	}
}

// Also usable by the composition's fast, descriptor-relative observation.
// Failure returns an empty observation. The caller owns both descriptors.
generation_named_file :: proc(dir, fd: posix.FD, leaf: cstring) -> (named, held: Generation_File) {
	n, h: posix.stat_t
	if posix.fstatat(dir, leaf, &n, {.SYMLINK_NOFOLLOW}) != .OK ||
	   posix.fstat(fd, &h) != .OK {return {}, {}}
	return generation_file(n), generation_file(h)
}

Generation_Image :: struct {
	image: wh.Image,
	file: Generation_File,
}

Generation_Pin :: struct {
	roots: Generation_Roots,
	status: Generation_Status,
	app, cli: Generation_Image,
}

// Fast evidence is collected from held descriptors and fresh named walks
// under continued exclusive custody. Full observations additionally hash
// both images and inspect both installed slots and their stage records.
Generation_Names :: struct {
	opened, named: Generation_Roots,
	tree, contents, macos: wh.Desktop_File,
	app_named, app_held, cli_named, cli_held: Generation_File,
	owner: Generation_Owner,
	lease_contended, channel_live: bool,
}

Generation_Observation :: struct {
	status: Generation_Status,
	names: Generation_Names,
	app, cli: wh.Image,
}

Generation_Review :: struct {
	// Selection is the operator's explicit request. Retained is the owner's
	// successful reviewed apply/recovery record and its surviving receipt.
	selected, retained: Generation_Receipt,
	review: [32]u8,
}

Generation_Approval :: struct {
	review: Generation_Review,
	pin: Generation_Pin,
	owner: Generation_Owner,
	session: Generation_Session,
	issued, deadline: u64,
}

// In the app process these are decoded from the authenticated owner
// handoff. The parent keeps its own guard and its original descriptors.
Generation_Handoff :: struct {
	pin: Generation_Pin,
	owner: Generation_Owner,
	session: Generation_Session,
	issued, deadline: u64,
}

Generation_Entry :: enum u8 {Ambiguous, Loose, Managed}

Generation_Challenge :: struct {
	entry: Generation_Entry,
	// The transport supplies these only after exact decoding (no trailing
	// data) and a complete challenge/reply on the inherited owner channel.
	handoff, exact_frame: bool,
	frame_session, reply_session: Generation_Session,
	frame_owner, peer: Generation_Owner,
	frame_child, spawned, self: Generation_Process,
	frame_issued, frame_deadline, now: u64,
	resolved_app: wh.Image,
	names: Generation_Names,
	// A full status already collected at this cut can independently veto
	// the challenge. The names and original descriptor checks still apply.
	full: ^Generation_Observation,
}

Generation_Decision :: enum u8 {
	None, Refused, Indeterminate, Approved, Accepted, Attached, Partial, Would_Block,
	Fenced, Stopping, Started, Not_Stopped, Joined, Reconcile_Required, Reconciled,
}

Generation_Fault :: enum u8 {
	None, History, Status, Current, Previous, State, Receipt, Run, Workspace, Install, Home,
	Caller, Parent, Child, Frame, Nonce, Deadline, Clock, Lease, Channel, Tree, Contents,
	MacOS, App_Inode, App_Bytes, App_Metadata, CLI_Inode, CLI_Bytes, CLI_Metadata,
	Members, Cleanup, App_Path, CLI_Path, Seal, Original_App, Stamp, Job_Time,
	Original_CLI, Classification, Handoff, Sidecar, Storage, Icon, Plist,
	Custody, Fence, Recovery_Review, Incumbent, Recovery_Needed, Order,
}

Generation_Result :: struct {decision: Generation_Decision, fault: Generation_Fault}
Generation_Life :: enum u8 {Available, Held, Stopping, Joined_Fenced}
Generation_Startup :: enum u8 {Idle, Exec, Challenge, Election, Sibling, Ready}

Generation_Cut :: enum u8 {
	None, Catalog_Before_Reserve, Enqueue, Before_Slot, Before_Spawn,
	Queue_Intent, Flush_Intent, Queue_Prepared_Ack, Flush_Prepared_Ack,
	Queue_Start_Ack, Flush_Start_Ack, Observe_Start,
}

Generation_Route :: enum u8 {None, Catalog, Source}
Generation_Request :: struct {
	session: Generation_Session,
	serial: u64,
}
Generation_Request_View :: struct {
	next: Generation_Cut,
	route: Generation_Route,
	ticket: u64,
	partial, started: bool,
}

Generation_View :: struct {
	startup: Generation_Startup,
	life: Generation_Life,
	session: Generation_Session,
	owner: Generation_Owner,
	receipt: Generation_Receipt,
	fenced, lost, reconciled, fresh, attached: bool,
}

@(private = "file")
Generation_Job :: struct {
	view: Generation_Request_View,
	request: Generation_Request,
	stamp: app.Desktop_Stamp,
	deadline, last_now: u64,
}

// One stable owner keeps this zero-initialized value through physical join.
// The small mutex guards the veto and request cursor. All observation,
// hashing and status acquisition must finish before calling the guard.
Generation_Guard :: struct {
	mutex: sync.Mutex,
	view: Generation_View,
	pin: Generation_Pin,
	incumbent: Generation_Process,
	issued, deadline: u64,
	last_request, last_ticket: u64,
	jobs: [wh.DESKTOP_SLOTS + 1]Generation_Job,
}

@(private = "file")
generation_bundle_valid :: proc(pin: Generation_Bundle) -> bool {
	return pin.generation != {} && pin.digest != {}
}

@(private = "file")
generation_process_valid :: proc(p: Generation_Process) -> bool {return p.pid > 1 && p.birth != 0}

@(private = "file")
generation_review_fault :: proc(review: ^Generation_Review, receipt: ^Generation_Receipt) -> Generation_Fault {
	if review.review == {} || review.selected != review.retained {return .History}
	if review.selected.current != receipt.current {return .Current}
	if review.selected.previous != receipt.previous {return .Previous}
	if review.selected.root != receipt.root || review.selected.sequence != receipt.sequence {return .State}
	if review.selected.transaction != receipt.transaction {return .Receipt}
	return .None
}

@(private = "file")
generation_tree_fault :: proc(expected, actual: ^Generation_Tree) -> Generation_Fault {
	if actual.file.inode == 0 || actual.file != expected.file || actual.digest == {} || actual.digest != expected.digest {
		return .Tree
	}
	if actual.contents != expected.contents {return .Contents}
	if actual.macos != expected.macos {return .MacOS}
	for actual_member, i in actual.members {
		expected_member := expected.members[i]
		kind := Generation_Member_Kind(i + 1)
		if actual_member.kind != kind || actual_member.kind != expected_member.kind || actual_member.mode != expected_member.mode ||
		   actual_member.length != expected_member.length || actual_member.digest != expected_member.digest {
			switch kind {
			case .Contents: return .Contents
			case .MacOS: return .MacOS
			case .Storage: return .Storage
			case .Icon: return .Icon
			case .Plist: return .Plist
			case .Invalid, .CLI, .App, .Resources: return .Members
			}
		}
	}
	return .None
}

@(private = "file")
generation_status_fault :: proc(expected, actual: ^Generation_Status, require_current: bool) -> Generation_Fault {
	if actual.result != .Clean {return .Status}
	if !actual.cleanup_ok {return .Cleanup}
	a, e := &actual.receipt, &expected.receipt
	if a.current != e.current || (a.current == {} && require_current) ||
	   (a.current != {} && !generation_bundle_valid(a.current)) {return .Current}
	if a.root.inode == 0 || a.root != e.root || a.sequence != e.sequence ||
	   (a.sequence == 0 && (a.current != {} || a.previous != {})) {return .State}
	if a.previous != e.previous || (a.previous != {} && !generation_bundle_valid(a.previous)) {return .Previous}
	if a.transaction != e.transaction || (a.transaction == {}) != (a.sequence == 0) {return .Receipt}
	if (a.current != {} || a.previous != {}) && !actual.sidecars_ok {return .Sidecar}
	if a.current != {} {
		fault := generation_tree_fault(&expected.current, &actual.current)
		if fault != .None {return fault}
	} else if actual.current != (Generation_Tree{}) || expected.current != (Generation_Tree{}) {
		return .Current
	}
	if a.previous != {} {
		fault := generation_tree_fault(&expected.previous, &actual.previous)
		if fault != .None {return fault}
	} else if actual.previous != (Generation_Tree{}) || expected.previous != (Generation_Tree{}) {
		return .Previous
	}
	return .None
}

// Also used for idle drift observation. The result grants no authority.
generation_status_difference :: proc(baseline, observed: ^Generation_Status) -> Generation_Fault {
	return generation_status_fault(baseline, observed, false)
}

@(private = "file")
generation_path_valid :: proc(image: ^wh.Image) -> bool {
	n := image.path_len
	if n <= 1 || n >= len(image.path) || image.path[0] != '/' || image.path[n] != 0 {return false}
	for c in image.path[:n] {
		if c == 0 {return false}
	}
	return true
}

@(private = "file")
generation_image_fault :: proc(expected: ^Generation_Image, actual: ^wh.Image, cli: bool) -> Generation_Fault {
	if !generation_path_valid(actual) || actual.path_len != expected.image.path_len {
		return .CLI_Path if cli else .App_Path
	}
	// desktop_sibling shortens an existing app path in place. The bytes
	// after its terminator are outside the resolved path.
	n := actual.path_len
	if string(actual.path[:n]) != string(expected.image.path[:n]) {return .CLI_Path if cli else .App_Path}
	if actual.dev != expected.file.id.device || actual.ino != expected.file.id.inode {
		return .CLI_Inode if cli else .App_Inode
	}
	if actual.sha == {} || actual.sha != expected.image.sha {return .CLI_Bytes if cli else .App_Bytes}
	return .None
}

@(private = "file")
generation_image_member :: proc(image: ^Generation_Image, m: ^Generation_Member, uid: u32) -> bool {
	f := &image.file.metadata
	return image.file.id.inode != 0 && f.size > 0 && u64(f.size) == m.length && u64(f.size) <= 1 << 30 &&
	       f.mode == (0o100000 | m.mode) && m.mode & 0o022 == 0 && m.mode & 0o111 != 0 &&
	       m.mode & 0o6000 == 0 && (f.uid == 0 || f.uid == uid) &&
	       m.digest == image.image.sha && generation_image_fault(image, &image.image, false) == .None
}

@(private = "file")
generation_role_paths :: proc(pin: ^Generation_Pin) -> Generation_Fault {
	a, c := &pin.app.image, &pin.cli.image
	if !generation_path_valid(a) {return .App_Path}
	if !generation_path_valid(c) {return .CLI_Path}
	app_path, cli_path := string(a.path[:a.path_len]), string(c.path[:c.path_len])
	if !strings.has_suffix(app_path, "/Noko.app/Contents/MacOS/noko-app") {return .App_Path}
	if !strings.has_suffix(cli_path, "/Noko.app/Contents/MacOS/noko") ||
	   cli_path != app_path[:a.path_len - len("-app")] {return .CLI_Path}
	return .None
}

@(private = "file")
generation_roots_fault :: proc(want, opened, named: Generation_Roots) -> Generation_Fault {
	if want.run.inode == 0 || want.run != opened.run || want.run != named.run {return .Run}
	if want.workspace.inode == 0 || want.workspace != opened.workspace || want.workspace != named.workspace {return .Workspace}
	if want.install.inode == 0 || want.install != opened.install || want.install != named.install {return .Install}
	if want.home.inode == 0 || want.home != opened.home || want.home != named.home {return .Home}
	return .None
}

@(private = "file")
generation_names_fault :: proc(pin: ^Generation_Pin, owner: Generation_Owner, n: ^Generation_Names) -> Generation_Fault {
	if !n.channel_live {return .Channel}
	if !n.lease_contended {return .Lease}
	if n.owner.parent != owner.parent {return .Parent}
	if n.owner.caller != owner.caller || n.owner.run_id != owner.run_id || n.owner.uid != owner.uid {return .Caller}
	roots := generation_roots_fault(pin.roots, n.opened, n.named)
	if roots != .None {return roots}
	t := &pin.status.current
	if n.tree != t.file {return .Tree}
	if t.contents.inode == 0 || n.contents != t.contents {return .Contents}
	if t.macos.inode == 0 || n.macos != t.macos {return .MacOS}
	if n.app_named.id != pin.app.file.id {return .App_Inode}
	if n.cli_named.id != pin.cli.file.id {return .CLI_Inode}
	if n.app_held.id != pin.app.file.id {return .Original_App}
	if n.cli_held.id != pin.cli.file.id {return .Original_CLI}
	if n.app_named.metadata != pin.app.file.metadata || n.app_held.metadata != pin.app.file.metadata {return .App_Metadata}
	if n.cli_named.metadata != pin.cli.file.metadata || n.cli_held.metadata != pin.cli.file.metadata {return .CLI_Metadata}
	return .None
}

@(private = "file")
generation_full_fault :: proc(pin: ^Generation_Pin, owner: Generation_Owner, observed: ^Generation_Observation) -> Generation_Fault {
	fault := generation_status_fault(&pin.status, &observed.status, true)
	if fault != .None {return fault}
	fault = generation_names_fault(pin, owner, &observed.names)
	if fault != .None {return fault}
	fault = generation_image_fault(&pin.app, &observed.app, false)
	if fault != .None {return fault}
	return generation_image_fault(&pin.cli, &observed.cli, true)
}

@(private = "file")
generation_release_veto :: proc(g: ^Generation_Guard) -> Generation_Fault {
	if g.view.life == .Held || g.view.life == .Stopping {return .Custody}
	if (g.view.fenced || g.view.lost) && !g.view.reconciled {return .Fence}
	return .None
}

@(private = "file")
generation_forward_veto :: proc(g: ^Generation_Guard, session: Generation_Session) -> Generation_Fault {
	if session == {} || g.view.session != session {return .Nonce}
	if g.view.lost {return .Channel}
	if g.view.fenced {return .Fence}
	if g.view.life != .Held {return .Custody}
	return .None
}

@(private = "file")
generation_stop :: proc(g: ^Generation_Guard, fault: Generation_Fault) {
	g.view.life = .Stopping
	g.view.fenced = g.view.fenced || fault != .None
}

@(private = "file")
generation_stopping_drift :: proc(g: ^Generation_Guard, veto, fault: Generation_Fault) {
	if veto == .Custody && g.view.life == .Stopping && fault != .None {g.view.fenced = true}
}

@(private = "file")
generation_denied :: proc(job: ^Generation_Job, fault: Generation_Fault) -> Generation_Result {
	if job != nil {
		next := job.view.next
		if next > .Flush_Intent || (next == .Flush_Intent && job.view.partial) {
			return {.Indeterminate, fault}
		}
	}
	return {.Refused, fault}
}

generation_view :: proc(g: ^Generation_Guard) -> Generation_View {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	return g.view
}

generation_pin :: proc(g: ^Generation_Guard, session: Generation_Session, out: ^Generation_Pin) -> bool {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	out^ = {}
	if session == {} || session != g.view.session {return false}
	out^ = g.pin
	return true
}

// A managed/ambiguous startup with no handoff has no effects. Only the
// classifier's positive loose result may continue through the old entry.
generation_entry :: proc(entry: Generation_Entry, handoff: bool) -> Generation_Result {
	if entry == .Loose && !handoff {return {.Accepted, .None}}
	if !handoff {return {.Refused, .Handoff}}
	if entry != .Managed {return {.Refused, .Classification}}
	return {.Accepted, .None}
}

generation_approve :: proc(g: ^Generation_Guard, wanted: ^Generation_Approval,
	observed: ^Generation_Observation) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	fault := generation_release_veto(g)
	if fault != .None {return {.Refused, fault}}
	a := wanted
	if !generation_process_valid(a.owner.parent) || a.owner.caller == {} || a.owner.run_id == {} {
		return {.Refused, .Parent}
	}
	if a.session == {} || a.session == g.view.session {return {.Refused, .Nonce}}
	if a.issued == 0 || a.deadline <= a.issued {return {.Refused, .Deadline}}
	fault = generation_full_fault(&a.pin, a.owner, observed)
	if fault != .None {return {.Refused, fault}}
	fault = generation_review_fault(&a.review, &observed.status.receipt)
	if fault != .None {return {.Refused, fault}}
	if a.pin.roots.install != a.pin.status.receipt.root {return {.Refused, .Install}}
	fault = generation_role_paths(&a.pin)
	if fault != .None {return {.Refused, fault}}
	if !generation_image_member(&a.pin.app, &a.pin.status.current.members[4], a.owner.uid) {return {.Refused, .Members}}
	if !generation_image_member(&a.pin.cli, &a.pin.status.current.members[3], a.owner.uid) {return {.Refused, .Members}}
	fresh := g.view.fenced && g.view.reconciled && a.owner != g.view.owner
	g.view = {
		startup = .Exec, life = .Held, session = a.session, owner = a.owner,
		receipt = a.pin.status.receipt, fresh = fresh,
	}
	g.pin = a.pin
	g.issued, g.deadline = a.issued, a.deadline
	g.incumbent = {}
	g.jobs, g.last_request, g.last_ticket = {}, 0, 0
	return {.Approved, .None}
}

// Exec, Election and Sibling each consume a full observation. The check
// alone is available before election or sibling resolution does any work.
// Only the second call publishes the corresponding effect.
generation_startup_check :: proc(g: ^Generation_Guard, session: Generation_Session,
	cut: Generation_Startup, observed: ^Generation_Observation) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	return generation_startup_locked(g, session, cut, observed)
}

@(private = "file")
generation_startup_locked :: proc(g: ^Generation_Guard, session: Generation_Session,
	cut: Generation_Startup, observed: ^Generation_Observation) -> Generation_Result {
	veto := generation_forward_veto(g, session)
	if cut != g.view.startup || (cut != .Exec && cut != .Election && cut != .Sibling) {
		return {.Refused, .Order if veto == .None else veto}
	}
	if veto != .None && veto != .Custody {return {.Refused, veto}}
	fault := generation_full_fault(&g.pin, g.view.owner, observed)
	if veto != .None {generation_stopping_drift(g, veto, fault); return {.Refused, veto}}
	if fault != .None {generation_stop(g, fault); return {.Refused, fault}}
	return {.Accepted, .None}
}

generation_exec :: proc(g: ^Generation_Guard, session: Generation_Session,
	observed: ^Generation_Observation) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	result := generation_startup_locked(g, session, .Exec, observed)
	if result.decision == .Accepted {g.view.startup = .Challenge}
	return result
}

@(private = "file")
generation_challenge_fault :: proc(pin: ^Generation_Pin, owner: Generation_Owner, session: Generation_Session,
	issued, deadline: u64, c: ^Generation_Challenge) -> Generation_Fault {
	entry := generation_entry(c.entry, c.handoff)
	if entry.decision != .Accepted {return entry.fault}
	if c.entry != .Managed {return .Classification}
	if !c.exact_frame {return .Frame}
	if c.frame_owner.parent != owner.parent || c.peer.parent != owner.parent {return .Parent}
	if c.frame_owner != owner || c.peer != owner {return .Caller}
	if !generation_process_valid(c.self) || c.frame_child != c.self || c.spawned != c.self {return .Child}
	if session == {} || c.frame_session != session || c.reply_session != session {return .Nonce}
	if issued == 0 || c.frame_issued != issued || c.frame_deadline != deadline || c.now >= deadline {return .Deadline}
	if c.now < issued {return .Clock}
	if c.full != nil {
		fault := generation_full_fault(pin, owner, c.full)
		if fault != .None {return fault}
	}
	fault := generation_names_fault(pin, owner, &c.names)
	if fault != .None {return fault}
	return generation_image_fault(&pin.app, &c.resolved_app, false)
}

generation_challenge :: proc(g: ^Generation_Guard, session: Generation_Session,
	challenge: ^Generation_Challenge) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	veto := generation_forward_veto(g, session)
	if g.view.startup != .Challenge {return {.Refused, .Order if veto == .None else veto}}
	if veto != .None && veto != .Custody {return {.Refused, veto}}
	fault := generation_challenge_fault(&g.pin, g.view.owner, g.view.session, g.issued, g.deadline, challenge)
	if veto != .None {generation_stopping_drift(g, veto, fault); return {.Refused, veto}}
	if fault != .None {generation_stop(g, fault); return {.Refused, fault}}
	g.view.startup = .Election
	return {.Accepted, .None}
}

// App-side equivalent of consuming Challenge on a guard in another
// process. The trusted transport establishes custody and binds the parent,
// spawned process and nonce before publishing the decoded handoff. Consume
// it once, on an unused guard, against an independent installed inspection.
generation_accept_handoff :: proc(g: ^Generation_Guard, handoff: ^Generation_Handoff,
	observed: ^Generation_Observation, challenge: ^Generation_Challenge) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	if g.view.session != {} || g.view.life != .Available {return {.Refused, .Custody}}
	if !generation_process_valid(handoff.owner.parent) || handoff.owner.caller == {} || handoff.owner.run_id == {} {
		return {.Refused, .Parent}
	}
	fault := generation_challenge_fault(&handoff.pin, handoff.owner, handoff.session,
		handoff.issued, handoff.deadline, challenge)
	if fault != .None {return {.Refused, fault}}
	fault = generation_full_fault(&handoff.pin, handoff.owner, observed)
	if fault != .None {return {.Refused, fault}}
	if handoff.pin.roots.install != handoff.pin.status.receipt.root {return {.Refused, .Install}}
	fault = generation_role_paths(&handoff.pin)
	if fault != .None {return {.Refused, fault}}
	if !generation_image_member(&handoff.pin.app, &handoff.pin.status.current.members[4], handoff.owner.uid) ||
	   !generation_image_member(&handoff.pin.cli, &handoff.pin.status.current.members[3], handoff.owner.uid) {
		return {.Refused, .Members}
	}
	g.pin = handoff.pin
	g.issued, g.deadline = handoff.issued, handoff.deadline
	g.view = {
		startup = .Election, life = .Held, session = handoff.session, owner = handoff.owner,
		receipt = handoff.pin.status.receipt,
	}
	return {.Accepted, .None}
}

generation_election :: proc(g: ^Generation_Guard, session: Generation_Session,
	observed: ^Generation_Observation, election: as.Desktop_Election,
	incumbent: Generation_Process = {}) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	result := generation_startup_locked(g, session, .Election, observed)
	if result.decision != .Accepted {return result}
	switch election {
	case .Elected:
		g.view.startup = .Sibling
		return result
	case .Attached:
		g.incumbent = incumbent
		g.view.attached = true
		generation_stop(g, .Incumbent)
		return {.Attached, .None}
	case .Refused:
		generation_stop(g, .None)
		return {.Refused, .None}
	}
	return {.Refused, .Order}
}

generation_sibling :: proc(g: ^Generation_Guard, session: Generation_Session,
	observed: ^Generation_Observation, selected: ^wh.Image, sealed: bool) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	result := generation_startup_locked(g, session, .Sibling, observed)
	fault: Generation_Fault = .Seal if !sealed else generation_image_fault(&g.pin.cli, selected, true)
	if result.decision != .Accepted {
		if g.view.startup == .Sibling {generation_stopping_drift(g, result.fault, fault)}
		return result
	}
	if fault != .None {generation_stop(g, fault); return {.Refused, fault}}
	g.view.startup = .Ready
	return result
}

@(private = "file")
generation_ready_locked :: proc(g: ^Generation_Guard, session: Generation_Session,
	observed: ^Generation_Observation) -> Generation_Result {
	veto := generation_forward_veto(g, session)
	if g.view.startup != .Ready {return {.Refused, .Order if veto == .None else veto}}
	if veto != .None && veto != .Custody {return {.Refused, veto}}
	fault := generation_full_fault(&g.pin, g.view.owner, observed)
	if veto != .None {generation_stopping_drift(g, veto, fault); return {.Refused, veto}}
	if fault != .None {generation_stop(g, fault); return {.Refused, fault}}
	return {.Accepted, .None}
}

// Use this preflight for reviewed operations that do not create a worker
// request. Selection consumes a separate check and issues a one-use cursor.
generation_preflight :: proc(g: ^Generation_Guard, session: Generation_Session,
	observed: ^Generation_Observation) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	return generation_ready_locked(g, session, observed)
}

generation_select :: proc(g: ^Generation_Guard, session: Generation_Session, route: Generation_Route,
	stamp: app.Desktop_Stamp, observed: ^Generation_Observation) -> (Generation_Request, Generation_Result) {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	result := generation_ready_locked(g, session, observed)
	if result.decision != .Accepted {return {}, result}
	if route != .Catalog && route != .Source {return {}, {.Refused, .Order}}
	if !as.desktop_stamp_valid(stamp) {return {}, {.Refused, .Stamp}}
	if g.last_request == max(u64) {return {}, {.Refused, .Order}}
	for &job in g.jobs {
		if job.request.serial != 0 {continue}
		g.last_request += 1
		request := Generation_Request{session, g.last_request}
		job = {
			view = {next = .Catalog_Before_Reserve if route == .Catalog else .Enqueue, route = route},
			request = request, stamp = stamp,
		}
		return request, result
	}
	return {}, {.Refused, .Order}
}

@(private = "file")
generation_job :: proc(g: ^Generation_Guard, request: Generation_Request) -> ^Generation_Job {
	if request.serial == 0 || request.session != g.view.session {return nil}
	for &job in g.jobs {
		if job.request == request {return &job}
	}
	return nil
}

generation_request_view :: proc(g: ^Generation_Guard, request: Generation_Request) -> (Generation_Request_View, bool) {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	job := generation_job(g, request)
	if job == nil {return {}, false}
	return job.view, true
}

// Release a cursor after abandonment before enqueue or after existing job
// settlement. This does not release session custody or roll back effects.
generation_forget :: proc(g: ^Generation_Guard, request: Generation_Request) -> bool {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	job := generation_job(g, request)
	if job == nil {return false}
	job^ = {}
	return true
}

@(private = "file")
generation_job_check :: proc(g: ^Generation_Guard, job: ^Generation_Job,
	request: Generation_Request, cut: Generation_Cut) -> Generation_Result {
	veto := generation_forward_veto(g, request.session)
	if veto != .None {return generation_denied(job, veto)}
	if job == nil || job.view.next != cut {return generation_denied(job, .Order)}
	return {.Accepted, .None}
}

@(private = "file")
generation_job_fault :: proc(g: ^Generation_Guard, job: ^Generation_Job, fault: Generation_Fault) -> Generation_Result {
	generation_stop(g, fault)
	return generation_denied(job, fault)
}

// Reserve, slot acquisition and spawn are separate full status cuts.
// Stamp, time and stopping are sampled again after the expensive read.
generation_job_check_full :: proc(g: ^Generation_Guard, request: Generation_Request, cut: Generation_Cut,
	observed: ^Generation_Observation, stamp: app.Desktop_Stamp, now, deadline: u64,
	stopping: bool) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	job := generation_job(g, request)
	result := generation_job_check(g, job, request, cut)
	if job == nil || job.view.next != cut {return result}
	if result.fault == .Custody {
		generation_stopping_drift(g, .Custody, generation_full_fault(&g.pin, g.view.owner, observed))
		if stamp != job.stamp {generation_stopping_drift(g, .Custody, .Stamp)}
	}
	if result.decision != .Accepted {return result}
	if cut != .Catalog_Before_Reserve && cut != .Before_Slot && cut != .Before_Spawn {
		return generation_denied(job, .Order)
	}
	if stopping {return generation_denied(job, .None)}
	fault := generation_full_fault(&g.pin, g.view.owner, observed)
	if fault != .None {return generation_job_fault(g, job, fault)}
	if stamp != job.stamp {return generation_job_fault(g, job, .Stamp)}
	switch cut {
	case .Catalog_Before_Reserve: job.view.next = .Enqueue
	case .Before_Slot: job.view.next = .Before_Spawn
	case .Before_Spawn:
		if now == 0 || deadline <= now {return generation_job_fault(g, job, .Job_Time)}
		job.last_now, job.deadline = now, deadline
		job.view.next = .Queue_Intent
	case .None, .Enqueue, .Queue_Intent, .Flush_Intent, .Queue_Prepared_Ack, .Flush_Prepared_Ack,
	     .Queue_Start_Ack, .Flush_Start_Ack, .Observe_Start:
		return generation_denied(job, .Order)
	}
	return result
}

// This is the only guard needed under the Source/jobs publication locks.
// It performs no observation, calls no callback and never enters the owner.
generation_enqueue :: proc(g: ^Generation_Guard, request: Generation_Request,
	stamp: app.Desktop_Stamp, ticket: u64) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	job := generation_job(g, request)
	result := generation_job_check(g, job, request, .Enqueue)
	if job != nil && job.view.next == .Enqueue && stamp != job.stamp {
		generation_stopping_drift(g, result.fault, .Stamp)
	}
	if job == nil || result.decision != .Accepted {return result}
	if job.stamp != stamp {return generation_job_fault(g, job, .Stamp)}
	if ticket == 0 || ticket <= g.last_ticket {return {.Refused, .Order}}
	g.last_ticket = ticket
	job.view.ticket = ticket
	job.view.next = .Before_Slot
	return result
}

Generation_Send_Observation :: struct {
	names: Generation_Names,
	// Optional independent full inspection obtained by the caller. Keep the
	// fast path usable without running installed status on each write.
	full: ^Generation_Observation,
	stamp: app.Desktop_Stamp,
	now: u64,
	stopping: bool,
}

@(private = "file")
generation_send_fault :: proc(g: ^Generation_Guard, job: ^Generation_Job,
	observed: ^Generation_Send_Observation) -> Generation_Fault {
	if observed.full != nil {
		fault := generation_full_fault(&g.pin, g.view.owner, observed.full)
		if fault != .None {return fault}
	}
	fault := generation_names_fault(&g.pin, g.view.owner, &observed.names)
	if fault != .None {return fault}
	if observed.stamp != job.stamp {return .Stamp}
	if observed.now < job.last_now || observed.now >= job.deadline {return .Job_Time}
	return .None
}

generation_queue :: proc(g: ^Generation_Guard, request: Generation_Request, phase: wh.Desktop_Phase,
	observed: ^Generation_Send_Observation) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	job := generation_job(g, request)
	cut, next: Generation_Cut
	switch phase {
	case .Intent: cut, next = .Queue_Intent, .Flush_Intent
	case .Prepared_Ack: cut, next = .Queue_Prepared_Ack, .Flush_Prepared_Ack
	case .Start_Ack: cut, next = .Queue_Start_Ack, .Flush_Start_Ack
	case .Empty, .Prepare, .Reserved, .Admitted, .Finished, .Refused: return generation_denied(job, .Order)
	case: return generation_denied(job, .Order)
	}
	result := generation_job_check(g, job, request, cut)
	if job != nil && job.view.next == cut && result.fault == .Custody {
		generation_stopping_drift(g, .Custody, generation_send_fault(g, job, observed))
	}
	if job == nil || result.decision != .Accepted {return result}
	if observed.stopping {return generation_denied(job, .None)}
	fault := generation_send_fault(g, job, observed)
	if fault != .None {return generation_job_fault(g, job, fault)}
	job.last_now = observed.now
	job.view.next = next
	return result
}

Generation_Write :: enum u8 {Failed, Partial, Complete, Would_Block}
// One nonblocking write to the already prepared channel. Run under the guard
// mutex so a synchronized loss cannot slip between the veto and the write.
// The borrowed callback must never call a guard, jobs or owner operation.
Generation_Writer :: proc(user: rawptr, phase: wh.Desktop_Phase, ticket: u64) -> Generation_Write

generation_flush :: proc(g: ^Generation_Guard, request: Generation_Request, phase: wh.Desktop_Phase,
	observed: ^Generation_Send_Observation, writer: Generation_Writer, user: rawptr) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	job := generation_job(g, request)
	cut, next: Generation_Cut
	switch phase {
	case .Intent: cut, next = .Flush_Intent, .Queue_Prepared_Ack
	case .Prepared_Ack: cut, next = .Flush_Prepared_Ack, .Queue_Start_Ack
	case .Start_Ack: cut, next = .Flush_Start_Ack, .Observe_Start
	case .Empty, .Prepare, .Reserved, .Admitted, .Finished, .Refused: return generation_denied(job, .Order)
	case: return generation_denied(job, .Order)
	}
	result := generation_job_check(g, job, request, cut)
	if job != nil && job.view.next == cut && result.fault == .Custody {
		generation_stopping_drift(g, .Custody, generation_send_fault(g, job, observed))
	}
	if job == nil || result.decision != .Accepted {return result}
	if observed.stopping {return generation_denied(job, .None)}
	fault := generation_send_fault(g, job, observed)
	if fault != .None {return generation_job_fault(g, job, fault)}
	job.last_now = observed.now
	if writer == nil {return generation_job_fault(g, job, .Order)}
	switch writer(user, phase, job.view.ticket) {
	case .Partial:
		job.view.partial = true
		return {.Partial, .None}
	case .Complete:
		job.view.next, job.view.partial = next, false
		return {.Accepted, .None}
	case .Would_Block: return {.Would_Block, .None}
	case .Failed:
		// A transport failure fences further authority. Earlier bytes keep
		// their ambiguity even though this write made no progress.
		g.view.life, g.view.fenced = .Stopping, true
		return generation_denied(job, .None)
	}
	return generation_job_fault(g, job, .Order)
}

// Adapter for the existing nonblocking transport. Waiting includes both
// partial progress and no progress in the workerhost API.
generation_write_channel :: proc(user: rawptr, phase: wh.Desktop_Phase, ticket: u64) -> Generation_Write {
	channel := (^wh.Desktop_Channel)(user)
	if channel == nil || !channel.sending || channel.outgoing.phase != phase ||
	   channel.outgoing.record.ticket != ticket || channel.write_at < 0 ||
	   channel.write_at >= size_of(wh.Desktop_Frame) {return .Failed}
	before := channel.write_at
	switch wh.desktop_flush(channel) {
	case .Ready: return .Complete
	case .Waiting: return .Partial if channel.write_at > before else .Would_Block
	case .Closed: return .Failed
	}
	return .Failed
}

// Observe delivery even after stop/loss. Catalog and Reload report Admitted
// after Intent using the existing protocol, without the instance barriers.
generation_observe_start :: proc(g: ^Generation_Guard, request: Generation_Request,
	admitted: ^wh.Desktop_Frame = nil) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	job := generation_job(g, request)
	if job == nil || job.view.started || (g.view.life != .Held && g.view.life != .Stopping) {
		return {.Refused, .Order}
	}
	start_sent := job.view.next == .Observe_Start
	if admitted != nil && admitted.phase == .Admitted && admitted.record.ticket == job.view.ticket &&
	   job.view.next == .Queue_Prepared_Ack {
		mode := admitted.record.binding.mode
		start_sent = (job.view.route == .Catalog && mode == u8(app.Desktop_Mode.Catalog_Run)) ||
		             (job.view.route == .Source && mode == u8(app.Desktop_Mode.Instance_Reload))
	}
	if !start_sent {return {.Refused, .None}}
	job.view.started = true
	return {.Started, .None}
}

generation_lose_owner :: proc(g: ^Generation_Guard, session: Generation_Session) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	if session == {} || g.view.session != session {return {.Refused, .Nonce}}
	if g.view.life != .Held && g.view.life != .Stopping {return {.Refused, .Custody}}
	g.view.lost = true
	generation_stop(g, .Channel)
	return {.Fenced, .Channel}
}

generation_drain :: proc(g: ^Generation_Guard, session: Generation_Session) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	if session == {} || g.view.session != session {return {.Refused, .Nonce}}
	if g.view.life != .Held {return {.Refused, .Custody}}
	generation_stop(g, .None)
	return {.Stopping, .None}
}

Generation_Join :: enum u8 {Not_Stopped, Clean, Unacknowledged, Abnormal}

// Clean means physical join/reap, explicit drain acknowledgement and checked
// cleanup. The final observation is taken under custody before closing the
// original descriptors. NOT_STOPPED keeps them and the veto owner alive.
generation_join :: proc(g: ^Generation_Guard, session: Generation_Session, how: Generation_Join,
	observed: ^Generation_Observation) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	if session == {} || g.view.session != session {return {.Refused, .Nonce}}
	if g.view.life != .Stopping {return {.Refused, .Custody}}
	if how != .Not_Stopped && how != .Clean && how != .Unacknowledged && how != .Abnormal {
		return {.Refused, .Order}
	}
	fault := generation_full_fault(&g.pin, g.view.owner, observed)
	if how == .Not_Stopped {g.view.fenced = true; return {.Not_Stopped, fault}}
	if how == .Clean && fault == .None && !g.view.fenced && !g.view.lost && !g.view.attached {
		g.view.life = .Available
		return {.Joined, .None}
	}
	g.view.life, g.view.fenced = .Joined_Fenced, true
	return {.Reconcile_Required, fault}
}

// Delivery/input writes consume the retained baseline and independent idle
// status. The owner serializes the actual delivery operation and obtains a
// new retained baseline from that operation; the guard never applies it.
generation_delivery :: proc(g: ^Generation_Guard, baseline, observed: ^Generation_Status) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	fault := generation_release_veto(g)
	if fault == .None {fault = generation_status_fault(baseline, observed, false)}
	if fault != .None {return {.Refused, fault}}
	return {.Accepted, .None}
}

Generation_Incumbent_Exit :: struct {
	observed: Generation_Process,
	gone: bool,
}

// An idle recovery needs a separately observed divergence before recovery;
// after a fenced join the old incarnation itself establishes the need.
// The fresh result and the owner's retained recovery review must agree.
generation_reconcile :: proc(g: ^Generation_Guard, baseline, before, after: ^Generation_Status,
	review: ^Generation_Review, incumbent: Generation_Incumbent_Exit = {}) -> Generation_Result {
	sync.mutex_lock(&g.mutex)
	defer sync.mutex_unlock(&g.mutex)
	if g.view.life != .Available && g.view.life != .Joined_Fenced {return {.Refused, .Custody}}
	if g.view.attached && (!incumbent.gone || !generation_process_valid(incumbent.observed) ||
	   incumbent.observed != g.incumbent) {return {.Refused, .Incumbent}}
	drift := generation_status_fault(baseline, before, false)
	if g.view.life != .Joined_Fenced && drift == .None {return {.Refused, .Recovery_Needed}}
	if generation_review_fault(review, &after.receipt) != .None {return {.Refused, .Recovery_Review}}
	fault := generation_status_fault(after, after, false)
	if fault != .None {return {.Refused, fault}}
	g.view.life = .Available
	g.view.reconciled = g.view.fenced && g.view.session != {}
	return {.Reconciled, drift}
}
