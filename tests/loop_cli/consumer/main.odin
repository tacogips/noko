package main

// External consumer of the public odin/loopcli surface.

import "core:fmt"
import "core:os"
import lc "../../../odin/loopcli"

main :: proc() {
	p := new(lc.Publication)
	defer free(p)
	facts := new(lc.Facts)
	defer free(facts)
	grant := lc.Grant{id = 1, revision = 1}
	facts.run_id, facts.revision, facts.status = 1, 1, .Incomplete
	ok := lc.pub_begin(p, {grant}) && lc.pub_admit(p, 1, facts) && lc.pub_fence(p, true) &&
		lc.pub_settle(p, true) && lc.pub_publish(p) && !lc.pub_publish(p)
	if !ok { os.exit(1) }
	fmt.println("loopcli consumer ok")
}
