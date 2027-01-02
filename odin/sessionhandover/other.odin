#+build !darwin
package sessionhandover

// Only the Darwin private storage backend exists.
process_main :: proc(args: []string) -> int {
	return 1
}
