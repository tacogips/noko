//! Root `NokoShell` GPUI view and navigation state for the design-only prototype.

pub mod ops_deck;
pub mod secondary;
pub mod workflow_canvas;

use crate::{
    components::pill_nav::top_bar,
    theme::{ThemeMode, ThemeTokens},
    views::workflow_canvas::CanvasViewport,
};
use gpui::{
    Context, FontWeight, InteractiveElement, IntoElement, ParentElement, Render,
    StatefulInteractiveElement, Styled, Window, div, linear_color_stop, linear_gradient, px,
};

/// Top-level navigation destinations in the floating pill switcher.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NavSection {
    Today,
    Workflows,
    Bots,
    Plugins,
    Settings,
}

impl NavSection {
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            Self::Today => "Today",
            Self::Workflows => "Workflows",
            Self::Bots => "Bots",
            Self::Plugins => "Plugins",
            Self::Settings => "Settings",
        }
    }

    #[must_use]
    pub fn element_id(self) -> &'static str {
        match self {
            Self::Today => "nav-today",
            Self::Workflows => "nav-workflows",
            Self::Bots => "nav-bots",
            Self::Plugins => "nav-plugins",
            Self::Settings => "nav-settings",
        }
    }
}

/// Active scope selector chip under the hero title.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScopeChip {
    Default,
    TeamA,
    AllRemotes,
}

impl ScopeChip {
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            Self::Default => "default",
            Self::TeamA => "team.a",
            Self::AllRemotes => "All Remotes",
        }
    }

    #[must_use]
    pub fn element_id(self) -> &'static str {
        match self {
            Self::Default => "scope-default",
            Self::TeamA => "scope-team-a",
            Self::AllRemotes => "scope-all-remotes",
        }
    }
}

/// Active timeframe pill for the bottom-left stem-and-cap history chart.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Timeframe {
    H24,
    D7,
    D30,
}

impl Timeframe {
    #[must_use]
    pub fn label(self) -> &'static str {
        match self {
            Self::H24 => "24 hours",
            Self::D7 => "7 days",
            Self::D30 => "30 days",
        }
    }

    #[must_use]
    pub fn element_id(self) -> &'static str {
        match self {
            Self::H24 => "tf-24h",
            Self::D7 => "tf-7d",
            Self::D30 => "tf-30d",
        }
    }
}

/// Design-only root GPUI shell view (zero backend I/O).
pub struct NokoShell {
    pub theme: ThemeMode,
    pub active_section: NavSection,
    pub scope: ScopeChip,
    pub timeframe: Timeframe,
    pub ask_open: bool,
    pub canvas: CanvasViewport,
}

impl Default for NokoShell {
    fn default() -> Self {
        Self {
            theme: ThemeMode::Light,
            active_section: NavSection::Today,
            scope: ScopeChip::Default,
            timeframe: Timeframe::D30,
            ask_open: false,
            canvas: CanvasViewport::default(),
        }
    }
}

impl Render for NokoShell {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let tokens = ThemeTokens::for_mode(self.theme);

        let body = match self.active_section {
            NavSection::Today => ops_deck::render_ops_deck(
                &tokens,
                self.scope,
                self.timeframe,
                cx,
                |view, scope, cx| {
                    view.scope = scope;
                    cx.notify();
                },
                |view, tf, cx| {
                    view.timeframe = tf;
                    cx.notify();
                },
            )
            .into_any_element(),
            NavSection::Workflows => workflow_canvas::render_workflow_canvas(
                &tokens,
                self.canvas,
                cx,
                |view, dx, dy, cx| {
                    view.canvas.pan_by(dx, dy);
                    cx.notify();
                },
                |view, zoom, cx| {
                    view.canvas.set_zoom(zoom);
                    cx.notify();
                },
                |view, cx| {
                    view.canvas.reset();
                    cx.notify();
                },
                |view, cx| {
                    view.canvas.toggle_minimap();
                    cx.notify();
                },
                |view, nx, ny, cx| {
                    view.canvas.jump_to_normalized(nx, ny);
                    cx.notify();
                },
            )
            .into_any_element(),
            other => secondary::render_secondary_preview(&tokens, other).into_any_element(),
        };

        let mut root = div()
            .relative()
            .flex()
            .flex_col()
            .size_full()
            .bg(tokens.bg_canvas)
            .text_color(tokens.ink_primary)
            .overflow_hidden()
            // Ambient radial-style soft aura glow behind upper Bento grid
            .child(
                div()
                    .absolute()
                    .top(px(40.))
                    .left(px(340.))
                    .w(px(520.))
                    .h(px(360.))
                    .rounded_full()
                    .bg(linear_gradient(
                        135.,
                        linear_color_stop(tokens.aura_primary, 0.0),
                        linear_color_stop(tokens.aura_secondary, 1.0),
                    )),
            )
            // Main padded container
            .child(
                div()
                    .relative()
                    .flex()
                    .flex_col()
                    .size_full()
                    .px(px(24.))
                    .py(px(14.))
                    .gap(px(14.))
                    .child(top_bar(
                        &tokens,
                        self.active_section,
                        self.ask_open,
                        cx,
                        |view, section, cx| {
                            view.active_section = section;
                            cx.notify();
                        },
                        |view, _, _, cx| {
                            view.theme = view.theme.toggle();
                            cx.notify();
                        },
                        |view, _, _, cx| {
                            view.ask_open = !view.ask_open;
                            cx.notify();
                        },
                    ))
                    .child(div().flex_1().min_h(px(0.)).child(body)),
            );

        if self.ask_open {
            root = root.child(render_ask_drawer(&tokens, cx));
        }

        root
    }
}

fn render_ask_drawer(tokens: &ThemeTokens, cx: &mut Context<NokoShell>) -> impl IntoElement {
    div()
        .absolute()
        .top(px(74.))
        .right(px(24.))
        .bottom(px(20.))
        .w(px(340.))
        .p(px(18.))
        .rounded(px(24.))
        .bg(tokens.bg_surface)
        .border_1()
        .border_color(tokens.border_glass)
        .shadow(tokens.card_shadow())
        .flex()
        .flex_col()
        .justify_between()
        .child(
            div()
                .flex()
                .flex_col()
                .gap(px(12.))
                .child(
                    div()
                        .flex()
                        .flex_row()
                        .items_center()
                        .justify_between()
                        .child(
                            div()
                                .text_sm()
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(tokens.ink_primary)
                                .child("Ask Noko"),
                        )
                        .child(
                            div()
                                .id("btn-close-ask")
                                .cursor_pointer()
                                .px(px(10.))
                                .py(px(3.))
                                .rounded_full()
                                .bg(tokens.bg_surface_subtle)
                                .text_xs()
                                .text_color(tokens.ink_secondary)
                                .on_click(cx.listener(|view, _, _, cx| {
                                    view.ask_open = false;
                                    cx.notify();
                                }))
                                .child("Close"),
                        ),
                )
                .child(
                    div()
                        .p(px(12.))
                        .rounded(px(14.))
                        .bg(tokens.bg_surface_subtle)
                        .text_xs()
                        .text_color(tokens.ink_secondary)
                        .child(
                            "Design preview drawer. Context chips and confirmed action cards attach here when wired to AppHostActor.",
                        ),
                ),
        )
        .child(
            div()
                .px(px(14.))
                .py(px(10.))
                .rounded_full()
                .bg(tokens.bg_surface_subtle)
                .text_xs()
                .text_color(tokens.ink_muted)
                .child("Ask about workflows, sessions, or bots..."),
        )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_shell_starts_in_light_today_view() {
        let shell = NokoShell::default();
        assert_eq!(shell.theme, ThemeMode::Light);
        assert_eq!(shell.active_section, NavSection::Today);
        assert_eq!(shell.scope, ScopeChip::Default);
        assert_eq!(shell.timeframe, Timeframe::D30);
        assert!(!shell.ask_open);
    }

    #[test]
    fn theme_mode_toggles_between_light_and_dark() {
        assert_eq!(ThemeMode::Light.toggle(), ThemeMode::Dark);
        assert_eq!(ThemeMode::Dark.toggle(), ThemeMode::Light);
    }
}
