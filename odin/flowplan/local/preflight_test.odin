#+test
package local

import "core:testing"
import fp ".."
import fr "../../flowrun"

@(private)
clock :: proc(ctx: rawptr) -> u64 {return 0}
@(private)
start :: proc(ctx: rawptr, job: ^fr.Job) -> bool {return false}
@(private)
join :: proc(ctx: rawptr, job: ^fr.Job) {}

@(test)
preflight_authority_and_callback_order :: proc(t: ^testing.T) {
 source :: `{"format":"noko-local-v1","id":"r","entryStepId":"s","nodes":[{"id":"l","kind":"literal","text":"x"},{"id":"a","kind":"agent"}],"steps":[{"id":"s","nodeId":"l"},{"id":"a","nodeId":"a"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"a"}}]}`
 p,d := fp.compile(transmute([]u8)string(source),nil,context.allocator)
 if !testing.expect(t,d.code == .None) {return}
 defer fp.release(&p)
 cfg := fr.Run_Config{run_id=1,max_steps=1,deadline_ms=1}
 host := fr.Host{now_ms=clock}
 caps := fp.Capabilities{roles={.Compute,.Assistant},agent=true}
 testing.expect_value(t,preflight(&p,{},cfg,host).code,.Denied)
 testing.expect_value(t,preflight(&p,caps,cfg,host).code,.Denied)
 grant := fr.Grant{executable="relative",working_dir="/tmp",home="/tmp"}
 cfg.grant = &grant
 testing.expect_value(t,preflight(&p,caps,cfg,host).code,.Usage)
 grant.executable = "/bin/test"
 x := preflight(&p,caps,cfg,host)
 testing.expect_value(t,x.code,.Internal)
 testing.expect_value(t,x.at.segments[1].field,"start")
 host.start = start
 x = preflight(&p,caps,cfg,host)
 testing.expect_value(t,x.code,.Internal)
 testing.expect_value(t,x.at.segments[1].field,"join")
 host.join = join
 testing.expect_value(t,preflight(&p,caps,cfg,host).code,.None)
 cfg.max_steps = 0
 testing.expect_value(t,preflight(&p,{},cfg,host).code,.Usage)
}
