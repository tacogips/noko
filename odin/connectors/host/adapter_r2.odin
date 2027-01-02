#+build darwin
package connector_host

// Release 2 adapter. Admits up to 1,000,000 input bytes and calls the shared handler.
import "base:runtime"
import catalog "../catalog"

@(private)
adapter_r2 :: proc(tag: catalog.Handler, name: string, input: []u8, out_cap: u64, a: runtime.Allocator) -> Handler_Result {
	if u64(len(input)) > catalog.RELEASE_2_INPUT_BYTES {return {status = .Limit}}
	return run_handler(tag, name, input, out_cap, a)
}
