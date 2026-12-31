package httpturns

import "core:mem"
import "core:sync"
import policy "../agentpolicy"
import http "../../vendor/odin-http-client/odin/http"

// The wrapper borrows its context through the synchronous exchange. A
// successful dial transfers its connection to the wrapper, which closes it.
Decision_Connection_Wrapper :: struct {
 ctx: rawptr,
 wrap: proc(ctx: rawptr, conn: http.Conn) -> http.Conn,
}

Public_Decision_Perform :: #type proc(destination: policy.Decision_Destination, ctl: Public_Control,
 req: http.Request, connection: Decision_Connection_Wrapper, a: mem.Allocator) -> (http.Response, http.Failure, Public_End)

@(private)
g_public_decision: struct {
 state: u32, // atomic: unset, installing, ready
 perform: Public_Decision_Perform,
}

install_public_decision :: proc "contextless" (perform: Public_Decision_Perform) -> bool {
 if perform == nil { return false }
 if _, won := sync.atomic_compare_exchange_strong(&g_public_decision.state, 0, 1); !won { return false }
 g_public_decision.perform = perform
 sync.atomic_store(&g_public_decision.state, 2)
 return true
}

public_decision_installed :: proc "contextless" () -> bool {
 return sync.atomic_load(&g_public_decision.state) == 2
}

Decision_Credential_Status :: enum u8 { Invalid, Ok, Denied, Io, Cleanup }

// ctx is the reader identity sealed by the issuer. read is called at most
// once, with a cap-plus-one buffer. Ok attests EOF and a successful close.
// On early exchange failure the caller still owns any unopened descriptors.
Decision_Credential_Reader :: struct {
 ctx: rawptr,
 read: proc(ctx: rawptr, buffer: []u8, ctl: Public_Control) -> (int, Decision_Credential_Status),
}
