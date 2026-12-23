// An importing host of odin/cataloggraphql that uses only its public surface.
// It records every callback so a refusal can be shown to reach no storage.
package consumer

import "core:mem"
import "core:strings"
import cg "../../../odin/cataloggraphql"
import gql "../../../vendor/odin-graphql/graphql"

Recorder :: struct { lists, details, registers, updates, deletes: int }

LISTED_ID :: "query-fixture-listed"
MISSING_ID :: "missing"

calls :: proc(r: Recorder) -> int {
 return r.lists + r.details + r.registers + r.updates + r.deletes
}

@(private)
committed :: proc(id: string) -> cg.Entry {
 return {workflow_id = id, origin_id = "fixture-origin", revision = "fixture-revision", active = true}
}

@(private)
on_list :: proc(data: rawptr, arena: mem.Allocator) -> ([]cg.Entry, cg.Code) {
 (cast(^Recorder)data).lists += 1
 entries := make([]cg.Entry, 1, arena)
 entries[0] = committed(LISTED_ID)
 return entries, .None
}

@(private)
on_detail :: proc(data: rawptr, target: cg.Target, with_definition: bool, arena: mem.Allocator) -> (cg.Entry, cg.Code) {
 (cast(^Recorder)data).details += 1
 if target.workflow_id == MISSING_ID { return {}, .Workflow_Not_Found }
 return committed(LISTED_ID), .None
}

@(private)
on_register :: proc(data: rawptr, request: cg.Register_Request, with_definition: bool, arena: mem.Allocator) -> (cg.Entry, cg.Code) {
 (cast(^Recorder)data).registers += 1
 return committed(LISTED_ID), .None
}

@(private)
on_update :: proc(data: rawptr, request: cg.Update_Request, with_definition: bool, arena: mem.Allocator) -> (cg.Entry, cg.Code) {
 (cast(^Recorder)data).updates += 1
 if request.revision != "fixture-revision" { return {}, .Registry_Conflict }
 return committed(LISTED_ID), .None
}

@(private)
on_delete :: proc(data: rawptr, request: cg.Delete_Request, arena: mem.Allocator) -> cg.Code {
 (cast(^Recorder)data).deletes += 1
 return .None
}

@(private)
on_execution :: proc(data: rawptr, id: string, arena: mem.Allocator) -> (string, cg.Execution_Read) {
 return "", .Missing
}

// One authenticated request. The returned body lives in the temporary allocator.
ask :: proc(recorder: ^Recorder, grants: cg.Grants, body: string) -> (string, bool) {
 host := cg.Host{data = rawptr(recorder), list = on_list, detail = on_detail, register = on_register, update = on_update, delete = on_delete, execution = on_execution}
 principal: int
 response, handled := cg.execute(&host, rawptr(&principal), grants, transmute([]u8)body, gql.default_limits(), context.allocator)
 if !handled { return "", false }
 defer gql.destroy_response(&response, context.allocator)
 text, err := strings.clone(string(response.body), context.temp_allocator)
 return text, err == nil
}
