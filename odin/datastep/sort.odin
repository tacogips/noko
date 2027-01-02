package datastep

import "core:slice"

// Ticks charged for sorting n rows.
@(private)
sort_cost :: proc "contextless" (n: int) -> int {
	bits := 1
	for v := n; v > 1; v >>= 1 {bits += 1}
	return n*bits
}

@(private)
sort_strings :: proc(values: []string) {
	slice.sort_by(values, string_less)
}

// Binary search in a sorted slice.
@(private)
contains_sorted :: proc "contextless" (values: []string, key: string) -> bool {
	low, high := 0, len(values)
	for low < high {
		mid := low + (high-low)/2
		switch {
		case values[mid] == key: return true
		case values[mid] < key: low = mid+1
		case: high = mid
		}
	}
	return false
}
