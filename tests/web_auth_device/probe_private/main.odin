package main

// Must not compile. Each name is private to its package.

import wd "../../../odin/webdevice"
import wdl "../../../odin/webdevice/local"
import "../../../odin/webhost"

main :: proc() {
	_ = wd.observe
	_ = wdl.begin
	_ = wdl.new_token
	_ = webhost.device_open
}
