package providertransport

// The Darwin adapter (native asynchronous resolution, numeric connect with
// getpeername verification and interruptible OS TLS) is not implemented in
// this increment. Gate A stays open until it is reviewed. Callers must treat
// the transport as unavailable.
ADAPTER_READY :: false
