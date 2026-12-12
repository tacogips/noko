//! Terminal event loop. Input is read by a separately owned thread.
use crate::{
    bridge::{HostCommand, HostEvent, UiBridge},
    shell::{Bot, ControlCommand, Shell},
};
use crossterm::event::{self, Event, KeyCode, KeyEventKind, KeyModifiers};
use ratatui::{Terminal, backend::Backend};
use std::{
    io,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

const FRAME_INTERVAL: Duration = Duration::from_millis(33);
/// Index of the needs-you view, whose countdowns depend on wall-clock time.
const NEEDS_YOU_VIEW: usize = 2;
/// Idle redraw period. The terminal lives on the draw worker, so the loop cannot
/// observe a size change that arrives without a resize event; a periodic frame
/// lets the backend notice it.
const IDLE_REDRAW_INTERVAL: Duration = Duration::from_secs(1);

/// Run the application on the current terminal, restoring it on exit.
pub fn run_terminal(
    bridge: UiBridge,
    cancel: tokio_util::sync::CancellationToken,
) -> io::Result<()> {
    use crossterm::{
        execute,
        terminal::{EnterAlternateScreen, LeaveAlternateScreen, disable_raw_mode, enable_raw_mode},
    };
    use ratatui::backend::CrosstermBackend;
    enable_raw_mode()?;
    let result = (|| {
        execute!(io::stdout(), EnterAlternateScreen)?;
        let terminal = Terminal::new(CrosstermBackend::new(io::stdout()))?;
        App::new(bridge).run(terminal, cancel)
    })();
    let screen = execute!(io::stdout(), LeaveAlternateScreen);
    let raw = disable_raw_mode();
    result.and(screen).and(raw)
}

/// UI state for the initial host connection screen.
pub struct App {
    bridge: UiBridge,
    status: HostEvent,
    shell: Shell,
    quit: bool,
    idle_redraw: Duration,
}

impl App {
    /// Create a UI around a host-side bridge.
    #[must_use]
    pub fn new(bridge: UiBridge) -> Self {
        let shell = Shell {
            host_control: Some(bridge.command_sender()),
            ..Shell::default()
        };
        Self {
            bridge,
            status: HostEvent::Connecting,
            shell,
            quit: false,
            idle_redraw: IDLE_REDRAW_INTERVAL,
        }
    }

    /// Replace the navigation hierarchy with the latest host snapshot.
    pub fn set_bots(&mut self, bots: Vec<Bot>) {
        self.shell.bots = bots;
        self.shell.selected = self
            .shell
            .selected
            .min(self.shell.rows().len().saturating_sub(1));
    }

    /// Replace the displayed chat with a host-provided snapshot.
    pub fn set_chat(&mut self, chat: crate::views::bot_chat::BotChat) {
        self.shell.chat = chat;
    }

    /// Replace the displayed inspector with a host-provided snapshot.
    pub fn set_drone_inspector(
        &mut self,
        inspector: crate::views::drone_inspector::DroneInspector,
    ) {
        self.shell.inspector = inspector;
    }

    /// Replace escalation cards from the authoritative host snapshot.
    pub fn set_needs_you(&mut self, queue: crate::views::needs_you::NeedsYouQueue) {
        self.shell.needs_you = queue;
    }

    /// Replace the workflow catalog and optional host-produced version diff.
    pub fn set_workflows(
        &mut self,
        workflows: Vec<crate::views::workflows::Workflow>,
        diff: Option<crate::views::workflows::Diff>,
    ) {
        self.shell.workflows = workflows;
        self.shell.workflow_diffs = diff.into_iter().collect();
        self.shell.workflow_index = 0;
    }

    /// Replace the task and knowledge snapshots.
    pub fn set_tasks_and_notes(
        &mut self,
        tasks: Vec<crate::views::tasks_knowledge::Task>,
        notes: Vec<crate::views::tasks_knowledge::Note>,
    ) {
        self.shell.tasks = tasks;
        self.shell.notes = notes;
    }

    /// Replace the plugin catalog snapshot.
    pub fn set_plugins(&mut self, plugins: Vec<crate::views::plugins::Plugin>) {
        self.shell.plugins = plugins;
    }

    /// Replace the harness and mesh snapshot.
    pub fn set_mesh(&mut self, mesh: crate::views::agents_mesh::Snapshot) {
        self.shell.mesh = mesh;
    }

    /// Replace the host settings snapshot.
    pub fn set_settings(&mut self, settings: crate::views::settings::Snapshot) {
        self.shell.settings = settings;
    }

    /// Attach a bounded deterministic control consumer.
    pub fn set_control_sender(&mut self, sender: mpsc::SyncSender<ControlCommand>) {
        self.shell.control = Some(sender);
    }

    /// Handle a terminal event without waiting for the host.
    pub fn handle_event(&mut self, event: Event) {
        if let Event::Key(key) = event
            && key.kind == KeyEventKind::Press
        {
            if key.code == KeyCode::Char('c') && key.modifiers.contains(KeyModifiers::CONTROL) {
                self.quit = true;
                return;
            }
            if self.shell.key(key) {
                return;
            }
            match key.code {
                KeyCode::Char('q') | KeyCode::Esc => self.quit = true,
                KeyCode::Char('r') => {
                    self.shell.notice = self
                        .bridge
                        .try_send(HostCommand::Refresh)
                        .err()
                        .map(|error| format!("Refresh failed: {error}"));
                }
                _ => {}
            }
        }
    }

    fn update_host_snapshot(&mut self) {
        self.status = self.bridge.latest();
        if let HostEvent::DroneSnapshot(drones) = &self.status {
            self.shell.host_drones = Some(drones.clone());
        }
        if let HostEvent::Snapshot {
            drones,
            tasks,
            workflows,
            monitors,
            plugins,
            settings,
            unavailable,
        } = &self.status
        {
            let available = |name: &str| !unavailable.iter().any(|item| item == name);
            if available("tasks") {
                self.shell.host_tasks = Some(tasks.clone());
            }
            if available("drones") {
                self.shell.host_drones = Some(drones.clone());
            }
            if available("monitors") {
                self.shell.host_monitors = Some(monitors.clone());
            }
            if available("plugins")
                && let Some(entries) = plugins.as_array()
            {
                self.shell.plugins = entries
                    .iter()
                    .filter_map(|entry| {
                        let id = entry.get("id")?.as_str()?.to_owned();
                        Some(crate::views::plugins::Plugin {
                            name: entry
                                .get("name")
                                .and_then(serde_json::Value::as_str)
                                .unwrap_or(&id)
                                .to_owned(),
                            enabled: entry
                                .get("enabled")
                                .and_then(serde_json::Value::as_bool)
                                .unwrap_or(false),
                            id,
                            ..Default::default()
                        })
                    })
                    .collect();
            }
            if available("settings")
                && let Some(profiles) = settings
                    .get("profiles")
                    .and_then(serde_json::Value::as_array)
            {
                self.shell.settings.profiles = profiles
                    .iter()
                    .filter_map(serde_json::Value::as_str)
                    .map(str::to_owned)
                    .collect();
            }
            if available("settings") {
                if let Some(profile) = settings
                    .get("current_profile")
                    .and_then(serde_json::Value::as_str)
                {
                    self.shell.settings.current_profile = profile.to_owned();
                }
                if let Some(interval) = settings.get("monitor_interval") {
                    self.shell.settings.monitor_interval = interval
                        .as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| interval.to_string());
                }
            }
            if available("workflows")
                && let Some(entries) = workflows.as_array()
            {
                self.shell.workflows = entries
                    .iter()
                    .filter_map(|entry| {
                        let id = entry.get("id")?.as_str()?.to_owned();
                        Some(crate::views::workflows::Workflow {
                            name: id.clone(),
                            id,
                            digest: entry.get("digest")?.as_str()?.to_owned(),
                            valid: true,
                            ..Default::default()
                        })
                    })
                    .collect();
                self.shell.workflow_index = self
                    .shell
                    .workflow_index
                    .min(self.shell.workflows.len().saturating_sub(1));
                self.shell.workflow_diffs = entries
                    .iter()
                    .filter_map(|entry| {
                        let diff = entry.get("diff")?;
                        Some(crate::views::workflows::Diff {
                            workflow_id: entry.get("id")?.as_str()?.to_owned(),
                            from: diff.get("from")?.as_str()?.to_owned(),
                            to: diff.get("to")?.as_str()?.to_owned(),
                            text: diff.get("text")?.as_str()?.to_owned(),
                        })
                    })
                    .collect();
            }
        }
    }

    /// Draw the latest coalesced host state.
    pub fn draw<B: Backend>(&mut self, terminal: &mut Terminal<B>) -> io::Result<()> {
        self.update_host_snapshot();
        crate::render::draw(terminal, &self.status, &self.shell)
    }

    /// Run with terminal input and output on owned I/O threads.
    ///
    /// The event loop never waits for either worker while handling events. The
    /// owned terminal must be configured by the caller before starting.
    pub fn run<B: Backend + Send + 'static>(
        &mut self,
        terminal: Terminal<B>,
        cancel: tokio_util::sync::CancellationToken,
    ) -> io::Result<()> {
        let (tx, rx) = mpsc::sync_channel(256);
        let stop = Arc::new(AtomicBool::new(false));
        let input_stop = Arc::clone(&stop);
        let input = thread::spawn(move || {
            input_loop(&tx, &input_stop, event::poll, event::read);
        });
        let result = self.run_with_events_cancel(terminal, rx, &cancel);
        stop.store(true, Ordering::Relaxed);
        if input.join().is_err() && result.is_ok() {
            return Err(io::Error::other("terminal input worker panicked"));
        }
        result
    }

    /// Run the terminal loop with an injected stream of input events.
    ///
    /// A closed input stream is treated as an error unless a quit event has
    /// already been handled. Terminal drawing remains on a separate worker.
    pub fn run_with_events<B: Backend + Send + 'static>(
        &mut self,
        terminal: Terminal<B>,
        rx: mpsc::Receiver<io::Result<Event>>,
    ) -> io::Result<()> {
        self.run_with_events_cancel(terminal, rx, &tokio_util::sync::CancellationToken::new())
    }

    /// Run with injected events until cancellation or a quit event.
    pub fn run_with_events_cancel<B: Backend + Send + 'static>(
        &mut self,
        mut terminal: Terminal<B>,
        rx: mpsc::Receiver<io::Result<Event>>,
        cancel: &tokio_util::sync::CancellationToken,
    ) -> io::Result<()> {
        let (frames, frame_rx) = mpsc::sync_channel::<(HostEvent, Shell)>(1);
        let (output_errors, errors) = mpsc::sync_channel(1);
        let (done_tx, done_rx) = mpsc::sync_channel(1);
        let output = thread::spawn(move || {
            while let Ok((status, shell)) = frame_rx.recv() {
                if let Err(error) = crate::render::draw(&mut terminal, &status, &shell) {
                    let _ = output_errors.try_send(error);
                    break;
                }
            }
            let _ = done_tx.send(());
        });
        let mut dirty = true;
        let mut first_frame = true;
        let mut last_draw = Instant::now();
        let result = (|| {
            while !self.quit && !cancel.is_cancelled() {
                let start = Instant::now();
                loop {
                    match rx.try_recv() {
                        Ok(event) => {
                            // Keys, mouse, focus, and resize all force a redraw.
                            dirty = true;
                            self.handle_event(event?);
                            if self.quit {
                                break;
                            }
                        }
                        Err(mpsc::TryRecvError::Empty) => break,
                        Err(mpsc::TryRecvError::Disconnected) => {
                            return Err(io::Error::other("terminal input stopped"));
                        }
                    }
                }
                if self.quit {
                    break;
                }
                if let Ok(error) = errors.try_recv() {
                    return Err(error);
                }
                // The first pass always re-derives so state set before `run`
                // is reconciled exactly as a per-frame derivation would.
                if first_frame || self.bridge.has_changed() {
                    self.update_host_snapshot();
                    dirty = true;
                }
                // The needs-you view renders a wall-clock countdown and shared
                // card state that can change without any event.
                dirty |= self.shell.view == NEEDS_YOU_VIEW;
                first_frame = false;
                dirty |= last_draw.elapsed() >= self.idle_redraw;
                if dirty {
                    match frames.try_send((self.status.clone(), self.shell.clone())) {
                        Ok(()) => {
                            dirty = false;
                            last_draw = Instant::now();
                        }
                        Err(mpsc::TrySendError::Full(_)) => {}
                        Err(mpsc::TrySendError::Disconnected(_)) => {
                            return Err(errors
                                .try_recv()
                                .unwrap_or_else(|_| io::Error::other("terminal output stopped")));
                        }
                    }
                } else if output.is_finished() {
                    return Err(errors
                        .try_recv()
                        .unwrap_or_else(|_| io::Error::other("terminal output stopped")));
                }
                if let Some(delay) = FRAME_INTERVAL.checked_sub(start.elapsed()) {
                    thread::sleep(delay);
                }
            }
            Ok(())
        })();
        drop(frames);
        let output_failed = finish_output(output, done_rx);
        result?;
        if output_failed {
            return Err(io::Error::other("terminal output worker panicked"));
        }
        Ok(())
    }
}

fn input_loop(
    tx: &mpsc::SyncSender<io::Result<Event>>,
    stop: &AtomicBool,
    mut poll: impl FnMut(Duration) -> io::Result<bool>,
    mut read: impl FnMut() -> io::Result<Event>,
) {
    while !stop.load(Ordering::Relaxed) {
        match poll(FRAME_INTERVAL) {
            Ok(true) => match read() {
                Ok(event) => {
                    if tx.send(Ok(event)).is_err() {
                        break;
                    }
                }
                Err(error) => {
                    let _ = tx.send(Err(error));
                    break;
                }
            },
            Ok(false) => {}
            Err(error) => {
                let _ = tx.send(Err(error));
                break;
            }
        }
    }
}

fn finish_output(output: thread::JoinHandle<()>, done: mpsc::Receiver<()>) -> bool {
    match done.recv_timeout(Duration::from_millis(250)) {
        Ok(()) | Err(mpsc::RecvTimeoutError::Disconnected) => output.join().is_err(),
        Err(mpsc::RecvTimeoutError::Timeout) => false,
    }
}

#[cfg(test)]
#[path = "app_tests.rs"]
mod tests;
