package main

// An independent public consumer of the pure registry package.

import "core:os"
import reg "../../../odin/containerregistry"

main :: proc() {
	os.exit(0 if run() else 1)
}

// Returns before main exits so that deferred cleanup runs.
run :: proc() -> bool {
	snapshot: reg.Snapshot
	reg.snapshot_init(&snapshot)
	defer reg.snapshot_destroy(&snapshot)
	target := reg.Target{runtime = .Docker, image = "consumer:1"}
	ok := reg.apply(&snapshot, reg.Register{"consumer", target, false}) == .Ok
	ok = ok && reg.apply(&snapshot, reg.Select_Profile{"consumer"}) == .Ok
	ok = ok && reg.apply(&snapshot, reg.Remove{"consumer", false}) == .Selected
	selected, status := reg.resolve(&snapshot, "", false, {})
	ok = ok && status == .Ok && selected == target
	ok = ok && reg.apply(&snapshot, reg.Remove{"consumer", true}) == .Ok
	_, status = reg.resolve(&snapshot, "", false, {})
	ok = ok && status == .No_Default && len(snapshot.profiles) == 0
	return ok
}
