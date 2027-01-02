#+build darwin
package desktopjobs

import "core:mem"
import "core:mem/virtual"
import "core:sync"
import "core:sys/posix"
import app "../appmodel"
import as "../appservice"
import ar "../approot"
import wh "../workerhost"

@(private)
STOP_TERM_MS :: u64(1000)
@(private)
STOP_KILL_MS :: u64(1900)

Authority :: struct {
	user: rawptr,
	observe: proc(user: rawptr) -> app.Desktop_Stamp,
	// Recheck the reviewed profile, provider/model selection, target and grant.
	// Called outside the jobs mutex, before taking an OS slot.
	verify: proc(user: rawptr, admission: app.Desktop_Admission) -> (Reviewed, bool),
	// The Source's exact durable cancellation path, after confirmed journal
	// presence. The socket independently requests cooperative stop.
	cancel: proc(user: rawptr, key: app.Desktop_Key, run: app.Run_Reference, binding: wh.Desktop_Binding),
	incarnation: [32]u8,
}

Reviewed :: struct {
	// Required for Instance Run; Catalog uses the original public parser.
	deadline_ms: u64,
	// The read-only reapplication result for a reviewed Instance Reload.
	replacement: app.Desktop_Digests,
}

Observation :: struct {
	outcome: app.Desktop_Outcome,
	ticket: u64,
	recovered_key, member_generation: u64,
	mode: app.Desktop_Mode,
	target, profile: app.Desktop_Text,
	pid: i32,
	wait_status: i32,
	reaped, orphan_exited, blocked, busy: bool,
}

Hooks :: struct {
	user: rawptr,
	sync: wh.Desktop_Sync_Observer,
	ack: proc(user: rawptr, slot: u8, phase: wh.Desktop_Phase, sent: bool),
}

Jobs :: struct {
	allocator: mem.Allocator,
	home: string,
	dir, owner: i32,
	app_pin: wh.Desktop_File,
	image: wh.Image,
	authority: Authority,
	managed_mode: bool,
	managed: Managed_Binding,
	hooks: Hooks,
	pulse: as.Signal,
	mutex: sync.Mutex,
	ready, draining, started, joined, close_failed: bool,
	publication_close_failed: bool, // protected by mutex
	last_ticket: u64,
	offer_serial: u64,
	offer: Offer,
	pending: [wh.DESKTOP_SLOTS]Pending,
	visible: [wh.DESKTOP_SLOTS]Observation,
	visible_binding: [wh.DESKTOP_SLOTS]wh.Desktop_Binding,
	slots: [wh.DESKTOP_SLOTS]Slot,
}

@(private)
Pending :: struct {
	admission: app.Desktop_Admission,
	arguments: Arguments,
	request: Generation_Request,
	present, stop: bool,
}

@(private)
Slot :: struct {
	saved: wh.Desktop_Slot_Record,
	record: wh.Desktop_Record,
	channel: wh.Desktop_Channel,
	key: app.Desktop_Key,
	request: Generation_Request,
	last: Observation,
	ack: wh.Desktop_Phase,
	pid: i32,
	stop_at: u64,
	term_sent, kill_sent, failed, uncertain, finished, refused: bool,
	started: bool,
	retry_at: u64,
}

// All inputs except Authority.user and the optional Hooks.user are copied or
// duplicated. Both callback owners must live through the physical service join.
open :: proc(home: string, run_dir, owner_lock: i32, authority: Authority,
	a: mem.Allocator, hooks: Hooks = {}) -> (^Jobs, bool) {
	if authority.observe == nil || authority.verify == nil || authority.incarnation == {} {return nil, false}
	image, trusted := wh.desktop_sibling()
	if !trusted {return nil, false}
	return open_pinned(home, run_dir, owner_lock, authority, image, a, hooks)
}

@(private)
open_pinned :: proc(home: string, run_dir, owner_lock: i32, authority: Authority,
	image: wh.Image, a: mem.Allocator, hooks: Hooks) -> (^Jobs, bool) {
	app_fd, status := ar.open(home, .App, false)
	if status != .Ready {return nil, false}
	pin, pinned := wh.desktop_dir_pin(app_fd)
	expected_dir := wh.open_private_dir(app_fd, "run", false)
	app_closed := posix.close(posix.FD(app_fd)) == .OK
	if expected_dir < 0 {return nil, false}
	expected, checked := wh.desktop_dir_pin(expected_dir)
	dir_closed := posix.close(posix.FD(expected_dir)) == .OK
	given, matched := wh.desktop_dir_pin(run_dir)
	if !checked || !matched || !pinned || !app_closed || !dir_closed || given != expected {return nil, false}
	if _, bound := wh.desktop_file_at(run_dir, "app.lock", owner_lock); !bound {return nil, false}
	probe := posix.openat(posix.FD(run_dir), "app.lock", {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if probe < 0 {return nil, false}
	held := wh.desktop_lock_held(i32(probe))
	closed := posix.close(probe) == .OK
	if !held || !closed || !wh.desktop_lock(owner_lock) {return nil, false}
	j, err := new(Jobs, a)
	if err != nil || j == nil {return nil, false}
	j.allocator, j.dir, j.owner = a, -1, -1
	ok := false
	defer if !ok {_ = destroy(j)}
	j.home, err = strings_clone(home, a)
	if err != nil {return nil, false}
	j.dir, j.owner = wh.desktop_dup(run_dir), wh.desktop_dup(owner_lock)
	if j.dir < 0 || j.owner < 0 {return nil, false}
	j.image, j.app_pin, j.authority, j.hooks = image, pin, authority, hooks
	for &slot in j.slots {slot.channel.fd = -1}
	ok = true
	return j, true
}

@(private)
strings_clone :: proc(s: string, a: mem.Allocator) -> (string, mem.Allocator_Error) {
	buf, err := make([]u8, len(s), a)
	if err != nil {return "", err}
	copy(buf, s)
	return string(buf), nil
}

// Call only after appservice reports a physical join. On an uncertain join
// the caller retains the Jobs, owner lock and all callbacks until exit.
destroy :: proc(j: ^Jobs) -> bool {
	if j == nil {return true}
	if j.started && !j.joined {return false}
	for &slot in j.slots {managed_forget_slot(j, &slot)}
	ok := !j.close_failed && !j.publication_close_failed
	if j.dir >= 0 {ok = (posix.close(posix.FD(j.dir)) == .OK) && ok}
	if j.owner >= 0 {ok = (posix.close(posix.FD(j.owner)) == .OK) && ok}
	delete(j.home, j.allocator)
	free(j, j.allocator)
	return ok
}

service :: proc(j: ^Jobs) -> as.Service {
	if j == nil {return {}}
	return {name = "desktop-jobs", policy = .Never, data = j, signal = &j.pulse, run = jobs_run}
}

bind :: proc(j: ^Jobs, runtime: ^app.Desktop_Runtime) {
	if j == nil || runtime == nil {return}
	runtime.jobs, runtime.launch, runtime.stop = j, launch, stop
}

@(private)
copy_pending :: proc(ad: app.Desktop_Admission, a: mem.Allocator) -> (Pending, bool) {
	p := Pending{admission = ad, present = true}
	p.admission.catalog_config_fd, p.admission.catalog_store_fd = -1, -1
	args, copied := arguments_copy(ad.args, a)
	if !copied {return {}, false}
	p.arguments = args
	p.admission.args = args.args
	if ad.choice.mode == .Catalog_Run {
		p.admission.catalog_config_fd = wh.desktop_dup(ad.catalog_config_fd)
		p.admission.catalog_store_fd = wh.desktop_dup(ad.catalog_store_fd)
		if p.admission.catalog_config_fd < 0 || p.admission.catalog_store_fd < 0 {
			_ = pending_clear(&p, a)
			return {}, false
		}
	}
	return p, true
}

@(private)
pending_clear :: proc(p: ^Pending, a: mem.Allocator) -> bool {
	if !p.present {return true}
	c, s := p.admission.catalog_config_fd, p.admission.catalog_store_fd
	ok := c < 0 || posix.close(posix.FD(c)) == .OK
	if s >= 0 {ok = (posix.close(posix.FD(s)) == .OK) && ok}
	arguments_free(&p.arguments, a)
	p^ = {}
	return ok
}

launch :: proc(data: rawptr, ad: app.Desktop_Admission, signal: ^as.Signal) -> app.Desktop_Outcome {
	j := (^Jobs)(data)
	if j == nil || j.managed_mode {
		return {key = ad.key, state = .Refused}
	}
	return launch_pending(j, ad, {}, signal)
}

@(private)
launch_pending :: proc(j: ^Jobs, ad: app.Desktop_Admission, request: Generation_Request,
	signal: ^as.Signal) -> app.Desktop_Outcome {
	out := app.Desktop_Outcome{key = ad.key, state = .Refused}
	if ad.ticket == 0 || ad.choice.preview == {} ||
	   !as.desktop_stamp_valid(ad.key.stamp) || ad.key.section_generation == 0 ||
	   (signal != nil && as.signal_stopped(signal)) {
		managed_abandon(j, request)
		return out
	}
	digest, valid := wh.desktop_arg_digest(ad.args)
	if !valid || digest != ad.choice.operation {
		managed_abandon(j, request)
		return out
	}
	// The enclosing Source selection commit may already hold the owner mutex.
	// The service calls Authority.observe after custody has returned.
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	defer if j.managed_mode && out.state != .Pending {
		managed_abandon_locked(j, request)
	}
	if j.draining || !j.ready || ad.ticket <= j.last_ticket {return out}
	if !j.managed_mode {j.last_ticket = ad.ticket}
	for &v in j.visible {
		if v.blocked && v.target.n == 0 {out.state = .Indeterminate; return out}
	}
	for &p, i in j.pending {
		if p.present || j.visible[i].blocked || j.visible[i].busy {continue}
		copy, copied := copy_pending(ad, j.allocator)
		if !copied {return out}
		if (j.managed_mode && (as.signal_stopped(&j.pulse) ||
		    (signal != nil && as.signal_stopped(signal)))) ||
		   !managed_enqueue(j, ad, request) {
			if !pending_clear(&copy, j.allocator) {
				j.publication_close_failed = true
				out.state = .Indeterminate
			}
			return out
		}
		j.last_ticket = ad.ticket
		copy.request = request
		p = copy
		copy = {}
		j.visible_binding[i] = {}
		target := ad.choice.instance.identity if ad.choice.mode != .Catalog_Run else ad.choice.catalog.id
		out.state = .Pending
		stamp := ad.key.stamp
		profile, _ := app.desktop_text(string(stamp.profile[:stamp.profile_n]))
		j.visible[i] = {outcome = out, ticket = ad.ticket, mode = ad.choice.mode, target = target, profile = profile, busy = true}
		as.signal_notify(&j.pulse)
		return out
	}
	out.state = .Busy
	return out
}

stop :: proc(data: rawptr, ticket: u64, key: app.Desktop_Key) -> app.Desktop_Outcome {
	j := (^Jobs)(data)
	if j == nil || ticket == 0 {return {key = key, state = .Stale}}
	if j.authority.observe(j.authority.user) != key.stamp {return {key = key, state = .Stale}}
	result, binding, exact := stop_request(j, ticket, key)
	if exact && j.authority.cancel != nil {j.authority.cancel(j.authority.user, key, result.run, binding)}
	return result
}

@(private)
stop_request :: proc(j: ^Jobs, ticket: u64, key: app.Desktop_Key) -> (app.Desktop_Outcome, wh.Desktop_Binding, bool) {
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	for v, i in j.visible {
		if v.ticket != ticket || v.outcome.key != key {continue}
		if !v.busy {return v.outcome, {}, false}
		exact := !j.pending[i].stop && app.run_reference_valid(v.outcome.run)
		j.pending[i].stop = true
		result := v.outcome
		result.state = .Requested
		as.signal_notify(&j.pulse)
		return result, j.visible_binding[i], exact
	}
	return {key = key, state = .Stale}, {}, false
}

snapshot :: proc(j: ^Jobs, stamp: app.Desktop_Stamp) -> (out: [wh.DESKTOP_SLOTS]Observation) {
	if j == nil || !as.desktop_stamp_valid(stamp) {return}
	stamp := stamp
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	for &v, i in j.visible {
		if v.outcome.key.stamp == stamp {out[i] = v; continue}
		if v.outcome.key.stamp != {} || (!v.blocked && !v.orphan_exited) {continue}
		if v.member_generation == stamp.member_generation &&
		   app.desktop_string(&v.profile) == string(stamp.profile[:stamp.profile_n]) {
			out[i] = v
			out[i].outcome.key.stamp = stamp
		} else if v.blocked {
			out[i] = {outcome = {state = .Indeterminate}, blocked = true}
		}
	}
	return
}

// Quit first withdraws readiness. The supervisor then stops and joins this
// service before the shell releases its owner, hub or callback storage.
drain :: proc(j: ^Jobs) {
	if j == nil {return}
	if j.managed_mode && j.managed.guard != nil {
		_ = generation_drain(j.managed.guard, j.managed.session)
	}
	sync.mutex_lock(&j.mutex)
	j.draining = true
	j.offer = {}
	sync.mutex_unlock(&j.mutex)
	as.signal_notify(&j.pulse)
}

@(private)
jobs_run :: proc(data: rawptr, signal: ^as.Signal) -> string {
	j := (^Jobs)(data)
	sync.mutex_lock(&j.mutex)
	if j.started {sync.mutex_unlock(&j.mutex); return "already-started"}
	j.started = true
	sync.mutex_unlock(&j.mutex)
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		j.joined = true
		return "workspace"
	}
	defer virtual.arena_destroy(&arena)
	context.temp_allocator = virtual.arena_allocator(&arena)
	if j.managed_mode {
		if !managed_binding_valid(j.managed) {
			drain(j)
			j.joined = true
			return "generation-binding"
		}
		observed := managed_full(j.managed)
		result := generation_preflight(j.managed.guard, j.managed.session, &observed)
		if result.decision != .Accepted || as.signal_stopped(signal) {
			drain(j)
			j.joined = true
			return ""
		}
	}
	for i in 0 ..< len(j.slots) {
		if j.managed_mode && (!managed_live(j) || as.signal_stopped(signal)) {break}
		slot_recover(j, i, true)
	}
	sync.mutex_lock(&j.mutex)
	j.ready = true
	sync.mutex_unlock(&j.mutex)
	for {
		if as.signal_stopped(signal) {drain(j)}
		managed_poll(j)
		live := false
		for i in 0 ..< len(j.slots) {
			slot_turn(j, i)
			if j.managed_mode && !managed_live(j) {drain(j)}
			live = live || j.slots[i].pid != 0
		}
		virtual.arena_free_all(&arena)
		sync.mutex_lock(&j.mutex)
		closing := j.draining
		sync.mutex_unlock(&j.mutex)
		if closing && !live {break}
		if closing {wh.desktop_sleep()}
		else {_ = as.signal_wait(signal, 10)}
	}
	sync.mutex_lock(&j.mutex)
	close_failed := j.close_failed || j.publication_close_failed
	sync.mutex_unlock(&j.mutex)
	j.joined = true
	return "descriptor-close" if close_failed else ""
}

@(private)
publish_visible :: proc(j: ^Jobs, i: int, value: Observation, binding: wh.Desktop_Binding) {
	sync.mutex_lock(&j.mutex)
	if !j.pending[i].present || j.pending[i].admission.ticket == value.ticket {j.visible[i] = value; j.visible_binding[i] = binding}
	sync.mutex_unlock(&j.mutex)
}

@(private)
is_stopping :: proc(j: ^Jobs, i: int) -> bool {
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	return j.draining || j.pending[i].stop || as.signal_stopped(&j.pulse)
}

@(private)
take_pending :: proc(j: ^Jobs, i: int) -> (Pending, Observation, bool) {
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	p := j.pending[i]
	j.pending[i] = {}
	return p, j.visible[i], j.draining || as.signal_stopped(&j.pulse)
}

@(private)
release_pending :: proc(j: ^Jobs, p: ^Pending) -> bool {
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	return pending_clear(p, j.allocator)
}

ready :: proc(j: ^Jobs) -> bool {
	if j == nil {return false}
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	return j.ready && !j.draining && managed_live(j)
}
