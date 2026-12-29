package google_service_admin

import "../spec"
import "../wire"

build :: proc(id: spec.ID, args: ^spec.Operands, storage: ^wire.Storage) -> (wire.Request, bool) {
	if storage == nil || spec.get(id).role != .Admin || !spec.valid(id, args) {return {}, false}
	path := wire.Buffer{data = storage.path[:]}
	body := wire.Buffer{data = storage.body[:]}
	wire.write(&path, "/v1/projects/", args.project, "/billingInfo")
	#partial switch id {
	case .Billing_Get:
	case .Billing_Link:
		wire.write(&body, "{\"billingAccountName\":\"billingAccounts/", args.billing_account, "\"}")
	case .Billing_Unlink:
		wire.write(&body, "{\"billingAccountName\":\"\"}")
	case:
		return {}, false
	}
	return wire.finish(id, &path, &body)
}
