#+build darwin
package instance_local

import "core:crypto/sha2"
import "core:fmt"
import "core:mem/virtual"

import app "../../appmodel"
import root "../../approot"
import ca "../../configadmin"
import lc "../../localconfig"
import mc "../../modelconfig"
import catalog "../../modelcatalog"
import models "../../modelconfig/store"
import ms "../../modelswitch"
import pv "../../providers"
import providers "../../providers/store"
import rh "../../runhost"

Names :: struct {
	instance, vendor, model: pv.Text,
	driver: pv.Driver,
	profile: ms.Profile_ID,
}

@(private)
VENDOR_NAMES :: catalog.Vendor_Names{ca.VENDOR_ANTHROPIC, ca.VENDOR_OPENAI, ca.VENDOR_GOOGLE, ca.CUSTOM_VENDOR_PREFIX}

// Grants identify an existing selectable local provider group by a concrete
// model and a route. Where the public argv cannot distinguish two groups
// with the same model and route, refuse the ambiguous binding.
configured_models :: proc(home, profile: string, req: ^rh.Request, out: ^[ms.MAX_PROFILES]Names) -> (digest: [32]u8, ok: bool) {
	out^ = {}
	if !req.has_grant && !req.profile_mode {return {}, true}
	path: [root.MAX_PATH]u8
	location, located := root.locate(home, .Profiles, path[:])
	if !located {return {}, false}
	loc, reason := lc.catalog_locator(location, profile)
	if reason != .None {return {}, false}

	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return {}, false}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	snap, err := new(pv.Snapshot, a)
	if err != nil || providers.load(&loc, "local", snap, read_only = true) != .None {return {}, false}
	cfg, state := models.load(home, a)
	if state != .Ready && state != .Absent {return {}, false}
	for driver in pv.Driver {
		spec, has := pv.descriptor(driver)
		if !has || spec.profile == .None {continue}
		route, mapped := mc.route_parse(pv.driver_id(driver))
		if !mapped {continue}
		model := mc.resolve(&cfg, route, "").model
		if mc.model_ok(route, model) {snap.defaults[driver], _ = pv.text_make(model)}
	}
	list, list_err := new(catalog.Runtime_Catalog, a)
	if list_err != nil {return {}, false}
	catalog.runtime_catalog(snap, VENDOR_NAMES, list)
	count := req.profile_count if req.profile_mode else 1
	if count < 1 || count > len(out) {return {}, false}
	h: sha2.Context_256
	sha2.init_256(&h)
	tag: [128]u8
	hash_text(&h, fmt.bprintf(tag[:], "%d %d %v", snap.revision, cfg.revision, state))
	hash_text(&h, profile)
	for i in 0 ..< count {
		id, model := ms.Profile_ID.Claude, req.grant.model
		if req.profile_mode {id, model = req.profiles[i].id, req.profiles[i].model}
		selection, found := find_model(snap, list, id, model)
		if !found {return {}, false}
		out[i] = selection
		hash_text(&h, pv.driver_id(selection.driver))
		hash_text(&h, pv.text_of(&selection.instance))
		hash_text(&h, pv.text_of(&selection.vendor))
		hash_text(&h, model)
	}
	sha2.final(&h, digest[:])
	return digest, true
}

@(private)
find_model :: proc(snap: ^pv.Snapshot, list: ^catalog.Runtime_Catalog, id: ms.Profile_ID, model: string) -> (choice: Names, ok: bool) {
	if model == "" {return {}, false}
	if _, known := ms.profile_spec(id); !known {return {}, false}
	for i in 0 ..< list.count {
		g := &list.groups[i]
		spec, described := pv.descriptor(g.driver)
		if !described || spec.profile != id {continue}
		vendor := catalog.runtime_vendor(g)
		index, found := catalog.runtime_lookup(list, vendor, model)
		if !found || index != i {continue}
		entry, listed := pv.find_view(snap, g.instance)
		route, mapped := mc.route_parse(pv.driver_id(g.driver))
		if !listed || !mapped || entry.driver != g.driver || !catalog.observation_selectable(entry) || !mc.model_ok(route, model) {continue}
		if ok {return {}, false}
		choice.instance, _ = pv.text_make(g.instance)
		choice.vendor, _ = pv.text_make(vendor)
		choice.model, _ = pv.text_make(model)
		choice.driver, choice.profile, ok = g.driver, id, true
	}
	return
}

grant_commitment :: proc(home: string, binding: ^app.Desktop_Instance, req: ^rh.Request, out: ^Review) -> ([32]u8, bool) {
	metadata, configured := configured_models(home, app.desktop_string(&binding.profile), req, &out.models)
	if !configured {return {}, false}
	paths, ok := grant_review(req^, out)
	if !ok {return {}, false}
	data: [64]u8
	copy(data[:32], metadata[:])
	copy(data[32:], paths[:])
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, data[:])
	out_digest: [32]u8
	sha2.final(&h, out_digest[:])
	return out_digest, true
}
