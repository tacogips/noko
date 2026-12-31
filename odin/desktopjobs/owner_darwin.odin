#+build darwin
package desktopjobs

import "core:mem"
import "core:sys/posix"
import app "../appmodel"
import as "../appservice"
import ar "../approot"
import cat "../catalog"
import local "../instanceexecution/local"
import ph "../planhost"
import runhome "../runhome"
import rh "../runhost"
import wh "../workerhost"

// Start recovery under the elected owner before any Source can post a job.
// The owner and runtime both live through the physical supervisor join.
open_elected :: proc(owner: ^as.Desktop_Owner, runtime: ^app.Desktop_Runtime,
	supervisor: ^as.Supervisor, a: mem.Allocator, hooks: Hooks = {}) -> (^Jobs, bool) {
	resources, ok := as.desktop_owner_resources(owner)
	if !ok || runtime == nil || supervisor == nil {return nil, false}
	j, opened := open(owner.home, resources.run_fd, resources.lock_fd, elected_authority(owner, resources), a, hooks)
	if !opened {return nil, false}
	if as.spawn(supervisor, service(j)) != .None {
		_ = destroy(j)
		return nil, false
	}
	bind(j, runtime)
	return j, true
}

// Only an actual Elected result advances the same host's guard to Sibling.
// The host, runtime and owner all outlive the physical supervisor join.
// The managed Source adapter must pass its cursor to launch_managed.
open_elected_managed :: proc(owner: ^as.Desktop_Owner, runtime: ^app.Desktop_Runtime,
	supervisor: ^as.Supervisor, binding: Managed_Binding, a: mem.Allocator, hooks: Hooks = {}) -> (^Jobs, bool) {
	if !managed_binding_valid(binding) || runtime == nil || supervisor == nil || runtime.owner != rawptr(owner) {
		return nil, false
	}
	resources, ok := as.desktop_owner_resources(owner)
	if !ok {return nil, false}
	j, opened := open_managed_pinned(owner.home, resources, elected_authority(owner, resources), binding, a, hooks)
	if !opened {return nil, false}
	if as.spawn(supervisor, service(j)) != .None {
		_ = destroy(j)
		return nil, false
	}
	bind(j, runtime)
	return j, true
}

@(private)
elected_authority :: proc(owner: ^as.Desktop_Owner, resources: as.Desktop_Launch_Owner) -> Authority {
	return {
		user = owner, observe = as.desktop_owner_observe, verify = verify_elected,
		incarnation = resources.incarnation, cancel = cancel_elected,
	}
}

@(private)
open_managed_pinned :: proc(home: string, resources: as.Desktop_Launch_Owner, authority: Authority,
	binding: Managed_Binding, a: mem.Allocator, hooks: Hooks) -> (^Jobs, bool) {
	if !managed_binding_valid(binding) {return nil, false}
	view := generation_view(binding.guard)
	if view.session != binding.session || view.startup != .Sibling {return nil, false}
	observed := managed_full(binding)
	check := generation_startup_check(binding.guard, binding.session, .Sibling, &observed)
	if check.decision != .Accepted {return nil, false}
	pin: Generation_Pin
	if !generation_pin(binding.guard, binding.session, &pin) {return nil, false}
	if len(home) == 0 || len(home) > ar.MAX_PATH {return nil, false}
	home_path: [ar.MAX_PATH + 1]u8
	copy(home_path[:], home)
	// The profile owner and full observer independently check canonical
	// spelling. Compare the opened directory to the launcher's physical pin.
	home_fd := posix.open(cstring(&home_path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if home_fd < 0 {return nil, false}
	home_pin, pinned := wh.desktop_dir_pin(i32(home_fd))
	closed := posix.close(home_fd) == .OK
	if !pinned || !closed || home_pin != pin.roots.home {return nil, false}

	image, sealed := wh.desktop_sibling()
	// Re-observe after resolution, even if the sibling could not be sealed.
	// A successful check publishes Ready only after Jobs has its resources.
	j: ^Jobs
	if sealed {
		prepared, opened := open_pinned(home, resources.run_fd, resources.lock_fd, authority, image, a, hooks)
		if !opened {return nil, false}
		j = prepared
	}
	observed = managed_full(binding)
	selected := generation_sibling(binding.guard, binding.session, &observed, &image, sealed)
	if j == nil || selected.decision != .Accepted {
		_ = destroy(j)
		return nil, false
	}
	j.managed_mode, j.managed = true, binding
	return j, true
}

@(private)
verify_elected :: proc(user: rawptr, ad: app.Desktop_Admission) -> (Reviewed, bool) {
	owner := (^as.Desktop_Owner)(user)
	if _, current := as.desktop_owner_launch(owner, ad.key.stamp); !current {return {}, false}
	if ad.choice.mode == .Catalog_Run {
		return {}, verify_catalog(ad)
	}
	args := ad.args
	if len(args) < 13 {return {}, false}
	root_buf: [4096]u8
	root := instance_root(owner.home, root_buf[:])
	if root == "" || args[3] != root {return {}, false}
	operands: []string
	switch ad.choice.mode {
	case .Instance_Reload:
		if len(args) != 14 || args[12] != "--definition" {return {}, false}
		operands = args[13:]
	case .Instance_Run, .Instance_Concurrent:
		if args[12] != "--wait" {return {}, false}
		operands = args[13:]
	case .None, .Catalog_Run: return {}, false
	}
	review: local.Review
	if local.preview({root, ad.choice.instance, owner.home}, ad.choice.mode, operands, args, &review) != "" ||
	   review.choice != ad.choice {return {}, false}
	deadline := review.deadline_ms
	return {deadline, {review.selected.revision, review.selected.instance}}, true
}

@(private)
cancel_elected :: proc(user: rawptr, key: app.Desktop_Key, run: app.Run_Reference, saved: wh.Desktop_Binding) {
	owner := (^as.Desktop_Owner)(user)
	binding := saved
	if _, current := as.desktop_owner_launch(owner, key.stamp); !current {return}
	buf: [4096]u8
	switch r in run {
	case app.Default_Run:
		root, found := runhome.root(owner.home, r.number, buf[:])
		if found && r.number == saved.number {
			_ = rh.desktop_catalog_cancel(root, r.number, catalog_pin(&binding), context.allocator)
		}
	case app.Instance_Run:
		root := instance_root(owner.home, buf[:])
		if root != "" {
			guard := Cancel_Guard{owner, key.stamp}
			_ = local.stop_session(root, r, context.allocator, {user = &guard, current = cancel_current})
		}
	}
}

@(private)
Cancel_Guard :: struct {owner: ^as.Desktop_Owner, stamp: app.Desktop_Stamp}

@(private)
cancel_current :: proc(user: rawptr) -> bool {
	g := (^Cancel_Guard)(user)
	_, current := as.desktop_owner_launch(g.owner, g.stamp)
	return current
}

@(private)
verify_catalog :: proc(ad: app.Desktop_Admission) -> bool {
	if len(ad.args) < 2 || ad.args[0] != "workflow" || ad.args[1] != "run" {return false}
	req, parsed := rh.parse_request("run", ad.args[2:])
	if parsed != .Ok || !rh.catalog_launch_request_valid(req) {return false}
	c := ad.choice.catalog
	id := app.desktop_string(&c.id)
	if req.snapshot != (rh.Catalog_Coord{c.authority, id, c.sequence}) {return false}
	held, opened := cat.open({
		config_fd = ad.catalog_config_fd, store_fd = ad.catalog_store_fd,
		device = c.root.device, inode = c.root.inode,
		config_device = c.config.device, config_inode = c.config.inode, authority = c.authority,
	}, .Existing, context.allocator)
	if opened != .None {return false}
	inputs := ph.input_view(&req.inputs)
	selected, read := cat.select_durable(&held, {principal = rh.NATIVE_CATALOG_OWNER, read = true, source = true},
		{c.authority, id, c.sequence}, cat.Digest_Pair{c.digests.revision, c.digests.instance}, inputs, context.allocator)
	if read != .None {
		// A failed selection leaves the owner with the caller.
		_, _ = cat.close_checked(&held)
		return false
	}
	review, valid := rh.catalog_launch_preflight(req, {req.snapshot, selected.bytes, selected.revision, selected.instance}, context.allocator)
	preview_matches := valid && rh.desktop_catalog_preview(req, &review) == ad.choice.preview
	// Releasing a durable selection closes its catalog owner as well.
	closed, why := cat.durable_release_checked(&selected)
	if closed == .Retained {_, _ = cat.close_checked(&held)}
	return closed == .Closed && why == .None && preview_matches
}
