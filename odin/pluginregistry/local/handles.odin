package pluginregistry_local

import reg ".."

// The `plugin` words this package owns. Every other word keeps its own path.
handles :: proc(word: string) -> bool {
	_, owned := reg.op_of(word)
	return owned
}
