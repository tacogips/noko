// The shared synchronous request and observation rules. A host supplies the
// authenticated plan, current lease, transport and persistence.
package google_service_execution

import "../admin"
import "../deleter"
import "../reader"
import "../spec"
import "../wire"
import "../writer"

mutation_request :: proc(id: spec.ID, args: ^spec.Operands, storage: ^wire.Storage) -> (wire.Request, bool) {
	row := spec.get(id)
	if !row.mutation || !spec.valid(id, args) || !spec.project_operand_valid(id, args.project) {return {}, false}
	switch row.role {
	case .Writer: return writer.build(id, args, storage)
	case .Deleter: return deleter.build(id, args, storage)
	case .Admin: return admin.build(id, args, storage)
	case .Reader, .Invalid: return {}, false
	}
	return {}, false
}

probe_request :: proc(id: spec.ID, args: ^spec.Operands, storage: ^wire.Storage,
                      resource := "") -> (wire.Request, spec.Operands, bool) {
	args_copy := args^
	read: spec.ID
	#partial switch id {
	case .Services_Enable: read = .Services_Get
	case .Projects_Delete, .Projects_Restore:
		read = .Projects_Get
		if resource != "" {args_copy.project = resource}
	case .Keys_Create, .Keys_Restrict, .Keys_Delete, .Keys_Restore:
		args_copy.service = ""
		if resource != "" {args_copy.key = resource}
		args_copy.fields = {.Project}
		read = .Keys_List
		if args_copy.key != "" {
			args_copy.fields += {.Key}
			read = .Keys_Get
		}
	case .Overrides_Create, .Overrides_Update, .Overrides_Delete:
		read = .Overrides_List
		args_copy.fields -= {.Value, .Override}
		args_copy.value = 0
		args_copy.override = ""
	case .Billing_Link, .Billing_Unlink:
		args_copy.fields = {.Project}
		args_copy.billing_account = ""
		request, built := admin.build(.Billing_Get, &args_copy, storage)
		return request, args_copy, built
	case: return {}, {}, false
	}
	request, built := reader.build(read, &args_copy, storage)
	return request, args_copy, built
}
