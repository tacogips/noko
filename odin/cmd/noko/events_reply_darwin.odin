#+build darwin
package main

import "base:runtime"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:time"
import catalog "../../catalog"
import evs "../../eventsserve"
import ph "../../planhost"
import rh "../../runhost"
import sc "../../sessioncli"
import tr "../../taskreconcile"

@(private)
EES_REPLY_CALLER :: catalog.Caller{principal = "local", read = true, source = true}

@(private)
Ees_Reply_Grant :: struct {
	owner, source, source_digest, account, channel, rule, origin, workflow, revision, capability, operation: string,
	sequence: i64,
	input: string, // rendered after the exact route matches
}

@(private)
ees_reply_platform :: proc(op: evs.Remote_Operation) -> (rh.Inbound_Platform, string) {
	#partial switch op {
	case .Telegram_Updates: return .Telegram, "sendMessage"
	case .Discord_Messages: return .Discord, "channel.messages.create"
	case .Slack_History: return .Slack, "chat.postMessage"
	}
	return .Invalid, ""
}

@(private)
ees_reply_grants :: proc(raw: []u8, a: mem.Allocator) -> (grants: []Ees_Reply_Grant, ok: bool) {
	d := evs.parse(raw, a, evs.MAX_CONFIG_DEPTH) or_return
	if d.nodes[0].kind != .Object || d.nodes[0].count != 2 do return
	version := evs.member_of_kind(&d, 0, "version", .Number) or_return
	rows := evs.member_of_kind(&d, 0, "grants", .Array) or_return
	count := d.nodes[rows].count
	if d.nodes[version].text != "1" || count > 100 do return
	result, err := make([]Ees_Reply_Grant, count, a)
	if err != nil do return
	i := 0
	for row := d.nodes[rows].first; row != 0; row = d.nodes[row].sibling {
		if d.nodes[row].kind != .Object || d.nodes[row].count != 12 do return
		n := evs.member_of_kind(&d, row, "sequence", .Number) or_return
		sequence := evs.parse_integer(d.nodes[n].text) or_return
		g := Ees_Reply_Grant{
			owner = evs.source_text(&d,row,"owner"), source = evs.source_text(&d,row,"source_id"),
			source_digest = evs.source_text(&d,row,"source_grants_sha256"), account = evs.source_text(&d,row,"account"),
			channel = evs.source_text(&d,row,"channel"), rule = evs.source_text(&d,row,"rule_id"),
			origin = evs.source_text(&d,row,"catalog_origin"), workflow = evs.source_text(&d,row,"workflow_id"),
			revision = evs.source_text(&d,row,"workflow_sha256"), capability = evs.source_text(&d,row,"capability"),
			operation = evs.source_text(&d,row,"operation"), sequence = sequence,
		}
		for id in ([5]string{g.source,g.channel,g.rule,g.workflow,g.capability}) {
			if !evs.remote_identifier(id) do return
		}
		if g.owner != sc.LOCAL_OWNER || g.account == "" || sequence < 1 ||
		   !evs.remote_digest_string(g.source_digest) || !evs.remote_digest_string(g.revision) {
			return
		}
		for prior in result[:i] {
			if prior.source == g.source && prior.rule == g.rule && prior.channel == g.channel do return
		}
		result[i] = g
		i += 1
	}
	return result, true
}

@(private)
ees_reply_reader_match :: proc(g: Ees_Reply_Grant, descriptor: evs.Remote_Descriptor, digest: evs.Digest) -> bool {
	b := descriptor.binding
	platform, operation := ees_reply_platform(descriptor.operation)
	hash := evs.digest_text(digest)
	adapter := evs.SOURCE_NAMES[b.adapter]
	capability := strings.trim_prefix(g.capability, adapter)
	return capability != g.capability && strings.has_prefix(capability, ".") && capability[1:] == b.id && platform != .Invalid && g.source == b.id && g.account == b.account &&
		g.source_digest == string(hash[:]) && evs.remote_has_channel(descriptor, g.channel) &&
		g.operation == operation
}

@(private)
ees_reply_snapshot_match :: proc(g: Ees_Reply_Grant, owner: ^catalog.Owner, detail: ^catalog.Registry_Detail) -> bool {
	buffer: [33 + 128]u8
	origin := catalog.catalog_origin(owner.root.authority, detail.head.id, buffer[:]) or_return
	hash := evs.digest_text(evs.Digest(detail.revision))
	return detail.content_kind == .Inbound_Worker && detail.head.active && g.origin == origin &&
		g.workflow == detail.head.id && g.sequence == detail.head.sequence && g.revision == string(hash[:])
}

// Called by A on its pinned bytes before readiness. Validate each row against an
// actual remote reader and the checked active catalog, even in read-only mode.
@(private)
ees_reply_validate :: proc(host: ^Ees_Sources, raw: []u8, a: mem.Allocator) -> bool {
	if !rh.inbound_events_current(host.config.root, host.config.root_fd) do return false
	grants := ees_reply_grants(raw, a) or_return
	access, found := catalog_cli_root(.Read, "")
	if found != .Ready do return false
	defer catalog_close_root(access.root)
	if !ees_scope_admitted(host.remote.scope, access.root, host.config.directory) do return false
	owner, opened := ees_catalog_open(access)
	if opened != .None do return false
	valid := ees_reply_validate_rows(host, &owner, grants)
	if catalog.close(&owner) != .None || !valid do return false
	if host.read_only do return true
	if !ees_sources_authorized(host) || !ees_remote_reply_named(host) do return false
	store: rh.Inbound_Store
	if rh.inbound_open(&store, host.config.root, host.config.root_fd) != .Committed do return false
	return rh.inbound_close(&store)
}

@(private)
ees_reply_validate_rows :: proc(host: ^Ees_Sources, owner: ^catalog.Owner, grants: []Ees_Reply_Grant) -> bool {
	for g in grants {
		reader_found := false
		for &reader in host.readers {
			if reader.mode == .Remote && ees_reply_reader_match(g, reader.remote.descriptor, host.grant_digest) {
				reader_found = true
				break
			}
		}
		if !reader_found do return false
		rule_found := false
		for rule in host.config.rules {
			if !rule.routine && rule.source == g.source && rule.id == g.rule && rule.workflow == g.workflow {
				rule_found = true
				break
			}
		}
		if !rule_found do return false
		detail, err := catalog.registry_detail(owner, EES_REPLY_CALLER, g.workflow, true, context.allocator, require_complete_file = true)
		if err != .None do return false
		valid := ees_reply_snapshot_match(g, owner, &detail)
		catalog.release_registry_detail(&detail, context.allocator)
		if !valid do return false
	}
	return true
}

@(init, private)
ees_reply_register :: proc "contextless" () {
	context = runtime.default_context()
	ees_remote_register_reply(ees_reply_validate)
}

// The offer, grants, rendered input and witness remain in the frame arena.
// The selected graph and store are independently owned through settlement.
@(private)
Ees_Reply_Head :: struct {
	run: ^Ees_Run,
	origin: Ees_Remote_Origin,
	grants: []Ees_Reply_Grant,
	store: rh.Inbound_Store,
	db_open: bool,
}

@(private)
ees_reply_head :: proc(head: ^Ees_Reply_Head, run: ^Ees_Run, a: mem.Allocator) -> Ees_Done {
	origin, live := ees_remote_origin(run)
	if !live do return .Ok
	offer := run.source_offer
	raw, info, read := ees_source_snapshot(run.config.root_fd, "reply-grants.json", a)
	if !read || !rd_same_snapshot(offer.host.remote.reply_info, info) ||
	   evs.digest_bytes(raw) != origin.reply_digest {
		return .Stopped
	}
	grants, parsed := ees_reply_grants(raw, a)
	if !parsed do return .Log_Failed
	head^ = {run = run, origin = origin, grants = grants}
	return .Ok
}

@(private)
ees_reply_grant_slot :: proc(head: ^Ees_Reply_Head, rule: Ees_Rule) -> ^Ees_Reply_Grant {
	if head.run == nil || rule.routine do return nil
	for &g in head.grants {
		if g.rule == rule.id && g.workflow == rule.workflow && g.channel == head.origin.route.channel &&
		   ees_reply_reader_match(g, head.origin.descriptor, head.origin.grant_digest) {
			return &g
		}
	}
	return nil
}

@(private)
ees_reply_grant_for :: proc(head: ^Ees_Reply_Head, rule: Ees_Rule) -> (Ees_Reply_Grant, bool) {
	g := ees_reply_grant_slot(head, rule)
	if g == nil do return {}, false
	return g^, true
}

// Render the exact reply inputs and reserve projection space for every live
// reply rule before the first effect. Admission checks the real ID again.
@(private)
ees_reply_preflight :: proc(head: ^Ees_Reply_Head, log: ^Ees_Log, rules: []Ees_Rule, events: ^evs.Doc,
	envelope: evs.Envelope, rendered: string, guard: ^Ees_Guard) -> Ees_Done {
	if head.run == nil do return .Ok
	a := ees_guard_allocator(guard)
	planned: [100]evs.Receipt
	count := 0
	for rule in rules {
		if rule.source != envelope.source_id do continue
		grant := ees_reply_grant_slot(head, rule)
		if grant == nil do continue
		grant.input = ees_reply_input(head.run, rule, events, envelope, a) or_else ""
		if grant.input == "" do return .Memory if guard.failures != 0 else .Log_Failed
		id := evs.receipt_id(envelope.source_id, envelope.event_id, rule.id)
		text, err := strings.clone(string(id[:]), a)
		if err != nil do return .Memory
		r := evs.Receipt{receipt_id = text, source_id = envelope.source_id, event_id = envelope.event_id,
			rule_id = rule.id, envelope = rendered, outcome = .Dispatched,
			detail = "session-00000000000000000000000000000000", agent_access = .None}
		_, present, checked := ees_reply_prior(log, r)
		if !checked do return .Log_Failed
		if !present {
			if count == len(planned) do return .Log_Failed
			planned[count] = r
			count += 1
		}
	}
	return ees_log_room(log, guard, ..planned[:count]) if count != 0 else .Ok
}

@(private)
ees_reply_select :: proc(run: ^Ees_Run, grant: Ees_Reply_Grant) -> (catalog.Inbound_Selection, Ees_Done) {
	access, found := catalog_cli_root(.Read, "")
	if found != .Ready do return {}, .Log_Failed
	defer catalog_close_root(access.root)
	if !ees_scope_admitted(run.opts.scope, access.root, run.config.directory) do return {}, .Log_Failed
	owner, opened := catalog.open_copy(access.root)
	if opened != .None do return {}, ees_reply_catalog_error(opened)
	selected, status := ees_reply_select_owned(&owner, grant)
	if catalog.close(&owner) != .None {
		if status == .Ok do _ = catalog.finish_inbound(&selected)
		return {}, .Uncertain
	}
	return selected, status
}

@(private)
ees_reply_catalog_error :: proc(error: catalog.Error) -> Ees_Done {
	return .Busy if error == .Busy || error == .In_Use else .Log_Failed
}

@(private)
ees_reply_select_owned :: proc(owner: ^catalog.Owner, grant: Ees_Reply_Grant) -> (catalog.Inbound_Selection, Ees_Done) {
	detail, err := catalog.registry_detail(owner, EES_REPLY_CALLER, grant.workflow, true, context.allocator, require_complete_file = true)
	if err != .None do return {}, ees_reply_catalog_error(err)
	defer catalog.release_registry_detail(&detail, context.allocator)
	if !ees_reply_snapshot_match(grant, owner, &detail) do return {}, .Log_Failed
	key := catalog.Snapshot{owner.root.authority, detail.head.id, grant.sequence}
	selected, held := catalog.select_inbound(owner, EES_REPLY_CALLER, key, {detail.revision,detail.instance}, context.allocator)
	return selected, .Ok if held == .None else ees_reply_catalog_error(held)
}

@(private)
ees_reply_input :: proc(run: ^Ees_Run, rule: Ees_Rule, doc: ^evs.Doc, envelope: evs.Envelope, a: mem.Allocator) -> (value: string, ok: bool) {
	pairs := evs.render_template(&run.config.doc, rule.template, doc, envelope,
		{ph.MAX_INPUT_BINDINGS, ph.MAX_INPUT_BYTES}, a) or_return
	slice.sort_by(pairs[:], proc(a, b: evs.Pair) -> bool {return a.name < b.name})
	wire := evs.writer(a, rh.INBOUND_VALUE_LIMIT)
	evs.put(&wire, "{")
	for pair, i in pairs {
		if i > 0 do evs.put(&wire, ",")
		evs.put_quoted(&wire, pair.name)
		evs.put(&wire, ":")
		evs.put_quoted(&wire, pair.value)
	}
	evs.put(&wire, "}")
	return string(wire.bytes[:]), !wire.failed
}

@(private)
ees_reply_now :: proc(_: rawptr = nil) -> tr.Instant {
	return tr.from_unix_nanos(time.time_to_unix_nano(time.now()))
}

@(private)
ees_reply_status :: proc(status: rh.Inbound_Status) -> Ees_Done {
	#partial switch status {
	case .Delivered, .Rejected, .No_Effect, .Uncertain: return .Ok
	case .Busy: return .Busy
	case .Quota: return .Full
	case .Unknown: return .Uncertain
	case .Denied: return .Stopped
	}
	return .Log_Failed
}

// Durable E2 witness. One bounded file per source/rule is reused only after
// the owner has advanced past its previous head. A session commit alone
// cannot supply this independent evidence.
@(private)
Ees_Reply_Witness :: struct {
	name: [72]u8,
	stamp: [64]u8,
	info: posix.stat_t,
	present: bool,
	pending: rh.Inbound_Recovery,
}

@(private)
ees_reply_witness_read :: proc(head: ^Ees_Reply_Head, receipt: evs.Receipt, key: rh.Inbound_Key, w: ^Ees_Reply_Witness, a: mem.Allocator) -> bool {
	offer := head.run.source_offer
	cp := offer.cp
	name := evs.digest_text(evs.digest_fields({"noko.events.reply-witness.v1", receipt.source_id, receipt.rule_id}))
	copy(w.name[:], name[:])
	copy(w.name[64:], ".reply")
	tag := evs.writer(a, 128)
	evs.put_integer(&tag, cp.remote_position.batch)
	evs.put(&tag, "/")
	evs.put_integer(&tag, i64(cp.head))
	evs.put(&tag, "/")
	evs.put_integer(&tag, cp.generation)
	evs.put(&tag, "/")
	evs.put_integer(&tag, cp.attempt)
	if tag.failed do return false
	binding := head.origin.ticket.binding
	w.stamp = evs.digest_text(evs.digest_fields({string(binding[:]), cp.batch, cp.pins, cp.rules, cp.log_generation,
		string(tag.bytes[:]), receipt.receipt_id, receipt.envelope, head.origin.route.channel, head.origin.route.message_id}))
	w.pending.key = key
	dir := posix.FD(offer.reader.store.dir)
	file := cstring(&w.name[0])
	if posix.fstatat(dir, file, &w.info, {.SYMLINK_NOFOLLOW}) != .OK do return posix.errno() == .ENOENT
	if !ees_remote_private_named(i32(dir), file) do return false
	raw, info, read := ees_source_snapshot(i32(dir), file, a)
	if !read || !rd_same_snapshot(info, w.info) do return false
	d := evs.parse(raw, a, 4) or_return
	if d.nodes[0].kind != .Object || d.nodes[0].count != 6 do return false
	batch_node := evs.member_of_kind(&d, 0, "batch", .Number) or_return
	head_node := evs.member_of_kind(&d, 0, "head", .Number) or_return
	batch := evs.parse_integer(d.nodes[batch_node].text) or_return
	index := evs.parse_integer(d.nodes[head_node].text) or_return
	stamp := evs.source_text(&d, 0, "stamp")
	witness := evs.source_text(&d, 0, "witness")
	if !evs.remote_digest_string(stamp) || !evs.remote_digest_string(witness) || batch < 0 || index < 0 do return false
	if batch < cp.remote_position.batch || (batch == cp.remote_position.batch && index < i64(cp.head)) do return true
	if batch != cp.remote_position.batch || index != i64(cp.head) || stamp != string(w.stamp[:]) do return false
	origin := evs.source_text(&d, 0, "origin")
	workflow := evs.source_text(&d, 0, "workflow")
	if !evs.remote_identifier(workflow) || len(origin) != 33+len(workflow) ||
	   origin[32] != '/' || origin[33:] != workflow ||
	   (key.origin != "" && (key.origin != origin || key.workflow != workflow)) {return false}
	w.pending.key = {origin, workflow, key.receipt}
	copy(w.pending.witness[:], witness)
	w.present = true
	return true
}

@(private)
ees_reply_witness_write :: proc(head: ^Ees_Reply_Head, w: ^Ees_Reply_Witness, witness: rh.Inbound_Witness, a: mem.Allocator) -> bool {
	if w.present do return w.pending.witness == witness && rd_sync(head.run.source_offer.reader.store.dir)
	offer := head.run.source_offer
	dir := offer.reader.store.dir
	file := cstring(&w.name[0])
	current: posix.stat_t
	stat := posix.fstatat(posix.FD(dir), file, &current, {.SYMLINK_NOFOLLOW})
	if w.info.st_ino == 0 {
		if stat == .OK || posix.errno() != .ENOENT do return false
	} else if stat != .OK || !rd_same_snapshot(w.info, current) {
		return false
	}
	wire := evs.writer(a, 640)
	evs.put(&wire, `{"origin":`)
	evs.put_quoted(&wire, w.pending.key.origin)
	evs.put(&wire, `,"workflow":`)
	evs.put_quoted(&wire, w.pending.key.workflow)
	evs.put(&wire, `,"batch":`)
	evs.put_integer(&wire, offer.cp.remote_position.batch)
	evs.put(&wire, `,"head":`)
	evs.put_integer(&wire, i64(offer.cp.head))
	evs.put(&wire, `,"stamp":`)
	evs.put_quoted(&wire, string(w.stamp[:]))
	evs.put(&wire, `,"witness":`)
	digest := witness
	evs.put_quoted(&wire, string(digest[:]))
	evs.put(&wire, "}")
	if wire.failed || !ees_checkpoint_current(&offer.reader.store) ||
	   !ees_state_publish(dir, file, wire.bytes[:], &w.info) {
		return false
	}
	w.pending.witness, w.present = witness, true
	return true
}

@(private)
Ees_Reply_Run :: struct {
	head: ^Ees_Reply_Head,
	selection: catalog.Inbound_Selection,
	store: ^rh.Inbound_Store,
	binding: rh.Inbound_Binding,
	log: ^Ees_Log,
	guard: ^Ees_Guard,
	receipt: evs.Receipt,
	witness: ^Ees_Reply_Witness,
	reservation: Ees_Done,
	session_text: []u8, // room for the exact committed ID before admission
}

@(private)
ees_reply_reserve :: proc(user: rawptr, id: rh.Inbound_ID) -> rh.Inbound_Status {
	job := (^Ees_Reply_Run)(user)
	session := id
	r := job.receipt
	r.outcome, r.detail = .Dispatched, rh.inbound_session_id(&session)
	job.reservation = ees_log_room(job.log, job.guard, r)
	#partial switch job.reservation {
	case .Ok: return .Committed
	case .Full: return .Quota
	}
	return .Unavailable
}

@(private)
ees_reply_current :: proc(user: rawptr, binding: rh.Inbound_Binding) -> bool {
	job := (^Ees_Reply_Run)(user)
	run := job.head.run
	if binding != job.binding || rh.inbound_events_fd(job.store) < 0 ||
	   (job.witness.present && !ees_reply_witness_current(job)) ||
	   !ees_remote_reply_current(run, job.head.origin) {
		return false
	}
	access, found := catalog_cli_root(.Read, "")
	if found != .Ready do return false
	defer catalog_close_root(access.root)
	if !ees_scope_admitted(run.opts.scope, access.root, run.config.directory) do return false
	owner, opened := catalog.open_copy(access.root)
	if opened != .None do return false
	checked := catalog.check_inbound(&owner, EES_REPLY_CALLER, job.selection, context.allocator)
	return catalog.close(&owner) == .None && checked == .None
}

@(private)
ees_reply_prior :: proc(log: ^Ees_Log, receipt: evs.Receipt) -> (prior: evs.Receipt, found, valid: bool) {
	for row in log.receipts {
		if row.receipt_id != receipt.receipt_id && evs.receipt_key(row) != evs.receipt_key(receipt) do continue
		if found || row.receipt_id != receipt.receipt_id || evs.receipt_key(row) != evs.receipt_key(receipt) ||
		   row.original_receipt_id != "" || row.envelope != receipt.envelope ||
		   row.outcome != .Dispatched || row.agent_access != .None {
			return {}, false, false
		}
		prior, found = row, true
	}
	return prior, found, true
}

@(private)
ees_reply_witness_current :: proc(job: ^Ees_Reply_Run) -> bool {
	offer := job.head.run.source_offer
	dir := offer.reader.store.dir
	name := cstring(&job.witness.name[0])
	file_info: posix.stat_t
	return ees_checkpoint_current(&offer.reader.store) && ees_remote_private_named(dir, name) &&
		posix.fstatat(posix.FD(dir), name, &file_info, {.SYMLINK_NOFOLLOW}) == .OK &&
		rd_same_snapshot(job.witness.info, file_info)
}

@(private)
ees_reply_projection :: proc(job: ^Ees_Reply_Run, key: rh.Inbound_Key, id: rh.Inbound_ID, witness: rh.Inbound_Witness) -> bool {
	if key != job.witness.pending.key || witness != job.witness.pending.witness || !ees_reply_witness_current(job) do return false
	run := job.head.run
	offer := run.source_offer

	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return false
	defer virtual.arena_destroy(&scratch)
	guard: Ees_Guard
	a := ees_guard_init(&guard, virtual.arena_allocator(&scratch))
	log: Ees_Log
	opened := ees_log_open(&log, run.config.root_fd, false, .Serve, &run.agents, &guard, existing_only = true, try_once = true)
	verified := false
	if opened == .Ok && log.fd >= 0 && !log.needs_lf {
		same_generation := offer.cp.armed && ees_remote_preflight(run, &log, {}, a) == .Ok
		prior, found, valid := ees_reply_prior(&log, job.receipt)
		session := id
		verified = same_generation && valid && found &&
			prior.detail == rh.inbound_session_id(&session) && ees_log_stable(&log, run.config.root_fd)
	}
	return ees_log_close(&log) && verified
}

@(private)
ees_reply_projected_binding :: proc(user: rawptr, binding: rh.Inbound_Binding, id: rh.Inbound_ID) -> bool {
	job := (^Ees_Reply_Run)(user)
	witness := rh.inbound_binding_witness(binding) or_return
	return ees_reply_projection(job, binding.key, id, witness)
}

@(private)
ees_reply_projected_recovery :: proc(user: rawptr, key: rh.Inbound_Key, id: rh.Inbound_ID, witness: rh.Inbound_Witness) -> bool {
	return ees_reply_projection((^Ees_Reply_Run)(user), key, id, witness)
}

@(private)
ees_reply_dispatch :: proc(head: ^Ees_Reply_Head, grant: Ees_Reply_Grant, log: ^Ees_Log, receipt: evs.Receipt, guard: ^Ees_Guard, matching: int) -> (Ees_Item, Ees_Done) {
	run := head.run
	a := ees_guard_allocator(guard)
	if !head.db_open {
		opened := rh.inbound_open(&head.store, run.config.root, run.config.root_fd)
		if opened != .Committed do return {}, ees_reply_status(opened)
		head.db_open = true
	}
	key := rh.Inbound_Key{grant.origin, grant.workflow, receipt.receipt_id}
	witness: Ees_Reply_Witness
	if !ees_reply_witness_read(head, receipt, key, &witness, a) do return {}, .Unrecorded
	job := Ees_Reply_Run{head = head, store = &head.store, log = log, guard = guard, receipt = receipt, witness = &witness}
	_, recorded, valid := ees_reply_prior(log, receipt)
	if !valid do return {}, .Log_Failed
	id: rh.Inbound_ID
	found := rh.Inbound_Status.No_Effect
	if witness.present {
		id, found = rh.inbound_find_pending(&head.store, witness.pending)
	}
	if found != .Duplicate && (recorded || found != .No_Effect) {
		return {}, .Unrecorded if recorded || found == .Conflict else ees_reply_status(found)
	}

	custody: rh.Inbound_Custody
	defer if custody.store != nil do _ = rh.inbound_custody_close(&custody)
	defer if job.selection.serial != 0 do _ = catalog.finish_inbound(&job.selection)
	session_text, allocation := make([]u8, len(id.value), a)
	if allocation != nil do return {}, .Memory
	job.session_text = session_text
	fresh := false
	if found == .No_Effect {
		if !ees_source_effect(run, log) do return {}, .Stopped
		if head.origin.ticket.generation != u64(run.source_offer.cp.generation) do return {}, .Log_Failed
		prepared := ees_reply_prepare(&job, grant, a)
		if prepared != .Ok do return {}, prepared
		exact := rh.inbound_binding_witness(job.binding) or_else {}
		if exact == {} || guard.failures != 0 do return {}, .Memory if guard.failures != 0 else .Log_Failed
		if !ees_reply_current(&job, job.binding) do return {}, .Busy
		if !ees_reply_witness_write(head, &witness, exact, a) do return {}, .Uncertain
		ees_reply_test_cut("witnessed")
		id, found = rh.inbound_admit(&head.store, job.binding, {&job,ees_reply_reserve,ees_reply_current}, ees_reply_now(), &custody)
		if job.reservation != .Ok do return {}, job.reservation
		if found == .Unknown {
			id, found = rh.inbound_find_pending(&head.store, witness.pending)
			if found == .No_Effect do return {}, .Busy
		}
		fresh = found == .Committed
		if !fresh && found != .Duplicate do return {}, ees_reply_status(found)
	} else {
		// Reacquire the exact definition while authority can be reconstructed.
		// If it changed since the owner offered this head, only the durable
		// witness may settle the previous session. Recovery never gains custody.
		prepared := ees_reply_prepare(&job, grant, a)
		if prepared == .Busy || prepared == .Memory do return {}, prepared
		if prepared == .Ok {
			exact, verified := rh.inbound_binding_witness(job.binding)
			if !verified || exact != witness.pending.witness do return {}, .Unrecorded
		}
	}

	if fresh do ees_reply_test_cut("admitted")
	r, projected := ees_reply_write_projection(&job, id, a)
	if projected != .Ok do return {}, projected
	status: rh.Inbound_Status
	if fresh {
		progress := rh.Inbound_Progress{&job, ees_reply_projected_binding, ees_reply_current}
		status = ees_reply_drive(&job, &custody, progress)
		if !rh.inbound_custody_close(&custody) do return {}, .Uncertain
		if catalog.finish_inbound(&job.selection) != .None do return {}, .Uncertain
	} else {
		status = ees_reply_recover_projected(&job, id)
		if job.selection.serial != 0 && catalog.finish_inbound(&job.selection) != .None do return {}, .Uncertain
	}
	if done := ees_reply_status(status); done != .Ok do return {}, done
	reopened := ees_log_open(log, run.config.root_fd, true, .Serve, &run.agents, guard, matching, existing_only = true, try_once = true)
	log.fault = run.fault
	if reopened != .Ok do return {}, reopened
	current, exists, exact := ees_reply_prior(log, r)
	if !exact || !exists || current.detail != r.detail || !run.source_offer.cp.armed ||
	   ees_remote_preflight(run, log, {}, a) != .Ok {return {}, .Unrecorded}
	return {r, !fresh}, .Ok
}

@(private)
ees_reply_write_projection :: proc(job: ^Ees_Reply_Run, id: rh.Inbound_ID, a: mem.Allocator) -> (evs.Receipt, Ees_Done) {
	run := job.head.run
	log := job.log
	if !ees_log_refresh(log, run.config.root_fd) do return {}, .Unrecorded
	session := id
	if len(job.session_text) == 0 {
		buffer, error := make([]u8, len(session.value), a)
		if error != nil do return {}, .Memory
		job.session_text = buffer
	}
	copy(job.session_text, session.value[:])
	r := job.receipt
	r.outcome, r.agent_access, r.detail = .Dispatched, .None, string(job.session_text)
	prior, recorded, valid := ees_reply_prior(log, r)
	if !valid do return {}, .Unrecorded
	if recorded {
		if log.needs_lf || prior.detail != r.detail || !ees_log_sync(log, .Reuse_Log, r.receipt_id) {
			return {}, .Unrecorded
		}
	} else if appended := ees_log_append(log, job.guard, r); appended != .Ok {
		return {}, ees_unsettled(appended, false)
	}
	if !ees_log_refresh(log, run.config.root_fd) ||
	   ees_reply_projection_cut(log, r.receipt_id, .Directory) ||
	   !rd_sync(run.config.root_fd) || !ees_log_close(log) {
		return {}, .Uncertain
	}
	ees_reply_test_cut("projected")
	return r, .Ok
}

@(private)
ees_reply_recover_projected :: proc(job: ^Ees_Reply_Run, id: rh.Inbound_ID) -> rh.Inbound_Status {
	return rh.inbound_recover(job.store, id, job.witness.pending, {job, ees_reply_projected_recovery}, ees_reply_now())
}

// Terminal-only handoff for the owner of a verified, armed historical head.
// The caller still owns the nonblocking source and log locks and supplies a
// previously admitted writer on the same pinned BASE. This can repair the
// receipt and settle its exact old session when current grants cannot be
// reconstructed. It never advances a checkpoint or activates a session.
// matched says that a same-head witness exists. After a projection, log is
// closed and the caller may reopen it before processing any other rule.
ees_reply_recover_armed :: proc(run: ^Ees_Run, store: ^rh.Inbound_Store, log: ^Ees_Log, receipt: evs.Receipt,
	guard: ^Ees_Guard) -> (matched: bool, done: Ees_Done) {
	if run == nil || store == nil || log == nil || guard == nil do return false, .Stopped
	offer := run.source_offer
	if run.mode != .Serve || !run.opts.chat_replies || offer == nil || offer.host.read_only ||
	   offer.reader.mode != .Remote || !offer.cp.armed {return false, .Stopped}
	device, inode, pinned := ees_identity(rh.inbound_events_fd(store))
	root_device, root_inode, configured := ees_identity(run.config.root_fd)
	if !pinned || !configured || device != root_device || inode != root_inode do return false, .Stopped
	platform, _ := ees_reply_platform(offer.reader.remote.descriptor.operation)
	cp := offer.cp
	if platform == .Invalid || cp.head < 0 || cp.head >= len(cp.events) || cp.head >= len(cp.routes) ||
	   receipt.envelope != cp.events[cp.head] || receipt.source_id != offer.reader.binding.id {return false, .Stopped}
	id := evs.receipt_id(receipt.source_id, receipt.event_id, receipt.rule_id)
	if string(id[:]) != receipt.receipt_id do return false, .Log_Failed
	a := ees_guard_allocator(guard)
	d, parsed := evs.parse(transmute([]u8)receipt.envelope, a, evs.MAX_CONFIG_DEPTH-1)
	if !parsed do return false, .Log_Failed
	envelope, shaped := evs.envelope_full(&d)
	if !shaped || envelope.source_id != receipt.source_id || envelope.event_id != receipt.event_id do return false, .Log_Failed
	if checked := ees_remote_preflight(run, log, {}, a); checked != .Ok do return false, checked
	head := Ees_Reply_Head{run = run, origin = {ticket = {binding = offer.reader.store.binding}, route = cp.routes[cp.head]}}
	witness: Ees_Reply_Witness
	if !ees_reply_witness_read(&head, receipt, {receipt = receipt.receipt_id}, &witness, a) do return false, .Unrecorded
	if !witness.present do return false, .Ok
	session, status := rh.inbound_find_pending(store, witness.pending)
	if status == .No_Effect {
		// The crash cut before admission has no session to recover.
		_, exists, exact := ees_reply_prior(log, receipt)
		return true, .Ok if exact && !exists else .Unrecorded
	}
	if status != .Duplicate do return true, ees_reply_status(status)
	job := Ees_Reply_Run{head = &head, store = store, log = log, guard = guard, receipt = receipt, witness = &witness}
	if _, projected := ees_reply_write_projection(&job, session, a); projected != .Ok do return true, projected
	return true, ees_reply_status(ees_reply_recover_projected(&job, session))
}

@(private)
ees_reply_prepare :: proc(job: ^Ees_Reply_Run, grant: Ees_Reply_Grant, a: mem.Allocator) -> Ees_Done {
	run := job.head.run
	origin := job.head.origin
	environment := run.source_offer.cp.generation
	if environment <= 0 do return .Log_Failed
	selected, status := ees_reply_select(run, grant)
	if status != .Ok do return status
	job.selection = selected
	view, valid := catalog.inbound_view(selected)
	if !valid do return .Log_Failed
	instance := evs.digest_text(evs.Digest(view.digests.instance))
	reply_digest := evs.digest_text(origin.reply_digest)
	instance_text, instance_err := strings.clone(string(instance[:]), a)
	reply_text, reply_err := strings.clone(string(reply_digest[:]), a)
	if instance_err != nil || reply_err != nil do return .Memory
	platform, operation := ees_reply_platform(origin.descriptor.operation)
	graph := view.graph
	worker := graph.steps[graph.reply_step]
	job.binding = {
		key = job.witness.pending.key, platform = platform, caller = sc.LOCAL_OWNER,
		source = grant.source, rule = grant.rule, account = grant.account, channel = origin.route.channel,
		target = origin.route.message_id, capability = grant.capability, operation = operation,
		endpoint = origin.descriptor.binding.endpoint, source_grants_sha256 = grant.source_digest,
		reply_grants_sha256 = reply_text, workflow_sha256 = grant.revision, instance_sha256 = instance_text,
		sequence = view.key.sequence, environment = environment, source_bytes = string(view.bytes),
		input = grant.input, entry = graph.steps[0].id, worker_step = worker.id, worker_node = graph.nodes[worker.node].id,
	}
	return .Ok
}
