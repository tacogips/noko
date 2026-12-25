#+build !darwin
// Local files are read on macOS only, as the connector base is.
package connector_notion

files_open :: proc(f: ^Files, dirs: []string) -> bool {
	f^ = {}
	return false
}

files_close :: proc(f: ^Files) {
	f^ = {}
}

files_read :: proc(f: ^Files, path: string, before, after: int) -> (data: []u8, st: Status) {
	return nil, .Unsupported
}
