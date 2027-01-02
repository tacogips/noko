#+test
#+build darwin
package cli

import "core:c"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:testing"
import fr "../../flowrun"
import local "../../flowplan/local"
import process "../../../vendor/miko/process"

@(test)
review_host_exclusive_and_revalidate :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "review-host-", context.temp_allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	canonical: [posix.PATH_MAX]u8
	resolved := posix.realpath(fmt.ctprintf("%s", root), raw_data(canonical[:]))
	if !testing.expect(t, resolved != nil) {return}
	work := fmt.tprintf("%s/work", string(resolved))
	other := fmt.tprintf("%s/other", string(resolved))
	if !testing.expect(t, os.make_directory(work) == nil && os.make_directory(other) == nil) {return}
	if !testing.expect(t, posix.chmod(fmt.ctprintf("%s", work), transmute(posix.mode_t)posix._mode_t(0o700)) == .OK) {return}
	grant := fr.Grant{executable="/usr/bin/true", working_dir=work, home=other}
	first, second: Review_Host
	if !testing.expect(t, review_host_open(&first, grant, context.allocator)) {return}
	defer review_host_close(&first)
	testing.expect(t, !review_host_open(&second, grant, context.allocator))
	driver := review_host_driver(&first)
	testing.expect(t, driver.lease(driver.ctx, grant, driver.device, driver.inode))
	wrong := grant
	wrong.working_dir = other
	testing.expect(t, !driver.lease(driver.ctx, wrong, driver.device, driver.inode))
	moved := fmt.tprintf("%s/moved", string(resolved))
	if !testing.expect(t, os.rename(work, moved) == nil && os.make_directory(work) == nil) {return}
	testing.expect(t, !driver.lease(driver.ctx, grant, driver.device, driver.inode))
	testing.expect(t, os.remove(work) == nil && os.rename(moved, work) == nil)
	review_host_close(&first)
	testing.expect(t, review_host_open(&second, grant, context.allocator))
	review_host_close(&second)
}

@(test)
review_host_offline_and_cleanup :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "review-host-job-", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer os.remove_all(root)
	canonical: [posix.PATH_MAX]u8
	resolved := posix.realpath(fmt.ctprintf("%s", root), raw_data(canonical[:]))
	if !testing.expect(t, resolved != nil) { return }

	work := fmt.tprintf("%s/work", string(resolved))
	home := fmt.tprintf("%s/home", string(resolved))
	exe := fmt.tprintf("%s/offline reviewer", string(resolved))
	if !testing.expect(t, os.make_directory(work) == nil && os.make_directory(home) == nil) ||
	   !testing.expect(t, posix.chmod(fmt.ctprintf("%s", work), transmute(posix.mode_t)posix._mode_t(0o700)) == .OK) ||
	   !testing.expect(t, os.write_entire_file_from_string(exe, REVIEW_TEST_FIXTURE, {.Read_User, .Write_User, .Execute_User}) == nil) ||
	   !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/controlled", home), "private") == nil) {
		return
	}

	grant := fr.Grant{executable = "/usr/bin/true", working_dir = work, home = work}
	h: Review_Host
	if !testing.expect(t, review_host_open(&h, grant, context.allocator)) { return }
	defer review_host_close(&h)
	d := review_host_driver(&h)
	job := local.Review_Job{
		grant = {executable = exe, working_dir = work, home = home},
		id = {ticket = {run_id = 7, serial = 3, step = 2}, role = .Review, device = d.device, inode = d.inode, revision = 9},
		input = "projected review input",
	}
	frame: [fr.REVIEW_REQUEST_BYTES]u8
	n, encoded := fr.review_encode_request(frame[:], job.id, transmute([]u8)job.input)
	if !testing.expect(t, encoded) ||
	   !testing.expect(t, os.write_entire_file(fmt.tprintf("%s/request", work), frame[:n]) == nil) {
		return
	}
	mode_file := fmt.tprintf("%s/mode", work)
	pid_file := fmt.tprintf("%s/pid", work)

	job.deadline_ms = d.now_ms(d.ctx)
	testing.expect(t, !d.start(d.ctx, &job))
	testing.expect_value(t, d.join(d.ctx, &job).status, fr.Status.Failed)

	for mode in ([?]string{"empty", "valid", "stop", "replace", "stall"}) {
		fixture_mode := mode
		if mode == "stop" || mode == "replace" { fixture_mode = "valid" }
		if !testing.expect(t, os.write_entire_file_from_string(mode_file, fixture_mode) == nil) { return }
		job.deadline_ms = d.now_ms(d.ctx) + 10_000
		if !testing.expect(t, d.start(d.ctx, &job)) { return }
		testing.expect(t, !d.start(d.ctx, &job))
		if mode == "stall" {
			pid: c.int
			for d.now_ms(d.ctx) < job.deadline_ms && !d.poll(d.ctx, &job) {
				pid = review_test_pid(pid_file)
				if pid > 1 { break }
				d.wait(d.ctx, 5)
			}
			testing.expect(t, pid > 1 && process.probe_pid_alive(pid))
			// Signal the test process while its offline controller is live.
			testing.expect(t, posix.kill(posix.getpid(), .SIGINT) == .OK)
			result := d.join(d.ctx, &job)
			testing.expect_value(t, result.status, fr.Status.Cancelled)
			testing.expect(t, h.worker == nil && h.job == nil)
			testing.expect(t, pid > 1 && !process.probe_pid_alive(pid) && !process.probe_group_alive(pid))

			review_host_close(&h)
			if !testing.expect(t, review_host_open(&h, grant, context.allocator)) { return }
			testing.expect(t, !d.cancelled(d.ctx))
			continue
		}
		for !d.poll(d.ctx, &job) && d.now_ms(d.ctx) < job.deadline_ms {
			d.wait(d.ctx, 5)
		}
		if !testing.expect(t, d.poll(d.ctx, &job)) { return }

		moved := fmt.tprintf("%s/moved", string(resolved))
		if mode == "stop" {
			d.stop(d.ctx, &job)
		}
		if mode == "replace" && !testing.expect(t, os.rename(work, moved) == nil && os.make_directory(work) == nil) {
			return
		}
		result := d.join(d.ctx, &job)
		if mode == "replace" && !testing.expect(t, os.remove(work) == nil && os.rename(moved, work) == nil) {
			return
		}
		testing.expect(t, result.id == job.id && h.worker == nil && h.job == nil)
		pid := review_test_pid(pid_file)
		testing.expect(t, pid > 1 && !process.probe_pid_alive(pid) && !process.probe_group_alive(pid))
		if !testing.expect(t, os.remove(pid_file) == nil) { return }
		switch mode {
		case "empty", "replace":
			testing.expect_value(t, result.status, fr.Status.Failed)
		case "stop":
			testing.expect_value(t, result.status, fr.Status.Cancelled)
		case "valid":
			testing.expect_value(t, result.status, fr.Status.Ok)
			testing.expect_value(t, result.verdict, fr.Review_Verdict.Passed)
			testing.expect_value(t, result.n, len("reviewed"))
			testing.expect_value(t, string(result.bytes[:len("reviewed")]), "reviewed")
		}
		if mode != "valid" {
			testing.expect(t, result.n == 0 && result.verdict == .Invalid)
		}
	}
}
