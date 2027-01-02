#+test
#+build darwin
package main

@require import "core:fmt"
@require import "core:mem"
@require import "core:mem/virtual"
@require import "core:os"
@require import "core:sync"
@require import "core:testing"
@require import "core:thread"
@require import "core:time"
@require import pdfcli "../../pdfcli"
@require import tc "../../taskcommand"
@require import trl "../../taskreconcile/local"

when #config(NOKO_WORK_HOST_TEST, false) {
	@(private = "file")
	Work_Hold :: struct {
		lock: sync.Mutex,
		changed: sync.Cond,
		entered, release, queued_renewed: bool,
		task, point: string,
	}

	@(private = "file")
	observe_work :: proc(data: rawptr, task, point: string) {
		hold := cast(^Work_Hold)data
		if task == "task-2" && point == "queued-renewed" {
			sync.mutex_lock(&hold.lock)
			hold.queued_renewed = true
			sync.cond_broadcast(&hold.changed)
			// Keep the renewal in flight until close has stopped admissions.
			for !hold.release {sync.cond_wait(&hold.changed, &hold.lock)}
			sync.mutex_unlock(&hold.lock)
			return
		}
		if task != hold.task || point != hold.point {return}
		sync.mutex_lock(&hold.lock)
		hold.entered = true
		sync.cond_broadcast(&hold.changed)
		for !hold.release {sync.cond_wait(&hold.changed, &hold.lock)}
		sync.mutex_unlock(&hold.lock)
	}

	@(private = "file")
	release_work :: proc(hold: ^Work_Hold) {
		sync.mutex_lock(&hold.lock)
		hold.release = true
		sync.cond_broadcast(&hold.changed)
		sync.mutex_unlock(&hold.lock)
	}

	@(private = "file")
	Work_Listener :: struct {
		host: ^Task_Run_Host,
		code: int,
	}

	@(private = "file")
	run_work_listener :: proc(listener: ^Work_Listener) {
		opts, _, parsed := catalog_serve_parse({"--catalog", "--read", "--once"})
		listener.code = 2
		if parsed {listener.code = catalog_work_serve(opts, "", time.tick_now(), listener.host)}
	}

	@(private = "file")
	read_work_fixture :: proc(t: ^testing.T, database, task: string) -> (tc.Json, bool) {
		rows, failure := trl.read_tasks(database, task)
		if !testing.expect(t, failure == "" && len(rows) == 1, failure) {return {}, false}
		return tc.json_parse(rows[0])
	}

	@(private = "file")
	Work_Allocation_Fault :: struct {
		backing: mem.Allocator,
		fail_at, calls: int,
	}

	@(private = "file")
	work_failing_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	                                old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		fault := cast(^Work_Allocation_Fault)data
		if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
			fault.calls += 1
			if fault.calls == fault.fail_at {return nil, .Out_Of_Memory}
		}
		return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}

	@(private = "file")
	check_work_preparation_allocations :: proc(t: ^testing.T, database: string, task: tc.Json) {
		for limit, calls := 0, 1; limit <= calls; limit += 1 {
			scratch: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
			defer virtual.arena_destroy(&scratch)
			fault := Work_Allocation_Fault{backing = virtual.arena_allocator(&scratch), fail_at = limit}
			allocator := mem.Allocator{work_failing_allocator, &fault}
			host := Task_Run_Host{mode = .Composed}
			prepared: Task_Run_Job
			defer mem.zero_explicit(&prepared, size_of(prepared))
			message := task_run_host_prepare(&host, database, "task-3", task, {0, 1}, &prepared, allocator)
			if limit == 0 {
				calls = fault.calls
				testing.expect(t, message == "" && calls > 0, message)
			} else {
				testing.expect(t, message != "" && prepared.request.session == "")
			}
		}
	}

	@(private = "file")
	Work_Submitter :: struct {
		host: ^Task_Run_Host,
		database: string,
		task: tc.Json,
		job: ^Task_Run_Job,
		message: string,
		allocator: mem.Allocator,
	}

	@(private = "file")
	submit_work_fixture :: proc(submission: ^Work_Submitter) {
		submission.allocator = context.allocator
		submission.job, submission.message = task_run_host_submit(submission.host, submission.database,
			"task-3", submission.task, submission.allocator)
	}

	@(private = "file")
	check_work_close_while_preparing :: proc(t: ^testing.T, database: string, supplied: tc.Json) {
		hold := Work_Hold{task = "task-3", point = "prepared"}
		host: Task_Run_Host
		if !testing.expect(t, task_run_host_start(&host, .Composed, {data = &hold, notify = observe_work})) {return}
		defer task_run_host_join(&host)
		submission := Work_Submitter{host = &host, database = database, task = supplied}
		// lifetime: submission is borrowed until the test joins the submitter.
		submitter := thread.create_and_start_with_poly_data(&submission, submit_work_fixture)
		if !testing.expect(t, submitter != nil) {return}
		entered := wait_for_work(t, &hold)
		task_run_host_close(&host)
		if entered {testing.expect(t, !task_run_host_try_join(&host))}
		release_work(&hold)
		thread.destroy(submitter)
		task_run_host_join(&host)
		if !testing.expect(t, submission.job != nil, submission.message) {return}
		defer task_run_job_destroy(submission.job, submission.allocator)
		testing.expect_value(t, submission.job.result.message, RUN_HOST_CLOSED)
	}

	@(private = "file")
	wait_for_work :: proc(t: ^testing.T, hold: ^Work_Hold) -> bool {
		sync.mutex_lock(&hold.lock)
		deadline := time.tick_add(time.tick_now(), 10 * time.Second)
		for !hold.entered && time.tick_diff(time.tick_now(), deadline) > 0 {
			_ = sync.cond_wait_with_timeout(&hold.changed, &hold.lock, time.tick_diff(time.tick_now(), deadline))
		}
		entered := hold.entered
		sync.mutex_unlock(&hold.lock)
		return testing.expect(t, entered)
	}

	@(private = "file")
	Work_Successor_Trace :: struct {
		mode: string,
		proposals, receipts, entries: int,
	}

	@(private = "file")
	work_successor_decide :: proc(data: rawptr, proposal: trl.Run_Successor_Proposal,
	                              commitment: [32]u8) -> Task_Run_Successor_Decision {
		trace := cast(^Work_Successor_Trace)data
		trace.proposals += 1
		fmt.printfln("work-successor-proposal %s %s %s %s", proposal.source.session, proposal.destination,
			proposal.source.resume, proposal.issuer)
		if trace.mode == "accept" {return {true, commitment}}
		if trace.mode == "swapped" {return {approved = true}}
		return {}
	}

	@(private = "file")
	work_successor_result :: proc(data: rawptr, result: Task_Run_Result) {
		trace := cast(^Work_Successor_Trace)data
		if result.confirmed && result.receipt.status == .Completed {
			trace.receipts += 1
			fmt.printfln("work-successor-sent %s %s %s", result.receipt.task, result.receipt.attempt, result.receipt.session)
		} else {
			fmt.printfln("work-successor-refused %s", result.message)
		}
	}

	@(private = "file")
	work_successor_entry :: proc(data: rawptr, entry: Task_Run_Entry) {
		trace := cast(^Work_Successor_Trace)data
		trace.entries += 1
		fmt.printfln("work-successor-compose %s %s %s %s %s %d %d %d", entry.task, entry.attempt,
			entry.session, entry.execution, entry.step, entry.fence, entry.ticket, entry.ordinal)
	}

	@(private = "file")
	check_work_successor_allocations :: proc(t: ^testing.T, request: Task_Run_Successor_Request) {
		for limit, calls := 0, 1; limit <= calls; limit += 1 {
			scratch: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
			defer virtual.arena_destroy(&scratch)
			fault := Work_Allocation_Fault{backing = virtual.arena_allocator(&scratch), fail_at = limit}
			allocator := mem.Allocator{work_failing_allocator, &fault}
			trace := Work_Successor_Trace{mode = "deny"}
			host := Task_Run_Host{mode = .Composed, decider = {&trace, "fixture-local-owner", work_successor_decide}}
			prepared: Task_Run_Job
			defer mem.zero_explicit(&prepared, size_of(prepared))
			message := task_run_prepare_successor(&host, request, {0, 1}, &prepared, allocator)
			if limit == 0 {
				calls = fault.calls
				if !testing.expect(t, calls > 0 && trace.proposals == 1 && message == TASK_SUCCESSOR_DENIED, message) {return}
			} else {
				if !testing.expect(t, fault.calls >= limit && trace.proposals == 0 && message != "", message) {return}
			}
		}
		fmt.println("work-successor-allocations-checked")
	}

	@(private = "file")
	check_work_successor_owner :: proc(t: ^testing.T, database, source, handover, mode: string) {
		if mode == "allocations" {
			check_work_successor_allocations(t, {database, "task-1", source, handover})
			return
		}
		if mode == "observe" {
			receipt, verified := trl.run_observe_successor(database, "task-1", source, handover)
			fmt.printfln("work-successor-observed %v %s", verified, receipt.session)
			return
		}
		opts, _, parsed := catalog_serve_parse({"--catalog", "--read", "--once"})
		if !testing.expect(t, parsed) {return}
		trace := Work_Successor_Trace{mode = mode}
		decision: Task_Run_Successor_Decider
		if mode != "no-supplier" {
			issuer := os.get_env_alloc("NOKO_TEST_WORK_ISSUER", context.allocator)
			decision = {&trace, "fixture-local-owner" if issuer == "" else issuer, work_successor_decide}
		}
		host: Task_Run_Host
		if !testing.expect(t, task_run_host_start(&host, .Composed, {data = &trace, entry = work_successor_entry}, decision)) {return}
		request := Task_Run_Successor_Request{database, "task-1", source, handover}
		testing.expect_value(t, catalog_work_serve(opts, "", time.tick_now(), &host, {request, &trace, work_successor_result}), 0)
		testing.expect(t, trace.receipts <= 1 && trace.entries <= 1)
	}

	@(test)
	catalog_work_counts_host_custody_and_reopen :: proc(t: ^testing.T) {
		scratch: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
		defer virtual.arena_destroy(&scratch)
		context.allocator = virtual.arena_allocator(&scratch)
		database := os.get_env_alloc("NOKO_TEST_WORK_DATABASE", context.allocator)
		if !testing.expect(t, database != "") {return}
		if source := os.get_env_alloc("NOKO_TEST_WORK_SOURCE", context.allocator); source != "" {
			if mode := os.get_env_alloc("NOKO_TEST_WORK_SUCCESSOR", context.allocator); mode != "" {
				handover := os.get_env_alloc("NOKO_TEST_WORK_HANDOVER", context.allocator)
				check_work_successor_owner(t, database, source, handover, mode)
				return
			}
			receipt, published, failure := catalog_work_recover(database, source, context.allocator)
			mode := os.get_env_alloc("NOKO_TEST_WORK_EXPECT", context.allocator)
			if mode == "refuse" {
				testing.expect(t, failure != "" && !published)
				return
			}
			testing.expect_value(t, failure, "")
			if mode != "race" {testing.expect_value(t, published, mode == "publish")}
			fmt.println("work-report-published" if published else "work-report-observed")
			if published {testing.expect(t, receipt.status == .Suspended && receipt.handover != "")}
			return
		}
		a, has_a := read_work_fixture(t, database, "task-1")
		b, has_b := read_work_fixture(t, database, "task-2")
		c, has_c := read_work_fixture(t, database, "task-3")
		if !testing.expect(t, has_a && has_b && has_c) {return}

		hold := Work_Hold{task = "task-1", point = "compose-entered"}
		host: Task_Run_Host
		if !testing.expect(t, task_run_host_start(&host, .Composed, {data = &hold, notify = observe_work})) {return}
		defer {
			release_work(&hold)
			task_run_host_join(&host)
		}
		listener := Work_Listener{host = &host}
		// lifetime: the test owns listener and joins its thread before returning.
		server := thread.create_and_start_with_poly_data(&listener, run_work_listener)
		if !testing.expect(t, server != nil) {return}
		defer if server != nil {thread.destroy(server)}

		first, failed := task_run_host_submit(&host, database, "task-1", a)
		if !testing.expect(t, first != nil && failed == "", failed) {return}
		defer {
			release_work(&hold)
			task_run_host_join(&host)
			task_run_job_destroy(first, context.allocator)
		}
		if !wait_for_work(t, &hold) {return}

		second, refused := task_run_host_submit(&host, database, "task-2", b)
		if !testing.expect(t, second != nil && refused == "", refused) {return}
		defer {
			release_work(&hold)
			task_run_host_join(&host)
			task_run_job_destroy(second, context.allocator)
		}
		third, full := task_run_host_submit(&host, database, "task-3", c)
		testing.expect(t, third == nil && full == RUN_HOST_FULL)
		sync.mutex_lock(&hold.lock)
		deadline := time.tick_add(time.tick_now(), 10 * time.Second)
		for !hold.queued_renewed && time.tick_diff(time.tick_now(), deadline) > 0 {
			_ = sync.cond_wait_with_timeout(&hold.changed, &hold.lock, time.tick_diff(time.tick_now(), deadline))
		}
		renewed := hold.queued_renewed
		sync.mutex_unlock(&hold.lock)
		testing.expect(t, renewed, "queued lease did not renew while the executor was held")

		_ = pdfcli.write_all(.Out, "work-held\n")
		thread.destroy(server)
		server = nil
		testing.expect_value(t, listener.code, 0)
		closed_job, closed := task_run_host_submit(&host, database, "task-3", c)
		testing.expect(t, closed_job == nil && closed == RUN_HOST_CLOSED)
		testing.expect(t, !task_run_host_try_join(&host))
		release_work(&hold)
		task_run_host_join(&host)
		testing.expect(t, host.worker == nil && host.heartbeat == nil &&
			host.worker_done && host.heartbeat_done && tc.custody_drained(&host.custody),
			"Work close did not join both workers after the queued ticket drained")
		first_result := task_run_job_wait(&host, first)
		second_result := task_run_job_wait(&host, second)
		testing.expect(t, first_result.code == tc.EXIT_SUSPENDED, first_result.message)
		testing.expect(t, second_result.code == tc.EXIT_SUCCESS, second_result.message)
		check_work_close_while_preparing(t, database, c)
		check_work_preparation_allocations(t, database, c)
		fmt.println("work-drained")
	}
}
