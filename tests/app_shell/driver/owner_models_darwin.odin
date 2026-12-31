#+build darwin
package main

import "core:fmt"
import "core:sys/posix"
import "core:time"

import approot "../../../odin/approot"
import as "../../../odin/appservice"
import launch "../../../odin/desktoplaunch"
import lc "../../../odin/localconfig"
import pv "../../../odin/providers"
import store "../../../odin/providers/store"

owner_models :: proc(home, model: string) -> int {
	if !pv.valid_model(model) || owner_profile(home, "init") != 0 {return fail("model fixture setup failed")}
	b: [approot.MAX_PATH]u8
	root, located := approot.locate(home, .Profiles, b[:])
	if !located {return fail("model profile root missing")}
	loc, owned := lc.catalog_locator(root, lc.CATALOG_DEFAULT_PROFILE)
	if owned != .None {return fail("model profile missing")}
	snap, alloc_err := new(pv.Snapshot)
	if alloc_err != nil {return fail("model snapshot allocation failed")}
	defer free(snap)
	instance, _ := pv.text_make("fixture-agent")
	model_name, _ := pv.text_make(model)
	add := pv.Command{
		op = .Add, grant = {.Add}, id = instance, driver = .Claude_Code, has_custom = true,
		custom = {count = 1, items = {0 = model_name}},
	}
	if store.mutate(&loc, "local", &add, {}, snap) != .None {return fail("model registration failed")}

	owner, elected := as.desktop_owner_open(home, context.allocator)
	if elected != .Elected {return fail("model owner refused")}
	supervisor, opened := as.open(-1, as.DEFAULT_TIMING, context.allocator)
	if !opened {
		_ = as.desktop_owner_close(owner)
		return fail("model service allocation failed")
	}
	if as.spawn(supervisor, as.desktop_owner_service(owner)) != .None {
		if !as.shutdown(supervisor, 3000) {exit_stuck()}
		_ = as.desktop_owner_close(owner)
		return fail("model service startup failed")
	}
	as.desktop_owner_attached(owner, true)
	ok := exercise_models(home, owner, snap, &loc, instance, model_name)
	as.desktop_owner_stop(owner)
	if !as.shutdown(supervisor, 3000) {exit_stuck()}
	if !as.desktop_owner_close(owner) || !ok {return fail("model review did not match store and path facts")}
	fmt.println("models reviewed", 2)
	return 0
}

exercise_models :: proc(home: string, owner: ^as.Desktop_Owner, snap: ^pv.Snapshot, loc: ^lc.Locator, instance, model: pv.Text) -> bool {
	stamp := as.desktop_owner_observe(owner)
	deadline := time.tick_add(time.tick_now(), 3 * time.Second)
	for !as.desktop_profile_current(home, stamp) {
		if time.tick_diff(time.tick_now(), deadline) <= 0 {return false}
		time.sleep(10 * time.Millisecond)
	}
	options, loaded := launch.choices_read(home, stamp)
	if !loaded {return false}
	defer launch.choices_release(&options)
	match: launch.Choice
	count := 0
	for row in options.rows {
		if row.instance == instance && row.model == model {
			match = row
			count += 1
		}
	}
	if count != 1 {return false}
	exe, eok := launch.path_make(fmt.tprintf("%s/fixture-exe", home))
	wd, wok := launch.path_make(fmt.tprintf("%s/fixture-work", home))
	private_home, hok := launch.path_make(fmt.tprintf("%s/fixture-home", home))
	if !eok || !wok || !hok {return false}
	g := launch.Grant_Selection{mode = .Legacy_Claude, default = match.profile, count = 1, workspace = wd}
	g.members[0] = {match, exe, private_home}
	legacy, legacy_ok := launch.grant_preview(home, stamp, g)
	g.mode = .Profile_Set
	modern, modern_ok := launch.grant_preview(home, stamp, g)
	if !legacy_ok || !modern_ok || !launch.grant_current(home, &legacy) || !launch.grant_current(home, &modern) {return false}
	tokens: [launch.GRANT_TOKENS]string
	n, valid := launch.grant_args(&modern, &tokens)
	if !valid || n != 11 || tokens[10] != pv.text_of(&match.model) {return false}
	g.members[0].model.vendor = {}
	if _, bad := launch.grant_preview(home, stamp, g); bad {return false}

	old_path: [approot.MAX_PATH + 1]u8
	new_path: [approot.MAX_PATH + 1]u8
	copy(old_path[:], fmt.tprintf("%s/fixture-replacement", home))
	copy(new_path[:], launch.path_text(&exe))
	if posix.rename(cstring(&old_path[0]), cstring(&new_path[0])) != 0 ||
	   launch.grant_current(home, &legacy) || launch.grant_current(home, &modern) {return false}
	remove := pv.Command{op = .Remove, grant = {.Remove}, expected = snap.revision, id = instance}
	if store.mutate(loc, "local", &remove, {}, snap) != .None {return false}
	updated, read := launch.choices_read(home, stamp)
	if !read {return false}
	defer launch.choices_release(&updated)
	for row in updated.rows {if row.instance == instance {return false}}
	return updated.providers_revision > options.providers_revision
}
