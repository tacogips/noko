//! `Today` Bento Command Deck — Hero KPI + Semicircular Gauge, 3+5 Bento Grid,
//! Stem-and-Cap History Panel, and Vibrant Chromatic Live Cards Deck.

use crate::{
    components::{
        bento_card::{BentoTileSpec, TileStyle, bento_tile, status_pill},
        charts::{
            micro_bars, micro_constellation, micro_phase_dots, micro_progress_rail,
            micro_sparkline, semicircular_gauge, stem_and_cap_chart,
        },
        live_cards::{LiveCardKind, LiveCardSpec, live_card},
    },
    theme::ThemeTokens,
    views::{ScopeChip, Timeframe},
};
use gpui::{
    Context, FontWeight, InteractiveElement, IntoElement, ParentElement,
    StatefulInteractiveElement, Styled, div, px,
};

const SERIES_24H: &[(f32, Option<f32>)] = &[
    (46., None),
    (54., Some(58.)),
    (42., None),
    (64., Some(68.)),
    (58., None),
    (38., None),
    (49., None),
    (61., None),
    (44., None),
    (36., None),
    (41., None),
    (39., None),
];

const SERIES_7D: &[(f32, Option<f32>)] = &[
    (52., None),
    (60., Some(64.)),
    (48., None),
    (70., Some(74.)),
    (63., Some(67.)),
    (44., None),
    (41., None),
    (58., None),
    (51., None),
    (42., None),
    (37., None),
    (45., None),
    (39., None),
    (35., None),
];

const SERIES_30D: &[(f32, Option<f32>)] = &[
    (58., None),
    (64., Some(68.)),
    (52., None),
    (70., Some(73.)),
    (66., Some(69.)),
    (48., None),
    (44., None),
    (60., None),
    (54., None),
    (42., None),
    (38., None),
    (46., None),
    (40., None),
    (36., None),
];

/// Renders the full `Today` Bento Command Deck view.
pub fn render_ops_deck<V: 'static>(
    tokens: &ThemeTokens,
    active_scope: ScopeChip,
    active_timeframe: Timeframe,
    cx: &mut Context<V>,
    on_scope: impl Fn(&mut V, ScopeChip, &mut Context<V>) + Copy + 'static,
    on_timeframe: impl Fn(&mut V, Timeframe, &mut Context<V>) + Copy + 'static,
) -> impl IntoElement {
    let (score, score_text, delta_caption) = match active_scope {
        ScopeChip::Default => (
            86.0,
            "86",
            "+3 pts  Fleet score · Healthy autonomous cadence",
        ),
        ScopeChip::TeamA => (
            92.0,
            "92",
            "+5 pts  Fleet score · Zero watchdog nudges today",
        ),
        ScopeChip::AllRemotes => (81.0, "81", "+1 pt   Fleet score · 2 paired remotes synced"),
    };

    let (series, highlight_title, highlight_delta) = match active_timeframe {
        Timeframe::H24 => (SERIES_24H, "42 runs", "+14% vs yesterday"),
        Timeframe::D7 => (SERIES_7D, "168 runs", "+11% vs last week"),
        Timeframe::D30 => (SERIES_30D, "42 avg/d", "+18% vs last month"),
    };

    div()
        .flex()
        .flex_col()
        .size_full()
        .gap(px(14.))
        .child(
            // Hero title + scope selector pills + delta line
            div()
                .flex()
                .flex_col()
                .gap(px(8.))
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_baseline()
                        .gap(px(8.))
                        .child(
                            div()
                                .text_size(px(28.))
                                .line_height(px(32.))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(tokens.ink_primary)
                                .child("Noko"),
                        )
                        .child(
                            div()
                                .text_size(px(28.))
                                .line_height(px(32.))
                                .font_weight(FontWeight::LIGHT)
                                .text_color(tokens.ink_secondary)
                                .child("today"),
                        ),
                )
                .child(
                    div().flex().flex_row().items_center().gap(px(8.)).children(
                        [ScopeChip::Default, ScopeChip::TeamA, ScopeChip::AllRemotes]
                            .into_iter()
                            .map(|scope| {
                                let selected = scope == active_scope;
                                div()
                                    .id(scope.element_id())
                                    .cursor_pointer()
                                    .px(px(13.))
                                    .py(px(5.))
                                    .rounded_full()
                                    .bg(if selected {
                                        tokens.bg_pill_active
                                    } else {
                                        tokens.bg_surface
                                    })
                                    .text_xs()
                                    .font_weight(if selected {
                                        FontWeight::SEMIBOLD
                                    } else {
                                        FontWeight::NORMAL
                                    })
                                    .text_color(if selected {
                                        tokens.ink_inverse
                                    } else {
                                        tokens.ink_secondary
                                    })
                                    .on_click(cx.listener(move |view, _, _, cx| {
                                        on_scope(view, scope, cx);
                                    }))
                                    .child(scope.label())
                            }),
                    ),
                )
                .child(
                    div()
                        .text_xs()
                        .text_color(tokens.ink_secondary)
                        .child(delta_caption),
                ),
        )
        .child(
            // Row 1: Hero KPI + Semicircular Gauge on left, 3 asymmetric Bento tiles on right
            div()
                .flex()
                .flex_row()
                .items_center()
                .gap(px(14.))
                .w_full()
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_center()
                        .justify_between()
                        .w(px(360.))
                        .pr(px(10.))
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .items_baseline()
                                .gap(px(4.))
                                .child(
                                    div()
                                        .text_size(px(64.))
                                        .line_height(px(68.))
                                        .font_weight(FontWeight::MEDIUM)
                                        .text_color(tokens.ink_primary)
                                        .child(score_text),
                                )
                                .child(
                                    div()
                                        .text_size(px(16.))
                                        .text_color(tokens.ink_muted)
                                        .child("/100"),
                                ),
                        )
                        .child(semicircular_gauge(score, tokens)),
                )
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .flex_1()
                        .gap(px(14.))
                        .child(div().flex_1().child(bento_tile(
                            tokens,
                            BentoTileSpec {
                                icon: "~",
                                label: "Active runs · fanout",
                                value: "14",
                                unit: "live",
                                style: TileStyle::FrostedFocus,
                            },
                            micro_progress_rail(),
                        )))
                        .child(div().flex_1().child(bento_tile(
                            tokens,
                            BentoTileSpec {
                                icon: "o",
                                label: "Watchdog uptime",
                                value: "12h 35m",
                                unit: "",
                                style: TileStyle::Surface,
                            },
                            micro_bars(tokens.ink_primary, tokens.border_hairline),
                        )))
                        .child(div().flex_1().child(bento_tile(
                            tokens,
                            BentoTileSpec {
                                icon: "c",
                                label: "Autonomy pool",
                                value: "78",
                                unit: "%",
                                style: TileStyle::Surface,
                            },
                            micro_phase_dots(2, tokens.ink_primary, tokens.ink_muted),
                        ))),
                ),
        )
        .child(
            // Row 2: 5 uniform crisp Bento metric tiles
            div()
                .flex()
                .flex_row()
                .gap(px(14.))
                .w_full()
                .child(div().flex_1().child(bento_tile(
                    tokens,
                    BentoTileSpec {
                        icon: "*",
                        label: "Token budget",
                        value: "42",
                        unit: "k tok",
                        style: TileStyle::Surface,
                    },
                    status_pill(tokens.badge_good_bg, tokens.badge_good_fg, "Normal"),
                )))
                .child(div().flex_1().child(bento_tile(
                    tokens,
                    BentoTileSpec {
                        icon: "v",
                        label: "Merge queue",
                        value: "2.4",
                        unit: "m avg",
                        style: TileStyle::Surface,
                    },
                    status_pill(tokens.badge_info_bg, tokens.badge_info_fg, "-12 s"),
                )))
                .child(div().flex_1().child(bento_tile(
                    tokens,
                    BentoTileSpec {
                        icon: "^",
                        label: "Cache hit rate",
                        value: "64",
                        unit: "%",
                        style: TileStyle::Surface,
                    },
                    micro_sparkline(tokens.ink_primary),
                )))
                .child(div().flex_1().child(bento_tile(
                    tokens,
                    BentoTileSpec {
                        icon: "+",
                        label: "Bots activity",
                        value: "12",
                        unit: "today",
                        style: TileStyle::Surface,
                    },
                    micro_bars(tokens.ink_secondary, tokens.border_hairline),
                )))
                .child(div().flex_1().child(bento_tile(
                    tokens,
                    BentoTileSpec {
                        icon: "#",
                        label: "Plugins live",
                        value: "8.6",
                        unit: "k ev",
                        style: TileStyle::Surface,
                    },
                    micro_constellation(tokens.ink_primary, tokens.ink_muted),
                ))),
        )
        .child(
            // Row 3: Bottom split workspace — Stem-and-Cap History + Vibrant Live Cards Deck
            div()
                .flex()
                .flex_row()
                .flex_1()
                .min_h(px(238.))
                .gap(px(16.))
                .p(px(20.))
                .rounded(px(24.))
                .bg(tokens.bg_surface)
                .shadow(tokens.card_shadow())
                .child(
                    // Bottom-Left (~52%): Analytical history panel
                    div()
                        .flex()
                        .flex_col()
                        .justify_between()
                        .w(px(620.))
                        .flex_shrink_0()
                        .pr(px(10.))
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .items_center()
                                .justify_between()
                                .child(
                                    div()
                                        .flex()
                                        .flex_col()
                                        .child(
                                            div()
                                                .text_base()
                                                .font_weight(FontWeight::SEMIBOLD)
                                                .text_color(tokens.ink_primary)
                                                .child("Run history"),
                                        )
                                        .child(
                                            div()
                                                .text_xs()
                                                .text_color(tokens.ink_muted)
                                                .child("Completed runs & watchdog nudges"),
                                        ),
                                )
                                .child(
                                    div().flex().flex_row().gap(px(6.)).children(
                                        [Timeframe::H24, Timeframe::D7, Timeframe::D30]
                                            .into_iter()
                                            .map(|tf| {
                                                let selected = tf == active_timeframe;
                                                div()
                                                    .id(tf.element_id())
                                                    .cursor_pointer()
                                                    .px(px(11.))
                                                    .py(px(4.))
                                                    .rounded_full()
                                                    .bg(if selected {
                                                        tokens.bg_pill_active
                                                    } else {
                                                        tokens.bg_surface_subtle
                                                    })
                                                    .text_size(px(11.))
                                                    .font_weight(if selected {
                                                        FontWeight::SEMIBOLD
                                                    } else {
                                                        FontWeight::NORMAL
                                                    })
                                                    .text_color(if selected {
                                                        tokens.ink_inverse
                                                    } else {
                                                        tokens.ink_secondary
                                                    })
                                                    .on_click(cx.listener(move |view, _, _, cx| {
                                                        on_timeframe(view, tf, cx);
                                                    }))
                                                    .child(tf.label())
                                            }),
                                    ),
                                ),
                        )
                        .child(stem_and_cap_chart(
                            series,
                            9,
                            highlight_title,
                            highlight_delta,
                            tokens,
                        )),
                )
                .child(
                    // Bottom-Right (~48%): Chromatic "Live cards" horizontal deck
                    div()
                        .flex()
                        .flex_col()
                        .justify_between()
                        .flex_1()
                        .min_w(px(0.))
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .items_center()
                                .justify_between()
                                .child(
                                    div()
                                        .flex()
                                        .flex_row()
                                        .items_baseline()
                                        .gap(px(10.))
                                        .child(
                                            div()
                                                .text_base()
                                                .font_weight(FontWeight::SEMIBOLD)
                                                .text_color(tokens.ink_primary)
                                                .child("Your live cards"),
                                        )
                                        .child(
                                            div()
                                                .text_xs()
                                                .font_weight(FontWeight::SEMIBOLD)
                                                .text_color(tokens.ink_primary)
                                                .child("8"),
                                        )
                                        .child(
                                            div()
                                                .text_xs()
                                                .text_color(tokens.ink_muted)
                                                .child("live now"),
                                        ),
                                )
                                .child(
                                    div()
                                        .flex()
                                        .items_center()
                                        .justify_center()
                                        .w(px(28.))
                                        .h(px(28.))
                                        .rounded_full()
                                        .bg(tokens.bg_surface_subtle)
                                        .text_xs()
                                        .text_color(tokens.ink_primary)
                                        .child("↗"),
                                ),
                        )
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .gap(px(10.))
                                .w_full()
                                .child(live_card(LiveCardSpec {
                                    kind: LiveCardKind::EmeraldWave,
                                    eyebrow: "DRONE",
                                    title: "PR Review",
                                    subtitle: "Step 4/6 · clean",
                                    footer_left: "12m elapsed",
                                    status_pill: "Running",
                                }))
                                .child(live_card(LiveCardSpec {
                                    kind: LiveCardKind::BerryDotMatrix,
                                    eyebrow: "AGENT",
                                    title: "1,240",
                                    subtitle: "tok/m · peak load",
                                    footer_left: "4 active",
                                    status_pill: "Active",
                                }))
                                .child(live_card(LiveCardSpec {
                                    kind: LiveCardKind::OceanCurves,
                                    eyebrow: "SYNC",
                                    title: "2.4 k",
                                    subtitle: "events/min",
                                    footer_left: "0 dropped",
                                    status_pill: "Stream",
                                }))
                                .child(live_card(LiveCardSpec {
                                    kind: LiveCardKind::AmberHorizon,
                                    eyebrow: "MERGE",
                                    title: "64%",
                                    subtitle: "SHA gate pass",
                                    footer_left: "3 queued",
                                    status_pill: "Review",
                                })),
                        ),
                ),
        )
}
