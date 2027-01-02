package providertransport

// True where the reviewed native adapter exists: asynchronous resolution,
// numeric connect with peer verification, interruptible OS TLS and the private
// trust helper. A host must also call host_entry first in main, otherwise every
// reservation fails closed.
ADAPTER_READY :: NATIVE_SUPPORTED
