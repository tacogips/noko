//! Native GPUI desktop visual prototype for `noko-app` (design-only, zero backend I/O).

pub mod components;
pub mod theme;
pub mod views;

use gpui::{
    App, AppContext, Application, Bounds, TitlebarOptions, WindowBounds, WindowOptions, px, size,
};
use views::NokoShell;

/// Launches the minimal design-only GPUI desktop window.
pub fn run() {
    Application::new().run(|cx: &mut App| {
        let bounds = Bounds::centered(None, size(px(1380.), px(840.)), cx);
        let options = WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(bounds)),
            titlebar: Some(TitlebarOptions {
                title: Some("Noko".into()),
                appears_transparent: true,
                ..Default::default()
            }),
            ..Default::default()
        };

        let _ = cx.open_window(options, |_window, cx| cx.new(|_| NokoShell::default()));
        cx.activate(true);
    });
}
