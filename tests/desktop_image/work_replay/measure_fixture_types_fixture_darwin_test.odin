#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:testing"
import dd "../../../odin/desktopdelivery"

// The inventory and journal use different index types and orders. Check the
// storage shape at compile time without instantiating an owning aggregate.
#assert(type_of(Originals{}.plan.roots) == [FRoot]FAnchor)
#assert(type_of(FInventory{}.roots) == [FRoot]FValue)
#assert(type_of(FInventory{}.nodes) == [FNode]FValue)
#assert(type_of(Observer{}.roots) == [FRoot]FHeld)
#assert(type_of(Observer{}.nodes) == [FNode]FHeld)
#assert(type_of(Fixture{}.initial) == [FRoot]FValue)
#assert(type_of(Fixture{}.current) == [FRoot]FValue)
#assert(type_of(Fixture{}.release) == FValue)
#assert(type_of(Fixture{}.sentinel) == FValue)
#assert(type_of(Fixture{}.journal) == [17]FEntry)
#assert(type_of(Fixture{}.first) == [5]FHeld)
#assert(type_of(Originals{}.creation) == [9]FWitness)
#assert(type_of(Originals{}.captured) == bit_set[0..=8])
#assert(type_of(Originals{}.seal) == [558]u8)
#assert(type_of(Originals{}.baseline) == [7482]u8)
#assert(type_of(FPlan{}.build) == [8192]u8)
#assert(type_of(FPlan{}.bundle) == [1024]u8)
#assert(type_of(FPlan{}.deps) == [4]dd.Dependency)
#assert(type_of(FPlan{}.payload) == [5]string)
#assert(type_of(FPlan{}.argv) == [dd.Role][16]string)
#assert(type_of(FPlan{}.argc) == [dd.Role]int)
#assert(type_of(FPlan{}.members) == [8]dd.Member)
#assert(type_of(FMeta{}.raw) == [4096]u8)
#assert(type_of(FNames{}.lengths) == [4]int)
#assert(type_of(FNames{}.names) == [4][255]u8)

@(test)
work_measure_fixture_layout_literal_edges :: proc(t: ^testing.T) {
	Expected_Edge :: struct {
		node: FNode,
		anchor: bool,
		parent_ordinal: int,
		leaf: string,
		mode: u16,
		seed: int,
	}
	// Wire order from the independent inventory. Parent ordinals and full
	// modes are literal so the check detects shifted enum values and type bits.
	edges := [?]Expected_Edge{
		{.Build,         true,  0, "build-112233445566778899abcdef01234567",          0o040700, -1},
		{.Stage,         true,  0, "stage-99aabbccddeeff001122334455667788",          0o040700, -1},
		{.Build_Record,  false, 0, "build.record",                                  0o100600, -1},
		{.Bundle_Record, false, 1, "bundle.record",                                 0o100600, -1},
		{.Seal,          true,  1, "stage-metadata-99aabbccddeeff001122334455667788", 0o100400, -1},
		{.App_Image,     false, 0, "noko-app",                                      0o100755, 0},
		{.CLI_Image,     false, 0, "noko",                                          0o100755, 1},
		{.Storage_Image, false, 0, "noko-storage",                                  0o100755, 2},
		{.App,           false, 1, "Noko.app",                                      0o040755, -1},
		{.Contents,      false, 8, "Contents",                                      0o040755, -1},
		{.Plist,         false, 9, "Info.plist",                                    0o100644, 3},
		{.MacOS,         false, 9, "MacOS",                                         0o040755, -1},
		{.CLI,           false, 11, "noko",                                        0o100755, 1},
		{.Main,          false, 11, "noko-app",                                     0o100755, 0},
		{.Storage,       false, 11, "noko-storage",                                 0o100755, 2},
		{.Resources,     false, 9, "Resources",                                     0o040755, -1},
		{.Icon,          false, 15, "NokoAppIcon.icns",                             0o100644, 4},
	}
	testing.expect_value(t, len(FNode), len(edges))
	anchors := [?]FRoot{.Workspace, .Store, .Source, .Tools}
	testing.expect_value(t, len(FRoot), len(anchors))
	for root, ordinal in anchors {
		testing.expect_value(t, int(root), ordinal)
	}

	anchor_children: [FRoot]int
	node_children: [FNode]int
	directories := 0
	for edge, ordinal in edges {
		testing.expect_value(t, int(edge.node), ordinal)
		spec, err := measure_fixture_spec(edge.node)
		testing.expect_value(t, err, dd.Error.None)
		testing.expect_value(t, spec.leaf, edge.leaf)
		testing.expect_value(t, spec.mode, edge.mode)
		testing.expect_value(t, spec.seed, edge.seed)
		if edge.anchor {
			parent, ok := spec.parent.(FRoot)
			if testing.expect(t, ok) && testing.expect_value(t, int(parent), edge.parent_ordinal) {
				anchor_children[parent] += 1
			}
		} else {
			parent, ok := spec.parent.(FNode)
			if testing.expect(t, ok) && testing.expect_value(t, int(parent), edge.parent_ordinal) {
				node_children[parent] += 1
			}
		}
		if spec.mode & 0o170000 == 0o040000 {
			directories += 1
		}
	}
	// Store also contains the preexisting workspace anchor. Export listings
	// have no fixture-created FNode children.
	testing.expect_value(t, anchor_children, [FRoot]int{
		.Workspace = 2, .Store = 1, .Source = 0, .Tools = 0,
	})
	testing.expect_value(t, node_children, [FNode]int{
		.Build = 4, .Stage = 2, .Build_Record = 0, .Bundle_Record = 0, .Seal = 0,
		.App_Image = 0, .CLI_Image = 0, .Storage_Image = 0, .App = 1, .Contents = 3,
		.Plist = 0, .MacOS = 3, .CLI = 0, .Main = 0, .Storage = 0, .Resources = 1, .Icon = 0,
	})
	testing.expect_value(t, directories, 6)
	testing.expect_value(t, len(edges) - directories, 11)
}

@(test)
work_measure_fixture_layout_literal_orders :: proc(t: ^testing.T) {
	creation := MEASURE_FIXTURE_CREATE_ORDER
	first_cut := MEASURE_FIXTURE_FIRST_CUT_ORDER
	capture := MEASURE_FIXTURE_CAPTURE_ORDER
	expected_creation := [17]int{0, 5, 6, 7, 2, 1, 8, 9, 10, 11, 12, 13, 14, 15, 16, 3, 4}
	expected_first_cut := [5]int{0, 2, 5, 6, 7}
	expected_capture := [9]int{8, 9, 10, 11, 12, 13, 14, 15, 16}

	seen: [FNode]bool
	for node, slot in creation {
		if !testing.expect_value(t, int(node), expected_creation[slot]) {
			continue
		}
		testing.expect(t, !seen[node])
		spec, err := measure_fixture_spec(node)
		testing.expect_value(t, err, dd.Error.None)
		if parent, ok := spec.parent.(FNode); ok && testing.expect(t, 0 <= int(parent) && int(parent) < 17) {
			testing.expect(t, seen[parent])
		}
		seen[node] = true
	}
	for present in seen {
		testing.expect(t, present)
	}
	for node, slot in first_cut {
		testing.expect_value(t, int(node), expected_first_cut[slot])
	}
	for node, slot in capture {
		testing.expect_value(t, int(node), expected_capture[slot])
	}
	sites := [?]FSite{
		.Invalid, .Inputs, .Records, .Route, .Listing, .Metadata, .Create,
		.Capture, .Write, .Mode, .Sync, .Build_Cut, .Seal, .Hold, .Compare,
		.Encode, .Unlock, .Remove, .Close, .Free, .Complete,
	}
	testing.expect_value(t, len(FSite), len(sites))
	for site, ordinal in sites {
		testing.expect_value(t, int(site), ordinal)
	}
}

@(test)
work_measure_fixture_layout_invalid_node :: proc(t: ^testing.T) {
	// A value enum has no nil input. Zero is the real Build node. Invalid
	// ordinals must instead give a nil parent and an otherwise empty result.
	zero_node: FNode
	spec, err := measure_fixture_spec(zero_node)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, spec.leaf, "build-112233445566778899abcdef01234567")

	invalid := [?]int{-1, 17, min(int), max(int)}
	for ordinal in invalid {
		rejected, reject_error := measure_fixture_spec(FNode(ordinal))
		testing.expect_value(t, reject_error, dd.Error.Invalid)
		testing.expect(t, rejected.parent == nil)
		testing.expect_value(t, rejected.leaf, "")
		testing.expect_value(t, rejected.mode, u16(0))
		testing.expect_value(t, rejected.seed, 0)
	}
}
