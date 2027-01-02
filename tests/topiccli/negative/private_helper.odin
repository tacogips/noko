// Rendering helpers are private to the package.
package main

import tc "../../../odin/topiccli"

main :: proc() {
	buf: [16]u8
	o := tc.Out{data = buf[:]}
	tc.render_page(&o, nil, nil)
}
