//! Design-only placeholder views for Workflows, Bots, Plugins, and Settings
//! showing the same Luminous Porcelain card and pill grammar.

use crate::{theme::ThemeTokens, views::NavSection};
use gpui::{FontWeight, IntoElement, ParentElement, Styled, div, px};

/// Renders a clean design-only preview card grid for secondary top-level tabs.
#[must_use]
pub fn render_secondary_preview(tokens: &ThemeTokens, section: NavSection) -> impl IntoElement {
    let (title, qualifier, subtitle, cards): (&str, &str, &str, [(&str, &str, &str); 3]) =
        match section {
            NavSection::Workflows => (
                "Workflows",
                "studio",
                "Design preview — catalog cards, DAG canvas, and typed run launcher.",
                [
                    (
                        "release-pipeline",
                        "Immutable · Verified",
                        "6 steps · 0 stalls",
                    ),
                    (
                        "pr-review-loop",
                        "Mutable · Active",
                        "4 steps · D18 Watchdog",
                    ),
                    (
                        "daily-digest",
                        "Scheduled · 09:00",
                        "3 steps · Skip overlap",
                    ),
                ],
            ),
            NavSection::Bots => (
                "Bots",
                "5-lane board",
                "Design preview — Needs you, In progress, Waiting, Planned, and Closed.",
                [
                    (
                        "Needs you",
                        "1 permission card",
                        "Awaiting operator approval",
                    ),
                    ("In progress", "3 active bots", "Streaming ACP activity"),
                    ("Waiting", "2 scheduled jobs", "Upkeep & look-around"),
                ],
            ),
            NavSection::Plugins => (
                "Plugins",
                "catalog",
                "Design preview — unified manifest catalog, SHA-256 download stepper, and runner.",
                [
                    ("anydoc", "Installed · CLI", "1 action · sandboxed"),
                    ("web", "Installed · CLI", "2 actions · sandboxed"),
                    ("notion", "Available · SHA-256", "2 actions · ready"),
                ],
            ),
            NavSection::Settings => (
                "Settings",
                "host",
                "Design preview — Appearance, Profile, Connection Mode, and [plugin.exec].",
                [
                    (
                        "Appearance",
                        "Light / Dark parity",
                        "Porcelain & Obsidian tokens",
                    ),
                    (
                        "Connection",
                        "LocalHost active",
                        "DirectServer passkey ready",
                    ),
                    ("Plugin Exec", "Sandbox On", "Monotonic denial rules"),
                ],
            ),
            NavSection::Today => (
                "Noko",
                "today",
                "Command Deck",
                [
                    ("Active", "14", "live"),
                    ("Watchdog", "0", "stalled"),
                    ("Plugins", "8", "ready"),
                ],
            ),
        };

    div()
        .flex()
        .flex_col()
        .size_full()
        .gap(px(18.))
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(4.))
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_baseline()
                        .gap(px(8.))
                        .child(
                            div()
                                .text_size(px(28.))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(tokens.ink_primary)
                                .child(title),
                        )
                        .child(
                            div()
                                .text_size(px(28.))
                                .font_weight(FontWeight::LIGHT)
                                .text_color(tokens.ink_secondary)
                                .child(qualifier),
                        ),
                )
                .child(
                    div()
                        .text_xs()
                        .text_color(tokens.ink_secondary)
                        .child(subtitle),
                ),
        )
        .child(
            div()
                .flex()
                .flex_row()
                .gap(px(14.))
                .children(cards.into_iter().map(|(name, meta, detail)| {
                    div()
                        .flex()
                        .flex_col()
                        .justify_between()
                        .flex_1()
                        .h(px(176.))
                        .p(px(20.))
                        .rounded(px(22.))
                        .bg(tokens.bg_surface)
                        .shadow(tokens.card_shadow())
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .items_center()
                                .justify_between()
                                .child(
                                    div()
                                        .text_base()
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(tokens.ink_primary)
                                        .child(name),
                                )
                                .child(
                                    div()
                                        .flex()
                                        .items_center()
                                        .justify_center()
                                        .w(px(28.))
                                        .h(px(28.))
                                        .rounded_full()
                                        .bg(tokens.bg_pill_active)
                                        .text_xs()
                                        .text_color(tokens.ink_inverse)
                                        .child("↗"),
                                ),
                        )
                        .child(
                            div()
                                .flex()
                                .flex_col()
                                .gap(px(4.))
                                .child(
                                    div()
                                        .text_xs()
                                        .font_weight(FontWeight::MEDIUM)
                                        .text_color(tokens.ink_secondary)
                                        .child(meta),
                                )
                                .child(div().text_xs().text_color(tokens.ink_muted).child(detail)),
                        )
                })),
        )
}
