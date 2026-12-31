package modelcatalog

import "core:mem"
import mc "../modelconfig"
import pv "../providers"

Pricing_Reason :: enum {
	Unavailable, // zero value cannot authorize a quote
	Ready,
	Denied,
	Refresh_Required,
	Unsupported_Source,
	Stale,
	Memory,
}

// The instance is checked before the catalog collapses rows by driver and ID.
// Strings in the returned pin borrow the request arguments.
Pricing_Pin :: struct {
	instance, model: string,
	driver: pv.Driver,
	route: mc.Route,
	requested_source, listed_source: mc.Source,
	loopback_port: u16,
	provider_revision, config_revision: u64,
	listed_at: i64,
}

pricing_admit :: proc(snap: ^pv.Snapshot, config: ^mc.Config, instance, model: string,
	route: mc.Route, source: mc.Source, port: u16, now: i64, a: mem.Allocator) -> (Pricing_Pin, Pricing_Reason) {
	if route != .OpenRouter || source != .OpenRouter_Api || !mc.source_allowed(route, source) {
		return {}, .Unsupported_Source
	}
	if !pv.valid_id(instance) || !mc.model_ok(route, model) {return {}, .Denied}
	v, found := pv.find_view(snap, instance)
	if !found || v.reg == nil || v.driver != .OpenRouter {return {}, .Denied}
	if !observation_selectable(v) {return {}, .Unavailable}

	entry := &config.routes[route]
	expected := mc.Source.OpenRouter_Api if port == 0 else mc.Source.Test_Loopback
	if !mc.source_allowed(route, entry.source) || entry.source != expected || entry.at <= 0 {
		return {}, .Refresh_Required
	}
	if now < entry.at {return {}, .Stale}
	member := false
	for listed in entry.models {
		if listed == model {member = true; break}
	}
	if !member {return {}, .Refresh_Required}
	// Use precisely the same configured default as the public model catalog.
	default_model := mc.resolve(config, route, "").model
	declared := default_model == model
	for &custom in v.reg.custom.items[:v.reg.custom.count] {
		if pv.text_of(&custom) == model {declared = true; break}
	}
	if !declared {return {}, .Denied}

	// The reported rows of other drivers cannot contribute to this filtered merge.
	reported, err := make([]Candidate, len(entry.models), a)
	if err != nil {return {}, .Memory}
	defer delete(reported, a)
	for name, i in entry.models {
		reported[i] = {entry = {backend = v.driver, id = name, label = name}, layer = .Reported}
	}
	storage, rows, why := catalog(snap, {present = true, value = pv.driver_id(v.driver)}, a, reported)
	#partial switch why {
	case .None:
	case .Memory: return {}, .Memory
	case: return {}, .Unavailable
	}
	defer delete(storage, a)
	for row in rows {
		if row.backend == v.driver && row.id == model {
			return {instance, model, v.driver, route, source, entry.source, port, snap.revision, config.revision, entry.at}, .Ready
		}
	}
	return {}, .Unavailable
}
