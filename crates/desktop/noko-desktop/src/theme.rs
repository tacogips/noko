//! Luminous Porcelain & Ambient Telemetry theme tokens (Light & Dark parity).

use gpui::{BoxShadow, Hsla, point, px, rgb, rgba};

/// Active visual theme mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThemeMode {
    Light,
    Dark,
}

impl ThemeMode {
    #[must_use]
    pub fn toggle(self) -> Self {
        match self {
            Self::Light => Self::Dark,
            Self::Dark => Self::Light,
        }
    }

    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            Self::Light => "Light",
            Self::Dark => "Dark",
        }
    }
}

/// Complete surface, border, ink, and semantic accent token table.
#[derive(Debug, Clone, Copy)]
pub struct ThemeTokens {
    pub mode: ThemeMode,
    pub bg_canvas: Hsla,
    pub bg_surface: Hsla,
    pub bg_surface_subtle: Hsla,
    pub bg_pill_active: Hsla,
    pub bg_pill_inactive: Hsla,
    pub bg_glass_focus_top: Hsla,
    pub bg_glass_focus_bottom: Hsla,
    pub border_hairline: Hsla,
    pub border_glass: Hsla,
    pub ink_primary: Hsla,
    pub ink_secondary: Hsla,
    pub ink_muted: Hsla,
    pub ink_inverse: Hsla,
    pub accent_sky: Hsla,
    pub accent_emerald: Hsla,
    pub accent_berry: Hsla,
    pub accent_amber: Hsla,
    pub accent_coral: Hsla,
    pub aura_primary: Hsla,
    pub aura_secondary: Hsla,
    pub badge_good_bg: Hsla,
    pub badge_good_fg: Hsla,
    pub badge_info_bg: Hsla,
    pub badge_info_fg: Hsla,
}

impl ThemeTokens {
    #[must_use]
    pub fn for_mode(mode: ThemeMode) -> Self {
        match mode {
            ThemeMode::Light => Self::light(),
            ThemeMode::Dark => Self::dark(),
        }
    }

    #[must_use]
    pub fn light() -> Self {
        Self {
            mode: ThemeMode::Light,
            bg_canvas: rgb(0xf4f6f9).into(),
            bg_surface: rgb(0xffffff).into(),
            bg_surface_subtle: rgb(0xeef1f6).into(),
            bg_pill_active: rgb(0x111317).into(),
            bg_pill_inactive: rgba(0xffffffcc).into(),
            bg_glass_focus_top: rgba(0x3898e8cc).into(),
            bg_glass_focus_bottom: rgba(0x5288e6e0).into(),
            border_hairline: rgba(0x11131712).into(),
            border_glass: rgba(0xffffffb8).into(),
            ink_primary: rgb(0x111317).into(),
            ink_secondary: rgb(0x6b7280).into(),
            ink_muted: rgb(0x9ca3af).into(),
            ink_inverse: rgb(0xffffff).into(),
            accent_sky: rgb(0x2e90fa).into(),
            accent_emerald: rgb(0x16a34a).into(),
            accent_berry: rgb(0xdb2777).into(),
            accent_amber: rgb(0xd97706).into(),
            accent_coral: rgb(0xdc2626).into(),
            aura_primary: rgba(0x38bdf844).into(),
            aura_secondary: rgba(0x60a5fa26).into(),
            badge_good_bg: rgba(0x22c55e22).into(),
            badge_good_fg: rgb(0x15803d).into(),
            badge_info_bg: rgba(0x3b82f622).into(),
            badge_info_fg: rgb(0x1d4ed8).into(),
        }
    }

    #[must_use]
    pub fn dark() -> Self {
        Self {
            mode: ThemeMode::Dark,
            bg_canvas: rgb(0x0c0f14).into(),
            bg_surface: rgb(0x151a22).into(),
            bg_surface_subtle: rgb(0x1c222d).into(),
            bg_pill_active: rgb(0xf3f5f8).into(),
            bg_pill_inactive: rgba(0x1e2531cc).into(),
            bg_glass_focus_top: rgba(0x2563ebaa).into(),
            bg_glass_focus_bottom: rgba(0x0284c7bb).into(),
            border_hairline: rgba(0xffffff14).into(),
            border_glass: rgba(0xffffff38).into(),
            ink_primary: rgb(0xf2f4f8).into(),
            ink_secondary: rgb(0x94a3b8).into(),
            ink_muted: rgb(0x64748b).into(),
            ink_inverse: rgb(0x0c0f14).into(),
            accent_sky: rgb(0x38bdf8).into(),
            accent_emerald: rgb(0x4ade80).into(),
            accent_berry: rgb(0xf472b6).into(),
            accent_amber: rgb(0xfbbf24).into(),
            accent_coral: rgb(0xf87171).into(),
            aura_primary: rgba(0x0ea5e933).into(),
            aura_secondary: rgba(0x38bdf818).into(),
            badge_good_bg: rgba(0x4ade8026).into(),
            badge_good_fg: rgb(0x4ade80).into(),
            badge_info_bg: rgba(0x38bdf826).into(),
            badge_info_fg: rgb(0x38bdf8).into(),
        }
    }

    #[must_use]
    pub fn card_shadow(&self) -> Vec<BoxShadow> {
        match self.mode {
            ThemeMode::Light => vec![
                BoxShadow {
                    color: rgba(0x0f172a0b).into(),
                    offset: point(px(0.), px(8.)),
                    blur_radius: px(24.),
                    spread_radius: px(0.),
                },
                BoxShadow {
                    color: rgba(0x0f172a08).into(),
                    offset: point(px(0.), px(1.)),
                    blur_radius: px(2.),
                    spread_radius: px(0.),
                },
            ],
            ThemeMode::Dark => vec![BoxShadow {
                color: rgba(0x00000044).into(),
                offset: point(px(0.), px(8.)),
                blur_radius: px(24.),
                spread_radius: px(0.),
            }],
        }
    }
}
