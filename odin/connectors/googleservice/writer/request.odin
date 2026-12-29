package google_service_writer

import "../spec"
import "../wire"

build :: proc(id: spec.ID, args: ^spec.Operands, storage: ^wire.Storage) -> (wire.Request, bool) {
	if storage == nil || spec.get(id).role != .Writer || !spec.valid(id, args) {return {}, false}
	path := wire.Buffer{data = storage.path[:]}
	body := wire.Buffer{data = storage.body[:]}
	query := ""
	#partial switch id {
	case .Services_Enable:
		wire.write(&path, "/v1/projects/", args.project, "/services/", args.service, ":enable")
		wire.write(&body, "{}")
	case .Overrides_Create, .Overrides_Update:
		wire.quota_path(&path, args)
		wire.quota_body(&body, args.value)
		if id == .Overrides_Update {query = "updateMask=overrideValue"}
	case .Keys_Create, .Keys_Restrict:
		wire.keys_path(&path, args)
		wire.write(&body, "{\"restrictions\":{\"apiTargets\":[{\"service\":\"", args.service, "\"}]}}")
		if id == .Keys_Restrict {query = "updateMask=restrictions"}
	case:
		return {}, false
	}
	return wire.finish(id, &path, &body, query)
}
