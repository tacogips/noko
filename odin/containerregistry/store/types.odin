// Package containerregistry_store persists the registry snapshot as one private
// `containers.toml` under an absolute application root.
package containerregistry_store

FILE_NAME :: "containers.toml"
LOCK_NAME :: "container-registry.lock"

Error :: enum u8 {
	None,
	Bad_Root,
	Unsafe,
	Invalid,
	Too_Large,
	Busy,
	IO,
	// Renamed into place but the directory sync failed. Reopen before retrying.
	Uncertain,
	Out_Of_Memory,
}

error_text :: proc(err: Error) -> string {
	switch err {
	case .None: return "ok"
	case .Bad_Root: return "container registry root is unavailable"
	case .Unsafe: return "could not read the private container registry (unsafe ownership, mode or link)"
	case .Invalid: return "invalid container registry definition"
	case .Too_Large: return "container registry would exceed its size limit"
	case .Busy: return "container registry is busy"
	case .IO: return "could not access the private container registry"
	case .Uncertain: return "container registry durability is uncertain; reopen before retrying"
	case .Out_Of_Memory: return "out of memory"
	}
	return "container registry error"
}
