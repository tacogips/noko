#+test
package runstate

import "core:testing"

@(test)
test_revoked_views :: proc(t: ^testing.T) {
	s := new(Workspace)
	defer free(s)
	s.revision = 1
	s.active_n = 1
	s.text[0] = 'X'
	s.input.size = 1
	testing.expect(t,len(active_view(s)) == 1 && string(input_view(s)) == "X")
	// Failed replay revokes the candidate even when old payload remains.
	testing.expect(t,!apply_record(nil,nil,{},nil,s))
	testing.expect(t,head_revision(s) == 0)
	testing.expect(t,len(active_view(s)) == 0)
	testing.expect(t,len(input_view(s)) == 0)
	s.terminal.cause = .Succeeded
	_, visible := terminal_view(s)
	testing.expect(t,!visible)
	_, result, ok := terminal_result(s)
	testing.expect(t,!ok && result == "")
}

@(test)
test_invalid_view_bounds :: proc(t: ^testing.T) {
	s := new(Workspace)
	defer free(s)
	s.revision = 1
	for n in ([2]int{-1,len(s.active)+1}) {
		s.active_n = n
		testing.expect(t,len(active_view(s)) == 0)
	}
	s.terminal.cause = .Succeeded
	s.input.size = u32(len(s.text)+1)
	testing.expect(t,len(input_view(s)) == 0)
	_, output, ok := terminal_result(s)
	testing.expect(t,!ok && output == "")
}
