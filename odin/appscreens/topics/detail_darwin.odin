#+build darwin
package topics_screen

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:unicode"

import "./disclosure"
import profiles "../profiles"
import appmodel "../../appmodel"
import approot "../../approot"
import appservice "../../appservice"
import delegate "../../delegate"
import drones "../../delegate/store"
import evs "../../eventsserve"
import lc "../../localconfig"
import jobs "../../topicjobs"
import jobstore "../../topicjobs/store"
import tm "../../topicmemory"
import tp "../../topics"
import ts "../../topics/store"
import wb "../../workboard"

Detail_Verb :: enum u8 { Receipt = 32, History, Suggestions, Memory, Next, Back }

@(private)
DETAIL_OK :: u8(40)
@(private)
DETAIL_UNAVAILABLE :: "Detail unavailable. Select the topic or agent task again."
@(private)
DETAIL_BUSY :: "The detail store is busy. Select again to retry."

// The host owns this zero-initializable value through hub shutdown. Configure
// the optional narrower grant and redactor before starting the hub. The grant
// runs synchronously on the worker and must fail closed when authority is unknown.
Detail_Host :: struct {
	user: rawptr,
	allows: proc(user: rawptr, subject: tp.Key, tab: disclosure.Tab, kind: jobs.Kind) -> bool,
	redactor: tm.Redactor,
	// The UI owns issuance. The worker may clear only the exact request it read.
	using mailbox: Detail_Mailbox,
}

@(private)
Detail_Mailbox :: struct {
	mutex: sync.Mutex,
	want: disclosure.Request,
	generation: u64,
}

@(private)
Detail_Row :: struct {
	text: string, // owned by the snapshot
	heading: bool,
}

@(private)
Detail :: struct {
	request: disclosure.Request,
	rows: []Detail_Row,
	next: jobs.Cursor,
	problem: string,
}

@(private)
pinned_drone :: proc(id: string, directory, database: disclosure.Identity) -> disclosure.Drone {
	// Production drone IDs are UUIDs. Refuse damaged identifiers before they
	// can become a label or a SQLite lookup.
	if len(id) != 36 || directory.inode == 0 || database.inode == 0 {return {}}
	for c, i in transmute([]u8)id {
		if i == 8 || i == 13 || i == 18 || i == 23 {
			if c != '-' {return {}}
		} else if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return {}}
	}
	d := disclosure.Drone{directory = directory, database = database}
	d.length = copy(d.id[:], id)
	return d
}

@(private)
detail_request :: proc(h: ^Detail_Host) -> disclosure.Request {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	return h.want
}

@(private)
detail_revoke :: proc(h: ^Detail_Host, request: disclosure.Request) {
	sync.mutex_lock(&h.mutex)
	if h.want == request {h.want = {}}
	sync.mutex_unlock(&h.mutex)
}

@(private)
disclosure_pin :: proc(fd: i32, name: cstring) -> (disclosure.Identity, disclosure.File) {
	if !ts.private_directory(fd) {return {}, {}}
	id, ok := tm.directory_id(fd)
	if !ok || id.inode == 0 {return {}, {}}
	st: posix.stat_t
	if posix.fstatat(posix.FD(fd), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {return {}, {}}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	file := disclosure.File{
		id = {u64(u32(st.st_dev)), u64(st.st_ino)},
		size = i64(st.st_size), mode = mode, uid = u32(st.st_uid), links = u64(st.st_nlink),
		modified = {i64(st.st_mtim.tv_sec), i64(st.st_mtim.tv_nsec)},
		changed = {i64(st.st_ctim.tv_sec), i64(st.st_ctim.tv_nsec)},
	}
	if file.id.inode == 0 || file.id.device != id.device || file.size < 0 ||
	   file.uid != u32(posix.geteuid()) || mode & 0o170077 != 0o100000 || file.links != 1 {return {}, {}}
	return {id.device, id.inode}, file
}

@(private)
detail_profile :: proc(home: string, scratch: ^profiles.Observed) -> disclosure.Profile {
	profiles.observe(home, scratch)
	if scratch.state != .Ready && scratch.state != .Absent {return {}}
	catalog := &scratch.catalog
	name := lc.name_string(&catalog.active)
	index, found := lc.catalog_find(catalog, name)
	p := disclosure.Profile{
		known = found, present = scratch.state == .Ready,
		revision = catalog.revision, uid = u32(posix.geteuid()),
	}
	if !found || len(name) > len(p.name) {return {}}
	copy(p.name[:], name)
	p.generation = catalog.members[index].generation
	return p
}

// Rebuild the subject from a current listed row. For Receipt the agent must
// belong to that same exact row. The lossy click keys never name a store read.
@(private)
detail_subject :: proc(data: ^Data, topic_index: int, agent: ^Agent_Row, tab: disclosure.Tab, kind: jobs.Kind) -> disclosure.Subject {
	if !data.profile.known || data.problems[.Topics] != "" ||
	   topic_index < 0 || topic_index >= len(data.topics) {return {}}
	row := &data.topics[topic_index]
	if row.key == 0 || !row.listed || row.life != .Active || row.revision == 0 ||
	   row.directory.inode == 0 || row.policy.id.inode == 0 {return {}}
	topic, ok := wb.topic_make(row.id)
	if !ok {return {}}
	subject := disclosure.Subject{
		profile = data.profile, directory = row.directory, policy = row.policy,
		key = {BOT, topic, row.revision}, tab = tab, kind = kind,
	}
	switch tab {
	case .Receipt:
		if data.problems[.Agents] != "" || agent == nil || agent.key == 0 ||
		   int(agent.topic) != topic_index || agent.drone.length == 0 || kind != .Invalid {return {}}
		subject.drone = agent.drone
	case .History, .Suggestions:
		if kind != .Upkeep && kind != .Look_Around {return {}}
	case .Memory:
		if kind != .Invalid {return {}}
	case .None:
		return {}
	}
	return subject
}

@(private)
detail_live :: proc(data: ^Data, request: disclosure.Request) -> disclosure.Subject {
	s := request.subject
	if s.tab == .Receipt {
		i, ok := agent_by_key(data, request.row)
		if !ok {return {}}
		agent := &data.agents[i]
		return detail_subject(data, int(agent.topic), agent, s.tab, s.kind)
	}
	i, ok := topic_by_key(data, request.row)
	if !ok {return {}}
	return detail_subject(data, i, nil, s.tab, s.kind)
}

@(private)
detail_action :: proc(r: ^Reader, action: appmodel.Action) -> u8 {
	if r.detail_host == nil {return appmodel.CODE_UNSUPPORTED}
	want := detail_request(r.detail_host)
	if action.verb == u8(Detail_Verb.Back) {
		if want.ticket == 0 {
			r.detail_request, r.detail_page, r.detail_next = {}, {}, {}
			r.dirty = true
		}
		return DETAIL_OK
	}
	// Delayed actions have no authority to clear or install a newer request.
	if want.ticket == 0 || action.ticket != want.ticket {return u8(Act_Code.Gone)}
	valid := action.key == want.row
	if action.verb == u8(Detail_Verb.Next) {
		valid = valid && disclosure.next_page(r.detail_page, want, r.detail_next)
	} else {
		valid = valid && int(action.verb) == int(Detail_Verb.Receipt) + int(want.subject.tab) - 1 &&
		        want.cursor == {} && want.previous == 0
	}
	if !valid {
		detail_revoke(r.detail_host, want)
		return u8(Act_Code.Refused)
	}
	r.detail_request, r.detail_page, r.detail_next = want, {}, {}
	r.parts[.Topics].again = true
	if want.subject.tab == .Receipt {r.parts[.Agents].again = true}
	r.dirty = true
	return DETAIL_OK
}

@(private)
detail_read :: proc(r: ^Reader, data: ^Data, a: mem.Allocator, stop: ^appservice.Signal) {
	want := r.detail_request
	if want.ticket == 0 {return}
	if detail_superseded(r, want) {return}
	output := Detail{request = want, problem = DETAIL_UNAVAILABLE}
	if detail_live(data, want) == want.subject {
		output = load_detail(r, want, a, stop)
	}
	if detail_superseded(r, want) {return}
	if stop != nil && appservice.signal_stopped(stop) {
		output = {request = want, problem = DETAIL_UNAVAILABLE}
	}
	if output.problem != "" {
		detail_revoke(r.detail_host, want)
		r.detail_request, r.detail_page, r.detail_next = {}, {}, {}
	} else {
		r.detail_page, r.detail_next = want, output.next
	}
	data.detail = output
}

// Retain a page capability only while an already posted Next could consume it.
@(private)
detail_superseded :: proc(r: ^Reader, old: disclosure.Request) -> bool {
	next := detail_request(r.detail_host)
	if next == old {return false}
	r.detail_request = {}
	if !disclosure.next_page(r.detail_page, next, r.detail_next) {
		r.detail_page, r.detail_next = {}, {}
	}
	return true
}

@(private)
Detail_Read :: struct {
	reader: ^Reader,
	stop: ^appservice.Signal,
	request: disclosure.Request,
	fd: i32,
	allocator: mem.Allocator,
	rows: [dynamic]Detail_Row,
	next: jobs.Cursor,
	ok: bool,
	busy: bool,
}

@(private)
allowed_detail :: proc(c: ^Detail_Read) -> bool {
	host := c.reader.detail_host
	subject := c.request.subject
	return (c.stop == nil || !appservice.signal_stopped(c.stop)) &&
	       detail_request(host) == c.request && subject.profile.uid == u32(posix.geteuid()) &&
	       (host.allows == nil || host.allows(host.user, subject.key, subject.tab, subject.kind)) &&
	       (c.stop == nil || !appservice.signal_stopped(c.stop)) && detail_request(host) == c.request
}

// Compare the original named file and directory under the policy lock, then
// reopen through the private app root so a moved directory cannot authorize.
@(private)
detail_policy_current :: proc(user: rawptr) -> bool {
	c := (^Detail_Read)(user)
	r := c.reader
	s := c.request.subject
	dir, policy := disclosure_pin(c.fd, ts.IMAGE_NAME)
	if dir != s.directory || policy != s.policy || !allowed_detail(c) {return false}
	why: appmodel.Problem
	live, opened := open_part(r.store.user, r.home, "topics", &why)
	if opened != .Ready {return false}
	current, pin := disclosure_pin(live, ts.IMAGE_NAME)
	closed := folder_close(r.store.user, live)
	return closed && current == dir && pin == policy &&
	       detail_profile(r.home, &r.detail_profile_scratch) == s.profile &&
	       detail_request(r.detail_host) == c.request
}

@(private)
load_detail :: proc(r: ^Reader, want: disclosure.Request, a: mem.Allocator, stop: ^appservice.Signal) -> Detail {
	refused := Detail{request = want, problem = DETAIL_UNAVAILABLE}
	c := Detail_Read{reader = r, stop = stop, request = want, allocator = a}
	c.rows.allocator = a
	// Initial host check is outside every store lock.
	if !allowed_detail(&c) {return refused}
	why: appmodel.Problem
	fd, opened := open_part(r.store.user, r.home, "topics", &why)
	if opened != .Ready {return refused}
	c.fd = fd
	subject := want.subject
	if subject.tab == .Memory {
		path_buffer: [approot.MAX_PATH + 64]u8
		if path, ok := app_path(r.home, "topics", &path_buffer); ok {
			grant := tm.Grant_Request{subject.key.topic, subject.key.revision}
			result := tm.with_projection(path, BOT, {grant}, {&c, restrict_memory}, r.detail_host.redactor,
				&c, memory_detail, context.temp_allocator)
			c.ok = result == .None && c.ok
			c.busy = result == .Busy
		}
	} else {
		result := ts.with_policy(fd, BOT, subject.key.topic, &c, policy_detail, context.temp_allocator)
		c.ok = result == .None && c.ok
		c.busy = result == .Busy || c.busy
	}
	closed := folder_close(r.store.user, fd)
	if !c.ok || !closed {
		if c.busy && closed {refused.problem = DETAIL_BUSY}
		return refused
	}
	return {request = want, rows = c.rows[:], next = c.next}
}

@(private)
policy_detail :: proc(user: rawptr, policy: ts.Scoped_Policy) {
	c := (^Detail_Read)(user)
	s := c.request.subject
	if policy.device != s.directory.device || policy.inode != s.directory.inode ||
	   policy.life != .Active || policy.revision != s.key.revision || !detail_policy_current(c) {return}
	if s.tab == .Receipt {
		c.ok = receipt_detail(c)
	} else {
		result := jobstore.with_image(c.fd, false, false, c, detail_policy_current, job_detail)
		c.ok, c.busy = result.failure == .None, result.failure == .Busy
	}
	c.ok = c.ok && detail_policy_current(c)
}

// Text borrows either a stack formatter or the guarded store projection.
// The resulting row owns the copy through the draft arena.
@(private)
detail_row :: proc(c: ^Detail_Read, text: string, heading := false) -> bool {
	value, err := strings.clone(text, c.allocator)
	if err != nil {return false}
	n, append_err := append(&c.rows, Detail_Row{value, heading})
	return n == 1 && append_err == nil
}

@(private)
receipt_detail :: proc(c: ^Detail_Read) -> bool {
	r := c.reader
	why: appmodel.Problem
	fd, opened := open_part(r.store.user, r.home, "drones", &why)
	if opened != .Ready {return false}
	ok := receipt_from_store(c, fd)
	closed := folder_close(r.store.user, fd)
	if !ok || !closed {return false}
	// SQLite's path and the private HOME path must still name the pinned file.
	live, reopened := open_part(r.store.user, r.home, "drones", &why)
	if reopened != .Ready {return false}
	dir, db := disclosure_pin(live, drones.DATABASE)
	released := folder_close(r.store.user, live)
	pin := c.request.subject.drone
	return released && dir == pin.directory && db.id == pin.database
}

@(private)
receipt_from_store :: proc(c: ^Detail_Read, fd: i32) -> bool {
	s := c.request.subject
	dir, db := disclosure_pin(fd, drones.DATABASE)
	if dir != s.drone.directory || db.id != s.drone.database {return false}
	id := string(s.drone.id[:s.drone.length])
	lock_name: [64]u8
	name, named := drones.run_lock_name(&lock_name, id)
	if !named {return false}
	free_lock := drones.lock_probe(fd, name) == .Free
	store, opened := open_agents(fd, c.reader.home, .Read)
	if opened != .Ok {
		c.busy = opened == .Busy
		return false
	}
	record, read := drones.get(&store, id)
	current := drones.named_database(&store)
	closed := drones.close_checked(&store)
	after_dir, after_db := disclosure_pin(fd, drones.DATABASE)
	topic := s.key.topic
	if read == .Busy {c.busy = true}
	if read != .Ok || !current || !closed || after_dir != dir || after_db.id != db.id ||
	   record.id != id || record.topic != wb.topic_string(&topic) || record.events < 0 ||
	   record.elapsed_ms < 0 || record.answer_bytes < 0 || record.answer_total < record.answer_bytes {return false}
	// Placement is the same projection as delegate.render_receipt.
	buf: [160]u8
	state := delegate.state_name(record.state)
	if !delegate.terminal(record.state) {state = fmt.bprintf(buf[:], "%s (unfinished)", state)}
	if !detail_row(c, state, true) {return false}
	if free_lock && (record.state == .Starting || record.state == .Running) &&
	   !detail_row(c, "Owner lost. The task has no confirmed result.") {return false}
	return detail_row(c, fmt.bprintf(buf[:], "Topic  %s", record.topic)) &&
	       detail_row(c, fmt.bprintf(buf[:], "Drone  %s", id)) &&
	       detail_row(c, "Placement  local") &&
	       detail_row(c, "Cancel requested" if record.cancel_requested else "Cancel not requested") &&
	       detail_row(c, fmt.bprintf(buf[:], "Elapsed  %d ms", record.elapsed_ms)) &&
	       detail_row(c, fmt.bprintf(buf[:], "Events  %d", record.events)) &&
	       detail_row(c, fmt.bprintf(buf[:], "Answer  %d of %d bytes", record.answer_bytes, record.answer_total))
}

@(private)
DETAIL_PAGE_SIZE :: 4

@(private)
job_detail :: proc(image: ^jobs.Image, _: mem.Allocator, user: rawptr) -> jobs.Result {
	c := (^Detail_Read)(user)
	s := c.request.subject
	subject := jobs.Subject{s.directory.device, s.directory.inode, BOT, s.key.topic, s.kind}
	live := jobs.Authority{subject = subject, policy = s.key.revision, active = true}
	action: jobs.Action = .History if s.tab == .History else .Suggestions
	page, fail := jobs.page(image, live, action, c.request.cursor, DETAIL_PAGE_SIZE)
	if fail != .None {return {fail, 0, false}}
	for index in page.indices[:page.count] {
		ok := history_row(c, image, subject, index) if action == .History else suggestion_row(c, &image.suggestions[index])
		if !ok {return {.IO, 0, false}}
	}
	if page.count == 0 {
		if !detail_row(c, "No history on this page." if action == .History else "No pending suggestions on this page.") {
			return {.IO, 0, false}
		}
	}
	c.next = page.next
	return {.None, 0, false}
}

@(private)
history_row :: proc(c: ^Detail_Read, image: ^jobs.Image, subject: jobs.Subject, index: int) -> bool {
	entry := &image.entries[index]
	o := jobs.occurrence(image, subject, entry.occurrence)
	if o == nil {return false}
	buf: [180]u8
	if !detail_row(c, fmt.bprintf(buf[:], "Sequence %d, occurrence %d", entry.sequence, o.id), true) ||
	   !detail_row(c, fmt.bprintf(buf[:], "Scheduled %d, fired %d (Unix seconds)", o.second, o.fired_at)) ||
	   !detail_row(c, fmt.bprintf(buf[:], "%v, outcome %v, attempt %d", entry.stage, entry.outcome, entry.attempt)) {return false}
	if entry.event_receipt != "" {
		if !event_receipt_valid(entry.event_receipt) {return false}
		if !detail_row(c, fmt.bprintf(buf[:], "Event receipt  %s", entry.event_receipt)) {return false}
	}
	if entry.run_number != 0 && !detail_row(c, fmt.bprintf(buf[:], "Run  %d", entry.run_number)) {return false}
	if entry.stage == .Claimed && o.stage == .Claimed && o.offer_started {return detail_row(c, "Publication unknown")}
	if entry.stage == .Dispatched && o.stage == .Dispatched {return detail_row(c, "Terminal result unconfirmed")}
	return true
}

// Scheduled jobs persist the ID returned by eventsserve.receipt_id.
@(private)
event_receipt_valid :: proc(id: string) -> bool {
	if len(id) != evs.RECEIPT_ID_BYTES || !strings.has_prefix(id, evs.RECEIPT_PREFIX) {return false}
	for ch in transmute([]u8)id[len(evs.RECEIPT_PREFIX):] {
		if !(ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'f') {return false}
	}
	return true
}

@(private)
suggestion_row :: proc(c: ^Detail_Read, row: ^jobs.Suggestion) -> bool {
	buf: [320]u8
	digest: [64]u8
	hex := "0123456789abcdef"
	for b, i in row.digest {digest[2*i], digest[2*i+1] = hex[b >> 4], hex[b & 15]}
	return detail_row(c, fmt.bprintf(buf[:], "Suggestion %d, feedback %d, occurrence %d", row.id, row.feedback, row.occurrence), true) &&
	       detail_row(c, fmt.bprintf(buf[:], "Workflow  %s", row.workflow)) &&
	       detail_row(c, fmt.bprintf(buf[:], "Queue (cap %d) → Skip (cap 0)", row.before_cap)) &&
	       detail_row(c, fmt.bprintf(buf[:], "Base %d, policy %d, generation %d", row.base, row.policy, row.generation)) &&
	       text_rows(c, fmt.bprintf(buf[:], "Digest  %s", string(digest[:])), false)
}

@(private)
restrict_memory :: proc(user: rawptr, subject: tp.Key, action: tm.Action, _: tm.Origin) -> bool {
	c := (^Detail_Read)(user)
	return action == .Show && c.request.subject.tab == .Memory && subject == c.request.subject.key && allowed_detail(c)
}

@(private)
memory_detail :: proc(user: rawptr, projected: tm.Projection) -> tm.Failure {
	c := (^Detail_Read)(user)
	s := c.request.subject
	if projected.bot != BOT || projected.source != (tm.Directory_ID{s.directory.device, s.directory.inode}) ||
	   len(projected.selected) != 1 || projected.current == nil || !detail_policy_current(c) {return .Denied}
	doc := &projected.selected[0]
	if doc.grant != (tm.Grant_Request{s.key.topic, s.key.revision}) {return .Denied}
	buf: [96]u8
	if !detail_row(c, fmt.bprintf(buf[:], "Revision %d, version %d", doc.revision, doc.version)) {return .Allocation}
	at := 0
	for section in tm.Section {
		if !detail_row(c, fmt.bprintf(buf[:], "%v", section), true) {return .Allocation}
		for at < len(doc.entries) && doc.entries[at].section == section {
			entry := &doc.entries[at]
			if !text_rows(c, entry.id, true) || !text_rows(c, entry.text, false) {return .Allocation}
			at += 1
		}
	}
	c.ok = at == len(doc.entries) && detail_policy_current(c) && projected.current(projected.pin) &&
	       detail_request(c.reader.detail_host) == c.request
	return .None if c.ok else .Denied
}

// Preserve every entry and line break. Bound the width by display columns,
// cutting on rune boundaries so even long unspaced text has scrollable rows.
@(private)
text_rows :: proc(c: ^Detail_Read, text: string, heading: bool) -> bool {
	start, width := 0, 0
	for r, index in text {
		if r == '\n' {
			if !detail_row(c, text[start:index], heading) {return false}
			start, width = index + 1, 0
			continue
		}
		columns := max(1, unicode.normalized_east_asian_width(r))
		if width + columns > 32 {
			if !detail_row(c, text[start:index], heading) {return false}
			start, width = index, 0
		}
		width += columns
	}
	return detail_row(c, text[start:], heading)
}
