package main

// Separate importing replay of odin/servicemanifest/service_manifest.qnt. It reads ITF
// traces and replays them from init through every action using only the public
// production surface: compile, discover, select, recheck and close. The runner keeps
// its own world and grants, decoded from the recorded inputs alone. Expected values are
// compared after each step and never copied into the observation.

import "core:fmt"
import "core:os"
import sm "../../../odin/servicemanifest"
import q "../../../vendor/raven/quint-odin"

Runner :: struct {
	world:         World,
	cat:           sm.Catalog,
	revision:      sm.Digest,
	rev:           i64, // published revision changes seen so far
	gd, gr:        bool, // grants in force
	selection:     sm.Selection,
	has_selection: bool,
	sel, sel_rev:  i64,
	sel_gd, sel_gr: bool,
	// Observation of the latest step.
	status:        string,
	vis, exe:      [ROW_COUNT]i64,
	vis_n, exe_n:  int,
	reasons:       [ROW_COUNT]string,
	contracts:     [ROW_COUNT]string,
	listed:        int,
}

granted :: proc(r: ^Runner) -> sm.Scopes {
	scopes: sm.Scopes
	if r.gd {
		scopes += {.Discover}
	}
	if r.gr && MUTANT != "drop_scope" {
		scopes += {.Read}
	}
	return scopes
}

error_status :: proc(err: sm.Error) -> string {
	#partial switch err {
	case .None: return "ok"
	case .Duplicate_Alias: return "duplicate"
	case .Reserved_Alias: return "reserved"
	case .Duplicate_Key: return "exists"
	case .Unknown_Id: return "unknown"
	case .Denied: return "denied"
	case .Not_Granted: return "ungranted"
	}
	return "internal"
}

decision_status :: proc(d: sm.Decision) -> string {
	switch d {
	case .Eligible: return "eligible"
	case .Denied: return "denied"
	case .Stale: return "stale"
	case .External: return "external"
	case .Unavailable: return "unavailable"
	}
	return "internal"
}

// Publish the candidate world only when the production compile accepts all of it. A
// refusal leaves the published catalog, world and revision count untouched.
publish :: proc(r: ^Runner, candidate: World) -> sm.Error {
	cat, err := build_catalog(candidate)
	if err != .None {
		return err
	}
	sm.close(&r.cat)
	r.cat = cat
	r.world = candidate
	if cat.revision != r.revision {
		r.rev += 1
	}
	r.revision = cat.revision
	return .None
}

step_register :: proc(r: ^Runner, alias: i64) -> bool {
	candidate := r.world
	if candidate.pulls >= MAX_PULLS {
		return false
	}
	candidate.aliases[candidate.pulls] = alias
	candidate.pulls += 1
	r.status = error_status(publish(r, candidate))
	return true
}

step_share :: proc(r: ^Runner) -> bool {
	candidate := r.world
	if candidate.shared >= MAX_SHARED {
		return false
	}
	candidate.shared += 1
	r.status = error_status(publish(r, candidate))
	return true
}

step_edit :: proc(r: ^Runner) -> bool {
	if r.world.edits >= MAX_EDITS {
		r.status = "limit"
		return true
	}
	candidate := r.world
	candidate.edits += 1
	r.status = error_status(publish(r, candidate))
	return true
}

step_revoke :: proc(r: ^Runner, scope: i64) -> bool {
	switch scope {
	case 1: r.gd = false
	case 2: r.gr = false
	case: return false
	}
	r.status = "ok"
	return true
}

step_select :: proc(r: ^Runner, target: i64) -> bool {
	selection, err := sm.select(&r.cat, ROW_IDS[target], granted(r))
	r.status = error_status(err)
	if err != .None {
		return true
	}
	if r.has_selection {
		sm.release(&r.selection)
	}
	r.selection = selection
	r.has_selection = true
	r.sel, r.sel_rev, r.sel_gd, r.sel_gr = target, r.rev, r.gd, r.gr
	return true
}

step_discover :: proc(r: ^Runner, input: Input) -> bool {
	request := sm.Request {
		id              = ROW_IDS[input.want],
		executable_only = input.exec,
	}
	switch input.req {
	case 1:
		request.requested = {.Discover}
		request.has_requested = true
	case 2:
		request.requested = {.Discover, .Read}
		request.has_requested = true
	}
	indexes, err := sm.discover(&r.cat, granted(r), request)
	r.status = error_status(err)
	if err != .None {
		return true
	}
	defer delete(indexes)
	if len(indexes) > ROW_COUNT {
		return false
	}
	for index, n in indexes {
		row := r.cat.rows[index]
		r.vis[n] = row_code(row.id)
		r.reasons[n] = sm.availability_reason(row.availability)
		r.contracts[n] = fmt.tprintf("%s>%s#%d", row.input, row.output, len(row.args))
		if row.availability == .Executable {
			r.exe[r.exe_n] = r.vis[n]
			r.exe_n += 1
		}
	}
	r.vis_n = len(indexes)
	r.listed = len(indexes)
	return true
}

step_recheck :: proc(r: ^Runner) -> bool {
	if !r.has_selection {
		r.status = "none"
		return true
	}
	fresh, err := build_catalog(r.world)
	if err != .None {
		r.status = "internal"
		return true
	}
	decision := sm.recheck(r.selection, &fresh, granted(r))
	sm.close(&fresh)
	if MUTANT == "promote_external" && decision == .External {
		decision = .Eligible
	}
	r.status = decision_status(decision)
	return true
}

apply_init :: proc(r: ^Runner, input: Input) -> bool {
	if input.op != "init" {
		return false
	}
	r.gd, r.gr = true, true
	cat, err := build_catalog(r.world)
	if err != .None {
		return false
	}
	r.cat = cat
	r.revision = cat.revision
	r.status = "init"
	return true
}

apply_step :: proc(r: ^Runner, input: Input) -> bool {
	r.status = ""
	r.vis_n, r.exe_n, r.listed = 0, 0, 0
	switch input.op {
	case "register": return step_register(r, input.alias)
	case "share": return step_share(r)
	case "select": return step_select(r, input.target)
	case "edit": return step_edit(r)
	case "revoke": return step_revoke(r, input.scope)
	case "discover": return step_discover(r, input)
	case "recheck": return step_recheck(r)
	}
	return false
}

compare :: proc(r: ^Runner, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want := expected
	ok := q.check_field(diffs, "status", want.status, r.status)
	ok = q.check_field(diffs, "gd", want.gd, r.gd) && ok
	ok = q.check_field(diffs, "gr", want.gr, r.gr) && ok
	ok = q.check_field(diffs, "shared", want.shared, r.world.shared > 0) && ok
	ok = q.check_field(diffs, "pulls", want.pulls, i64(r.world.pulls)) && ok
	ok = q.check_field(diffs, "alias_fetch", want.alias_fetch, r.world.pulls > 0 && r.world.aliases[0] == 1) && ok
	ok = q.check_field(diffs, "edits", want.edits, i64(r.world.edits)) && ok
	ok = q.check_field(diffs, "rev", want.rev, r.rev) && ok
	ok = q.check_field(diffs, "sel", want.sel, r.sel) && ok
	ok = q.check_field(diffs, "sel_rev", want.sel_rev, r.sel_rev) && ok
	ok = q.check_field(diffs, "sel_gd", want.sel_gd, r.sel_gd) && ok
	ok = q.check_field(diffs, "sel_gr", want.sel_gr, r.sel_gr) && ok
	ok = q.check_list(diffs, "vis", want.vis[:want.vis_n], r.vis[:r.vis_n]) && ok
	ok = q.check_list(diffs, "exe", want.exe[:want.exe_n], r.exe[:r.exe_n]) && ok
	ok = q.check_list(diffs, "reasons", want.reasons[:want.reasons_n], r.reasons[:r.listed]) && ok
	ok = q.check_list(diffs, "contracts", want.contracts[:want.contracts_n], r.contracts[:r.listed]) && ok
	return ok
}

action_name :: proc(input: Input) -> string {
	return input.op
}

cleanup :: proc(r: ^Runner) {
	if r.has_selection {
		sm.release(&r.selection)
	}
	sm.close(&r.cat)
}

main :: proc() {
	driver := q.Driver(Runner, Expected, Input) {
		name            = "service-manifest",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
