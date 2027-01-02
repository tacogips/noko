#+build !darwin
package webcollect

import "core:time"

owner_open :: proc(o: ^Owner, home, key: string, source: Source, create, writer: bool) -> Decision {return .Unsupported}
owner_close :: proc(o: ^Owner) -> Decision {
	o^ = {}
	return .Ok
}
lock :: proc(o: ^Owner, end: time.Tick) -> Decision {return .Unsupported}
unlock :: proc(o: ^Owner) -> Decision {return .Unsupported}
load :: proc(o: ^Owner, s: ^State) -> Decision {return .Unsupported}
mark :: proc(o: ^Owner) -> Decision {return .Unsupported}
save :: proc(o: ^Owner, s: ^State, observer: Observer, committing := false) -> Decision {return .Unsupported}
