package google_service_reader

import "../spec"
import "../wire"

ENABLED_SERVICES_QUERY :: "filter=state%3AENABLED&fields=services%28name%2Cstate%29%2CnextPageToken&pageSize=50"

build :: proc(id: spec.ID, args: ^spec.Operands, storage: ^wire.Storage) -> (wire.Request, bool) {
	if storage == nil || spec.get(id).role != .Reader || !spec.valid(id, args) {return {}, false}
	path := wire.Buffer{data = storage.path[:]}
	body := wire.Buffer{data = storage.body[:]}
	query := ""
	#partial switch id {
	case .Projects_List:
		wire.write(&path, "/v3/projects:search")
	case .Projects_Get:
		wire.write(&path, "/v3/projects/", args.project)
	case .Services_List, .Services_Get:
		wire.write(&path, "/v1/projects/", args.project, "/services")
		if id == .Services_Get {
			wire.write(&path, "/", args.service)
			query = "fields=state"
		} else {
			query = ENABLED_SERVICES_QUERY
		}
	case .Keys_List, .Keys_Get:
		wire.keys_path(&path, args)
	case .IAM_Test:
		wire.write(&path, "/v3/projects/", args.project, ":testIamPermissions")
		wire.write(&body, "{\"permissions\":[")
		for permission, index in args.permissions[:args.permission_count] {
			if index > 0 {wire.write(&body, ",")}
			wire.write(&body, "\"", permission, "\"")
		}
		wire.write(&body, "]}")
	case .Quotas_List, .Overrides_List:
		wire.quota_path(&path, args)
	case:
		return {}, false
	}
	return wire.finish(id, &path, &body, query)
}
