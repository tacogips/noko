package main

// Must not compile. Every name below is internal to odin/specialistcatalog.

import sc "../../../odin/specialistcatalog"

main :: proc() {
 _ = sc.open_bound
 _ = sc.read_leaf
 _ = sc.same_roots
 _ = sc.open_owner
}
