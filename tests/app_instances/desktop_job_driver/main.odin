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
import dl "../../../odin/desktoplaunch"
import rh "../../../odin/runhost"
import runhome "../../../odin/runhome"
import wh "../../../odin/workerhost"

Fixture :: struct {
	stamp: app.Desktop_Stamp,
	dir: i32,
	mode: string,
	released: cstring,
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
	if phase != .Intent || point != .After_Directory_Sync {return}
	if f.mode == "expired" {
		// This request has a 1 ms deadline plus the custody allowance of
		// 2000 ms. Hold durable Intent past both, before the frame is queued.
		until := wh.now_ms() + 2500
		for wh.now_ms() < until {wh.desktop_sleep()}
		return
	}
	if f.mode != "hold-intent" {return}
	record, current := wh.desktop_slot_read(f.dir, slot)
	if current != .Valid {return}
	fmt.printf("intent %d %d %d\n", slot, record.child, record.generation)
	_ = wait_release(f)
}

catalog_review :: proc(root: cat.Verified_Root, req: rh.Request) -> (rh.Catalog_Launch_Review, bool) {
	caller := cat.Caller{principal = rh.NATIVE_CATALOG_OWNER, read = true, source = true}
	owner, opened := cat.open(root, .Existing, context.allocator)
	if opened != .None {return {}, false}
	key := req.snapshot
	selected, selected_err := cat.select_durable(&owner, caller, {key.authority, key.id, key.sequence}, nil, {}, context.allocator)
	if selected_err != .None {
		_, _ = cat.close_checked(&owner)
		return {}, false
	}
	review, allowed := rh.catalog_launch_preflight(req, {key, selected.bytes, selected.revision, selected.instance}, context.allocator)
	closed, why := cat.durable_release_checked(&selected)
	if closed == .Retained {_, _ = cat.close_checked(&owner)}
	return review, allowed && closed == .Closed && why == .None
}

admission :: proc(home, token: string, f: ^Fixture, config_fd, store_fd: i32, args: ^[10]string, path_buf: ^[4096]u8,
	number_buf: ^[32]u8) -> (app.Desktop_Admission, bool) {
	cfg, cfg_ok := wh.desktop_dir_pin(config_fd)
	store, store_ok := wh.desktop_dir_pin(store_fd)
	if !cfg_ok || !store_ok {return {}, false}
	root := cat.Verified_Root{store_fd = store_fd, config_fd = config_fd, device = store.device, inode = store.inode,
		config_device = cfg.device, config_inode = cfg.inode}
	// Review before reserving the default run number.
	args^ = {"workflow", "run", "--store", "/preview", "--run-id", "1", rh.CATALOG_OPTION, token, "--deadline-ms", "1"}
	n := len(args) if f.mode == "expired" else 8
	req, kind := rh.parse_request("run", args[2:n])
	if kind != .Ok {return {}, false}
	key := req.snapshot
	review, allowed := catalog_review(root, req)
	if !allowed {return {}, false}
	preview := rh.desktop_catalog_preview(req, &review)
	grant, granted := dl.catalog_grant(home, f.stamp, req, context.allocator)
	if !granted {return {}, false}
	number, problem := runhome.reserve(home)
	if problem.reason != .None {return {}, false}
	run_root, path_ok := runhome.root(home, number, path_buf[:])
	if !path_ok {return {}, false}
	run_fd := wh.open_root(run_root)
	if run_fd < 0 {return {}, false}
	run_pin, pinned := wh.desktop_dir_pin(run_fd)
	closed := posix.close(posix.FD(run_fd)) == .OK
	if !pinned || !closed {return {}, false}
	run_id := fmt.bprintf(number_buf[:], "%d", number)
	args[3], args[5] = run_root, run_id
	op, digested := jobs.desktop_operation(args[:n])
	id, named := app.desktop_text(key.id)
	if !digested || !named {return {}, false}
	return {
		ticket = 1, key = {stamp = f.stamp, section_generation = 1, verb = 1, target = 1},
		choice = {mode = .Catalog_Run, preview = preview, grant = grant.digest, operation = op,
			catalog = {root = {store.device, store.inode}, config = {cfg.device, cfg.inode},
				authority = key.authority, id = id, sequence = key.sequence, digests = {review.revision, review.instance}}},
		args = args[:n], catalog_config_fd = config_fd, catalog_store_fd = store_fd,
		default_root = {run_pin.device, run_pin.inode},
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
	owner, elected := as.desktop_owner_open(home, context.allocator)
	if elected != .Elected {return 4}
	defer _ = as.desktop_owner_close(owner)
	resources, bound := as.desktop_owner_resources(owner)
	if !bound {return 4}
	log := wh.open_private_dir(fd, "logs", true)
	if log < 0 {return 4}
	supervisor, active := as.open(posix.FD(log), as.DEFAULT_TIMING, context.allocator)
	if !active {return 4}
	if as.spawn(supervisor, as.desktop_owner_service(owner)) != .None {
		if !as.shutdown(supervisor, 3000) {os.exit(6)}
		return 4
	}
	as.desktop_owner_attached(owner, true)
	f := Fixture{dir = resources.run_fd, mode = mode, released = "release"}
	// lifetime: f survives the physical join below. An uncertain join exits
	// without releasing anything the worker can still use.
	runtime: app.Desktop_Runtime
	table, ok := jobs.open_elected(owner, &runtime, supervisor, context.allocator, {user = &f, sync = sync_observe})
	if !ok {
		as.desktop_owner_stop(owner)
		if !as.shutdown(supervisor, 3000) {os.exit(6)}
		return 5
	}
	f.stamp = as.desktop_owner_observe(owner)
	begin := wh.now_ms()
	for {
		if _, ready := as.desktop_owner_launch(owner, f.stamp); ready {break}
		if wh.now_ms() - begin >= 5000 {
			as.desktop_owner_stop(owner)
			if !as.shutdown(supervisor, 3000) {os.exit(6)}
			_ = jobs.destroy(table)
			return 7
		}
		wh.desktop_sleep()
	}
	code := journey(table, &f, token, home, mode)
	as.desktop_owner_stop(owner)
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
	args: [10]string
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
	if mode == "mismatched-grant" {ad.choice.grant[0] ~= 1}
	if mode == "mismatched-catalog" {ad.choice.catalog.digests.revision[0] ~= 1}
	if jobs.launch(table, ad, nil).state != .Pending || jobs.launch(table, ad, nil).state != .Refused {return 11}
	now := wh.now_ms()
	for wh.now_ms() - now < 12000 {
		for item in jobs.snapshot(table, f.stamp) {
			if item.ticket != ad.ticket || item.busy {continue}
			if item.outcome.state != .Pending {
				fmt.printf("job %v %v %d %v\n", item.outcome.state, item.reaped, item.wait_status, item.blocked)
				if mode == "swapped" {return 0 if !item.reaped && item.outcome.state == .Failed else 12}
				if mode == "mismatched-grant" || mode == "mismatched-catalog" || mode == "expired" {
					return check_refusal(f, item, mode)
				}
				return 0 if item.reaped && item.wait_status == 0 && item.outcome.state == .Completed &&
					item.outcome.run == app.Run_Reference(app.Default_Run{1}) else 12
			}
		}
		wh.desktop_sleep()
	}
	return 13
}

check_refusal :: proc(f: ^Fixture, item: jobs.Observation, mode: string) -> int {
	expired := mode == "expired"
	expected := app.Desktop_State.Stale if mode == "mismatched-catalog" else .Refused
	if item.outcome.state != expected || item.blocked || item.outcome.run != {} || item.reaped != expired {return 12}
	// The real private CLI exits 2 when it receives no admissible Intent.
	if item.wait_status != (2 << 8 if expired else 0) {return 12}
	// A mismatch must never acquire custody. An expired Intent may retire
	// only after the owned child exits without starting the run.
	record, read := wh.desktop_slot_read(f.dir, 0)
	generation := u64(1) if expired else 0
	return 0 if read == .Valid && record.phase == .Idle && record.generation == generation else 12
}
