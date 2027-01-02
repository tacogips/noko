package operator

// Families own their projections and contribute consecutive ranges here.
// The public at procedure supplies the absolute ordinal after selection.
@(private)
connector_count :: proc "contextless" () -> int {
	return GOOGLE_SERVICE_COUNT
}

@(private)
connector_at :: proc "contextless" (index: int) -> (Entry, bool) {
	if index >= 0 && index < GOOGLE_SERVICE_COUNT {
		return google_service_at(index)
	}
	return {}, false
}
