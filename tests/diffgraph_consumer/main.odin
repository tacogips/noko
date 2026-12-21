package main

// An independent consumer of the public odin/diffgraph API. It imports only that
// package and the standard library, and uses exported names by value. It checks
// the grant, ordered confirmation, publication and budget decisions with the
// same truth tables the command relies on. It exits 0 and prints one line on
// success. Any failure prints the reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import dg "../../odin/diffgraph"

fail :: proc(why: string) {
	fmt.eprintln("diffgraph consumer:", why)
	os.exit(1)
}

main :: proc() {
	if dg.ROOT_FIELD != "sessionDiff" {fail("root field")}
	if dg.MAX_ENTRIES != 512 {fail("entry bound")}
	// Admission is the exact conjunction.
	for mask in 0 ..< 8 {
		p, k, r := mask & 1 != 0, mask & 2 != 0, mask & 4 != 0
		if dg.admit(p, k, r) != (p && k && r) {fail("admit")}
	}
	// The grant needs every condition and a zero dispatch count.
	if !dg.grant(true, true, true, true, true, 0) {fail("full grant refused")}
	if dg.grant(true, true, true, true, true, 1) {fail("spent attempt granted again")}
	for i in 0 ..< 5 {
		c := [5]bool{true, true, true, true, true}
		c[i] = false
		if dg.grant(c[0], c[1], c[2], c[3], c[4], 0) {fail("grant without a condition")}
	}
	if !dg.scope_valid(1, 1, true) || dg.scope_valid(0, 1, true) || dg.scope_valid(1, 0, true) || dg.scope_valid(1, 2, false) {fail("scope")}
	// Confirmation binds the ordered pair.
	if !dg.confirmed(true, 1, 2, 1, 2, 3, 4) {fail("matching pair refused")}
	if dg.confirmed(true, 1, 2, 2, 1, 3, 4) {fail("reversed pair accepted")}
	if dg.confirmed(false, 1, 2, 1, 2, 3, 4) {fail("failed owner accepted")}
	if dg.confirmed(true, 1, 2, 1, 2, 0, 4) || dg.confirmed(true, 1, 2, 1, 2, 3, 0) {fail("zero revision accepted")}
	if !dg.confirmed(true, 5, 5, 5, 5, 1, 1) {fail("self comparison refused")}
	// Publication needs a settled, confirmed, complete single read, once.
	if !dg.publish(dg.settles(true, true), true, true, 1, false) {fail("publication refused")}
	if dg.publish(dg.settles(true, false), true, false, 1, false) {fail("incomplete publication")}
	if dg.publish(true, true, true, 1, true) {fail("second publication")}
	if dg.publish(true, true, true, 2, false) {fail("second read published")}
	// Budgets are checked and bounded.
	if !dg.budget_ok(dg.MAX_ENTRIES) || dg.budget_ok(dg.MAX_ENTRIES + 1) || dg.budget_ok(-1) {fail("budget")}
	if n, ok := dg.nodes_for(dg.MAX_ENTRIES); !ok || n != 7701 {fail("node count")}
	if dg.int_ok(2147483648) || !dg.int_ok(2147483647) {fail("int bound")}
	fmt.println("diffgraph consumer ok")
}
