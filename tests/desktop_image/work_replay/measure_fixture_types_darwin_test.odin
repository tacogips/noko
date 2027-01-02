#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:mem"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"

// These ordinals are the separate root and node orders in the baseline wire.
@(private)
FRoot :: enum { Workspace, Store, Source, Tools }

@(private)
FNode :: enum {
	Build, Stage, Build_Record, Bundle_Record, Seal,
	App_Image, CLI_Image, Storage_Image, App, Contents, Plist,
	MacOS, CLI, Main, Storage, Resources, Icon,
}

@(private)
FParent :: union { FRoot, FNode }

@(private)
FSpec :: struct {
	parent: FParent,
	leaf: string, // lifetime: static literal.
	mode: u16,   // Full mode including the file type.
	seed: int,   // -1 for a directory or generated file.
}

@(private)
FMeta :: struct {
	tag: u8,
	digest: dd.Digest,
	length: int,
	raw: [4096]u8,
}

@(private)
FWitness :: struct {
	id: dd.Root_ID,
	meta: FMeta,
}

// The complete immediate listing. Count distinguishes an empty listing from
// one with entries. FValue.present distinguishes observed from unobserved.
@(private)
FNames :: struct {
	count: int,
	lengths: [4]int,
	names: [4][255]u8,
}

@(private)
FValue :: struct {
	present: bool,
	path: Measure_Root_Path,
	stat: Retained_Stamp,
	meta: FMeta,
	names: FNames,
	bytes: string, // lifetime: backing belongs to the enclosing owner or a documented borrow.
	digest: dd.Digest,
}

// Only the containing owner may release the descriptor when owned is true.
@(private)
FHandle :: struct {
	fd: posix.FD,
	owned: bool,
}

@(private)
FHeld :: struct {
	handle: FHandle,
	value: FValue,
}

@(private)
FEntry :: struct {
	node: FNode,
	attempted, created, proven, finished, fenced: bool,
	parent_link_delta: u8,
	delta_known: bool,
	handle: FHandle,
	// lifetime: bytes may refer only to frozen inputs after comparison.
	empty, current: FValue,
	close_error: dd.Error,
}

@(private)
FAnchor :: struct {
	id: dd.Root_ID,
	path: Measure_Root_Path,
}

@(private)
FPlan :: struct {
	roots: [FRoot]FAnchor,
	records: Measure_Records,
	build: [8192]u8,
	bundle: [1024]u8,
	source, tool: dd.Digest,
	deps: [4]dd.Dependency,
	payload: [5]string, // lifetime: borrows measure_seed_bytes through seed release.
	argv: [dd.Role][16]string, // lifetime: borrows validated spans in this plan's build.
	argc: [dd.Role]int,
	members: [8]dd.Member, // lifetime: member names borrow static literals.
}

@(private)
FInventory :: struct {
	roots: [FRoot]FValue,
	nodes: [FNode]FValue,
}

// Fixture owns this backing at a stable address. Pass by pointer. Once ready,
// all observations are original evidence for later comparisons.
@(private)
Originals :: struct {
	plan: FPlan,
	creation: [9]FWitness,
	captured: bit_set[0..=8],
	seal: [558]u8,
	baseline: [7482]u8,
	inventory: FInventory, // lifetime: file bytes borrow Observer reads through observer release.
	ready: bool,
}

@(private)
FSite :: enum u8 {
	Invalid, Inputs, Records, Route, Listing, Metadata, Create,
	Capture, Write, Mode, Sync, Build_Cut, Seal, Hold, Compare,
	Encode, Unlock, Remove, Close, Free, Complete,
}

@(private)
FIssue :: struct {
	site: FSite,
	index: int, // Index in the site's order, or -1 when there is no index.
	error: dd.Error,
	errno: posix.Errno,
}

// Latch the first failure of each kind independently. Readiness is separate.
@(private)
FStatus :: struct {
	first, recheck, cleanup: FIssue,
	record: Measure_Record_Status,
}

// Single owner of independently opened descriptors and exact file read
// allocations. Keep at a stable address and pass by pointer through release.
@(private)
Observer :: struct {
	allocator: mem.Allocator,
	roots: [FRoot]FHeld,
	nodes: [FNode]FHeld,
	status: FStatus,
	active, ready: bool,
}

// The caller owns the inherited Handles, allocator and single zeroed Fixture
// allocation through final release. Keep Fixture at a stable address and pass
// it by pointer. It owns the seed, roots, Originals, Observer, creator journal
// and separate first-cut descriptors and reads.
@(private)
Fixture :: struct {
	handles: Handles, // lifetime: borrowed from the caller through fixture release.
	allocator: mem.Allocator,
	seed: Measure_Seed,
	roots: Measure_Roots, // lifetime: borrows this fixture's exact seed.
	originals: Originals,
	observer: Observer,
	initial, current: [FRoot]FValue,
	release, sentinel: FValue, // lifetime: sentinel bytes borrow literal "keep" after both reads.
	journal: [17]FEntry,
	used: int,
	first: [5]FHeld,
	status: FStatus,
	active, ready: bool,
}

// Journal slots run in creation order, with the Store seal last.
@(private)
MEASURE_FIXTURE_CREATE_ORDER :: [17]FNode{
	.Build, .App_Image, .CLI_Image, .Storage_Image, .Build_Record,
	.Stage, .App, .Contents, .Plist, .MacOS, .CLI, .Main, .Storage,
	.Resources, .Icon, .Bundle_Record, .Seal,
}

@(private)
MEASURE_FIXTURE_FIRST_CUT_ORDER :: [5]FNode{
	.Build, .Build_Record, .App_Image, .CLI_Image, .Storage_Image,
}

@(private)
MEASURE_FIXTURE_CAPTURE_ORDER :: [9]FNode{
	.App, .Contents, .Plist, .MacOS, .CLI, .Main, .Storage, .Resources, .Icon,
}

// The leaf borrows static storage. A rejected node returns an empty spec.
@(private)
measure_fixture_spec :: proc(node: FNode) -> (FSpec, dd.Error) {
	switch node {
	case .Build:
		return {FRoot.Workspace, "build-112233445566778899abcdef01234567", 0o040700, -1}, .None
	case .Stage:
		return {FRoot.Workspace, "stage-99aabbccddeeff001122334455667788", 0o040700, -1}, .None
	case .Build_Record:
		return {FNode.Build, "build.record", 0o100600, -1}, .None
	case .Bundle_Record:
		return {FNode.Stage, "bundle.record", 0o100600, -1}, .None
	case .Seal:
		return {FRoot.Store, "stage-metadata-99aabbccddeeff001122334455667788", 0o100400, -1}, .None
	case .App_Image:
		return {FNode.Build, "noko-app", 0o100755, 0}, .None
	case .CLI_Image:
		return {FNode.Build, "noko", 0o100755, 1}, .None
	case .Storage_Image:
		return {FNode.Build, "noko-storage", 0o100755, 2}, .None
	case .App:
		return {FNode.Stage, "Noko.app", 0o040755, -1}, .None
	case .Contents:
		return {FNode.App, "Contents", 0o040755, -1}, .None
	case .Plist:
		return {FNode.Contents, "Info.plist", 0o100644, 3}, .None
	case .MacOS:
		return {FNode.Contents, "MacOS", 0o040755, -1}, .None
	case .CLI:
		return {FNode.MacOS, "noko", 0o100755, 1}, .None
	case .Main:
		return {FNode.MacOS, "noko-app", 0o100755, 0}, .None
	case .Storage:
		return {FNode.MacOS, "noko-storage", 0o100755, 2}, .None
	case .Resources:
		return {FNode.Contents, "Resources", 0o040755, -1}, .None
	case .Icon:
		return {FNode.Resources, "NokoAppIcon.icns", 0o100644, 4}, .None
	}
	return {}, .Invalid
}
