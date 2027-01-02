#+build !darwin
package connector_web

@(private)
from_iconv :: proc(data: []u8, from: string, allocator := context.allocator) -> ([dynamic]u8, Status) {
	return nil, .Unsupported_Charset
}
