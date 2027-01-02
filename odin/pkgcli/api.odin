// Package pkgcli is the synchronous command boundary of the local package
// verbs init, validate, list and status. Inputs are borrowed for the call.
package pkgcli

import "base:runtime"
import "core:strings"

// Both streams are owned by the allocator given to run.
Outcome :: struct {
	code:     int,
	out, err: string,
}

outcome_destroy :: proc(o: ^Outcome, allocator := context.allocator) {
	delete(o.out, allocator)
	delete(o.err, allocator)
	o^ = {}
}

// Clone both streams. A failed allocation publishes nothing.
@(private)
owned :: proc(code: int, out, err: string, allocator: runtime.Allocator) -> Outcome {
	o, e := strings.clone(out, allocator)
	if e != nil {return Outcome{code = 1}}
	d, f := strings.clone(err, allocator)
	if f != nil {
		delete(o, allocator)
		return Outcome{code = 1}
	}
	return Outcome{code, o, d}
}
