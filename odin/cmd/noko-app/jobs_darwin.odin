#+build darwin
package main

import "core:mem"
import app "../../appmodel"
import service "../../appservice"
import jobs "../../desktopjobs"

// The owner, runtime and returned table are retained through the supervisor join.
desktop_jobs_start :: proc(supervisor: ^service.Supervisor, runtime: ^app.Desktop_Runtime,
	owner: ^service.Desktop_Owner, a: mem.Allocator) -> (^jobs.Jobs, bool) {
	return jobs.open_elected(owner, runtime, supervisor, a)
}
