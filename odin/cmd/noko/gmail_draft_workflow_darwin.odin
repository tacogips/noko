package main

import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import gmail "../../connectors/gmail"
import gmailwrite "../../connectors/gmailwrite"
import intent "../../connectors/gmailwrite/intent"
import google "../../connectors/google"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
gmail_draft_subject :: proc(view: fp.Gmail_View, binding: rh.Native_Gmail_Binding,
                           preview: rh.Native_Connector_Preview) -> (intent.Subject, bool) {
	coord := preview.snapshot
	if !gmail_workflow_accepts(nil, .Gmail_Draft_Create, view) || !rh.catalog_coord_valid(coord) ||
	   !rh.catalog_id_valid(preview.step) || binding.login == {} {return {}, false}
	subject := intent.Subject{
		snapshot_authority = coord.authority, login = binding.login, sequence = u64be(coord.sequence),
		source = preview.source, instance = preview.instance,
		store = {u64be(binding.app_device), u64be(binding.app_inode),
		         u64be(binding.credential_device), u64be(binding.credential_inode),
		         u64be(binding.google_device), u64be(binding.google_inode)},
	}
	copy(subject.account[:], view.account)
	copy(subject.snapshot_id[:], coord.id)
	copy(subject.step[:], preview.step)
	if !intent.hex_decode(view.mail_sha256, subject.mail[:]) {return {}, false}
	return subject, true
}

@(private)
Gmail_Draft_Store :: struct {
	app, dir: posix.FD,
}

@(private)
gmail_draft_open :: proc(create: bool, binding: ^rh.Native_Gmail_Binding = nil) -> (Gmail_Draft_Store, bool) {
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return {}, false}
	defer delete(home)
	app, ready := approot.open(home, .App, false)
	if ready != .Ready {return {}, false}
	store := Gmail_Draft_Store{app = posix.FD(app), dir = -1}
	owned := false
	defer if !owned {_ = gmail_draft_close(&store)}
	if binding != nil {
		info: posix.stat_t
		if posix.fstat(store.app, &info) != .OK || u64(info.st_dev) != binding.app_device ||
		   u64(info.st_ino) != binding.app_inode {return {}, false}
	}
	store.dir = intent.open_at(store.app, create)
	if store.dir < 0 {return {}, false}
	owned = true
	return store, true
}

@(private)
gmail_draft_close :: proc(store: ^Gmail_Draft_Store) -> bool {
	dir_ok := store.dir < 0 || posix.close(store.dir) == .OK
	app_ok := store.app < 0 || posix.close(store.app) == .OK
	store^ = {-1, -1}
	return dir_ok && app_ok
}

@(private)
gmail_draft_load :: proc(store: ^Gmail_Draft_Store, apply, confirm: string, subject: intent.Subject,
                        key: ^intent.Key, plan: ^intent.Plan) -> bool {
	id: intent.ID
	confirmation: intent.Digest
	return intent.hex_decode(apply, id[:]) && intent.hex_decode(confirm, confirmation[:]) &&
	       intent.key_at(store.dir, false, key) && intent.load(store.dir, id, key, plan) &&
	       plan.subject == subject && intent.equal(plan.confirmation, confirmation) &&
	       intent.linked(store.app, store.dir)
}

@(private)
gmail_draft_read_body :: proc(store: ^Gmail_Draft_Store, plan: ^intent.Plan) -> ([]u8, bool) {
	data, err := make([]u8, int(plan.body_size), context.allocator)
	if err != nil {return nil, false}
	if !intent.load_body(store.dir, plan, data) {
		gmail_draft_wipe(data)
		return nil, false
	}
	return data, true
}

@(private)
gmail_draft_wipe :: proc(data: []u8) {
	mem.zero_explicit(raw_data(data), len(data))
	delete(data)
}

@(private)
Gmail_Draft_Clock :: struct {
	sample: Maybe(i64),
	witness_consume: proc(now: i64) -> bool,
}

@(private)
gmail_draft_now :: proc(clock: Gmail_Draft_Clock) -> i64 {
	if now, fixed := clock.sample.?; fixed {return now}
	return gmail_workflow_now(nil)
}

@(private)
gmail_draft_cleanup :: proc(store: ^Gmail_Draft_Store, plan: ^intent.Plan, key: ^intent.Key,
                            now: i64, clock: Gmail_Draft_Clock) {
	// For a hypothetical sample, allow only consumed cleanup. Using the
	// authenticated issue time also protects an unused body if status
	// observes different marker state than the preceding eligibility check.
	cleanup_now := i64(plan.issued) if clock.sample != nil else now
	_, _ = intent.status(store.dir, plan, key, cleanup_now)
}

@(private)
gmail_workflow_draft_approval :: proc(_: rawptr, view: fp.Gmail_View, binding: rh.Native_Gmail_Binding,
                                     preview: rh.Native_Connector_Preview, apply, confirm: string,
                                     fresh: bool) -> ([32]u8, bool) {
	return gmail_draft_approval(view, binding, preview, apply, confirm, fresh, {})
}

@(private)
gmail_draft_approval :: proc(view: fp.Gmail_View, binding: rh.Native_Gmail_Binding,
                             preview: rh.Native_Connector_Preview, apply, confirm: string,
                             fresh: bool, clock: Gmail_Draft_Clock) -> ([32]u8, bool) {
	subject, valid := gmail_draft_subject(view, binding, preview)
	if !valid {return {}, false}
	bound := binding
	store, opened := gmail_draft_open(false, &bound)
	if !opened {return {}, false}
	defer if store.app >= 0 {_ = gmail_draft_close(&store)}
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan: intent.Plan
	if !gmail_draft_load(&store, apply, confirm, subject, &key, &plan) {return {}, false}
	now := gmail_draft_now(clock)
	if fresh {
		if !intent.current(&plan, now) || !intent.unused(store.dir, &plan) {
			gmail_draft_cleanup(&store, &plan, &key, now, clock)
			return {}, false
		}
		body, intact := gmail_draft_read_body(&store, &plan)
		if !intact {return {}, false}
		gmail_draft_wipe(body)
		if !intent.unused(store.dir, &plan) || !intent.current(&plan, gmail_draft_now(clock)) {return {}, false}
	} else if !intent.current(&plan, now) || !intent.unused(store.dir, &plan) {
		// Verify the same commitment after consumption/expiry. Disk cleanup
		// cannot turn an authenticated recovery into a new dispatch.
		gmail_draft_cleanup(&store, &plan, &key, now, clock)
	}
	linked := intent.linked(store.app, store.dir)
	if !gmail_draft_close(&store) || !linked {return {}, false}
	return ([32]u8)(plan.confirmation), true
}

@(private)
Gmail_Draft_Guard :: struct {
	work: ^rh.Native_Gmail_Work,
	store: ^Gmail_Draft_Store,
	plan: ^intent.Plan,
	key: ^intent.Key,
	physical: intent.Physical,
	lease: ^auth.Lease,
	clock: Gmail_Draft_Clock,
}

@(private)
gmail_draft_current :: proc(guard: ^Gmail_Draft_Guard) -> bool {
	return !transport.cancelled((^transport.Cancel)(guard.work.cancel)) &&
	       time.tick_diff(time.tick_now(), guard.work.deadline) > 0 &&
	       intent.current(guard.plan, gmail_draft_now(guard.clock)) && intent.linked(guard.store.app, guard.store.dir)
}

@(private)
gmail_draft_refresh_active :: proc(ctx: rawptr) -> bool {
	g := (^Gmail_Draft_Guard)(ctx)
	return gmail_draft_current(g) && g.work.active(g.work.live_ctx)
}

@(private)
gmail_draft_refresh_live :: proc(ctx: rawptr) -> bool {
	g := (^Gmail_Draft_Guard)(ctx)
	return gmail_draft_current(g) && g.work.live(g.work.live_ctx)
}

@(private)
gmail_draft_record_live :: proc(guard: ^Gmail_Draft_Guard) -> bool {
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	record: intent.Plan
	return intent.linked(guard.store.app, guard.store.dir) && intent.key_at(guard.store.dir, false, &key) &&
	       intent.equal(intent.Digest(key), intent.Digest(guard.key^)) &&
	       intent.load(guard.store.dir, guard.plan.id, &key, &record) && record == guard.plan^
}

@(private)
gmail_draft_send_live :: proc(ctx: rawptr) -> bool {
	g := (^Gmail_Draft_Guard)(ctx)
	return gmail_draft_current(g) && intent.dispatch_matches(g.store.dir, g.plan, g.key, g.physical) &&
	       gmail_workflow_lease_live(g.work, g.lease)
}

@(private)
gmail_workflow_draft :: proc(_: rawptr, work: ^rh.Native_Gmail_Work) -> (rh.Native_Gmail_Draft, rh.Native_Result) {
	if work == nil || work.cancel == nil || work.active == nil || work.live == nil {return {}, .Refused}
	if !work.live(work.live_ctx) {return {}, .Stopped}
	token_family, token_route := registry.find(google.SERVICE)
	mail_family, mail_route := registry.find("gmail-write")
	if !token_route || !mail_route {return {}, .Failed}
	tokens, mail: transport.Client
	defer transport.client_close(&tokens)
	defer transport.client_close(&mail)
	if transport.client_open(&tokens, {hosts = token_family.hosts}) != .None ||
	   transport.client_open(&mail, {hosts = mail_family.hosts}) != .None {return {}, .Failed}
	return gmail_draft_dispatch(work, &tokens, &mail)
}

// Clients are already restricted by the host. Tests can use the transport's
// in-process loopback grant without adding a shipping CLI fixture switch.
@(private)
gmail_draft_dispatch :: proc(work: ^rh.Native_Gmail_Work, tokens, mail: ^transport.Client,
                            clock: Gmail_Draft_Clock = {}) -> (rh.Native_Gmail_Draft, rh.Native_Result) {
	subject, valid := gmail_draft_subject(work.view, work.binding, work.dispatch.preview)
	ticket := work.dispatch.ticket
	if !valid || work.approval == {} || work.dispatch.policy == {} || work.dispatch.inode == 0 ||
	   ticket.run_id == 0 || ticket.serial == 0 || ticket.wave != 0 || ticket.item != 0 {return {}, .Refused}
	store, opened := gmail_draft_open(false, &work.binding)
	if !opened {return {}, .Refused}
	defer if store.app >= 0 {_ = gmail_draft_close(&store)}
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan: intent.Plan
	if !gmail_draft_load(&store, work.apply, work.confirm, subject, &key, &plan) ||
	   !intent.equal(plan.confirmation, intent.Digest(work.approval)) {return {}, .Refused}
	if !intent.unused(store.dir, &plan) {return {}, .Lost}
	now := gmail_draft_now(clock)
	if !intent.current(&plan, now) {
		gmail_draft_cleanup(&store, &plan, &key, now, clock)
		return {}, .Refused
	}
	body, loaded := gmail_draft_read_body(&store, &plan)
	if !loaded {
		if !intent.unused(store.dir, &plan) {return {}, .Lost}
		return {}, .Refused
	}
	defer gmail_draft_wipe(body)
	physical := intent.Physical{policy = work.dispatch.policy, device = u64be(work.dispatch.device),
		inode = u64be(work.dispatch.inode), run = u64be(ticket.run_id), serial = u32be(ticket.serial),
		step = u32be(ticket.step), wave = u32be(ticket.wave), item = u32be(ticket.item)}
	// lifetime: all referenced values are owned by this synchronous call or
	// borrowed from the joined native worker.
	guard := Gmail_Draft_Guard{work = work, store = &store, plan = &plan, key = &key, physical = physical, clock = clock}
	bounded := work^
	bounded.live_ctx, bounded.live, bounded.active = &guard, gmail_draft_refresh_live, gmail_draft_refresh_active
	lease, acquired := gmail_workflow_lease(&bounded, tokens)
	if acquired != .Ok {return {}, .Refused}
	defer auth.lease_destroy(&lease)
	guard.lease = &lease
	if !gmail_workflow_lease_live(&bounded, &lease) {return {}, .Stopped}
	if !gmail_draft_record_live(&guard) {return {}, .Refused}
	consume_now := gmail_draft_now(clock)
	if clock.witness_consume != nil && !clock.witness_consume(consume_now) {return {}, .Failed}
	if !intent.consume(store.dir, &plan, &key, physical, body, consume_now) ||
	   !gmail_draft_send_live(&guard) {return {}, .Lost}
	env := gmail.Env{client = mail, cancel = (^transport.Cancel)(work.cancel), bearer = lease.access}
	reply := gmailwrite.send_reviewed(&env, body, {work.deadline, {&guard, gmail_draft_send_live}})
	if reply.outcome == .Uncertain || !gmail_draft_record_live(&guard) ||
	   !gmail_workflow_lease_live(work, &lease) {return {}, .Lost}
	status := intent.Status.Created if reply.outcome == .Created else intent.Status.Rejected
	if !intent.finish(store.dir, &plan, &key, physical, status, string(reply.id[:reply.length])) ||
	   !gmail_draft_close(&store) {return {}, .Lost}
	if status == .Rejected {return {}, .Failed}
	return {reply.id, reply.length}, .Ok
}
