package catalog

// compare_bytes returns a splice whose insertion replaces the left middle.
// The suffix cannot overlap the prefix, even for identical inputs.
@(private)
compare_bytes :: proc(left, right: []u8) -> (prefix, suffix: int, removed, inserted: []u8) {
 limit := min(len(left), len(right))
 for prefix < limit && left[prefix] == right[prefix] { prefix += 1 }
 for suffix < limit-prefix && left[len(left)-suffix-1] == right[len(right)-suffix-1] { suffix += 1 }
 return prefix, suffix, left[prefix:len(left)-suffix], right[prefix:len(right)-suffix]
}
