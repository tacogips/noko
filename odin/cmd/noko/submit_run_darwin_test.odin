#+test
package main

import dr "../../directrun"
import lv "../../launchvalues"
import "core:mem"
import "core:testing"

@(private = "file")
submit_option_probe :: proc(o: ^dr.Run_Options, a: mem.Allocator) -> int {
	variables, patches: lv.Document
	defer lv.release(&variables)
	defer lv.release(&patches)
	_, code := load_launch_options(o, {}, &variables, &patches, a)
	return code
}

@(test)
submit_launch_value_allocation_failures :: proc(t: ^testing.T) {
	o, refusal := dr.parse_run({"demo", "--endpoint", "http://127.0.0.1:30481/graphql", "--submit-stdin",
		"--variables", `{"v":{"x":[null,7]}}`, "--var", "v=false", "--node-patch", "{}"})
	if !testing.expect(t, refusal.code == .None && o.route == .Submit) {return}
	counter := Fail_Alloc{backing = context.allocator}
	allocator := mem.Allocator{procedure = fail_alloc_proc, data = &counter}
	if !testing.expect_value(t, submit_option_probe(&o, allocator), 0) {return}
	total := counter.count
	testing.expect(t, total > 3)
	for i in 1..=total {
		counter.count, counter.fail_at = 0, i
		testing.expect_value(t, submit_option_probe(&o, allocator), 1)
		testing.expect_value(t, counter.count, i)
	}
}
