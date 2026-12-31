#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"

import tc "../../../odin/taskcommand"
import trl "../../../odin/taskreconcile/local"
import workhost "../../../odin/workhost"

custody_control :: proc(home, mode: string) -> int {
	storage: virtual.Arena
	if virtual.arena_init_growing(&storage) != nil {return 1}
	defer virtual.arena_destroy(&storage)
	a := virtual.arena_allocator(&storage)
	database, refusal := trl.resolve_database(home, "", a)
	if refusal != "" {return 1}
	rows, failed := trl.read_tasks(database, "task-1", a)
	if failed != "" || len(rows) != 1 {return 1}
	task, parsed := tc.json_parse(rows[0], a)
	if !parsed {return 1}
	if mode == "credentials" {
		// Real prepared admission with exactly one missing secret at a time.
		// Neither call should reach delivery or create a registration.
		host := workhost.Task_Run_Host{mode = .Composed}
		job: workhost.Task_Run_Job
		defer mem.zero_explicit(&job, size_of(job))
		if workhost.task_run_host_prepare(&host, database, "task-1", task, {0, 1}, &job, a) != "" {return 1}
		no_launch, no_lease := job.request, job.request
		no_launch.launch_token = ""
		no_lease.credential = ""
		_, launch := trl.run_admit(database, no_launch, workhost.task_run_now(), a)
		_, lease := trl.run_admit(database, no_lease, workhost.task_run_now(), a)
		if launch != "invalid task launch credentials" || lease != launch {return 1}
		fmt.println("credentials refused")
		return 0
	}

	// Keep the actual predecessor's job alive until the later writer call.
	// Only its earlier persisted execution payload comes back from the peer.
	host: workhost.Task_Run_Host
	if !workhost.task_run_host_start(&host, .Composed, {entry = entry}) {return 1}
	defer workhost.task_run_host_join(&host)
	job, refused := workhost.task_run_host_submit(&host, database, "task-1", task, a)
	if job == nil || refused != "" {return 1}
	defer workhost.task_run_job_destroy(job, a)
	result := workhost.task_run_job_wait(&host, job)
	if !result.confirmed || result.receipt.status != .Suspended {return 1}
	session := job.run.owner.session
	fmt.printfln("source %s", session)
	command: [4096]u8
	payload, read := read_command(command[:])
	if !read || payload == "" {return 1}
	failure := trl.run_record(database, job.run.owner, {session = session, status = .Running, payload = payload},
		workhost.task_run_now(), a)
	if failure != tc.run_refusal_message(.Lease_Lost) && failure != "task run custody could not be verified" {
		fmt.printfln("unexpected stale completion result %q", failure)
		return 1
	}
	fmt.println("late predecessor refused")
	return 0
}
