//! Design-only Workflow Studio DAG Canvas with a toggleable bottom-right
//! overview minimap and live viewport frame rectangle.

use crate::theme::ThemeTokens;
use gpui::{
    Context, FontWeight, Hsla, InteractiveElement, IntoElement, MouseButton, MouseDownEvent,
    ParentElement, PathBuilder, StatefulInteractiveElement, Styled, Window, canvas, div, point, px,
    rgb, rgba,
};

const WORLD_WIDTH: f32 = 1600.0;
const WORLD_HEIGHT: f32 = 960.0;
const VIEW_WIDTH_ESTIMATE: f32 = 1120.0;
const VIEW_HEIGHT_ESTIMATE: f32 = 580.0;
const MINIMAP_W: f32 = 196.0;
const MINIMAP_H: f32 = 114.0;

/// Interactive viewport state for the design-only DAG canvas.
#[derive(Debug, Clone, Copy)]
pub struct CanvasViewport {
    pub pan_x: f32,
    pub pan_y: f32,
    pub zoom: f32,
    pub minimap_visible: bool,
}

impl Default for CanvasViewport {
    fn default() -> Self {
        Self {
            pan_x: 110.0,
            pan_y: 80.0,
            zoom: 1.0,
            minimap_visible: true,
        }
    }
}

/// Normalized viewport rectangle inside the minimap (`0.0..=1.0`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MinimapRect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl CanvasViewport {
    pub fn pan_by(&mut self, dx: f32, dy: f32) {
        let vis_w = (VIEW_WIDTH_ESTIMATE / self.zoom).min(WORLD_WIDTH);
        let vis_h = (VIEW_HEIGHT_ESTIMATE / self.zoom).min(WORLD_HEIGHT);
        self.pan_x = (self.pan_x + dx).clamp(0.0, (WORLD_WIDTH - vis_w).max(0.0));
        self.pan_y = (self.pan_y + dy).clamp(0.0, (WORLD_HEIGHT - vis_h).max(0.0));
    }

    pub fn set_zoom(&mut self, next: f32) {
        self.zoom = next.clamp(0.65, 1.5);
        self.pan_by(0.0, 0.0);
    }

    pub fn reset(&mut self) {
        let visible = self.minimap_visible;
        *self = Self {
            minimap_visible: visible,
            ..Self::default()
        };
    }

    pub fn toggle_minimap(&mut self) {
        self.minimap_visible = !self.minimap_visible;
    }

    /// Computes the clamped normalized viewport rectangle (`0..=1`) for the minimap.
    #[must_use]
    pub fn minimap_rect(&self) -> MinimapRect {
        let vis_w = (VIEW_WIDTH_ESTIMATE / self.zoom).min(WORLD_WIDTH);
        let vis_h = (VIEW_HEIGHT_ESTIMATE / self.zoom).min(WORLD_HEIGHT);
        let x = (self.pan_x / WORLD_WIDTH).clamp(0.0, 1.0);
        let y = (self.pan_y / WORLD_HEIGHT).clamp(0.0, 1.0);
        let w = (vis_w / WORLD_WIDTH).clamp(0.08, 1.0 - x);
        let h = (vis_h / WORLD_HEIGHT).clamp(0.08, 1.0 - y);
        MinimapRect { x, y, w, h }
    }

    /// Centers the viewport on a normalized minimap coordinate (`0..=1`).
    pub fn jump_to_normalized(&mut self, nx: f32, ny: f32) {
        let vis_w = (VIEW_WIDTH_ESTIMATE / self.zoom).min(WORLD_WIDTH);
        let vis_h = (VIEW_HEIGHT_ESTIMATE / self.zoom).min(WORLD_HEIGHT);
        self.pan_x = (nx.clamp(0.0, 1.0) * WORLD_WIDTH - vis_w * 0.5)
            .clamp(0.0, (WORLD_WIDTH - vis_w).max(0.0));
        self.pan_y = (ny.clamp(0.0, 1.0) * WORLD_HEIGHT - vis_h * 0.5)
            .clamp(0.0, (WORLD_HEIGHT - vis_h).max(0.0));
    }
}

struct DemoNode {
    label: &'static str,
    role: &'static str,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    accent: u32,
}

const DEMO_NODES: &[DemoNode] = &[
    DemoNode {
        label: "Trigger",
        role: "Event",
        x: 140.0,
        y: 360.0,
        w: 156.0,
        h: 64.0,
        accent: 0x2e90fa,
    },
    DemoNode {
        label: "Plan",
        role: "Agent",
        x: 380.0,
        y: 360.0,
        w: 164.0,
        h: 64.0,
        accent: 0x2e90fa,
    },
    DemoNode {
        label: "Fanout · UI",
        role: "Drone",
        x: 640.0,
        y: 190.0,
        w: 176.0,
        h: 64.0,
        accent: 0x16a34a,
    },
    DemoNode {
        label: "Fanout · Core",
        role: "Drone",
        x: 640.0,
        y: 360.0,
        w: 176.0,
        h: 64.0,
        accent: 0x16a34a,
    },
    DemoNode {
        label: "Fanout · Formal",
        role: "Drone",
        x: 640.0,
        y: 530.0,
        w: 176.0,
        h: 64.0,
        accent: 0xdb2777,
    },
    DemoNode {
        label: "Review Gate",
        role: "Read-only",
        x: 940.0,
        y: 360.0,
        w: 176.0,
        h: 64.0,
        accent: 0xd97706,
    },
    DemoNode {
        label: "Merge & Notify",
        role: "Gate",
        x: 1240.0,
        y: 360.0,
        w: 184.0,
        h: 64.0,
        accent: 0x16a34a,
    },
];

const DEMO_EDGES: &[(usize, usize)] = &[
    (0, 1),
    (1, 2),
    (1, 3),
    (1, 4),
    (2, 5),
    (3, 5),
    (4, 5),
    (5, 6),
];

/// Renders the Workflows Studio DAG canvas with pan/zoom controls and a
/// toggleable bottom-right overview minimap.
#[allow(clippy::too_many_arguments)]
pub fn render_workflow_canvas<V: 'static>(
    tokens: &ThemeTokens,
    vp: CanvasViewport,
    cx: &mut Context<V>,
    on_pan: impl Fn(&mut V, f32, f32, &mut Context<V>) + Copy + 'static,
    on_zoom: impl Fn(&mut V, f32, &mut Context<V>) + Copy + 'static,
    on_reset: impl Fn(&mut V, &mut Context<V>) + Copy + 'static,
    on_toggle_minimap: impl Fn(&mut V, &mut Context<V>) + Copy + 'static,
    on_minimap_jump: impl Fn(&mut V, f32, f32, &mut Context<V>) + Copy + 'static,
) -> impl IntoElement {
    let dot_color = tokens.border_hairline;
    let edge_color = tokens.ink_muted;

    div()
        .flex()
        .flex_col()
        .size_full()
        .gap(px(12.))
        .child(
            // Header strip (clean, borderless)
            div()
                .flex()
                .flex_row()
                .items_baseline()
                .gap(px(8.))
                .child(
                    div()
                        .text_size(px(26.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(tokens.ink_primary)
                        .child("Workflows"),
                )
                .child(
                    div()
                        .text_size(px(26.))
                        .font_weight(FontWeight::LIGHT)
                        .text_color(tokens.ink_secondary)
                        .child("studio canvas"),
                ),
        )
        .child(
            // Full-bleed rounded DAG canvas surface (borderless tonal elevation)
            div()
                .relative()
                .flex_1()
                .min_h(px(420.))
                .rounded(px(24.))
                .bg(tokens.bg_surface)
                .shadow(tokens.card_shadow())
                .overflow_hidden()
                // Background dot grid + DAG edges painted on GPU canvas
                .child(
                    canvas(
                        |_, _, _| (),
                        move |bounds, (), window, _| {
                            let ox = f32::from(bounds.origin.x);
                            let oy = f32::from(bounds.origin.y);
                            let bw = f32::from(bounds.size.width);
                            let bh = f32::from(bounds.size.height);

                            // Subtle dot-grid
                            let spacing = (28.0 * vp.zoom).max(16.0);
                            let offset_x = (-vp.pan_x * vp.zoom).rem_euclid(spacing);
                            let offset_y = (-vp.pan_y * vp.zoom).rem_euclid(spacing);
                            let mut gx = offset_x;
                            while gx < bw {
                                let mut gy = offset_y;
                                while gy < bh {
                                    paint_rect(window, ox + gx, oy + gy, 2.0, 2.0, dot_color);
                                    gy += spacing;
                                }
                                gx += spacing;
                            }

                            // Smooth Bezier edges between DAG nodes
                            for &(from_idx, to_idx) in DEMO_EDGES {
                                let a = &DEMO_NODES[from_idx];
                                let b = &DEMO_NODES[to_idx];
                                let x1 = ox + (a.x + a.w - vp.pan_x) * vp.zoom;
                                let y1 = oy + (a.y + a.h * 0.5 - vp.pan_y) * vp.zoom;
                                let x2 = ox + (b.x - vp.pan_x) * vp.zoom;
                                let y2 = oy + (b.y + b.h * 0.5 - vp.pan_y) * vp.zoom;
                                let mid = (x1 + x2) * 0.5;
                                let mut pb = PathBuilder::stroke(px((1.8 * vp.zoom).max(1.2)));
                                pb.move_to(point(px(x1), px(y1)));
                                pb.cubic_bezier_to(
                                    point(px(x2), px(y2)),
                                    point(px(mid), px(y1)),
                                    point(px(mid), px(y2)),
                                );
                                if let Ok(path) = pb.build() {
                                    window.paint_path(path, edge_color);
                                }
                            }
                        },
                    )
                    .size_full(),
                )
                // Positioned DAG nodes
                .children(DEMO_NODES.iter().map(|node| {
                    let sx = (node.x - vp.pan_x) * vp.zoom;
                    let sy = (node.y - vp.pan_y) * vp.zoom;
                    let sw = node.w * vp.zoom;
                    let sh = node.h * vp.zoom;
                    let accent: Hsla = rgb(node.accent).into();

                    div()
                        .absolute()
                        .left(px(sx))
                        .top(px(sy))
                        .w(px(sw))
                        .h(px(sh))
                        .px(px(14.))
                        .py(px(10.))
                        .rounded(px(18.))
                        .bg(tokens.bg_surface)
                        .shadow(tokens.card_shadow())
                        .flex()
                        .flex_col()
                        .justify_center()
                        .gap(px(2.))
                        .child(
                            div()
                                .flex()
                                .flex_row()
                                .items_center()
                                .gap(px(6.))
                                .child(div().w(px(8.)).h(px(8.)).rounded_full().bg(accent))
                                .child(
                                    div()
                                        .text_xs()
                                        .font_weight(FontWeight::SEMIBOLD)
                                        .text_color(tokens.ink_primary)
                                        .child(node.label),
                                ),
                        )
                        .child(
                            div()
                                .text_size(px(10.5))
                                .text_color(tokens.ink_muted)
                                .child(node.role),
                        )
                }))
                // Top-Right translucent floating circular/oval canvas controls (opaque on hover)
                .child(
                    div()
                        .absolute()
                        .top(px(14.))
                        .right(px(14.))
                        .flex()
                        .flex_row()
                        .items_center()
                        .gap(px(6.))
                        .opacity(0.42)
                        .hover(|s| s.opacity(1.0))
                        .child(ctrl_circle("pan-left", "←", tokens, cx, move |v, cx| {
                            on_pan(v, -120.0, 0.0, cx)
                        }))
                        .child(ctrl_circle("pan-up", "↑", tokens, cx, move |v, cx| {
                            on_pan(v, 0.0, -90.0, cx)
                        }))
                        .child(ctrl_circle("pan-down", "↓", tokens, cx, move |v, cx| {
                            on_pan(v, 0.0, 90.0, cx)
                        }))
                        .child(ctrl_circle("pan-right", "→", tokens, cx, move |v, cx| {
                            on_pan(v, 120.0, 0.0, cx)
                        }))
                        .child(ctrl_circle("zoom-out", "−", tokens, cx, move |v, cx| {
                            on_zoom(v, vp.zoom - 0.15, cx)
                        }))
                        .child(
                            div()
                                .px(px(10.))
                                .py(px(6.))
                                .rounded_full()
                                .bg(tokens.bg_surface_subtle)
                                .text_xs()
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(tokens.ink_secondary)
                                .child(format!("{}%", (vp.zoom * 100.0).round() as i32)),
                        )
                        .child(ctrl_circle("zoom-in", "+", tokens, cx, move |v, cx| {
                            on_zoom(v, vp.zoom + 0.15, cx)
                        }))
                        .child(ctrl_pill("pan-reset", "Reset", tokens, cx, on_reset)),
                )
                // Bottom-Right Minimap Overlay (translucent by default, opaque on hover)
                .child(render_minimap_overlay(
                    tokens,
                    vp,
                    cx,
                    on_toggle_minimap,
                    on_minimap_jump,
                )),
        )
}

fn render_minimap_overlay<V: 'static>(
    tokens: &ThemeTokens,
    vp: CanvasViewport,
    cx: &mut Context<V>,
    on_toggle_minimap: impl Fn(&mut V, &mut Context<V>) + Copy + 'static,
    on_minimap_jump: impl Fn(&mut V, f32, f32, &mut Context<V>) + Copy + 'static,
) -> impl IntoElement {
    if !vp.minimap_visible {
        return div()
            .absolute()
            .right(px(16.))
            .bottom(px(16.))
            .opacity(0.45)
            .hover(|s| s.opacity(1.0))
            .child(
                div()
                    .id("btn-minimap-show")
                    .cursor_pointer()
                    .px(px(14.))
                    .py(px(7.))
                    .rounded_full()
                    .bg(tokens.bg_pill_active)
                    .shadow(tokens.card_shadow())
                    .text_xs()
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(tokens.ink_inverse)
                    .on_click(cx.listener(move |view, _, _, cx| on_toggle_minimap(view, cx)))
                    .child("Show map"),
            );
    }

    let rect = vp.minimap_rect();
    let frame_border = tokens.accent_sky;
    let frame_fill: Hsla = rgba(0x2e90fa24).into();
    let edge_color = tokens.ink_muted;

    div()
        .absolute()
        .right(px(16.))
        .bottom(px(16.))
        .w(px(MINIMAP_W + 16.0))
        .p(px(8.))
        .rounded(px(18.))
        .bg(tokens.bg_surface)
        .shadow(tokens.card_shadow())
        .opacity(0.50)
        .hover(|s| s.opacity(1.0))
        .flex()
        .flex_col()
        .gap(px(6.))
        .child(
            // Minimap header + oval Hide button
            div()
                .flex()
                .flex_row()
                .items_center()
                .justify_between()
                .px(px(4.))
                .child(
                    div()
                        .text_size(px(10.5))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(tokens.ink_secondary)
                        .child("Overview"),
                )
                .child(
                    div()
                        .id("btn-minimap-hide")
                        .cursor_pointer()
                        .px(px(9.))
                        .py(px(2.))
                        .rounded_full()
                        .bg(tokens.bg_surface_subtle)
                        .text_size(px(10.))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(tokens.ink_secondary)
                        .on_click(cx.listener(move |view, _, _, cx| on_toggle_minimap(view, cx)))
                        .child("Hide"),
                ),
        )
        .child(
            // Interactive scaled-down overview canvas with viewport frame (borderless)
            div()
                .id("minimap-surface")
                .cursor_pointer()
                .w(px(MINIMAP_W))
                .h(px(MINIMAP_H))
                .rounded(px(12.))
                .bg(tokens.bg_canvas)
                .overflow_hidden()
                .on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |view, ev: &MouseDownEvent, window: &mut Window, cx| {
                        // Compute approximate normalized click position inside bottom-right minimap
                        let win_bounds = window.viewport_size();
                        let map_left = f32::from(win_bounds.width) - 24.0 - 16.0 - 8.0 - MINIMAP_W;
                        let map_top = f32::from(win_bounds.height) - 14.0 - 16.0 - 8.0 - MINIMAP_H;
                        let nx =
                            ((f32::from(ev.position.x) - map_left) / MINIMAP_W).clamp(0.0, 1.0);
                        let ny = ((f32::from(ev.position.y) - map_top) / MINIMAP_H).clamp(0.0, 1.0);
                        on_minimap_jump(view, nx, ny, cx);
                    }),
                )
                .child(
                    canvas(
                        |_, _, _| (),
                        move |bounds, (), window, _| {
                            let ox = f32::from(bounds.origin.x);
                            let oy = f32::from(bounds.origin.y);
                            let mw = f32::from(bounds.size.width);
                            let mh = f32::from(bounds.size.height);
                            let sx = mw / WORLD_WIDTH;
                            let sy = mh / WORLD_HEIGHT;

                            // Scaled-down edges
                            for &(from_idx, to_idx) in DEMO_EDGES {
                                let a = &DEMO_NODES[from_idx];
                                let b = &DEMO_NODES[to_idx];
                                let mut pb = PathBuilder::stroke(px(1.0));
                                pb.move_to(point(
                                    px(ox + (a.x + a.w) * sx),
                                    px(oy + (a.y + a.h * 0.5) * sy),
                                ));
                                pb.line_to(point(
                                    px(ox + b.x * sx),
                                    px(oy + (b.y + b.h * 0.5) * sy),
                                ));
                                if let Ok(path) = pb.build() {
                                    window.paint_path(path, edge_color);
                                }
                            }

                            // Scaled-down nodes
                            for node in DEMO_NODES {
                                paint_rect(
                                    window,
                                    ox + node.x * sx,
                                    oy + node.y * sy,
                                    (node.w * sx).max(6.0),
                                    (node.h * sy).max(4.0),
                                    rgb(node.accent).into(),
                                );
                            }

                            // Visible viewport frame rectangle (fill + crisp border)
                            let fx = ox + rect.x * mw;
                            let fy = oy + rect.y * mh;
                            let fw = rect.w * mw;
                            let fh = rect.h * mh;
                            paint_rect(window, fx, fy, fw, fh, frame_fill);
                            paint_rect_stroke(window, fx, fy, fw, fh, 1.8, frame_border);
                        },
                    )
                    .size_full(),
                ),
        )
}

fn ctrl_circle<V: 'static>(
    id: &'static str,
    label: &'static str,
    tokens: &ThemeTokens,
    cx: &mut Context<V>,
    on_click: impl Fn(&mut V, &mut Context<V>) + 'static,
) -> impl IntoElement {
    div()
        .id(id)
        .cursor_pointer()
        .flex()
        .items_center()
        .justify_center()
        .w(px(30.))
        .h(px(30.))
        .rounded_full()
        .bg(tokens.bg_surface_subtle)
        .text_xs()
        .font_weight(FontWeight::MEDIUM)
        .text_color(tokens.ink_primary)
        .on_click(cx.listener(move |view, _, _, cx| on_click(view, cx)))
        .child(label)
}

fn ctrl_pill<V: 'static>(
    id: &'static str,
    label: &'static str,
    tokens: &ThemeTokens,
    cx: &mut Context<V>,
    on_click: impl Fn(&mut V, &mut Context<V>) + 'static,
) -> impl IntoElement {
    div()
        .id(id)
        .cursor_pointer()
        .flex()
        .items_center()
        .justify_center()
        .px(px(12.))
        .h(px(30.))
        .rounded_full()
        .bg(tokens.bg_surface_subtle)
        .text_xs()
        .font_weight(FontWeight::MEDIUM)
        .text_color(tokens.ink_primary)
        .on_click(cx.listener(move |view, _, _, cx| on_click(view, cx)))
        .child(label)
}

fn paint_rect(window: &mut Window, x: f32, y: f32, w: f32, h: f32, color: Hsla) {
    let pts = [
        point(px(x), px(y)),
        point(px(x + w), px(y)),
        point(px(x + w), px(y + h)),
        point(px(x), px(y + h)),
    ];
    let mut pb = PathBuilder::fill();
    pb.add_polygon(&pts, true);
    if let Ok(path) = pb.build() {
        window.paint_path(path, color);
    }
}

fn paint_rect_stroke(
    window: &mut Window,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    stroke_w: f32,
    color: Hsla,
) {
    let mut pb = PathBuilder::stroke(px(stroke_w));
    pb.move_to(point(px(x), px(y)));
    pb.line_to(point(px(x + w), px(y)));
    pb.line_to(point(px(x + w), px(y + h)));
    pb.line_to(point(px(x), px(y + h)));
    pb.close();
    if let Ok(path) = pb.build() {
        window.paint_path(path, color);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn minimap_toggles_visibility() {
        let mut vp = CanvasViewport::default();
        assert!(vp.minimap_visible);
        vp.toggle_minimap();
        assert!(!vp.minimap_visible);
        vp.toggle_minimap();
        assert!(vp.minimap_visible);
    }

    #[test]
    fn minimap_rect_stays_within_unit_bounds_under_pan_and_zoom() {
        let mut vp = CanvasViewport::default();
        vp.pan_by(5000.0, 5000.0);
        let r = vp.minimap_rect();
        assert!(r.x >= 0.0 && r.y >= 0.0);
        assert!(r.x + r.w <= 1.0001);
        assert!(r.y + r.h <= 1.0001);

        vp.set_zoom(1.5);
        let r2 = vp.minimap_rect();
        assert!(r2.w < r.w);
        assert!(r2.h < r.h);
    }

    #[test]
    fn jump_to_normalized_moves_viewport_inside_world() {
        let mut vp = CanvasViewport::default();
        vp.jump_to_normalized(0.0, 0.0);
        assert_eq!(vp.pan_x, 0.0);
        assert_eq!(vp.pan_y, 0.0);
        vp.jump_to_normalized(1.0, 1.0);
        let r = vp.minimap_rect();
        assert!((r.x + r.w - 1.0).abs() < 0.001);
        assert!((r.y + r.h - 1.0).abs() < 0.001);
    }
}
