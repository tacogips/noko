#+build darwin
package desktoplaunch

import "core:fmt"
import "core:mem"
import as "../appservice"
import ms "../modelswitch"
import pv "../providers"
import rh "../runhost"

// The model group and both store revisions are part of the displayed choice.
choice_binding :: proc(configured: ^Choices, row: ^Choice, mode: Grant_Mode) -> [32]u8 {
	spec, ok := ms.profile_spec(row.profile)
	if !ok {return {}}
	buf: [96]u8
	revisions := fmt.bprintf(buf[:], "%d/%d/%v/%v", configured.providers_revision,
		configured.models_revision, configured.models_present, mode)
	return ordered_args_digest({revisions, pv.driver_id(row.driver), spec.id, pv.text_of(&row.instance),
		pv.text_of(&row.vendor), pv.text_of(&row.model)})
}

Catalog_Grant :: struct {
	digest: [32]u8,
	executables: [ms.MAX_PROFILES][32]u8,
}

// Both the elected parent and its child reconstruct the choice from the public
// vector. Ambiguous configured groups cannot be named by that vector.
catalog_grant :: proc(home: string, stamp: as.Desktop_Stamp, req: rh.Request, a: mem.Allocator) -> (Catalog_Grant, bool) {
	physical, ok := rh.desktop_grant_commit(req)
	if !ok {return {}, false}
	if !req.has_grant && !req.profile_mode {return {digest = physical}, true}
	configured, loaded := choices_read(home, stamp, a)
	if !loaded {return {}, false}
	defer choices_release(&configured)
	mode := Grant_Mode.Legacy_Claude if req.has_grant else .Profile_Set
	count := 1 if req.has_grant else req.profile_count
	if count < 1 || count > ms.MAX_PROFILES {return {}, false}
	selection := Grant_Selection{mode = mode, count = u8(count), default = .Claude}
	workspace := req.grant.working_dir
	if req.profile_mode {workspace, selection.default = req.workdir, req.catalog.default}
	selection.workspace, ok = path_make(workspace)
	if !ok {return {}, false}
	bindings: [ms.MAX_PROFILES][32]u8
	for i in 0 ..< count {
		route, model := ms.Profile_ID.Claude, req.grant.model
		executable, private_home := req.grant.executable, req.grant.home
		if req.profile_mode {
			grant := req.profiles[i]
			route, model, executable, private_home = grant.id, grant.model, grant.executable, grant.private_root
		}
		member := &selection.members[i]
		for &row in configured.rows {
			if row.profile != route || pv.text_of(&row.model) != model ||
			   (mode == .Legacy_Claude && row.driver != .Claude_Code) {continue}
			if bindings[i] != {} {return {}, false}
			member.model = row
			bindings[i] = choice_binding(&configured, &row, mode)
		}
		if bindings[i] == {} {return {}, false}
		member.executable, ok = path_make(executable)
		if !ok {return {}, false}
		member.private_home, ok = path_make(private_home)
		if !ok {return {}, false}
	}
	review, pinned := grant_preview(home, stamp, selection, a)
	after, current := rh.desktop_grant_commit(req)
	if !pinned || !current || after != physical || review.providers_revision != configured.providers_revision ||
	   review.models_revision != configured.models_revision || review.models_present != configured.models_present {return {}, false}
	parts: [1 + 2*ms.MAX_PROFILES]string
	parts[0] = string(physical[:])
	out: Catalog_Grant
	for i in 0 ..< count {
		out.executables[i] = review.executables[i].digest
		parts[1+i*2] = string(bindings[i][:])
		parts[2+i*2] = string(out.executables[i][:])
	}
	out.digest = ordered_args_digest(parts[:1+count*2])
	return out, true
}
