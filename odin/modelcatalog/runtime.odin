// The selectable runtime choices of one checked provider snapshot. Every
// eligible instance has its own vendor key, so a vendor and model pair names
// exactly one instance and driver. The configuration owner passes its vendor
// names. Strings borrow the snapshot and those names. Nothing here allocates.
package modelcatalog

import pv "../providers"

MAX_CUSTOM_PREFIX :: 16
RUNTIME_VENDOR_BYTES :: MAX_CUSTOM_PREFIX + pv.MAX_ID

// The durable vendor spellings of the configuration record.
Vendor_Names :: struct {
	anthropic, openai, google: string,
	custom_prefix:             string, // at most MAX_CUSTOM_PREFIX bytes
}

Runtime_Group :: struct {
	vendor_buf:  [RUNTIME_VENDOR_BYTES]u8,
	vendor_n:    int,
	instance:    string,
	driver:      pv.Driver,
	models:      [pv.MAX_VIEW_MODELS]string,
	model_count: int,
	default_model: string, // configured, "" when none
}

// Eligible instances in view order. Large, so allocate it.
Runtime_Catalog :: struct {
	groups: [pv.MAX_VIEW]Runtime_Group,
	count:  int,
	claude_default: string, // configured, "" when none. Borrows the snapshot.
}

// The result borrows g.
runtime_vendor :: proc "contextless" (g: ^Runtime_Group) -> string {
	return string(g.vendor_buf[:g.vendor_n])
}

// Built-ins with a vendor name. Other built-ins have no configured default.
@(private)
builtin_vendor :: proc "contextless" (names: Vendor_Names, d: pv.Driver) -> (string, bool) {
	#partial switch d {
	case .Claude_Code: return names.anthropic, true
	case .Codex: return names.openai, true
	case .Antigravity: return names.google, true
	}
	return "", false
}

// A missing or unknown observation establishes declaration only.
observation_selectable :: proc "contextless" (v: pv.Instance) -> bool {
	return v.obs == nil || (v.obs.state != .Failed && v.obs.state != .Unavailable)
}

// An oversized custom prefix yields an empty catalog.
runtime_catalog :: proc(snap: ^pv.Snapshot, names: Vendor_Names, out: ^Runtime_Catalog) {
	out^ = {}
	if len(names.custom_prefix) > MAX_CUSTOM_PREFIX {return}
	out.claude_default, _ = pv.driver_default(snap, .Claude_Code)
	views: [pv.MAX_VIEW_MODELS]pv.Model_View
	for i in 0 ..< pv.view_count(snap) {
		v := pv.view_at(snap, i)
		n := pv.instance_models(v, &views)
		if n == 0 || !observation_selectable(v) {continue}
		g := &out.groups[out.count]
		if v.built_in {
			vendor, named := builtin_vendor(names, v.driver)
			if !named {continue}
			g.vendor_n = copy(g.vendor_buf[:], vendor)
		} else {
			g.vendor_n = copy(g.vendor_buf[:], names.custom_prefix)
			g.vendor_n += copy(g.vendor_buf[g.vendor_n:], v.id)
		}
		g.instance, g.driver = v.id, v.driver
		for k in 0 ..< n {g.models[k] = views[k].id}
		g.model_count = n
		g.default_model = v.default_model
		out.count += 1
	}
}

// The one group that serves exactly this pair.
runtime_lookup :: proc "contextless" (c: ^Runtime_Catalog, vendor, model: string) -> (index: int, found: bool) {
	for i in 0 ..< c.count {
		g := &c.groups[i]
		if runtime_vendor(g) != vendor {continue}
		for k in 0 ..< g.model_count {
			if g.models[k] == model {return i, true}
		}
	}
	return 0, false
}

// Missing: no eligible instance serves the pair. Unset: nothing is saved and no
// Claude default is configured. Selected: index names the serving group.
Selection :: enum u8 {
	Missing,
	Unset,
	Selected,
}

// Resolve a saved pair. Only the absent pair requests the configured Claude
// default, and even that must be a member.
runtime_select :: proc "contextless" (c: ^Runtime_Catalog, names: Vendor_Names, saved_vendor, saved_model: string) -> (vendor, model: string, index: int, state: Selection) {
	vendor, model = saved_vendor, saved_model
	if saved_vendor == "" && saved_model == "" {
		vendor = names.anthropic
		model = c.claude_default
		if model == "" {return vendor, "", -1, .Unset}
	}
	found: bool
	index, found = runtime_lookup(c, vendor, model)
	if !found {return vendor, model, -1, .Missing}
	return vendor, model, index, .Selected
}

// The number of selectable pairs.
runtime_pair_count :: proc "contextless" (c: ^Runtime_Catalog) -> (total: int) {
	for i in 0 ..< c.count {total += c.groups[i].model_count}
	return
}
