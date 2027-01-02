// Which resolved addresses may be connected to. Deny by default. No IO.
package connector_transport

// IPv4 uses the first four bytes of b.
Address :: struct {
	v6: bool,
	b:  [16]u8,
}

MAX_ADDRESSES :: 64

ipv4 :: proc "contextless" (a, b, c, d: u8) -> Address {
	return Address{b = {0 = a, 1 = b, 2 = c, 3 = d}}
}

@(private)
Block :: struct {
	prefix: [16]u8,
	bits:   int,
}

@(private)
in_block :: proc "contextless" (a: [16]u8, k: Block) -> bool {
	a, k := a, k
	whole := k.bits / 8
	for i in 0 ..< whole {
		if a[i] != k.prefix[i] {return false}
	}
	rest := k.bits % 8
	if rest == 0 {return true}
	mask := u8(0xff) << uint(8 - rest)
	return a[whole] & mask == k.prefix[whole] & mask
}

@(private)
DENIED_V4 := [?]Block {
	{{0 = 0}, 8},
	{{0 = 10}, 8},
	{{0 = 100, 1 = 64}, 10},
	{{0 = 127}, 8},
	{{0 = 169, 1 = 254}, 16},
	{{0 = 172, 1 = 16}, 12},
	{{0 = 192, 1 = 0, 2 = 0}, 24},
	{{0 = 192, 1 = 0, 2 = 2}, 24},
	{{0 = 192, 1 = 88, 2 = 99}, 24},
	{{0 = 192, 1 = 168}, 16},
	{{0 = 198, 1 = 18}, 15},
	{{0 = 198, 1 = 51, 2 = 100}, 24},
	{{0 = 203, 1 = 0, 2 = 113}, 24},
	{{0 = 224}, 3},
}

// Taken out of the global unicast block 2000::/3.
@(private)
DENIED_V6 := [?]Block {
	{{0 = 0x20, 1 = 0x01}, 23},
	{{0 = 0x20, 1 = 0x01, 2 = 0x0d, 3 = 0xb8}, 32},
	{{0 = 0x20, 1 = 0x02}, 16},
	{{0 = 0x3f, 1 = 0xf0}, 12},
}

// Mapped, NAT64, unique-local, link-local and loopback addresses are outside
// 2000::/3 and therefore refused.
address_public :: proc "contextless" (a: Address) -> bool {
	if !a.v6 {
		for k in DENIED_V4 {
			if in_block(a.b, k) {return false}
		}
		return true
	}
	if !in_block(a.b, {{0 = 0x20}, 3}) {return false}
	for k in DENIED_V6 {
		if in_block(a.b, k) {return false}
	}
	return true
}
