#+build !darwin
package webcollect

approval_check :: proc(home: string, want: Approval, phase: Approval_Phase, ticket: ^Approval_Ticket = nil,
                       permit: Permit = nil, data: rawptr = nil) -> bool {
	return false
}

approval_discard :: proc(home: string, ticket: ^Approval_Ticket) {}
