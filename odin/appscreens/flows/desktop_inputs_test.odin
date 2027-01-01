#+test
#+build darwin
package flows_screen

import "core:strings"
import "core:testing"

import appmodel "../../appmodel"
import ph "../../planhost"
import rh "../../runhost"

@(test)
desktop_editor_preserves_empty_embedded_equals_and_exact_order :: proc(t: ^testing.T) {
	editor: Input_Editor
	defer inputs_clear(&editor, context.allocator)
	testing.expect(t, input_pair(&editor, "first", "", context.allocator))
	testing.expect(t, input_pair(&editor, "second", "x=y=z", context.allocator))
	testing.expect(t, !input_pair(&editor, "second", "another", context.allocator))
	testing.expect(t, !input_pair(&editor, "bad..name", "v", context.allocator))
	testing.expect(t, !input_pair(&editor, "invalid", "\xff", context.allocator))
	testing.expect(t, !input_pair(&editor, "invalid", "nul\x00value", context.allocator))
	testing.expect(t, input_dependency(&editor, "second", context.allocator))
	testing.expect(t, input_dependency(&editor, "first", context.allocator))
	testing.expect(t, !input_dependency(&editor, "second", context.allocator))
	packed, ok := encode_inputs(&editor, context.allocator)
	if !testing.expect(t, ok) {return}
	defer delete(packed)
	copy_editor, copied := decode_inputs(packed, context.allocator)
	if !testing.expect(t, copied) {return}
	defer inputs_clear(&copy_editor, context.allocator)
	key: appmodel.Desktop_Catalog
	key.authority[0] = 1
	key.id, _ = appmodel.desktop_text("demo")
	key.sequence = 2
	args := new(Launch_Args)
	defer free(args)
	if !testing.expect(t, catalog_launch_args(args, &key, "/private/path/runs/7", 7, ph.input_view(&copy_editor.set), nil)) {return}
	req, parsed := rh.parse_request("run", args.args[2:args.n])
	if !testing.expect_value(t, parsed, rh.Parse_Kind.Ok) {return}
	testing.expect_value(t, req.inputs.n_pairs, 2)
	testing.expect_value(t, req.inputs.pairs[0].name, "first")
	testing.expect_value(t, req.inputs.pairs[0].value, "")
	testing.expect_value(t, req.inputs.pairs[1].value, "x=y=z")
	testing.expect_value(t, req.inputs.dependencies[0], "second")
	testing.expect_value(t, req.inputs.dependencies[1], "first")
	testing.expect(t, input_remove(&copy_editor, 0, false, context.allocator))
	testing.expect_value(t, copy_editor.set.pairs[0].name, "second")
}

@(test)
desktop_editor_rejects_the_successor_of_each_bound :: proc(t: ^testing.T) {
	editor: Input_Editor
	defer inputs_clear(&editor, context.allocator)
	value := [CATALOG_VALUE_MAX+1]u8{}
	for &c in value {c = 'x'}
	name: [CATALOG_ID_MAX+1]u8
	for &c in name {c = 'n'}
	testing.expect(t, !input_pair(&editor, string(name[:]), "x", context.allocator))
	testing.expect(t, !input_pair(&editor, "x", string(value[:]), context.allocator))
	testing.expect(t, !input_dependency(&editor, string(name[:]), context.allocator))
	for i in 0..<ph.MAX_INPUT_BINDINGS {
		name[0] = 'A'+u8(i/26)
		name[1] = 'A'+u8(i%26)
		id := string(name[:CATALOG_ID_MAX])
		testing.expect(t, input_pair(&editor, id, string(value[:CATALOG_VALUE_MAX]), context.allocator))
		testing.expect(t, input_dependency(&editor, id, context.allocator))
	}
	testing.expect_value(t, editor.set.bytes, ph.MAX_INPUT_BYTES)
	testing.expect(t, !input_pair(&editor, "extra", "", context.allocator))
	testing.expect(t, !input_dependency(&editor, "extra", context.allocator))
	wire, encoded := encode_inputs(&editor, context.allocator)
	if !testing.expect(t, encoded) {return}
	defer delete(wire)
	testing.expect_value(t, len(wire), CATALOG_INPUT_BYTES)
	_, truncated := decode_inputs(wire[:len(wire)-1], context.allocator)
	testing.expect(t, !truncated)
	_, malformed := decode_inputs(transmute([]u8)string("xstuff\x00"), context.allocator)
	testing.expect(t, !malformed)
	testing.expect(t, strings.index_byte(string(wire), 0) >= 0)
}
