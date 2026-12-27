#+test
package planhost

import "core:testing"
import fp "../flowplan"

@(test)
mixed_mapping_requires_each_capability :: proc(t: ^testing.T) {
	source := transmute([]u8)string(fp.MIXED_SOURCE)
	full := run_caps(false,true,true)
	p, diagnostic := open(source,nil,full,context.allocator)
	testing.expect_value(t,diagnostic.code,fp.Code.None)
	fp.release(&p)
	for caps in ([4]fp.Capabilities{
		run_caps(false,false,true),
		run_caps(false,true,false),
		{roles = {.Compute},command = true,kinds = {.Workflow},dynamic_items = true},
		{roles = {.Compute},command = true,kinds = {.Data,.Workflow}},
	}) {
		denied, d := open(source,nil,caps,context.allocator)
		testing.expect(t,denied == nil && d.code == .Denied)
		fp.release(&denied)
	}
}
