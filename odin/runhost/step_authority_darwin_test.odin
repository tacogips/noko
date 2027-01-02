#+test
#+build darwin
package runhost

// Every session owns its engine endpoint and frees it once
// (docs/migration/noko-step-union.md section 7.3).

import "core:strings"
import "core:testing"

@(test)
a_child_owns_its_endpoint :: proc(t: ^testing.T) {
	// The value the root session owns; the tree only borrows it.
	root, err := strings.clone("unix:///a.sock")
	if !testing.expect(t, err == nil) {return}
	defer delete(root)
	tree := new(Call_Tree)
	defer free(tree)
	tree.endpoint = root
	frames: [2]Call_Frame
	children: [2]^Session
	out := new(Report)
	defer free(out)
	for i in 0 ..< 2 {
		frames[i].tree = tree
		children[i] = new(Session)
		children[i].a = context.allocator
		children[i].calls = {tree = tree, frame = &frames[i]}
		testing.expect(t, container_endpoint(children[i], out))
		first := raw_data(children[i].container.endpoint)
		// A second call keeps the same value, so nothing is leaked.
		testing.expect(t, container_endpoint(children[i], out))
		testing.expect(t, raw_data(children[i].container.endpoint) == first)
		testing.expect_value(t, children[i].container.endpoint, "unix:///a.sock")
	}
	first := raw_data(children[0].container.endpoint)
	second := raw_data(children[1].container.endpoint)
	testing.expect(t, first != raw_data(root))
	testing.expect(t, second != raw_data(root))
	testing.expect(t, first != second)
	// On an ownership assertion failure, leave the aliased pointer with its
	// first owner so cleanup still releases every allocation exactly once.
	if first == raw_data(root) {children[0].container.endpoint = ""}
	second_owns := second != raw_data(root) && second != first
	if !second_owns {children[1].container.endpoint = ""}
	container_release(children[0])
	testing.expect_value(t, root, "unix:///a.sock")
	if second_owns {testing.expect_value(t, children[1].container.endpoint, "unix:///a.sock")}
	container_release(children[1])
	testing.expect_value(t, root, "unix:///a.sock")
	for child in children {free(child)}
}
