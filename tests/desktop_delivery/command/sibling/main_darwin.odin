#+build darwin
package main

import "core:os"
import "core:sys/posix"
import workerhost "../../../../odin/workerhost"

main :: proc() {
	if len(os.args) != 1 do os.exit(2)
	image, found := workerhost.desktop_sibling()
	if !found || !workerhost.desktop_image_current(&image) do os.exit(1)
	ready := [1]u8{'R'}
	if posix.write(1, raw_data(ready[:]), 1) != 1 do os.exit(1)
	changed: [1]u8
	for {
		n := posix.read(0, raw_data(changed[:]), 1)
		if n < 0 && posix.errno() == .EINTR do continue
		if n != 1 || changed[0] != 'C' do os.exit(1)
		break
	}
	// The fixture replaced the sibling after it was pinned. Identical bytes
	// at the same path with a different identity must fail the old pin.
	if workerhost.desktop_image_current(&image) do os.exit(1)
}
