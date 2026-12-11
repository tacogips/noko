//! 4-corner Bento metric tile and frosted translucent focus tile.

use crate::theme::ThemeTokens;
use gpui::{
    AnyElement, Div, FontWeight, IntoElement, ParentElement, Styled, div, linear_color_stop,
    linear_gradient, px, rgba,
};

/// Visual style of a Bento metric tile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TileStyle {
    Surface,
    FrostedFocus,
}

/// Static display specification for a 4-corner Bento tile.
pub struct BentoTileSpec<'a> {
    pub icon: &'a str,
    pub label: &'a str,
    pub value: &'a str,
    pub unit: &'a str,
    pub style: TileStyle,
}

/// Renders a 4-corner Bento metric tile with a bespoke bottom-right micro-visual.
#[must_use]
pub fn bento_tile(tokens: &ThemeTokens, spec: BentoTileSpec<'_>, micro_visual: AnyElement) -> Div {
    let is_focus = spec.style == TileStyle::FrostedFocus;

    let label_color = if is_focus {
        rgba(0xffffffe8).into()
    } else {
        tokens.ink_secondary
    };
    let value_color = if is_focus {
        rgba(0xffffffff).into()
    } else {
        tokens.ink_primary
    };
    let unit_color = if is_focus {
        rgba(0xffffffcc).into()
    } else {
        tokens.ink_muted
    };
    let icon_bg = if is_focus {
        rgba(0xffffff2e).into()
    } else {
        tokens.bg_surface_subtle
    };
    let icon_fg = if is_focus {
        rgba(0xffffffff).into()
    } else {
        tokens.ink_primary
    };
    let arrow_bg = if is_focus {
        rgba(0xffffffff).into()
    } else {
        tokens.bg_pill_active
    };
    let arrow_fg = if is_focus {
        tokens.ink_primary
    } else {
        tokens.ink_inverse
    };

    let mut card = div()
        .flex()
        .flex_col()
        .justify_between()
        .h(px(146.))
        .p(px(18.))
        .rounded(px(22.))
        .shadow(tokens.card_shadow());

    if is_focus {
        card = card
            .bg(linear_gradient(
                145.,
                linear_color_stop(tokens.bg_glass_focus_top, 0.0),
                linear_color_stop(tokens.bg_glass_focus_bottom, 1.0),
            ))
            .border_1()
            .border_color(tokens.border_glass);
    } else {
        card = card.bg(tokens.bg_surface);
    }

    card.child(
        // Top row: circular icon badge + circular drill-down arrow button
        div()
            .flex()
            .flex_row()
            .items_center()
            .justify_between()
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .w(px(28.))
                    .h(px(28.))
                    .rounded_full()
                    .bg(icon_bg)
                    .text_xs()
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(icon_fg)
                    .child(spec.icon.to_string()),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .justify_center()
                    .w(px(28.))
                    .h(px(28.))
                    .rounded_full()
                    .bg(arrow_bg)
                    .text_xs()
                    .font_weight(FontWeight::BOLD)
                    .text_color(arrow_fg)
                    .child("↗"),
            ),
    )
    .child(
        // Middle label
        div()
            .mt(px(6.))
            .text_sm()
            .font_weight(FontWeight::MEDIUM)
            .text_color(label_color)
            .child(spec.label.to_string()),
    )
    .child(
        // Bottom row: tabular KPI + unit on left, micro-visual on right
        div()
            .flex()
            .flex_row()
            .items_end()
            .justify_between()
            .mt_auto()
            .child(
                div()
                    .flex()
                    .flex_row()
                    .items_baseline()
                    .gap(px(4.))
                    .child(
                        div()
                            .text_size(px(28.))
                            .line_height(px(30.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(value_color)
                            .child(spec.value.to_string()),
                    )
                    .child(
                        div()
                            .text_xs()
                            .text_color(unit_color)
                            .child(spec.unit.to_string()),
                    ),
            )
            .child(micro_visual),
    )
}

/// Renders a compact tinted semantic pill badge (used inside Bento tiles).
#[must_use]
pub fn status_pill(bg: gpui::Hsla, fg: gpui::Hsla, text: &str) -> AnyElement {
    div()
        .px(px(8.))
        .py(px(3.))
        .rounded_full()
        .bg(bg)
        .text_size(px(10.5))
        .font_weight(FontWeight::SEMIBOLD)
        .text_color(fg)
        .child(text.to_string())
        .into_any_element()
}
