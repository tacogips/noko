//! Chromatic portrait "Live Cards" for active Bots, Workflows, Drones, and Plugins.

use gpui::{
    AnyElement, FontWeight, Hsla, IntoElement, ParentElement, PathBuilder, Styled, canvas, div,
    linear_color_stop, linear_gradient, point, px, rgb, rgba,
};
use std::f32::consts::PI;

/// Visual archetype for a vibrant Live Card.
#[derive(Debug, Clone, Copy)]
pub enum LiveCardKind {
    EmeraldWave,
    BerryDotMatrix,
    OceanCurves,
    AmberHorizon,
}

/// Static display specification for a Live Card.
pub struct LiveCardSpec<'a> {
    pub kind: LiveCardKind,
    pub eyebrow: &'a str,
    pub title: &'a str,
    pub subtitle: &'a str,
    pub footer_left: &'a str,
    pub status_pill: &'a str,
}

/// Renders a single vibrant gradient portrait Live Card (`146 x 192`).
#[must_use]
pub fn live_card(spec: LiveCardSpec<'_>) -> AnyElement {
    let (grad_from, grad_to): (Hsla, Hsla) = match spec.kind {
        LiveCardKind::EmeraldWave => (rgb(0x60e0a8).into(), rgb(0x28b83d).into()),
        LiveCardKind::BerryDotMatrix => (rgb(0xe02888).into(), rgb(0x7c1554).into()),
        LiveCardKind::OceanCurves => (rgb(0x22d3ee).into(), rgb(0x3b82f6).into()),
        LiveCardKind::AmberHorizon => (rgb(0xe59a4b).into(), rgb(0x7f4f24).into()),
    };

    let center_visual = match spec.kind {
        LiveCardKind::EmeraldWave => emerald_wave_visual(),
        LiveCardKind::BerryDotMatrix => berry_matrix_visual(),
        LiveCardKind::OceanCurves => ocean_curves_visual(),
        LiveCardKind::AmberHorizon => amber_horizon_visual(),
    };

    div()
        .flex()
        .flex_col()
        .justify_between()
        .flex_1()
        .min_w(px(126.))
        .h(px(192.))
        .p(px(12.))
        .rounded(px(20.))
        .bg(linear_gradient(
            165.,
            linear_color_stop(grad_from, 0.0),
            linear_color_stop(grad_to, 1.0),
        ))
        .child(
            // Top metadata + subtle pin circle
            div()
                .flex()
                .flex_col()
                .gap(px(2.))
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_center()
                        .justify_between()
                        .child(
                            div()
                                .text_size(px(9.5))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(rgba(0xffffffcc))
                                .child(spec.eyebrow.to_string()),
                        )
                        .child(
                            div()
                                .flex()
                                .items_center()
                                .justify_center()
                                .w(px(18.))
                                .h(px(18.))
                                .rounded_full()
                                .bg(rgba(0xffffff2e))
                                .text_size(px(9.))
                                .text_color(rgba(0xffffffff))
                                .child("↗"),
                        ),
                )
                .child(
                    div()
                        .text_sm()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(rgba(0xffffffff))
                        .child(spec.title.to_string()),
                )
                .child(
                    div()
                        .text_size(px(9.5))
                        .text_color(rgba(0xffffffcc))
                        .child(spec.subtitle.to_string()),
                ),
        )
        .child(center_visual)
        .child(
            // Footer caption + translucent pill status
            div()
                .flex()
                .flex_row()
                .items_center()
                .justify_between()
                .child(
                    div()
                        .text_size(px(9.5))
                        .text_color(rgba(0xffffffd8))
                        .child(spec.footer_left.to_string()),
                )
                .child(
                    div()
                        .px(px(7.))
                        .py(px(2.))
                        .rounded_full()
                        .bg(rgba(0xffffff36))
                        .text_size(px(9.5))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(rgba(0xffffffff))
                        .child(spec.status_pill.to_string()),
                ),
        )
        .into_any_element()
}

fn emerald_wave_visual() -> AnyElement {
    canvas(
        |_, _, _| (),
        |bounds, (), window, _| {
            let x0 = f32::from(bounds.origin.x);
            let y0 = f32::from(bounds.origin.y);
            let w = f32::from(bounds.size.width);
            let h = f32::from(bounds.size.height);

            let curve = [0.72, 0.68, 0.56, 0.34, 0.42, 0.22, 0.48, 0.62];
            let mut fill = PathBuilder::fill();
            let mut poly = Vec::with_capacity(curve.len() + 2);
            poly.push(point(px(x0), px(y0 + h)));
            for (i, v) in curve.iter().enumerate() {
                let x = x0 + (i as f32 / (curve.len() - 1) as f32) * w;
                poly.push(point(px(x), px(y0 + v * h)));
            }
            poly.push(point(px(x0 + w), px(y0 + h)));
            fill.add_polygon(&poly, true);
            if let Ok(path) = fill.build() {
                window.paint_path(path, rgba(0xffffff42));
            }

            let mut stroke = PathBuilder::stroke(px(1.6));
            for (i, v) in curve.iter().enumerate() {
                let x = x0 + (i as f32 / (curve.len() - 1) as f32) * w;
                let pt = point(px(x), px(y0 + v * h));
                if i == 0 {
                    stroke.move_to(pt);
                } else {
                    stroke.line_to(pt);
                }
            }
            if let Ok(path) = stroke.build() {
                window.paint_path(path, rgba(0xffffffdd));
            }
        },
    )
    .w_full()
    .h(px(64.))
    .into_any_element()
}

fn berry_matrix_visual() -> AnyElement {
    canvas(
        |_, _, _| (),
        |bounds, (), window, _| {
            let x0 = f32::from(bounds.origin.x) + 4.0;
            let y0 = f32::from(bounds.origin.y) + 2.0;
            let w = f32::from(bounds.size.width) - 8.0;
            let h = f32::from(bounds.size.height) - 4.0;
            let cols = 7;
            let rows = 6;
            for r in 0..rows {
                for c in 0..cols {
                    let cx = x0 + (c as f32 / (cols - 1) as f32) * w;
                    let cy = y0 + (r as f32 / (rows - 1) as f32) * h;
                    let hot = ((2..=4).contains(&r) && (3..=5).contains(&c)) || (r == 1 && c == 4);
                    let warm = (r + c) % 3 == 0;
                    let color: Hsla = if hot {
                        rgb(0xfde047).into()
                    } else if warm {
                        rgba(0xffffff88).into()
                    } else {
                        rgba(0xffffff30).into()
                    };
                    let radius = if hot { 3.2 } else { 2.0 };
                    paint_circle(window, cx, cy, radius, color);
                }
            }
        },
    )
    .w_full()
    .h(px(68.))
    .into_any_element()
}

fn ocean_curves_visual() -> AnyElement {
    canvas(
        |_, _, _| (),
        |bounds, (), window, _| {
            let x0 = f32::from(bounds.origin.x);
            let y0 = f32::from(bounds.origin.y);
            let w = f32::from(bounds.size.width);
            let h = f32::from(bounds.size.height);

            for layer in 0..4 {
                let base_y = y0 + h * (0.30 + layer as f32 * 0.18);
                let amp = 8.0 + layer as f32 * 3.0;
                let mut pb = PathBuilder::stroke(px(1.5));
                let steps = 20;
                for s in 0..=steps {
                    let t = s as f32 / steps as f32;
                    let x = x0 + t * w;
                    let y = base_y - (t * PI * 2.0 + layer as f32 * 0.8).sin() * amp * 0.5;
                    if s == 0 {
                        pb.move_to(point(px(x), px(y)));
                    } else {
                        pb.line_to(point(px(x), px(y)));
                    }
                }
                if let Ok(path) = pb.build() {
                    window.paint_path(path, rgba(0xffffff9e));
                }
            }
        },
    )
    .w_full()
    .h(px(66.))
    .into_any_element()
}

fn amber_horizon_visual() -> AnyElement {
    canvas(
        |_, _, _| (),
        |bounds, (), window, _| {
            let x0 = f32::from(bounds.origin.x);
            let y0 = f32::from(bounds.origin.y);
            let w = f32::from(bounds.size.width);
            let h = f32::from(bounds.size.height);

            let poly = [
                point(px(x0), px(y0 + h)),
                point(px(x0), px(y0 + h * 0.45)),
                point(px(x0 + w * 0.45), px(y0 + h * 0.55)),
                point(px(x0 + w), px(y0 + h * 0.32)),
                point(px(x0 + w), px(y0 + h)),
            ];
            let mut fill = PathBuilder::fill();
            fill.add_polygon(&poly, true);
            if let Ok(path) = fill.build() {
                window.paint_path(path, rgba(0x166534aa));
            }

            let mut line = PathBuilder::stroke(px(2.0));
            line.move_to(point(px(x0), px(y0 + h * 0.45)));
            line.line_to(point(px(x0 + w * 0.45), px(y0 + h * 0.55)));
            line.line_to(point(px(x0 + w), px(y0 + h * 0.32)));
            if let Ok(path) = line.build() {
                window.paint_path(path, rgb(0xfef08a));
            }
        },
    )
    .w_full()
    .h(px(66.))
    .into_any_element()
}

fn paint_circle(window: &mut gpui::Window, cx: f32, cy: f32, r: f32, color: Hsla) {
    let segs = 10;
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
