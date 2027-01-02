#+test
#+build darwin

package main

import "core:sys/posix"
import dd "../../../odin/desktopdelivery"
import di "../../../odin/desktopimage"
import n "../../../odin/desktopimage/native"

@(private)
Case_ID :: enum u8 { Invalid, Cancel_9, Nil_Base, Empty_Base, Cancel_8, Existing, Veto_12 }

@(private)
Site :: enum u8 { Invalid, Engine, Read, Copy, Walk, Contain }

@(private)
Cut :: enum u8 {
	Invalid, Initial, Before, Created, Before_Source, Copied,
	Walked, Stopping, Cleanup, Contained, Closed, Delayed,
}

@(private)
Fault :: struct {
	id: Case_ID,
	site: Site,
	step: di.Effect,
	ordinal: u16,
}

@(private)
Handles :: struct { root, seeds: posix.FD }

@(private)
Selection :: struct {
	rows: [12]Row,
	digest: dd.Digest,
	present: bool,
}

@(private)
Facts :: struct {
	new_empty, cancelled: bool,
	physical_seen, stop_seen: bool,
	before, after, stop: u32,
	grant: n.Engine_Grant,
}

@(private)
Comparison :: struct { checked, different, missing: bit_set[0..=1] }
