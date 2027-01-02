package google_service_intent

import "core:crypto"
import "core:sys/posix"

// The exclusive consumed marker stores the dispatch authentication tag. The
// winning writer also publishes the tag's inputs so status can verify them.
@(private)
Dispatch_Record :: struct #packed {
	version: u8,
	run, ticket: Plan_Text,
}

@(private)
dispatch_leaf :: proc(id: ID, out: ^[48]u8) -> bool {
	base: [42]u8
	if !marker_name(id, &base) {return false}
	copy(out[:32], base[:32])
	copy(out[32:], ".dispatch-v1")
	return true
}

consume_dispatch_at :: proc(dir: posix.FD, id: ID, tag: Digest, run, ticket: string) -> Consumption {
	record := Dispatch_Record{version = 1}
	name: [48]u8
	if tag == {} || run == "" || ticket == "" ||
	   !plan_text(&record.run, run) || !plan_text(&record.ticket, ticket) ||
	   !dispatch_leaf(id, &name) {return .Uncertain}
	result := consume_at(dir, id, tag)
	if result != .Durable {return result}
	if !publish_private(dir, cstring(&name[0]), (cast(^[size_of(Dispatch_Record)]u8)&record)[:]) {
		return .Uncertain
	}
	return .Durable
}

// Call only after authenticating the preview and its typed request. A crash
// between the two durable publications prevents both reconciliation and retry.
verify_dispatch_at :: proc(dir: posix.FD, plan: ^Plan, key: ^Key) -> bool {
	if plan == nil || plan.preview == {} || key == nil || key^ == {} ||
	   marker_at(dir, plan.id) != .Present {return false}
	name: [48]u8
	record: Dispatch_Record
	if !dispatch_leaf(plan.id, &name) ||
	   !read_private(dir, cstring(&name[0]), (cast(^[size_of(Dispatch_Record)]u8)&record)[:]) ||
	   record.version != 1 {return false}
	run, run_ok := plan_string(&record.run)
	ticket, ticket_ok := plan_string(&record.ticket)
	if !run_ok || !ticket_ok {return false}
	tag, valid := dispatch_tag(plan, run, ticket, key)
	marker: [42]u8
	stored: Digest
	return valid && marker_name(plan.id, &marker) && read_private(dir, cstring(&marker[0]), stored[:]) &&
	       crypto.compare_constant_time(tag[:], stored[:]) == 1
}
