#+build !darwin
package connector_apple

@(private)
native_run :: proc(ctx: rawptr, script: string, limits: Run_Limits, out: ^[dynamic]u8) -> Run_Status {
	return .Unsupported
}

@(private)
native_run_detailed :: proc(ctx: rawptr, script: string, limits: Run_Limits, out: ^[dynamic]u8) -> (status: Run_Status, unreaped: bool) {
	return .Unsupported, false
}

@(private)
native_load :: proc(ctx: rawptr, path: string, limit: int, out: ^[dynamic]u8) -> Run_Status {
	return .Unsupported
}

@(private)
native_probe :: proc(ctx: rawptr) -> Access {
	return .Undetermined
}
