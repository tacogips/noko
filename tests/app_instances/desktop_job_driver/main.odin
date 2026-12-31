#+build darwin
// Headless custody fixture. The sibling is the ordinary compiled noko CLI.
package main

import "core:fmt"
import "core:os"
import "core:sys/posix"
import app "../../../odin/appmodel"
import as "../../../odin/appservice"
import ar "../../../odin/approot"
import cat "../../../odin/catalog"
import jobs "../../../odin/desktopjobs"
import rh "../../../odin/runhost"
import runhome "../../../odin/runhome"
import wh "../../../odin/workerhost"

Fixture :: struct {
	stamp: app.Desktop_Stamp,
	dir: i32,
	mode: string,
	released: cstring,
}

observe :: proc(user: rawptr) -> app.Desktop_Stamp {return (^Fixture)(user).stamp}

verify :: proc(user: rawptr, admission: app.Desktop_Admission) -> (jobs.Reviewed, bool) {
	return {}, admission.key.stamp == observe(user)
}

wait_release :: proc(f: ^Fixture) -> bool {
	start := wh.now_ms()
	for wh.now_ms() - start < 10000 {
		info: posix.stat_t
		if posix.fstatat(posix.FD(f.dir), f.released, &info, {.SYMLINK_NOFOLLOW}) == .OK &&
		   posix.S_ISREG(info.st_mode) {return true}
		wh.desktop_sleep()
	}
	return false
}

sync_observe :: proc(user: rawptr, slot: u8, phase: wh.Desktop_Slot_Phase, point: wh.Desktop_Sync_Stage) {
	f := (^Fixture)(user)
	if f.mode != "hold-intent" || phase != .Intent || point != .After_Directory_Sync {return}
	record, current := wh.desktop_slot_read(f.dir, slot)
	if current != .Valid {return}
	fmt.printf("intent %d %d %d\n", slot, record.child, record.generation)
	_ = wait_release(f)
}

admission :: proc(home, token: string, f: ^Fixture, config_fd, store_fd: i32, args: ^[8]string, path_buf: ^[4096]u8,
	number_buf: ^[32]u8) -> (app.Desktop_Admission, bool) {
	key, valid := rh.catalog_token_parse(token)
	if !valid {return {}, false}
	cfg, cfg_ok := wh.desktop_dir_pin(config_fd)
	store, store_ok := wh.desktop_dir_pin(store_fd)
	if !cfg_ok || !store_ok {return {}, false}
	caller := cat.Caller{principal = rh.NATIVE_CATALOG_OWNER, read = true, source = true}
	root := cat.Verified_Root{store_fd = store_fd, config_fd = config_fd, device = store.device, inode = store.inode,
		config_device = cfg.device, config_inode = cfg.inode}
	owner, opened := cat.open(root, .Existing, context.allocator)
	if opened != .None {return {}, false}
	defer cat.close_checked(&owner)
	selected, selected_err := cat.select_durable(&owner, caller, {key.authority, key.id, key.sequence}, nil, {}, context.allocator)
	if selected_err != .None {return {}, false}
	defer cat.durable_release_checked(&selected)
	// Review before reserving the default run number.
	tail := [2]string{rh.CATALOG_OPTION, token}
	req, kind := rh.parse_request("run", {"--store", "/preview", "--run-id", "1", tail[0], tail[1]})
	if kind != .Ok {return {}, false}
	review, allowed := rh.catalog_launch_preflight(req, {key, selected.bytes, selected.revision, selected.instance}, context.allocator)
	if !allowed {return {}, false}
	preview := rh.desktop_catalog_preview(req, &review)
	grant, granted := rh.desktop_grant_commit(req)
	if !granted {return {}, false}
	number, problem := runhome.reserve(home)
	if problem.reason != .None {return {}, false}
	run_root, path_ok := runhome.root(home, number, path_buf[:])
	if !path_ok {return {}, false}
	run_id := fmt.bprintf(number_buf[:], "%d", number)
	args^ = {"workflow", "run", "--store", run_root, "--run-id", run_id, rh.CATALOG_OPTION, token}
	op, digested := jobs.desktop_operation(args[:])
	id, named := app.desktop_text(key.id)
	if !digested || !named {return {}, false}
	return {
		ticket = 1, key = {stamp = f.stamp, section_generation = 1, verb = 1, target = 1},
		choice = {mode = .Catalog_Run, preview = preview, grant = grant, operation = op,
			catalog = {root = {store.device, store.inode}, config = {cfg.device, cfg.inode},
				authority = key.authority, id = id, sequence = key.sequence, digests = {review.revision, review.instance}}},
		args = args[:], catalog_config_fd = config_fd, catalog_store_fd = store_fd,
	}, true
}

main :: proc() {
	os.exit(run())
}

run :: proc() -> int {
	if len(os.args) != 4 {return 2}
	mode, home, token := os.args[1], os.args[2], os.args[3]
	fd, opened := ar.open(home, .App, false)
	if opened != .Ready {return 3}
	defer posix.close(posix.FD(fd))
	pin, matched := wh.desktop_dir_pin(fd)
	if !matched {return 4}
	dir := wh.open_private_dir(fd, "run", true)
	if dir < 0 {return 4}
	defer posix.close(posix.FD(dir))
	lock := posix.openat(posix.FD(dir), "app.lock", {.RDWR, .CREAT, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
	if lock < 0 {return 4}
	defer posix.close(lock)
	if !wh.desktop_lock(i32(lock)) {return 4}
	log := wh.open_private_dir(fd, "logs", true)
	if log < 0 {return 4}
	supervisor, active := as.open(posix.FD(log), as.DEFAULT_TIMING, context.allocator)
	if !active {return 4}
	f := Fixture{stamp = {root = {pin.device, pin.inode}, profile = {0 = 't'}, profile_n = 1, selection_generation = 1},
		dir = dir, mode = mode, released = "release"}
	private_id: [32]u8
	wh.random_bytes(f.stamp.owner[:])
	wh.random_bytes(private_id[:])
	a := jobs.Authority{user = &f, observe = observe, verify = verify, incarnation = private_id}
	// lifetime: f survives the physical join below. On an uncertain join the
	// fixture exits immediately with the owner lock and callbacks still held.
	table, ok := jobs.open(home, dir, i32(lock), a, context.allocator, {user = &f, sync = sync_observe})
	if !ok {_ = as.shutdown(supervisor, 3000); return 5}
	if as.spawn(supervisor, jobs.service(table)) != .None {
		_ = jobs.destroy(table)
		_ = as.shutdown(supervisor, 3000)
		return 5
	}
	code := journey(table, &f, token, home, mode)
	jobs.drain(table)
	joined, released := as.shutdown_reported(supervisor, 3000)
	if !joined {os.exit(6)}
	deleted := jobs.destroy(table)
	if !released || !deleted {return 6}
	return code
}

journey :: proc(table: ^jobs.Jobs, f: ^Fixture, token, home, mode: string) -> int {
	start := wh.now_ms()
	for !jobs.ready(table) {
		if wh.now_ms() - start >= 5000 {return 7}
		wh.desktop_sleep()
	}
	if mode == "recover" {
		for row in jobs.snapshot(table, f.stamp) {
			fmt.printf("recovery %v %v %v\n", row.blocked, row.orphan_exited, row.reaped)
		}
		return 0
	}
	config_fd, config := ar.open(home, .Catalog_Config, false)
	if config != .Ready {return 8}
	defer posix.close(posix.FD(config_fd))
	store_fd, store := ar.open(home, .Catalog_Store, false)
	if store != .Ready {return 8}
	defer posix.close(posix.FD(store_fd))
	args: [8]string
	path_buf: [4096]u8
	number_buf: [32]u8
	ad, prepared := admission(home, token, f, config_fd, store_fd, &args, &path_buf, &number_buf)
	if !prepared {return 9}
	if mode == "swapped" {
		fmt.println("ready")
		if !wait_release(f) {return 10}
	}
	refused := ad
	refused.choice.preview = {}
	if jobs.launch(table, refused, nil).state != .Refused {return 11}
	if jobs.launch(table, ad, nil).state != .Pending || jobs.launch(table, ad, nil).state != .Refused {return 11}
	now := wh.now_ms()
	for wh.now_ms() - now < 12000 {
		for item in jobs.snapshot(table, f.stamp) {
			if item.ticket != ad.ticket || item.busy {continue}
			if item.outcome.state != .Pending {
				fmt.printf("job %v %v %d %v\n", item.outcome.state, item.reaped, item.wait_status, item.blocked)
				if mode == "swapped" {return 0 if !item.reaped && item.outcome.state == .Failed else 12}
				return 0 if item.reaped && item.wait_status == 0 && item.outcome.state == .Completed &&
					item.outcome.run == app.Run_Reference(app.Default_Run{1}) else 12
			}
		}
		wh.desktop_sleep()
	}
	return 13
}
