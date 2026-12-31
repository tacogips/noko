#+build darwin
package desktoplaunch

import "core:crypto/sha2"
import "core:mem"
import "core:mem/virtual"

import as "../appservice"
import approot "../approot"
import ca "../configadmin"
import lc "../localconfig"
import models "../modelcatalog"
import mc "../modelconfig"
import modelstore "../modelconfig/store"
import ms "../modelswitch"
import pv "../providers"
import rh "../runhost"
import providerstore "../providers/store"

@(private)
LOCAL_ACTOR :: "local"
@(private)
VENDORS :: models.Vendor_Names{ca.VENDOR_ANTHROPIC, ca.VENDOR_OPENAI, ca.VENDOR_GOOGLE, ca.CUSTOM_VENDOR_PREFIX}

Choice :: struct {
	instance, vendor, model: pv.Text,
	driver: pv.Driver,
	profile: ms.Profile_ID,
	effort: ms.Effort,
}

Choices :: struct {
	stamp: as.Desktop_Stamp,
	providers_revision, models_revision: u64,
	models_present: bool,
	rows: []Choice,
	allocator: mem.Allocator,
}

choices_release :: proc(c: ^Choices) {
	if c.rows != nil {delete(c.rows, c.allocator)}
	c^ = {}
}

// Owned bounded metadata. The caller still has to show the plan, paths,
// access and limits, and obtain a separate affirmative launch confirmation.
choices_read :: proc(home: string, stamp: as.Desktop_Stamp, a := context.allocator) -> (Choices, bool) {
	stamp := stamp
	if !as.desktop_profile_current(home, stamp) {return {}, false}
	root_buf: [approot.MAX_PATH]u8
	root, located := approot.locate(home, .Profiles, root_buf[:])
	if !located {return {}, false}
	l, reason := lc.catalog_locator(root, string(stamp.profile[:stamp.profile_n]))
	if reason != .None {return {}, false}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return {}, false}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)
	snap, snap_err := new(pv.Snapshot, scratch)
	if snap_err != nil || snap == nil || providerstore.load(&l, LOCAL_ACTOR, snap, read_only = true) != .None {return {}, false}
	cfg, status := modelstore.load(home, scratch)
	if status != .Ready && status != .Absent {return {}, false}
	for d in pv.Driver {
		desc, known := pv.descriptor(d)
		if !known || desc.profile == .None {continue}
		route, mapped := mc.route_parse(desc.id)
		if !mapped {continue}
		model := mc.resolve(&cfg, route, "").model
		if mc.model_ok(route, model) {snap.defaults[d], _ = pv.text_make(model)}
	}
	catalog, catalog_err := new(models.Runtime_Catalog, scratch)
	if catalog_err != nil || catalog == nil {return {}, false}
	models.runtime_catalog(snap, VENDORS, catalog)
	pairs := models.runtime_pair_count(catalog)
	rows, rows_err := make([dynamic]Choice, 0, pairs, scratch)
	if rows_err != nil {return {}, false}
	for i in 0 ..< catalog.count {
		g := &catalog.groups[i]
		v, found := pv.find_view(snap, g.instance)
		if !found || v.driver != g.driver || !models.observation_selectable(v) {return {}, false}
		desc, known := pv.descriptor(g.driver)
		if !known || desc.profile == .None {continue}
		spec, supported := ms.profile_spec(desc.profile)
		route, mapped := mc.route_parse(desc.id)
		if !supported || !mapped {continue}
		vendor := models.runtime_vendor(g)
		for model in g.models[:g.model_count] {
			if !mc.model_ok(route, model) {continue}
			if _, accepted := rh.profile_model_resolve(desc.profile, model); !accepted {continue}
			index, unique := models.runtime_lookup(catalog, vendor, model)
			if !unique || index != i {return {}, false}
			row := Choice{driver = g.driver, profile = desc.profile, effort = spec.effort}
			variants := [3]string{g.instance, vendor, model}
			for field, j in ([3]^pv.Text{&row.instance, &row.vendor, &row.model}) {
				value, bounded := pv.text_make(variants[j])
				if !bounded {return {}, false}
				field^ = value
			}
			_, appended := append(&rows, row)
			if appended != nil {return {}, false}
		}
	}
	if !as.desktop_profile_current(home, stamp) {return {}, false}
	out, out_err := make([]Choice, len(rows), a)
	if out_err != nil {return {}, false}
	copy(out, rows[:])
	return {stamp, snap.revision, cfg.revision, status == .Ready, out, a}, true
}

choices_key :: proc(configured: ^Choices) -> (digest: [32]u8) {
	if len(configured.rows) == 0 {return {}}
	h: sha2.Context_256
	sha2.init_256(&h)
	for &row in configured.rows {
		binding := choice_binding(configured, &row, .Profile_Set)
		sha2.update(&h, binding[:])
	}
	sha2.final(&h, digest[:])
	return
}
