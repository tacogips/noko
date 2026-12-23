// An independent caller of the public policy packages. It reads merged intent
// for the roots named on the command line and proves commit redecides authority.
package main

import "core:fmt"
import "core:os"
import policy "../../../odin/pluginpolicy"
import store "../../../odin/pluginpolicy/local"

main :: proc() {
	if len(os.args) != 3 {os.exit(2)}
	roots := store.Roots{config_base = os.args[1], work = os.args[2]}
	// A project snapshot and a forged intent still cannot relax policy.
	snapshot, prepared := store.prepare(roots, .Project, context.allocator)
	if prepared != .None {os.exit(1)}
	defer store.destroy_snapshot(&snapshot)
	refusal, failed := store.commit(roots, {op = .Set_Auto_Install, scope = .Project, enabled = true}, snapshot, context.allocator)
	if refusal != policy.Refusal.Project_Relax || failed != .None {os.exit(1)}
	text, shown := store.show(roots, context.allocator)
	if shown != .None {os.exit(1)}
	defer delete(text)
	fmt.print(text)
}
