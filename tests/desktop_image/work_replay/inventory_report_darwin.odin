package main

import "core:fmt"
import "core:sys/posix"

@(private = "file")
INVENTORY_REPORT_FORMAT :: `{{"scope":"passive retained W input and wire inventory",` +
	`"accepted":false,"inventoryMatched":%v,"exit":%d,"corpus":"%s",` +
	`"evidence":{{"manifestSha256":"%s","key":"%s","revision":"%s","ravenRevision":"%s"}},` +
	`"approved":{{"entries":%d,"rows":%d,"manifestBytes":%d,"traceBytes":%d,"maxTraceBytes":%d}},` +
	`"validated":{{"entries":%d,"rows":%d,"manifestBytes":%d,"traceBytes":%d}},` +
	`"first":{{"stage":"%s","index":%d,"indexScope":"%s","error":"%v"}},"cleanup":{{"stage":"%s","index":%d,"indexScope":"%s","error":"%v"}},` +
	`"missing":{{"fieldFixtureInventory":true,"nativeComparisons":0,` +
	`"rows":"for every trace in the selected approved corpus, every zero-based row from 0 through its declared row count minus 1",` +
	`"fields":["audit.{{operation,prefix,phase,stopped}}","input.{{op,sample}}","state.{{operation,prefix,phase,stopped}}","output.{{reply,change}}",` +
	`"before/after operation, raw callback and event span, namespace and stored evidence, initial/final P and ordered Parents deltas",` +
	`"trace/index, journey, registration, generation, attempt, actor/channel, grant, requested/actual effect, action, occurrence, subject, purpose, sequence/opcode, subaction, cut, operands, returns, writes",` +
	`"Issue/Bind/Ask/Answer/Open headers and endpoint, registration and operand pins, lease/epoch/clock, stage/baseline, Parents, snapshot/material/file pins, revision slots, tool and terminal observations, review/retention/launcher/receipt",` +
	`"all residual payload columns, defects, presented/reference frame and fact, time and closure evidence, failures/cleanup/uncertainty and delayed results"],` +
	`"owners":["native registration and engine session","independent fixture operands, namespace observer and raw ledger",` +
	`"workspace/store, source walk and copy, stage, baseline, metadata and P parent owners",` +
	`"approval issuer, live grant channel, external approval/history owner and child/launcher",` +
	`"Produce, Verify, Handoff and Finish engines, work/tool and Move owners, review, retention, containment and receipt"]}}}}` + "\n"

inventory_report :: proc(buffer: []u8, corpus: Corpus, result: Inventory_Result) -> string {
	corpus_name := ""
	switch corpus {
	case .Directed: corpus_name = "directed"
	case .Seeded: corpus_name = "seeded"
	case .Invalid:
	}
	pin := inventory_pin(corpus)
	first, cleanup := result.first, result.cleanup
	if first.error == .None do first = inventory_issue(.None, "None")
	if cleanup.error == .None do cleanup = inventory_issue(.None, "None")
	matched := inventory_exit(result) == 0
	validated: Inventory_Pin
	if matched do validated = pin
	return fmt.bprintf(buffer, INVENTORY_REPORT_FORMAT,
		matched, inventory_exit(result), corpus_name, pin.digest, pin.key, INVENTORY_REVISION, INVENTORY_RAVEN_REVISION,
		pin.limits.count, pin.limits.rows, pin.manifest_bytes, pin.limits.bytes, pin.limits.trace_bytes,
		validated.limits.count, validated.limits.rows, validated.manifest_bytes, validated.limits.bytes,
		first.stage, first.index, inventory_index_scope(first), first.error,
		cleanup.stage, cleanup.index, inventory_index_scope(cleanup), cleanup.error)
}

@(private = "file")
inventory_index_scope :: proc(issue: Inventory_Issue) -> string {
	if issue.index < 0 do return "none"
	switch issue.stage {
	case "Arguments", "Caller_Pin", "Field_Fixture_Inventory":
		return "argument_after_program"
	case "Directed_Declarations":
		return "directed_declaration"
	case:
		return "manifest_entry"
	}
}

inventory_write_report :: proc(fd: posix.FD, corpus: Corpus, result: Inventory_Result) -> bool {
	buffer: [8192]u8
	wire := inventory_report(buffer[:], corpus, result)
	if len(wire) == 0 || len(wire) >= len(buffer) || wire[len(wire)-1] != '\n' do return false
	bytes := transmute([]u8)wire
	interrupted := 0
	for len(bytes) > 0 {
		count := posix.write(fd, raw_data(bytes), uint(len(bytes)))
		if count < 0 && posix.errno() == .EINTR && interrupted < 8 {
			interrupted += 1
			continue
		}
		if count <= 0 || count > len(bytes) do return false
		bytes = bytes[int(count):]
	}
	return true
}
