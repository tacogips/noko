package main

// Negative visibility probe. It must fail to compile in a normal build because
// the trace adapter is compiled out without PROVIDER_TRANSPORT_TRACE.

import pt "../../../../../odin/providertransport"

main :: proc() {
	_ = pt.trace_open
}
