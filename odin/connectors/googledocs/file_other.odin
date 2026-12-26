#+build !darwin
// Other platforms have no connector transport and no credential store yet.
package connector_googledocs

import transport "../transport"

@(private)
Target :: enum u8 {
	Other,
	Absent,
	Regular,
}

@(private)
read_input :: proc(path: string, limit: u64, allocator := context.allocator, source: transport.Source = {}) -> ([]u8, Status) {
	return nil, .Unsupported
}

@(private)
target_state :: proc(path: string) -> Target {
	return .Other
}
