package install

import "core:testing"

@(test)
install_itf_rejects_changed_output_and_noncanonical_input :: proc(t: ^testing.T) {
	empty :: `{"id":{"#bigint":"0"},"pin":{"#bigint":"0"}}`
	initial :: `{"layout":{"trees":[` + empty + `,` + empty + `,` + empty + `,` + empty + `,` + empty +
	           `],"cleanup":{"#set":[]},"journal":{"#bigint":"0"},"receipt":{"#bigint":"0"},"review":{"#bigint":"0"},"sequence":{"#bigint":"0"}},"root":{"#bigint":"1"},"partial":{"#bigint":"-1"},"incomplete":false}`
	occupied :: `{"layout":{"trees":[{"id":{"#bigint":"1"},"pin":{"#bigint":"11"}},{"id":{"#bigint":"2"},"pin":{"#bigint":"12"}},` +
	            empty + `,` + empty + `,` + empty +
	            `],"cleanup":{"#set":[]},"journal":{"#bigint":"0"},"receipt":{"#bigint":"1"},"review":{"#bigint":"1"},"sequence":{"#bigint":"18446744073709551615"}},"root":{"#bigint":"1"},"partial":{"#bigint":"-1"},"incomplete":false}`
	no_effect :: `,"effect":{"effect":"None","src":{"#bigint":"-1"},"dst":{"#bigint":"-1"}},"observed":` + initial + `},"s":{`
	flags :: `,"due":{"#bigint":"0"},"origin":` + initial + `,"undoCrash":false,"enteredSwap":false,"partialCommit":false,"repeated":false}`
	head :: `{"#meta":{"format":"ITF"},"vars":["last","s"],"states":[` +
	        `{"#meta":{"index":0},"last":{"op":"init","input":{"#bigint":"0"},"status":"None"` + no_effect +
	        `"kind":"None","seq":{"#bigint":"0"},"mode":"None","disk":` + initial + flags + `},` +
	        `{"#meta":{"index":1},"last":{"op":"Upgrade","input":{"#bigint":"`
	tail :: no_effect + `"kind":"Upgrade","seq":{"#bigint":"18446744073709551615"},"mode":"Malformed","disk":` +
	        occupied + flags + `}]}`
	valid :: head + `18446744073709551615"},"status":"Malformed"` + tail
	wrong_result :: head + `18446744073709551615"},"status":"Preview"` + tail
	overflow :: head + `18446744073709551616"},"status":"Malformed"` + tail
	duplicate :: head + `18446744073709551615"},"status":"Malformed","status":"Malformed"` + tail

	testing.expect(t, check_document({"sequence-exhausted control", 0}, transmute([]u8)string(valid), context.allocator))
	testing.expect(t, !check_document({"changed last.status", 0}, transmute([]u8)string(wrong_result), context.allocator))
	testing.expect(t, !check_document({"overflow last.input", 0}, transmute([]u8)string(overflow), context.allocator))
	testing.expect(t, !check_document({"duplicate last.status", 0}, transmute([]u8)string(duplicate), context.allocator))
}
