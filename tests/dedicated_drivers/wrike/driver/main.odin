#+build darwin
package main

import "core:fmt"
import "core:os"
import cases ".."

main :: proc() {
	if !cases.exercise() {os.exit(1)}
	fmt.println("dedicated-drivers wrike ok")
}
