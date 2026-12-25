// Traces of a durable run for an OTLP collector the user named
// (docs/migration/noko-otlp-traces.md). This package does no IO: it judges
// the configuration, records bounded spans and encodes them as OTLP/HTTP
// JSON. telemetry/export sends them; runhost decides what a record means.
package telemetry

MAX_ADDRESS :: 1024
MAX_SERVICE :: MAX_CHARS * 4 // 256 characters of four bytes
DEFAULT_CAPACITY :: 2048
DEFAULT_SERVICE :: "noko-cli"
MAX_CAPACITY :: 1<<31 - 1

SOURCE_NOKO :: "NOKO_OTEL_ENDPOINT"
SOURCE_OTEL :: "OTEL_EXPORTER_OTLP_ENDPOINT"

// The values of the variables, nil when a variable is not set. Borrowed for
// the call of config_from.
Env :: struct {
	disabled, noko_endpoint, otel_endpoint, service_name, buffer_records: Maybe(string),
}

State :: enum u8 {
	Off,
	On,
	Bad_Address,
	Bad_Capacity,
}

Config :: struct {
	state:     State,
	source:    string, // lifetime: a constant of the program, the variable that gave the address
	address:   [MAX_ADDRESS]u8,
	address_n: int,
	service:   [MAX_SERVICE]u8, // scrubbed
	service_n: int,
	capacity:  int,
}

// Fills c from copies of env. c is Off unless an address is set and tracing is
// not disabled; the service name and the capacity are only judged then. The
// form of the address is checked by export.open, its length here.
config_from :: proc(c: ^Config, env: Env) {
	c^ = {}
	if disabled, set := env.disabled.?; set && is_true(disabled) {return}
	address, source := "", ""
	if noko, set := env.noko_endpoint.?; set {
		address, source = noko, SOURCE_NOKO
	} else if otel, set_otel := env.otel_endpoint.?; set_otel {
		address, source = otel, SOURCE_OTEL
	}
	if len(address) == 0 {return}
	c.source = source
	if len(address) > MAX_ADDRESS {
		c.state = .Bad_Address
		return
	}
	capacity := DEFAULT_CAPACITY
	if text, set := env.buffer_records.?; set {
		ok: bool
		capacity, ok = parse_capacity(text)
		if !ok {
			c.state = .Bad_Capacity
			return
		}
	}
	service := DEFAULT_SERVICE
	if name, set := env.service_name.?; set && len(name) > 0 {
		service = name
	}
	c.service_n = scrub(c.service[:], service)
	c.address_n = copy(c.address[:], address)
	c.capacity = capacity
	c.state = .On
}

// Borrows c.
config_address :: proc(c: ^Config) -> string {
	return string(c.address[:c.address_n])
}

// Borrows c.
config_service :: proc(c: ^Config) -> string {
	return string(c.service[:c.service_n])
}

@(private)
is_true :: proc "contextless" (text: string) -> bool {
	return len(text) == 4 && contains_fold(text, "true")
}

// Decimal digits only, 1 to MAX_CAPACITY.
@(private)
parse_capacity :: proc "contextless" (text: string) -> (int, bool) {
	if len(text) == 0 {return 0, false}
	value := 0
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		digit := int(c - '0')
		if value > (MAX_CAPACITY - digit) / 10 {return 0, false}
		value = value * 10 + digit
	}
	return value, value >= 1
}
