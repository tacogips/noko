#+build darwin
// Colors of the Rust desktop theme (noko-desktop/src/theme.rs at 3c7ee38), each
// channel divided by 255. Light is the default.
package appshell

import ui "../../vendor/emaki/odin/gekko/ui"

Theme :: struct {
	dark:                                                       bool,
	canvas, surface, subtle, pill, hairline:                    ui.Color,
	ink, ink_secondary, ink_muted, ink_inverse:                 ui.Color,
	sky, emerald, amber, coral:                                 ui.Color,
}

@(private)
rgb :: proc "contextless" (value: u32, alpha: u8 = 0xFF) -> ui.Color {
	return {
		f32(u8(value >> 16)) / 255,
		f32(u8(value >> 8)) / 255,
		f32(u8(value)) / 255,
		f32(alpha) / 255,
	}
}

theme_for :: proc "contextless" (dark: bool) -> Theme {
	if dark {
		return Theme {
			dark          = true,
			canvas        = rgb(0x0c0f14),
			surface       = rgb(0x151a22),
			subtle        = rgb(0x1c222d),
			pill          = rgb(0xf3f5f8),
			hairline      = rgb(0xffffff, 0x14),
			ink           = rgb(0xf2f4f8),
			ink_secondary = rgb(0x94a3b8),
			ink_muted     = rgb(0x64748b),
			ink_inverse   = rgb(0x0c0f14),
			sky           = rgb(0x38bdf8),
			emerald       = rgb(0x4ade80),
			amber         = rgb(0xfbbf24),
			coral         = rgb(0xf87171),
		}
	}
	return Theme {
		canvas        = rgb(0xf4f6f9),
		surface       = rgb(0xffffff),
		subtle        = rgb(0xeef1f6),
		pill          = rgb(0x111317),
		hairline      = rgb(0x111317, 0x12),
		ink           = rgb(0x111317),
		ink_secondary = rgb(0x6b7280),
		ink_muted     = rgb(0x9ca3af),
		ink_inverse   = rgb(0xffffff),
		sky           = rgb(0x2e90fa),
		emerald       = rgb(0x16a34a),
		amber         = rgb(0xd97706),
		coral         = rgb(0xdc2626),
	}
}
