//! Floating top bar with 4-dot Noko mark, centered segmented pill nav,
//! utility circle buttons, and compact profile/connection chip.

use crate::{theme::ThemeTokens, views::NavSection};
use gpui::{
    ClickEvent, Context, FontWeight, InteractiveElement, IntoElement, ParentElement,
    StatefulInteractiveElement, Styled, Window, div, px,
};

/// Renders the floating top navigation bar.
#[allow(clippy::too_many_arguments)]
pub fn top_bar<V: 'static>(
    tokens: &ThemeTokens,
    active: NavSection,
    ask_open: bool,
    cx: &mut Context<V>,
    on_select: impl Fn(&mut V, NavSection, &mut Context<V>) + Copy + 'static,
    on_toggle_theme: impl Fn(&mut V, &ClickEvent, &mut Window, &mut Context<V>) + 'static,
    on_toggle_ask: impl Fn(&mut V, &ClickEvent, &mut Window, &mut Context<V>) + 'static,
) -> impl IntoElement {
    let nav_items = [
        NavSection::Today,
        NavSection::Workflows,
        NavSection::Bots,
        NavSection::Plugins,
        NavSection::Settings,
    ];

    div()
        .flex()
        .flex_row()
        .items_center()
        .justify_between()
        .w_full()
        .h(px(54.))
        .px(px(6.))
        .child(
            // Left: geometric 4-dot Noko glyph + wordmark
            div()
                .id("brand-home")
                .cursor_pointer()
                .flex()
                .flex_row()
                .items_center()
                .gap(px(10.))
                .on_click(cx.listener(move |view, _, _, cx| on_select(view, NavSection::Today, cx)))
                .child(brand_glyph(tokens))
                .child(
                    div()
                        .text_sm()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(tokens.ink_primary)
                        .child("Noko"),
                ),
        )
        .child(
            // Center: floating segmented pill switcher
            div()
                .flex()
                .flex_row()
                .items_center()
                .gap(px(6.))
                .children(nav_items.into_iter().map(|section| {
                    let is_active = section == active;
                    let bg = if is_active {
                        tokens.bg_pill_active
                    } else {
                        tokens.bg_pill_inactive
                    };
                    let fg = if is_active {
                        tokens.ink_inverse
                    } else {
                        tokens.ink_secondary
                    };
                    div()
                        .id(section.element_id())
                        .cursor_pointer()
                        .px(px(16.))
                        .py(px(7.))
                        .rounded_full()
                        .bg(bg)
                        .text_xs()
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(fg)
                        .on_click(cx.listener(move |view, _, _, cx| on_select(view, section, cx)))
                        .child(section.label())
                })),
        )
        .child(
            // Right: circular/oval utility buttons + compact profile chip (borderless)
            div()
                .flex()
                .flex_row()
                .items_center()
                .gap(px(8.))
                .child(
                    div()
                        .id("btn-theme-toggle")
                        .cursor_pointer()
                        .flex()
                        .items_center()
                        .justify_center()
                        .px(px(12.))
                        .h(px(30.))
                        .rounded_full()
                        .bg(tokens.bg_surface)
                        .text_size(px(11.))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(tokens.ink_primary)
                        .on_click(cx.listener(on_toggle_theme))
                        .child(tokens.mode.label()),
                )
                .child(
                    div()
                        .id("btn-ask-toggle")
                        .cursor_pointer()
                        .flex()
                        .items_center()
                        .justify_center()
                        .px(px(12.))
                        .h(px(30.))
                        .rounded_full()
                        .bg(if ask_open {
                            tokens.bg_pill_active
                        } else {
                            tokens.bg_surface
                        })
                        .text_size(px(11.))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(if ask_open {
                            tokens.ink_inverse
                        } else {
                            tokens.ink_primary
                        })
                        .on_click(cx.listener(on_toggle_ask))
                        .child("Ask"),
                )
                .child(
                    // Profile & connection chip
                    div()
                        .flex()
                        .flex_row()
                        .items_center()
                        .gap(px(8.))
                        .pl(px(4.))
                        .pr(px(12.))
                        .py(px(3.))
                        .rounded_full()
                        .bg(tokens.bg_surface)
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .justify_center()
                                .w(px(24.))
                                .h(px(24.))
                                .rounded_full()
                                .bg(tokens.accent_emerald)
                                .text_size(px(10.5))
                                .font_weight(FontWeight::BOLD)
                                .text_color(tokens.ink_inverse)
                                .child("NK"),
                        )
                        .child(
                            div()
                                .flex()
                                .flex_col()
                                .child(
                                    div()
                                        .text_size(px(11.))
                                        .line_height(px(12.))
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(tokens.ink_primary)
                                        .child("default"),
                                )
                                .child(
                                    div()
                                        .text_size(px(9.5))
                                        .line_height(px(11.))
                                        .text_color(tokens.ink_muted)
                                        .child("Local host"),
                                ),
                        ),
                ),
        )
}

fn brand_glyph(tokens: &ThemeTokens) -> impl IntoElement {
    let dot = |color| div().w(px(4.)).h(px(4.)).rounded_full().bg(color);
    div()
        .flex()
        .flex_col()
        .items_center()
        .justify_center()
        .gap(px(2.))
        .w(px(18.))
        .h(px(18.))
        .child(dot(tokens.ink_primary))
        .child(
            div()
                .flex()
                .flex_row()
                .gap(px(5.))
                .child(dot(tokens.ink_primary))
                .child(dot(tokens.ink_primary)),
        )
        .child(dot(tokens.ink_primary))
}
