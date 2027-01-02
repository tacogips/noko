#+build darwin
package desktopjobs

import "core:sync"
import app "../appmodel"
import as "../appservice"
import wh "../workerhost"

// The same host owns the guard, session and observers through physical join.
// Observers do IO before entering the guard and never run under a Jobs or
// profile selection lock. Only the guard's bounded writer runs in its mutex.
Managed_Binding :: struct {
	guard: ^Generation_Guard,
	session: Generation_Session,
	user: rawptr,
	full: proc(user: rawptr) -> (Generation_Observation, bool),
	names: proc(user: rawptr) -> (Generation_Names, bool),
	control: proc(user: rawptr) -> Managed_Control,
}

Managed_Control :: enum u8 {Lost, Live, Stop}

@(private)
managed_binding_valid :: proc(b: Managed_Binding) -> bool {
	return b.guard != nil && b.session != {} && b.user != nil &&
	       b.full != nil && b.names != nil && b.control != nil
}

@(private)
managed_full :: proc(b: Managed_Binding) -> Generation_Observation {
	observed, collected := b.full(b.user)
	if !collected {return {}}
	return observed
}

@(private)
managed_live :: proc(j: ^Jobs) -> bool {
	if !j.managed_mode {return true}
	if !managed_binding_valid(j.managed) {return false}
	view := generation_view(j.managed.guard)
	return view.life == .Held && view.startup == .Ready && view.session == j.managed.session &&
	       !view.fenced && !view.lost
}

@(private)
managed_poll :: proc(j: ^Jobs) {
	if !j.managed_mode {return}
	b := j.managed
	if !managed_binding_valid(b) {
		drain(j)
		return
	}
	switch b.control(b.user) {
	case .Live:
	case .Stop:
		_ = generation_drain(b.guard, b.session)
	case .Lost:
		_ = generation_lose_owner(b.guard, b.session)
	}
	if !managed_live(j) {drain(j)}
}

// For an operation that does not create a job. Managed callers must have a
// bound table. Ordinary callers should continue through their existing path.
managed_preflight :: proc(j: ^Jobs, stamp: app.Desktop_Stamp, signal: ^as.Signal = nil) -> bool {
	if j == nil || !j.managed_mode || !managed_binding_valid(j.managed) {return false}
	b := j.managed
	observed := managed_full(b)
	result := generation_preflight(b.guard, b.session, &observed)
	return result.decision == .Accepted && managed_source_current(j, stamp, signal)
}

@(private)
managed_source_current :: proc(j: ^Jobs, stamp: app.Desktop_Stamp, signal: ^as.Signal) -> bool {
	if !as.desktop_stamp_valid(stamp) || j.authority.observe(j.authority.user) != stamp ||
	   (signal != nil && as.signal_stopped(signal)) {return false}
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	return j.ready && !j.draining && !as.signal_stopped(&j.pulse)
}

@(private)
managed_route :: proc(mode: app.Desktop_Mode) -> Generation_Route {
	switch mode {
	case .Catalog_Run:
		return .Catalog
	case .Instance_Run, .Instance_Concurrent, .Instance_Reload:
		return .Source
	case .None:
		return .None
	}
	return .None
}

// Call after validating the exact reviewed choice and before entering
// profile selection. The Source retains the cursor until launch publishes
// Pending. On any earlier exit call managed_abandon.
managed_select :: proc(j: ^Jobs, mode: app.Desktop_Mode, stamp: app.Desktop_Stamp,
	signal: ^as.Signal = nil) -> (Generation_Request, bool) {
	if j == nil || !j.managed_mode || !managed_binding_valid(j.managed) {return {}, false}
	b := j.managed
	observed := managed_full(b)
	if !managed_source_current(j, stamp, signal) {return {}, false}
	request, result := generation_select(b.guard, b.session, managed_route(mode), stamp, &observed)
	return request, result.decision == .Accepted
}

// Consume the Catalog reservation cut outside profile selection, immediately
// before runhome.reserve. The guard rechecks the stamp after the installed read.
managed_before_reserve :: proc(j: ^Jobs, request: Generation_Request,
	signal: ^as.Signal = nil) -> bool {
	if j == nil || !j.managed_mode || !managed_binding_valid(j.managed) ||
	   request.session != j.managed.session {return false}
	b := j.managed
	observed := managed_full(b)
	current := j.authority.observe(j.authority.user)
	stopping := signal != nil && as.signal_stopped(signal)
	sync.mutex_lock(&j.mutex)
	stopping = stopping || !j.ready || j.draining || as.signal_stopped(&j.pulse)
	sync.mutex_unlock(&j.mutex)
	result := generation_job_check_full(b.guard, request, .Catalog_Before_Reserve,
		&observed, current, 0, 0, stopping)
	return result.decision == .Accepted
}

// Safe to defer on the Source side. Publication and abandonment serialize on
// Jobs.mutex. Once enqueued, the service owns settlement and cursor release.
managed_abandon :: proc(j: ^Jobs, request: Generation_Request) {
	if j == nil || !j.managed_mode || j.managed.guard == nil || request.session != j.managed.session {return}
	sync.mutex_lock(&j.mutex)
	defer sync.mutex_unlock(&j.mutex)
	managed_abandon_locked(j, request)
}

@(private)
managed_abandon_locked :: proc(j: ^Jobs, request: Generation_Request) {
	view, present := generation_request_view(j.managed.guard, request)
	if present && view.ticket == 0 {
		_ = generation_forget(j.managed.guard, request)
	}
}

// Can run inside the existing selection commit. No owner/host callbacks or
// installed reads occur here. A missing cursor cannot use the ordinary path.
launch_managed :: proc(data: rawptr, ad: app.Desktop_Admission, request: Generation_Request,
	signal: ^as.Signal) -> app.Desktop_Outcome {
	j := (^Jobs)(data)
	if j == nil || !j.managed_mode || !managed_binding_valid(j.managed) ||
	   request.session != j.managed.session || request.serial == 0 {
		return {key = ad.key, state = .Refused}
	}
	return launch_pending(j, ad, request, signal)
}

@(private)
managed_enqueue :: proc(j: ^Jobs, ad: app.Desktop_Admission, request: Generation_Request) -> bool {
	b := j.managed
	if !j.managed_mode {return true}
	view, found := generation_request_view(b.guard, request)
	if !found || view.route != managed_route(ad.choice.mode) {return false}
	return generation_enqueue(b.guard, request, ad.key.stamp, ad.ticket).decision == .Accepted
}

@(private)
managed_forget_slot :: proc(j: ^Jobs, s: ^Slot) {
	if j.managed_mode && j.managed.guard != nil && s.request.serial != 0 {
		_ = generation_forget(j.managed.guard, s.request)
		s.request = {}
	}
}

@(private)
managed_send_sample :: proc(j: ^Jobs, i: int) -> Generation_Send_Observation {
	b := j.managed
	names, collected := b.names(b.user)
	if !collected {names = {}}
	bound := owner_bound(j)
	stamp := j.authority.observe(j.authority.user)
	stopping := !bound || j.slots[i].failed || is_stopping(j, i)
	return {names = names, stamp = stamp, now = wh.now_ms(), stopping = stopping}
}

@(private)
slot_queue :: proc(j: ^Jobs, i: int, phase: wh.Desktop_Phase) -> Generation_Decision {
	s := &j.slots[i]
	if j.managed_mode {
		if !managed_binding_valid(j.managed) {return .Refused}
		observed := managed_send_sample(j, i)
		result := generation_queue(j.managed.guard, s.request, phase, &observed)
		if result.decision != .Accepted {return result.decision}
	} else if is_stopping(j, i) || wh.now_ms() >= s.record.deadline ||
	          j.authority.observe(j.authority.user) != s.key.stamp || !owner_bound(j) {
		return .Refused if phase == .Intent else .Indeterminate
	}
	if !wh.desktop_queue(&s.channel, {record = s.record, phase = phase}) {
		return .Refused if phase == .Intent else .Indeterminate
	}
	return .Accepted
}

@(private)
slot_flush :: proc(j: ^Jobs, i: int, stopping, reaped: bool) -> Generation_Decision {
	s := &j.slots[i]
	if j.managed_mode {
		if !managed_binding_valid(j.managed) {return .Indeterminate}
		observed := managed_send_sample(j, i)
		observed.stopping = observed.stopping || reaped
		result := generation_flush(j.managed.guard, s.request, s.channel.outgoing.phase, &observed,
			generation_write_channel, &s.channel)
		return result.decision
	}
	if !stopping {
		switch wh.desktop_flush(&s.channel) {
		case .Ready:
			return .Accepted
		case .Waiting:
			return .Would_Block
		case .Closed:
		}
	}
	return .Refused
}

@(private)
slot_start_observed :: proc(j: ^Jobs, s: ^Slot, admitted: ^wh.Desktop_Frame = nil) -> bool {
	if !j.managed_mode || s.started {return true}
	if j.managed.guard == nil {return false}
	result := generation_observe_start(j.managed.guard, s.request, admitted)
	s.started = result.decision == .Started
	return s.started
}
