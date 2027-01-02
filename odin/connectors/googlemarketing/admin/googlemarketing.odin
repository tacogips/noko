package googlemarketing_admin

import "core:mem"
import effects "../../soceffects"
import spec "../spec"
import wire "../wire"

create_client :: proc(id: spec.ID, operands: spec.Operands, a: mem.Allocator) -> (out: effects.Wire, ok: bool) {
	if id != .Google_Ads_Customers_Create_Client || spec.validate(id, operands) != .Valid {return {}, false}
	value, typed := operands.(spec.Client)
	if !typed {return {}, false}
	row := spec.get(id)
	path := wire.ads_path(value.manager_customer_id, row.path, a) or_return
	name := wire.quote(value.name, a) or_return
	currency := wire.quote(value.currency_code, a) or_return
	zone := wire.quote(value.time_zone, a) or_return
	body := wire.join({`{"customerClient":{"currencyCode":`, currency, `,"descriptiveName":`, name, `,"timeZone":`, zone, "}}"}, a) or_return
	return wire.base(row, path, body, value.manager_customer_id, a)
}

invite :: proc(id: spec.ID, value: spec.Link, a: mem.Allocator) -> (out: effects.Wire, ok: bool) {
	if spec.validate(id, value) != .Valid {return {}, false}
	row := spec.get(id)
	path := wire.ads_path(value.manager_customer_id, row.path, a) or_return
	body := wire.join({`{"operation":{"create":{"clientCustomer":"customers/`, value.client_customer_id, `","status":"PENDING"}},"validateOnly":`,
		"true" if row.effect == .Validate else "false", "}"}, a) or_return
	return wire.base(row, path, body, value.manager_customer_id, a)
}

accept :: proc(id: spec.ID, value: spec.Link, preceding_resource: string, a: mem.Allocator) -> (out: effects.Wire, ok: bool) {
	if spec.validate(id, value) != .Valid {return {}, false}
	link := spec.link_resource(preceding_resource, value.manager_customer_id, value.client_customer_id) or_return
	row := spec.get(id)
	path := wire.ads_path(value.client_customer_id, "customerManagerLinks:mutate", a) or_return
	resource := wire.join({"customers/", value.client_customer_id, "/customerManagerLinks/", value.manager_customer_id, "~", link}, a) or_return
	body := wire.join({`{"operations":[{"update":{"resourceName":"`, resource, `","status":"ACTIVE"},"updateMask":"status"}],"validateOnly":`,
		"true" if row.effect == .Validate else "false", "}"}, a) or_return
	result := wire.base(row, path, body, value.client_customer_id, a) or_return
	result.correlation = resource
	return result, true
}
