#+build darwin
package quota_service_fixture

// Offline setup through the production catalog API. The caller owns the
// private root. No grant or bridge is opened by this program.

import "core:fmt"
import "core:os"
import ca "../../../odin/configadmin"
import lc "../../../odin/localconfig"

@(private)
move :: proc(root: string, op: lc.Catalog_Op, name: string) -> bool {
	catalog, next: lc.Catalog
	if lc.catalog_observe(root, &catalog) != .None {return false}
	return lc.catalog_change(root, {
		op = op, expected_revision = catalog.revision,
		expected_profile = lc.name_string(&catalog.active), name = name,
	}, &next) == .None
}

@(private)
init :: proc(root, active: string) -> bool {
	loc, resolved := lc.resolve(root, "default")
	if resolved != .None {return false}
	if _, init_err := lc.init(&loc); init_err != .None {return false}
	if !move(root, .Create, "blue") {return false}
	if active == "legacy" {return true}
	if active != "blue" && active != "local" {return false}

	{
		txn: lc.Owner_Txn
		if lc.owner_begin(root, &txn) != .Admit {return false}
		defer lc.owner_end(&txn)
		if lc.owner_create(&txn, "local") != .Admit || lc.owner_commit(&txn) != .Admit {return false}
	}

	record := ca.Record{port = 43987, enabled = .False}
	storage: [ca.MAX_RECORD_BYTES]u8
	n, fits := ca.encode(&record, storage[:])
	if !fits {return false}
	base, read_err := lc.admin_snapshot(&loc)
	if read_err != .None {return false}
	if _, write_err := lc.admin_publish(&loc, &base, string(storage[:n]), nil); write_err != .None {return false}
	return move(root, .Switch, active)
}

main :: proc() {
	if len(os.args) != 4 {os.exit(2)}
	root := os.args[2]
	switch os.args[1] {
	case "init":
		if !init(root, os.args[3]) {os.exit(1)}
	case "switch":
		if !move(root, .Switch, os.args[3]) {os.exit(1)}
	case: os.exit(2)
	}
	catalog: lc.Catalog
	if lc.catalog_observe(root, &catalog) != .None {os.exit(1)}
	member, found := lc.catalog_find(&catalog, "blue")
	if !found {os.exit(1)}
	fmt.printfln("%d %d %s", catalog.revision, catalog.members[member].generation, lc.name_string(&catalog.active))
}
