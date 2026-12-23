#+build darwin
package workcli

// The same no-follow directory walk that every work command uses, for the local
// attempt host. The caller closes the descriptor.
open_board_dir :: proc(path: string) -> (fd: i32, ok: bool) {
	opened, why := open_dir(path)
	if why != .None {return -1, false}
	return opened, true
}
