#+build darwin
package main

import "core:mem"
import app "../../appmodel"
import service "../../appservice"
import jobs "../../desktopjobs"

// The owner, runtime and returned table are retained through the supervisor join.
desktop_jobs_start :: proc(supervisor: ^service.Supervisor, runtime: ^app.Desktop_Runtime,
	owner: ^service.Desktop_Owner, host: ^Generation_Host, a: mem.Allocator) -> (^jobs.Jobs, bool) {
	if runtime == nil || runtime.managed != (host != nil) {return nil, false}
	if host == nil {return jobs.open_elected(owner, runtime, supervisor, a)}
	guard, session := generation_handle(host)
	table, ok := jobs.open_elected_managed(owner, runtime, supervisor, {
		guard = guard, session = session, user = host,
		full = desktop_generation_full, names = desktop_generation_names, control = desktop_generation_control,
	}, a)
	if !ok {return nil, false}
	// No shell or Source can read the runtime yet. Keep only the managed
	// admission path and the ordinary stop/recovery callback.
	runtime.launch = nil
	runtime.managed_preflight = desktop_managed_preflight
	runtime.managed_select = desktop_managed_select
	runtime.managed_before_reserve = desktop_managed_before_reserve
	runtime.managed_launch = desktop_managed_launch
	runtime.managed_abandon = desktop_managed_abandon
	return table, true
}

desktop_generation_full :: proc(user: rawptr) -> (jobs.Generation_Observation, bool) {
	return generation_observe((^Generation_Host)(user))
}

desktop_generation_names :: proc(user: rawptr) -> (jobs.Generation_Names, bool) {
	return generation_observe_names((^Generation_Host)(user))
}

desktop_generation_control :: proc(user: rawptr) -> jobs.Managed_Control {
	switch generation_control((^Generation_Host)(user)) {
	case .Live: return .Live
	case .Stop: return .Stop
	case .Lost: return .Lost
	}
	return .Lost
}

desktop_managed_preflight :: proc(user: rawptr, stamp: app.Desktop_Stamp, stop: ^service.Signal) -> bool {
	return jobs.managed_preflight((^jobs.Jobs)(user), stamp, stop)
}

desktop_managed_select :: proc(user: rawptr, mode: app.Desktop_Mode, stamp: app.Desktop_Stamp,
	stop: ^service.Signal) -> (app.Desktop_Generation_Request, bool) {
	request, ok := jobs.managed_select((^jobs.Jobs)(user), mode, stamp, stop)
	return {request.session, request.serial}, ok
}

desktop_managed_before_reserve :: proc(user: rawptr, request: app.Desktop_Generation_Request,
	stop: ^service.Signal) -> bool {
	return jobs.managed_before_reserve((^jobs.Jobs)(user), {request.session, request.serial}, stop)
}

desktop_managed_launch :: proc(user: rawptr, admission: app.Desktop_Admission,
	request: app.Desktop_Generation_Request, stop: ^service.Signal) -> app.Desktop_Outcome {
	return jobs.launch_managed(user, admission, {request.session, request.serial}, stop)
}

desktop_managed_abandon :: proc(user: rawptr, request: app.Desktop_Generation_Request) {
	jobs.managed_abandon((^jobs.Jobs)(user), {request.session, request.serial})
}

desktop_generation_running :: proc(user: rawptr) -> bool {
	host := (^Generation_Host)(user)
	return desktop_generation_continue(host, generation_control(host))
}

@(private)
desktop_generation_continue :: proc(host: ^Generation_Host, control: Generation_Control) -> bool {
	if host == nil || control != .Live {return false}
	guard, session := generation_handle(host)
	view := jobs.generation_view(guard)
	if view.life != .Held || view.startup != .Ready || view.fenced || view.lost {return false}
	if service.desktop_owner_observe(host.profile_owner) == {} {
		_ = jobs.generation_lose_owner(guard, session)
		return false
	}
	return true
}
