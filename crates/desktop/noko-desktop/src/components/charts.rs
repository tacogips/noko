//! Custom GPUI `canvas()` vector visualizations: semicircular arc gauge,
//! Bento micro-visuals, and stem-and-cap execution history timeline.

use crate::theme::ThemeTokens;
use gpui::{
    AnyElement, Bounds, FontWeight, Hsla, IntoElement, ParentElement, PathBuilder, Pixels, Styled,
    canvas, div, point, px, rgba,
};
use std::f32::consts::PI;

/// Semicircular arc gauge with radial tick marks and indicator needle.
#[must_use]
pub fn semicircular_gauge(score: f32, tokens: &ThemeTokens) -> AnyElement {
    let clamped = score.clamp(0.0, 100.0);
    let track_color = tokens.border_hairline;
    let tick_color = tokens.ink_muted;
    let fill_color = tokens.ink_secondary;
    let needle_color = tokens.ink_primary;
    let pivot_bg = tokens.bg_surface;
    let label_color = tokens.ink_muted;

    div()
        .flex()
        .flex_col()
        .items_center()
        .w(px(164.))
        .child(
            canvas(
                move |_, _, _| (),
                move |bounds: Bounds<Pixels>, (), window, _cx| {
                    let cx = f32::from(bounds.origin.x) + f32::from(bounds.size.width) * 0.5;
                    let cy = f32::from(bounds.origin.y) + f32::from(bounds.size.height) - 8.0;
                    let radius = (f32::from(bounds.size.width) * 0.44).min(68.0);

                    // Radial tick marks along the outer perimeter
                    let ticks = 24;
                    for i in 0..=ticks {
                        let t = i as f32 / ticks as f32;
                        let angle = PI + t * PI;
                        let inner = radius + 4.0;
                        let outer = radius + if i % 4 == 0 { 10.0 } else { 7.0 };
                        let mut pb = PathBuilder::stroke(px(1.2));
                        pb.move_to(point(
                            px(cx + angle.cos() * inner),
                            px(cy + angle.sin() * inner),
                        ));
                        pb.line_to(point(
                            px(cx + angle.cos() * outer),
                            px(cy + angle.sin() * outer),
                        ));
                        if let Ok(path) = pb.build() {
                            window.paint_path(path, tick_color);
                        }
                    }

                    // Background arc track
                    paint_arc(
                        window,
                        ArcSpec {
                            cx,
                            cy,
                            radius,
                            start_frac: 0.0,
                            end_frac: 1.0,
                            width: 8.0,
                            color: track_color,
                        },
                    );

                    // Active score arc
                    let frac = clamped / 100.0;
                    paint_arc(
                        window,
                        ArcSpec {
                            cx,
                            cy,
                            radius,
                            start_frac: 0.0,
                            end_frac: frac,
                            width: 8.0,
                            color: fill_color,
                        },
                    );

                    // Indicator needle
                    let needle_angle = PI + frac * PI;
                    let nx = cx + needle_angle.cos() * (radius - 2.0);
                    let ny = cy + needle_angle.sin() * (radius - 2.0);
                    let mut needle = PathBuilder::stroke(px(2.0));
                    needle.move_to(point(px(cx), px(cy)));
                    needle.line_to(point(px(nx), px(ny)));
                    if let Ok(path) = needle.build() {
                        window.paint_path(path, needle_color);
                    }

                    // Tip hollow marker ring
                    paint_dot(window, nx, ny, 4.5, needle_color);
                    paint_dot(window, nx, ny, 2.5, pivot_bg);

                    // Center pivot
                    paint_dot(window, cx, cy, 3.0, needle_color);
                },
            )
            .w(px(164.))
            .h(px(94.)),
        )
        .child(
            div()
                .flex()
                .flex_row()
                .justify_between()
                .w(px(148.))
                .mt(px(-2.))
                .text_size(px(10.))
                .text_color(label_color)
                .child("0")
                .child("Fleet index")
                .child("100"),
        )
        .into_any_element()
}

/// Horizontal progress rail with luminous active dot (Frosted focus tile).
#[must_use]
pub fn micro_progress_rail() -> AnyElement {
    canvas(
        |_, _, _| (),
        |bounds, (), window, _| {
            let y = f32::from(bounds.origin.y) + f32::from(bounds.size.height) * 0.5;
            let x0 = f32::from(bounds.origin.x) + 4.0;
            let x1 = f32::from(bounds.origin.x) + f32::from(bounds.size.width) - 6.0;
            let mut pb = PathBuilder::stroke(px(1.6));
            pb.move_to(point(px(x0), px(y)));
            pb.line_to(point(px(x1), px(y)));
            if let Ok(path) = pb.build() {
                window.paint_path(path, rgba(0xffffffb8));
            }
            for frac in [0.15, 0.45, 0.72] {
                paint_dot(
                    window,
                    x0 + (x1 - x0) * frac,
                    y,
                    2.2,
                    rgba(0xffffffcc).into(),
                );
            }
            paint_dot(window, x1 - 4.0, y, 5.0, rgba(0xffffffff).into());
        },
    )
    .w(px(58.))
    .h(px(20.))
    .into_any_element()
}

/// 12-bar rising micro-histogram (Watchdog uptime tile).
#[must_use]
pub fn micro_bars(color: Hsla, muted: Hsla) -> AnyElement {
    let heights: [f32; 10] = [0.22, 0.28, 0.34, 0.40, 0.48, 0.58, 0.68, 0.78, 0.90, 1.0];
    div()
        .flex()
        .flex_row()
        .items_end()
        .gap(px(2.5))
        .h(px(22.))
        .children(heights.into_iter().enumerate().map(|(idx, h)| {
            let bar_color = if idx >= 6 { color } else { muted };
            div()
                .w(px(2.5))
                .h(px(20.0 * h))
                .rounded_full()
                .bg(bar_color)
        }))
        .into_any_element()
}

/// 5-dot phase progression rail (Autonomy pool tile).
#[must_use]
pub fn micro_phase_dots(active_count: usize, active: Hsla, outline: Hsla) -> AnyElement {
    div()
        .flex()
        .flex_row()
        .items_center()
        .gap(px(3.5))
        .children((0..5).map(|i| {
            let filled = i >= 5usize.saturating_sub(active_count);
            let mut d = div().w(px(8.)).h(px(8.)).rounded_full().border_1();
            if filled {
                d = d.bg(active).border_color(active);
            } else {
                d = d.border_color(outline);
            }
            d
        }))
        .into_any_element()
}

/// Minimal Bezier sparkline curve (Cache hit tile).
#[must_use]
pub fn micro_sparkline(stroke: Hsla) -> AnyElement {
    canvas(
        |_, _, _| (),
        move |bounds, (), window, _| {
            let pts = [0.75, 0.35, 0.70, 0.30, 0.65, 0.25];
            let x0 = f32::from(bounds.origin.x) + 2.0;
            let y0 = f32::from(bounds.origin.y) + 2.0;
            let w = f32::from(bounds.size.width) - 4.0;
            let h = f32::from(bounds.size.height) - 4.0;

            let mut pb = PathBuilder::stroke(px(1.6));
            for (i, v) in pts.iter().enumerate() {
                let x = x0 + (i as f32 / (pts.len() - 1) as f32) * w;
                let y = y0 + v * h;
                if i == 0 {
                    pb.move_to(point(px(x), px(y)));
                } else {
                    let prev_x = x0 + ((i - 1) as f32 / (pts.len() - 1) as f32) * w;
                    let mid_x = (prev_x + x) * 0.5;
                    let prev_y = y0 + pts[i - 1] * h;
                    pb.cubic_bezier_to(
                        point(px(x), px(y)),
                        point(px(mid_x), px(prev_y)),
                        point(px(mid_x), px(y)),
                    );
                }
            }
            if let Ok(path) = pb.build() {
                window.paint_path(path, stroke);
            }
        },
    )
    .w(px(58.))
    .h(px(22.))
    .into_any_element()
}

/// Scatter-dot liveness constellation (Plugins live tile).
#[must_use]
pub fn micro_constellation(active: Hsla, muted: Hsla) -> AnyElement {
    canvas(
        |_, _, _| (),
        move |bounds, (), window, _| {
            let dots: [(f32, f32, bool); 8] = [
                (0.08, 0.72, false),
                (0.22, 0.55, true),
                (0.35, 0.78, false),
                (0.50, 0.38, true),
                (0.64, 0.62, true),
                (0.76, 0.28, false),
                (0.86, 0.74, true),
                (0.95, 0.45, false),
            ];
            let x0 = f32::from(bounds.origin.x);
            let y0 = f32::from(bounds.origin.y);
            let w = f32::from(bounds.size.width);
            let h = f32::from(bounds.size.height);
            for (dx, dy, is_hi) in dots {
                paint_dot(
                    window,
                    x0 + dx * w,
                    y0 + dy * h,
                    if is_hi { 2.4 } else { 1.7 },
                    if is_hi { active } else { muted },
                );
            }
        },
    )
    .w(px(56.))
    .h(px(22.))
    .into_any_element()
}

/// Stem-and-cap analytical history timeline with floating callout pill.
#[must_use]
pub fn stem_and_cap_chart(
    series: &'static [(f32, Option<f32>)],
    highlight_idx: usize,
    highlight_title: &'static str,
    highlight_delta: &'static str,
    tokens: &ThemeTokens,
) -> AnyElement {
    let grid_color = tokens.border_hairline;
    let stem_color = tokens.border_hairline;
    let cap_color = tokens.ink_primary;
    let warn_color = tokens.accent_amber;
    let muted = tokens.ink_muted;

    div()
        .relative()
        .flex()
        .flex_row()
        .w_full()
        .h(px(184.))
        .child(
            // Left Y-axis ticks
            div()
                .flex()
                .flex_col()
                .justify_between()
                .pr(px(12.))
                .py(px(10.))
                .text_size(px(10.))
                .text_color(muted)
                .child("80")
                .child("60")
                .child("40")
                .child("20"),
        )
        .child(
            div()
                .relative()
                .flex_1()
                .h_full()
                .child(
                    canvas(
                        |_, _, _| (),
                        move |bounds, (), window, _| {
                            let x0 = f32::from(bounds.origin.x);
                            let y0 = f32::from(bounds.origin.y) + 12.0;
                            let w = f32::from(bounds.size.width);
                            let h = f32::from(bounds.size.height) - 24.0;

                            // Faint horizontal gridlines
                            for row in 0..4 {
                                let y = y0 + (row as f32 / 3.0) * h;
                                let mut pb = PathBuilder::stroke(px(1.0));
                                pb.move_to(point(px(x0), px(y)));
                                pb.line_to(point(px(x0 + w), px(y)));
                                if let Ok(path) = pb.build() {
                                    window.paint_path(path, grid_color);
                                }
                            }

                            // Vertical stems + crisp horizontal caps
                            let n = series.len().max(1);
                            let step = w / n as f32;
                            for (i, (val, warn_val)) in series.iter().enumerate() {
                                let cx = x0 + step * (i as f32 + 0.5);
                                let top_y = y0 + (1.0 - (*val / 80.0).clamp(0.05, 0.98)) * h;
                                let bottom_y = y0 + h;

                                let mut stem = PathBuilder::stroke(px(1.2));
                                stem.move_to(point(px(cx), px(bottom_y)));
                                stem.line_to(point(px(cx), px(top_y)));
                                if let Ok(path) = stem.build() {
                                    window.paint_path(path, stem_color);
                                }

                                // Primary horizontal cap
                                let cap_c = if i == highlight_idx {
                                    warn_color
                                } else {
                                    cap_color
                                };
                                let mut cap = PathBuilder::stroke(px(2.4));
                                cap.move_to(point(px(cx - 5.5), px(top_y)));
                                cap.line_to(point(px(cx + 5.5), px(top_y)));
                                if let Ok(path) = cap.build() {
                                    window.paint_path(path, cap_c);
                                }

                                // Optional watchdog-nudge warning cap slightly above
                                if let Some(wv) = warn_val {
                                    let wy = y0 + (1.0 - (*wv / 80.0).clamp(0.05, 0.99)) * h;
                                    let mut wcap = PathBuilder::stroke(px(2.4));
                                    wcap.move_to(point(px(cx - 5.5), px(wy)));
                                    wcap.line_to(point(px(cx + 5.5), px(wy)));
                                    if let Ok(path) = wcap.build() {
                                        window.paint_path(path, warn_color);
                                    }
                                }
                            }
                        },
                    )
                    .size_full(),
                )
                .child(
                    // Floating callout pill (borderless oval)
                    div()
                        .absolute()
                        .right(px(36.))
                        .top(px(58.))
                        .px(px(14.))
                        .py(px(8.))
                        .rounded_full()
                        .bg(tokens.bg_surface_subtle)
                        .child(
                            div()
                                .text_xs()
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(tokens.ink_primary)
                                .child(highlight_title),
                        )
                        .child(
                            div()
                                .text_size(px(10.))
                                .text_color(tokens.ink_secondary)
                                .child(highlight_delta),
                        ),
                ),
        )
        .into_any_element()
}

struct ArcSpec {
    cx: f32,
    cy: f32,
    radius: f32,
    start_frac: f32,
    end_frac: f32,
    width: f32,
    color: Hsla,
}

fn paint_arc(window: &mut gpui::Window, spec: ArcSpec) {
    let segs = 36;
    let mut pb = PathBuilder::stroke(px(spec.width));
    for i in 0..=segs {
        let f = spec.start_frac + (spec.end_frac - spec.start_frac) * (i as f32 / segs as f32);
        let angle = PI + f * PI;
        let pt = point(
            px(spec.cx + angle.cos() * spec.radius),
            px(spec.cy + angle.sin() * spec.radius),
        );
        if i == 0 {
            pb.move_to(pt);
        } else {
            pb.line_to(pt);
        }
    }
    if let Ok(path) = pb.build() {
        window.paint_path(path, spec.color);
    }
}

fn paint_dot(window: &mut gpui::Window, cx: f32, cy: f32, r: f32, color: Hsla) {
    let segs = 12;
    let pts: Vec<_> = (0..segs)
        .map(|i| {
            let a = (i as f32 / segs as f32) * PI * 2.0;
            point(px(cx + a.cos() * r), px(cy + a.sin() * r))
        })
        .collect();
    let mut pb = PathBuilder::fill();
    pb.add_polygon(&pts, true);
    if let Ok(path) = pb.build() {
        window.paint_path(path, color);
    }
}
