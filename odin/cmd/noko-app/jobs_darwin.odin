#+build darwin
package main

import "core:mem"
import app "../../appmodel"
import service "../../appservice"
import jobs "../../desktopjobs"

// The shell calls this only after electing the owner, before exposing desktop
// admission callbacks. It retains the returned jobs through supervisor join.
desktop_jobs_start :: proc(supervisor: ^service.Supervisor, runtime: ^app.Desktop_Runtime,
	home: string, run_dir, owner_lock: i32, authority: jobs.Authority, a: mem.Allocator) -> (^jobs.Jobs, bool) {
	if supervisor == nil || runtime == nil {return nil, false}
	table, ok := jobs.open(home, run_dir, owner_lock, authority, a)
	if !ok {return nil, false}
	if service.spawn(supervisor, jobs.service(table)) != .None {
		_ = jobs.destroy(table)
		return nil, false
	}
	jobs.bind(table, runtime)
	return table, true
}
