package googlemarketing_reader

import "core:mem"
import "core:strings"
import effects "../../soceffects"
import spec "../spec"
import wire "../wire"

AGENCY_QUERY :: "SELECT customer_client.id, customer_client.descriptive_name, customer_client.manager, customer_client.level FROM customer_client WHERE customer_client.level <= 1"

Request :: struct {
	wire: effects.Wire,
	target, second_target: string,
}

// All allocations and returned strings borrow a request arena.
build :: proc(id: spec.ID, operands: spec.Operands, a: mem.Allocator) -> (request: Request, ok: bool) {
	row := spec.get(id)
	if row.effect != .Read || spec.validate(id, operands) != .Valid {return {}, false}
	fields := spec.unpack(operands)
	out: Request
	path, body: string
	if fields[.Request_Json] != "" {
		node := wire.object(fields[.Request_Json], spec.REQUEST_BYTES, a) or_return
		if row.shape == .Customer_JSON {
			if declared, exists := effects.json_member(node, "customerId"); exists &&
			   (declared.kind != .String || declared.text != fields[.Customer_Id]) {return {}, false}
		}
		if row.shape == .Inspect {
			out.target = wire.text(node, "siteUrl") or_return
			out.second_target = wire.text(node, "inspectionUrl") or_return
			if !spec.text_ok(out.target, spec.ID_BYTES) || !spec.text_ok(out.second_target, spec.ID_BYTES) {return {}, false}
		}
		body = wire.serialize(node, spec.REQUEST_BYTES, a) or_return
	}
	switch row.shape {
	case .Empty, .Inspect:
		path = row.path
	case .Search, .Customer, .Customer_JSON:
		out.target = fields[.Customer_Id]
		path = wire.ads_path(out.target, row.path, a) or_return
		if row.shape != .Customer_JSON {
			query := AGENCY_QUERY if row.shape == .Customer else fields[.Query]
			quoted := wire.quote(query, a) or_return
			body = wire.join({`{"query":`, quoted, "}"}, a) or_return
		}
	case .Target_Account, .Report, .AdMob_List, .AdMob_Report:
		out.target = fields[.Target_Account]
		account := wire.escape(out.target, true, a) or_return
		version := row.api_version
		if fields[.Api_Version] != "" {version = fields[.Api_Version]}
		path = wire.join({"/", version, "/accounts/", account, "/", row.path}, a) or_return
		if row.shape == .Report {
			metric := wire.escape(fields[.Metric], false, a) or_return
			path = wire.join({path, "?metrics=", metric}, a) or_return
			for key in ([?]spec.Field{.Dimension, .Date_Range}) {
				if fields[key] == "" {continue}
				value := wire.escape(fields[key], false, a) or_return
				param := "&dimensions=" if key == .Dimension else "&dateRange="
				path = wire.join({path, param, value}, a) or_return
			}
		}
	case .Property, .Property_JSON:
		out.target = fields[.Property]
		property := wire.escape(out.target, false, a) or_return
		separator := "/" if row.shape == .Property else ""
		path = wire.join({"/v1beta/properties/", property, separator, row.path}, a) or_return
	case .Site_JSON:
		out.target = fields[.Site]
		site := wire.escape(out.target, true, a) or_return
		path = wire.join({"/webmasters/v3/sites/", site, "/", row.path}, a) or_return
	case .Lookup:
		out.target = fields[.Manager_Customer_Id]
		out.second_target = fields[.Client_Customer_Id]
		out.wire = link_lookup(out.target, out.second_target, fields[.Resource_Name], a) or_return
		return out, true
	case .Invalid, .Campaign, .Removal, .Ad_Unit, .Client, .Link: return {}, false
	}
	out.wire = wire.base(row, path, body, "", a) or_return
	return out, true
}

link_lookup :: proc(manager, client, resource: string, a: mem.Allocator) -> (request: effects.Wire, ok: bool) {
	if _, valid := spec.link_resource(resource, manager, client); !valid {return {}, false}
	row := spec.get(.Google_Ads_Manager_Links_Lookup)
	path := wire.ads_path(manager, row.path, a) or_return
	body := wire.join({`{"query":"SELECT customer_client_link.manager_link_id FROM customer_client_link WHERE customer_client_link.resource_name = '`, resource, `'"}`}, a) or_return
	return wire.base(row, path, body, manager, a)
}

lookup_result :: proc(body, expected: string, a: mem.Allocator) -> bool {
	node, ok := wire.object(body, spec.RESPONSE_BYTES, a)
	if !ok {return false}
	if token, exists := effects.json_member(node, "nextPageToken"); exists && (token.kind != .String || token.text != "") {return false}
	results, found := effects.json_member(node, "results")
	if !found || results.kind != .Array || len(results.items) != 1 {return false}
	link, linked := effects.json_member(results.items[0], "customerClientLink")
	if !linked || link.kind != .Object {return false}
	value, present := effects.json_member(link, "managerLinkId")
	id, verified := wire.positive_id(value)
	return present && verified && id == expected
}

// The historical reader performs one provider exchange. Preserve the page
// envelope and continuation for the caller without claiming an aggregate.
render :: proc(id: spec.ID, body: string, out: []u8, a: mem.Allocator) -> (written: int, ok: bool) {
	if len(out) <= 1 || strings.trim_space(body) == "" {return 0, false}
	row := spec.get(id)
	if row.product == .AdMob && row.shape == .AdMob_Report {
		node, result := effects.decode_json(body, effects.json_bounds(spec.RESPONSE_BYTES), a)
		if result != .Valid || (node.kind != .Object && node.kind != .Array) {return 0, false}
		value := wire.serialize(node, min(len(out)-1, spec.RESPONSE_BYTES), a) or_return
		n := copy(out, value)
		out[n] = '\n'
		return n+1, true
	}
	node := wire.object(body, spec.RESPONSE_BYTES, a) or_return
	if _, failed := effects.json_member(node, "error"); failed {return 0, false}
	value := wire.serialize(node, min(len(out)-1, spec.RESPONSE_BYTES), a) or_return
	n := copy(out, value)
	out[n] = '\n'
	return n+1, true
}
