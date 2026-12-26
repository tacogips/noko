#+build !darwin
package connector_apple

import "core:os"
import "core:time"

// Only the macOS writer has calls to replace.
@(private)
Stream_Ops :: struct {}

// noko apple runs on macOS; elsewhere the refusal is written without a budget.
@(private)
write_stream :: proc(fd: int, data: []u8, budget: time.Duration, ops := Stream_Ops{}) -> bool {
	file := os.stderr if fd == 2 else os.stdout
	rest := data
	for len(rest) > 0 {
		n, err := os.write(file, rest)
		if err != nil || n <= 0 {return false}
		rest = rest[n:]
	}
	return true
}
