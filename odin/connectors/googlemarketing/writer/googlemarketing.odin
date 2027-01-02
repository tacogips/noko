package googlemarketing_writer

import "core:mem"
import "core:strconv"
import effects "../../soceffects"
import spec "../spec"
import wire "../wire"

campaign :: proc(id: spec.ID, operands: spec.Operands, a: mem.Allocator) -> (out: effects.Wire, ok: bool) {
	if spec.validate(id, operands) != .Valid {return {}, false}
	value, campaign := operands.(spec.Campaign)
	if !campaign {return {}, false}
	row := spec.get(id)
	path := wire.ads_path(value.customer_id, row.path, a) or_return
	name := wire.quote(value.name, a) or_return
	budget_name := wire.join({value.name, " budget"}, a) or_return
	budget_name = wire.quote(budget_name, a) or_return
	temp := wire.join({`"customers/`, value.customer_id, `/campaignBudgets/-1"`}, a) or_return
	amount, bounded := spec.budget(value.budget_micros)
	if !bounded {return {}, false}
	decimal: [32]u8
	body := wire.join({
		`{"mutateOperations":[{"campaignBudgetOperation":{"create":{"amountMicros":"`, strconv.write_int(decimal[:], i64(amount), 10),
		`","deliveryMethod":"STANDARD","name":`, budget_name, `,"resourceName":`, temp,
		`}}},{"campaignOperation":{"create":{"advertisingChannelType":"SEARCH","campaignBudget":`, temp,
		`,"manualCpc":{},"name":`, name,
		`,"networkSettings":{"targetContentNetwork":false,"targetGoogleSearch":true,"targetPartnerSearchNetwork":false,"targetSearchNetwork":true},"status":"PAUSED"}}}],"partialFailure":false,"validateOnly":`,
		"true" if row.effect == .Validate else "false", "}",
	}, a) or_return
	return wire.base(row, path, body, value.customer_id, a)
}

ad_unit :: proc(id: spec.ID, operands: spec.Operands, a: mem.Allocator) -> (body: string, ok: bool) {
	if id != .Admob_Adunits_Create_Native_Plan || spec.validate(id, operands) != .Valid {return "", false}
	value, typed := operands.(spec.Ad_Unit)
	if !typed {return "", false}
	account := wire.join({"accounts/", value.target_account}, a) or_return
	account = wire.quote(account, a) or_return
	app := wire.quote(value.app, a) or_return
	name := wire.quote(value.name, a) or_return
	return wire.join({`{"account":`, account, `,"adUnit":{"adFormat":"NATIVE","appId":`, app, `,"displayName":`, name, "}}"}, a)
}
