#+build !darwin
package connector_notion

@(private)
Checkpoint_Store :: struct {}
@(private)
Checkpoint_Tag :: enum u8 {Invalid, Header, Issue, Ack}
@(private)
checkpoint_open :: proc(_: ^Env, _: ^Checkpoint, _: bool) -> Fault {return fault_of(.Unsupported)}
@(private)
checkpoint_close :: proc(_: ^Checkpoint_Store) -> bool {return true}
@(private)
checkpoint_current :: proc(_: ^Env, _: ^Checkpoint_Store) -> bool {return false}
@(private)
checkpoint_load :: proc(_: ^Env, _: ^Checkpoint) -> bool {return false}
@(private)
checkpoint_append :: proc(_: ^Env, _: ^Checkpoint, _: Checkpoint_Tag, _: []Checkpoint_Row) -> bool {return false}
