#+test
package flowplan

import "core:mem"
import "core:strings"
import "core:testing"
import spec "../connectors/resend/spec"

@(test)
native_resend_projects_every_operation :: proc(t: ^testing.T) {
	hash :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
	for operation in spec.ID {
		row := spec.get(operation)
		if row.id == .Invalid {continue}
		operands: string
		switch operation {
		case .Domains_List, .Emails_List, .Receiving_List:
			operands = `,"limit":100,"after":"cursor"`
		case .Domains_Get, .Emails_Get, .Receiving_Get, .Sent_List, .Received_List:
			operands = `,"id":"parent"`
		case .Sent_Get, .Received_Get:
			operands = `,"id":"parent","attachmentId":"part"`
		case .Sent_Download, .Received_Download:
			operands = `,"id":"parent","attachmentId":"part","output":"/private/part"`
		case .Emails_Send, .Emails_Batch:
			operands = `,"input":"/private/mail","inputSha256":"` + hash + `"`
		case .Emails_Update:
			operands = `,"id":"parent","input":"/private/mail","inputSha256":"` + hash + `"`
		case .Verify:
			operands = `,"headers":"/private/headers","headersSha256":"` + hash +
				`","body":"/private/body","bodySha256":"` + hash + `"`
		case .Invalid:
		}
		source, authored := strings.concatenate({NATIVE_BEGIN, "{\"op\":\"resend.", row.name,
			"\",\"account\":\"fixture\",\"version\":1", operands, "}", NATIVE_END}, context.allocator)
		if !testing.expect(t, authored == nil) {return}
		defer delete(source)
		input, allocated := make([]u8, len(source), context.allocator)
		if !testing.expect(t, allocated == nil) {return}
		defer delete(input)
		copy(input, source)
		plan, diagnostic := compile(input, nil, context.allocator)
		defer release(&plan)
		if !testing.expect_value(t, diagnostic.code, Code.None) {return}
		mem.zero(raw_data(input), len(input))
		op, value, projected := native(&plan, 1)
		view, typed := value.(Resend_View)
		testing.expect(t, projected && typed && op == .Resend && resend_view_valid(view) &&
			view.operation == operation && view.version == 1 && view.account == "fixture")
		n, exported := export_source(&plan, input)
		testing.expect(t, exported && n == len(source) && string(input) == source)
	}
}

@(test)
native_resend_compile_allocation_failure_returns_no_plan :: proc(t: ^testing.T) {
	source := NATIVE_BEGIN + `{"op":"resend.domains.list","account":"reader","version":1,"limit":100}` + NATIVE_END
	audit: Compile_Allocation_Audit
	a := mem.Allocator{procedure = compile_audit_allocator, data = &audit}
	plan, diagnostic := compile(transmute([]u8)source, nil, a)
	testing.expect(t, plan != nil && diagnostic.code == .None)
	release(&plan)
	testing.expect_value(t, audit.live, 0)
	for failure in 1..=audit.attempts {
		fault := Compile_Allocation_Audit{fail_at = failure}
		allocator := mem.Allocator{procedure = compile_audit_allocator, data = &fault}
		failed, reason := compile(transmute([]u8)source, nil, allocator)
		testing.expect(t, failed == nil && reason.code == .Out_Of_Memory)
		release(&failed)
		testing.expect_value(t, fault.live, 0)
	}
}
