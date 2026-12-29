package adapter

// Private-result storage supplied by the single owning worker. The case
// specific wrapper copies into it before releasing the provider outcome.
CALL_VENDOR_ID_LIMIT :: 256

Call_Vendor_Event :: struct {
	length: u16,
	bytes: [CALL_VENDOR_ID_LIMIT]u8,
}
