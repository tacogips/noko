#+build !darwin
package connector_web

@(private)
from_iconv :: proc(data: []u8, from: string, allocator := context.allocator) -> (string, Status) {
	return "", .Unsupported_Charset
}
