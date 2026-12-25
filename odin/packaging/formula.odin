package packaging

import "core:mem"
import "core:strings"

Pin :: struct {
	target: Target,
	sha256: string,
	min_os: Os_Version,
}

@(private)
MacOS :: struct {
	major:  u16,
	symbol: string,
}

// Homebrew compares majors for a `depends_on macos:` symbol of 11 or newer.
@(private)
MACOS := [?]MacOS{
	{11, "big_sur"}, {12, "monterey"}, {13, "ventura"},
	{14, "sonoma"}, {15, "sequoia"}, {26, "tahoe"},
}

// The oldest listed macOS that is not older than `v`.
@(private)
macos_symbol :: proc(v: Os_Version) -> (string, bool) {
	if v.major < MACOS[0].major {
		return MACOS[0].symbol, true
	}
	for entry in MACOS {
		if entry.major > v.major || (entry.major == v.major && v.minor == 0) {
			return entry.symbol, true
		}
	}
	return "", false
}

// The file name of a formula: "<formula>.rb", or with "@<version>" when pinned.
formula_file :: proc(formula, version: string, pinned: bool, allocator: mem.Allocator) -> (string, Error) {
	if !valid_name(formula) {
		return "", .Unknown_Formula
	}
	if !valid_version(version) {
		return "", .Bad_Version
	}
	parts := []string{formula, "@", version, ".rb"}
	if !pinned {
		parts = []string{formula, ".rb"}
	}
	out, err := strings.concatenate(parts, allocator)
	if err != nil {
		return "", .Out_Of_Memory
	}
	return out, .None
}

// Homebrew's Formulary.class_s for the names this package accepts.
@(private)
write_class_name :: proc(b: ^strings.Builder, formula, version: string, pinned: bool) {
	upper := true
	for i in 0 ..< len(formula) {
		c := formula[i]
		if c == '-' {
			upper = true
			continue
		}
		if upper && c >= 'a' && c <= 'z' {
			c -= 'a' - 'A'
		}
		upper = false
		strings.write_byte(b, c)
	}
	if !pinned {
		return
	}
	// "@1.2.3" becomes "AT123": the dots are dropped.
	strings.write_string(b, "AT")
	for i in 0 ..< len(version) {
		if version[i] != '.' {
			strings.write_byte(b, version[i])
		}
	}
}

// A double quoted Ruby literal that never interpolates.
@(private)
write_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		switch c := s[i]; c {
		case '\\': strings.write_string(b, `\\`)
		case '"': strings.write_string(b, `\"`)
		case '#': strings.write_string(b, `\#`)
		case '\n': strings.write_string(b, `\n`)
		case '\r': strings.write_string(b, `\r`)
		case: strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private)
write_all :: proc(b: ^strings.Builder, parts: ..string) {
	for part in parts {
		strings.write_string(b, part)
	}
}

// The Homebrew formula for one release. `pins` holds every catalog target of the
// formula's unit once. A pinned formula has a versioned class and is keg-only.
render_formula :: proc(
	c: ^Catalog,
	formula, version: string,
	pins: []Pin,
	pinned: bool,
	allocator: mem.Allocator,
) -> (string, Error) {
	u, unit_err := formula_unit(c, formula)
	if unit_err != .None {
		return "", unit_err
	}
	if !valid_version(version) {
		return "", .Bad_Version
	}
	ordered: [Target]Pin
	present: Targets
	newest: Os_Version
	for pin in pins {
		if pin.target not_in u.targets || pin.target in present {
			return "", .Unsupported_Target
		}
		if !is_checksum(pin.sha256) {
			return "", .Checksum_Format
		}
		present += {pin.target}
		ordered[pin.target] = pin
		if pin.min_os.major > newest.major || (pin.min_os.major == newest.major && pin.min_os.minor > newest.minor) {
			newest = pin.min_os
		}
	}
	if present != u.targets {
		return "", .Unsupported_Target
	}
	macos, known := macos_symbol(newest)
	if !known {
		return "", .Image_System
	}

	// lifetime: the builder's bytes live in `allocator` and are the result.
	b, builder_err := strings.builder_make(0, 2048, allocator)
	if builder_err != nil {
		return "", .Out_Of_Memory
	}
	strings.write_string(&b, "class ")
	write_class_name(&b, formula, version, pinned)
	write_all(&b, " < Formula\n  desc ")
	write_quoted(&b, u.description)
	strings.write_string(&b, "\n  homepage ")
	write_quoted(&b, u.homepage)
	strings.write_string(&b, "\n  license ")
	write_quoted(&b, u.license)
	strings.write_byte(&b, '\n')
	if pinned {
		strings.write_string(&b, "  keg_only :versioned_formula\n")
	}
	if card(u.targets) == 1 {
		arch := .Darwin_Arm64 in u.targets ? ":arm64" : ":x86_64"
		write_all(&b, "  depends_on arch: ", arch, "\n")
	}
	write_all(&b, "  depends_on macos: :", macos, "\n  on_macos do\n")
	for t in Target {
		if t not_in u.targets {
			continue
		}
		name, name_err := archive_name(u, version, t, allocator)
		if name_err != .None {
			return "", name_err
		}
		url, url_err := strings.concatenate({c.release_url, "/v", version, "/", name}, allocator)
		if url_err != nil {
			return "", .Out_Of_Memory
		}
		write_all(&b, "    ", t == .Darwin_Arm64 ? "on_arm" : "on_intel", " do\n      url ")
		write_quoted(&b, url)
		strings.write_string(&b, "\n      sha256 ")
		write_quoted(&b, ordered[t].sha256)
		strings.write_string(&b, "\n    end\n")
	}
	strings.write_string(&b, "  end\n  def install\n    bin.install ")
	installed := 0
	for list in ([2][]string{u.binaries, u.companions}) {
		for name in list {
			if installed > 0 {
				strings.write_string(&b, ", ")
			}
			write_quoted(&b, name)
			installed += 1
		}
	}
	strings.write_string(&b, "\n  end\n  test do\n")
	// Only #{version} and #{bin} below are interpolations.
	at := strings.index(u.version_line, VERSION_TOKEN)
	if at < 0 {
		return "", .Catalog_Rule
	}
	for name in u.binaries {
		strings.write_string(&b, "    assert_equal \"")
		write_escaped(&b, u.version_line[:at])
		strings.write_string(&b, "#{version}")
		write_escaped(&b, u.version_line[at + len(VERSION_TOKEN):])
		write_all(&b, "\\n\", shell_output(\"#{bin}/", name, " ")
		write_escaped(&b, u.version_command)
		strings.write_string(&b, "\")\n")
	}
	strings.write_string(&b, "  end\nend\n")
	// A builder drops what it cannot grow for: the last line shows it was all written.
	if !strings.has_suffix(strings.to_string(b), "  end\nend\n") {
		return "", .Out_Of_Memory
	}
	return strings.to_string(b), .None
}

// The inside of a double quoted Ruby literal, without the quotes.
@(private)
write_escaped :: proc(b: ^strings.Builder, s: string) {
	start := strings.builder_len(b^)
	write_quoted(b, s)
	// Drop the two quotes write_quoted added.
	copy(b.buf[start:], b.buf[start + 1:])
	resize(&b.buf, len(b.buf) - 2)
}
