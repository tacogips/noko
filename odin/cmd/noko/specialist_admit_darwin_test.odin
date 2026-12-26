#+test
#+build darwin
package main

// Admission over a real catalog whose releases fail: nothing is published or
// kept, and a catalog that stays open keeps its roots.

import catalog "../../catalog"
import flowrun "../../flowrun"
import host "../../specialisthost"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
ADMIT_PLAIN :: `{"format":"noko-local-v1","id":"plain","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

// lifetime: every path lives in the temporary allocator of the test.
@(private = "file")
Admit_World :: struct {
	base, config, store: string,
}

@(private = "file")
admit_path :: proc(a, b: string) -> string {
	return strings.concatenate({a, b}, context.temp_allocator)
}

@(private = "file")
admit_world :: proc(t: ^testing.T) -> (w: Admit_World, ok: bool) {
	base := string(posix.getenv("TMPDIR"))
	if base == "" {base = "/tmp"}
	resolved: [posix.PATH_MAX]u8
	name := strings.clone_to_cstring(base, context.temp_allocator)
	if !testing.expect(t, posix.realpath(name, raw_data(resolved[:])) != nil) {return}
	template := transmute([]u8)admit_path(string(cstring(raw_data(resolved[:]))), "/specialist-admit.XXXXXX\x00")
	made := posix.mkdtemp(raw_data(template))
	if !testing.expect(t, made != nil) {return}
	w.base = string(made)
	for leaf in ([3]string{"/.noko", "/.noko/config", "/state"}) {
		path := strings.clone_to_cstring(admit_path(w.base, leaf), context.temp_allocator)
		if !testing.expect(t, posix.mkdir(path, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
	}
	w.config, w.store = admit_path(w.base, "/.noko/config"), admit_path(w.base, "/state")
	config_fd, store_fd := catalog_directory(w.config), catalog_directory(w.store)
	if !testing.expect(t, config_fd >= 0 && store_fd >= 0) {return}
	defer posix.close(posix.FD(config_fd))
	defer posix.close(posix.FD(store_fd))
	config_stat, store_stat: posix.stat_t
	if !testing.expect(t, posix.fstat(posix.FD(config_fd), &config_stat) == .OK && posix.fstat(posix.FD(store_fd), &store_stat) == .OK) {return}
	root := catalog.Verified_Root{store_fd = store_fd, config_fd = config_fd, device = u64(store_stat.st_dev), inode = u64(store_stat.st_ino), config_device = u64(config_stat.st_dev), config_inode = u64(config_stat.st_ino)}
	owner, opened := catalog.open(root, .Init, context.allocator)
	if !testing.expect_value(t, opened, catalog.Error.None) {return}
	items := [1]catalog.Change_Item{{id = "plain", bytes = transmute([]u8)string(ADMIT_PLAIN)}}
	key: catalog.Request_ID
	key[0] = 1
	receipt, applied := catalog.apply(&owner, catalog.Caller{principal = "local", author = true}, key, catalog.Change{intent = .Import, items = items[:], reason = "import"}, context.allocator)
	if applied == .None {release_receipt(&receipt)}
	closed := catalog.close(&owner)
	return w, testing.expect(t, applied == .None && closed == .None)
}

@(private = "file")
admit_remove :: proc(w: Admit_World) {
	for leaf in ([2]string{w.store, w.config}) {
		fd := catalog_directory(leaf)
		if fd < 0 {continue}
		for name in ([]cstring{"catalog.sqlite", "catalog.lock", "catalog.authority", "catalog.authority.lock"}) {
			_ = posix.unlinkat(posix.FD(fd), name, {})
		}
		posix.close(posix.FD(fd))
	}
}

// A healthy admission with its plan released.
@(private = "file")
expect_admitted :: proc(t: ^testing.T, w: Admit_World, loc := #caller_location) {
	plan: ^flowrun.Plan
	binding, result := job_admit_workflow(w.config, w.store, "plain", &plan)
	testing.expect_value(t, result, Job_Admission.Admitted, loc = loc)
	testing.expect(t, plan != nil && binding.workflow == "plain" && binding.config_root == w.config, loc = loc)
	flowrun.plan_release(&plan)
}

@(private = "file")
expect_refused :: proc(t: ^testing.T, w: Admit_World, loc := #caller_location) {
	plan: ^flowrun.Plan
	binding, result := job_admit_workflow(w.config, w.store, "plain", &plan)
	testing.expect_value(t, result, Job_Admission.Refused, loc = loc)
	testing.expect(t, plan == nil && binding == host.Binding{}, loc = loc)
	flowrun.plan_release(&plan)
}

@(test)
specialist_admission_keeps_nothing_after_a_failed_release :: proc(t: ^testing.T) {
	w, ok := admit_world(t)
	defer admit_remove(w)
	if !ok {return}
	defer job_release_seam = nil
	expect_admitted(t, w)
	for which in ([4]Job_Release{.Reader, .Selection, .Config_Root, .Store_Root}) {
		faults := Job_Release_Faults{fail = {which}}
		job_release_seam = &faults
		expect_refused(t, w)
		job_release_seam = nil
		testing.expect(t, !job_held.live)
		// Both roots of the attempt were closed, once.
		testing.expect_value(t, faults.roots_closed, 2)
		expect_admitted(t, w)
	}
}

@(test)
specialist_admission_keeps_the_roots_of_a_retained_catalog :: proc(t: ^testing.T) {
	w, ok := admit_world(t)
	defer admit_remove(w)
	if !ok {return}
	defer job_release_seam = nil
	for which in ([2]Job_Release{.Reader, .Selection}) {
		faults := Job_Release_Faults{retain = {which, .Held}}
		job_release_seam = &faults
		expect_refused(t, w)
		if !testing.expect(t, job_held.live && job_held.owner.db != nil) {return}
		config_fd, store_fd := job_held.config_fd, job_held.store_fd
		testing.expect(t, posix.fcntl(posix.FD(config_fd), .GETFD) >= 0 && posix.fcntl(posix.FD(store_fd), .GETFD) >= 0)
		testing.expect_value(t, faults.roots_closed, 0)
		// While it cannot be closed nothing else is admitted.
		expect_refused(t, w)
		testing.expect(t, job_held.live && job_held.config_fd == config_fd)
		testing.expect_value(t, faults.roots_closed, 0)
		job_release_seam = nil
		expect_admitted(t, w)
		testing.expect(t, !job_held.live)
	}
}
