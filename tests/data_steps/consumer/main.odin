// Test consumer of odin/datastep for tests/data_steps/check.py. It owns no rule:
// it evaluates or splits exactly what the spec file says.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"

import ds "../../../odin/datastep"

Spec :: struct {
	op, config, input, input_as, out_file: string,
}

Plan_Spec :: struct {
	sizes: []int,
	size, limit: int,
}

fail :: proc(message: string) -> ! {
	fmt.eprintfln("consumer: %s", message)
	os.exit(2)
}

read :: proc(path: string) -> []u8 {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {fail("unreadable file")}
	return data
}

// Prints the result (exit 0) or the failure evidence (exit 10).
evaluate :: proc(path: string) {
	spec: Spec
	if json.unmarshal(read(path), &spec) != nil {fail("bad spec")}
	op, known := ds.op_of(spec.op)
	if !known {fail("bad op")}
	request := ds.Request{op = op, config = spec.config, input = spec.input, input_as = .Text if spec.input_as == "text" else .Json}
	out := make([]u8, 1 << 20)
	n, reason := ds.evaluate(request, out, context.allocator)
	if reason != .None {
		evidence: [192]u8
		m := ds.render_failure(evidence[:], op, reason)
		fmt.print(string(evidence[:m]))
		os.exit(10)
	}
	fmt.print(string(out[:n]))
}

// Prints the batch end indexes, or "refused".
split :: proc(path: string) {
	spec: Plan_Spec
	if json.unmarshal(read(path), &spec) != nil {fail("bad spec")}
	ends := make([]int, max(len(spec.sizes), 1))
	n, ok := ds.batch_plan(spec.sizes, spec.size, spec.limit, ends)
	if !ok {
		fmt.print("refused")
		return
	}
	for end, i in ends[:n] {
		if i > 0 {fmt.print(",")}
		fmt.print(end)
	}
}

main :: proc() {
	if len(os.args) != 3 {fail("usage: consumer eval|split SPEC")}
	switch os.args[1] {
	case "eval": evaluate(os.args[2])
	case "split": split(os.args[2])
	case: fail("bad mode")
	}
}
