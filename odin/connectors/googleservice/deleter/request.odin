package google_service_deleter

import "../spec"
import "../wire"

build :: proc(id: spec.ID, args: ^spec.Operands, storage: ^wire.Storage) -> (wire.Request, bool) {
	if storage == nil || spec.get(id).role != .Deleter || !spec.valid(id, args) {return {}, false}
	path := wire.Buffer{data = storage.path[:]}
	body := wire.Buffer{data = storage.body[:]}
	#partial switch id {
	case .Projects_Delete, .Projects_Restore:
		wire.write(&path, "/v3/projects/", args.project)
		if id == .Projects_Restore {wire.write(&path, ":undelete")}
	case .Keys_Delete, .Keys_Restore:
		wire.keys_path(&path, args)
		if id == .Keys_Restore {wire.write(&path, ":undelete")}
	case .Overrides_Delete:
		wire.quota_path(&path, args)
	case:
		return {}, false
	}
	return wire.finish(id, &path, &body)
}
