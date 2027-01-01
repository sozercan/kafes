//! End to end: the Kafes session core against the mock host, over a real TCP and TLS connection.

#![cfg(target_os = "macos")]

use std::collections::BTreeMap;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::time::{Duration, Instant};

use ironrdp_rail::pdu::NotifyEventMessage;
use ironrdp_server::{RdpServerHandle, ServerAutoReconnect};
use kafes_core::keymap::CommandKey;
use kafes_core::notifications::{Message, Notification};
use kafes_core::session::{Cursor, Launch, Mode, MoveSize, Session, SessionState, Settings, Sink};
use kafes_core::trust::ServerTrust;
use kafes_core::windows::{Balloon, Icon, NotifyIcon, Rect, Window};
use kafes_mockhost::layout;

const WS_EX_TOOLWINDOW: u32 = 0x80;
const SC_CLOSE: u16 = 0xF060;

#[derive(Debug)]
enum Event {
    State(SessionState, String),
    Trusted(ServerTrust),
    Upserted(Window, Option<Rect>),
    Deleted(u32),
    Pixels {
        id: u32,
        content: (u32, u32),
        region: Rect,
        bgra: Vec<u8>,
    },
    Active(Option<u32>),
    ApplicationId(u32, String),
    LaunchResult(String, bool),
    NotifyIcon(NotifyIcon),
    NotifyIconDeleted(u32, u32),
    Balloon(Balloon),
    DisplayRequired(bool),
    Helper(Message),
}

struct ChannelSink(Sender<Event>);

impl Sink for ChannelSink {
    fn notification(&mut self, notification: &Notification) {
        let message = Message::Posted(notification.clone());
        let _ = self.0.send(Event::Helper(message));
    }
    fn notification_removed(&mut self, id: u32) {
        let _ = self.0.send(Event::Helper(Message::Removed(id)));
    }
    fn notifications_denied(&mut self) {
        let _ = self.0.send(Event::Helper(Message::Denied));
    }
    fn state(&mut self, state: SessionState, message: &str) {
        let _ = self.0.send(Event::State(state, message.to_owned()));
    }
    fn server_trusted(&mut self, trust: &ServerTrust) {
        let _ = self.0.send(Event::Trusted(trust.clone()));
    }
    fn window_upserted(&mut self, window: &Window, visible: Option<Rect>) {
        let _ = self.0.send(Event::Upserted(window.clone(), visible));
    }
    fn window_deleted(&mut self, id: u32) {
        let _ = self.0.send(Event::Deleted(id));
    }
    fn window_pixels(&mut self, id: u32, content: (u32, u32), region: Rect, bgra: &[u8]) {
        let _ = self.0.send(Event::Pixels {
            id,
            content,
            region,
            bgra: bgra.to_vec(),
        });
    }
    fn window_icon(&mut self, _: u32, _: bool, _: &Icon) {}
    fn active_window(&mut self, id: Option<u32>) {
        let _ = self.0.send(Event::Active(id));
    }
    fn z_order(&mut self, _: &[u32]) {}
    fn cursor(&mut self, _: Cursor<'_>) {}
    fn application_id(&mut self, window_id: u32, application_id: &str) {
        let _ = self
            .0
            .send(Event::ApplicationId(window_id, application_id.to_owned()));
    }
    fn launch_result(&mut self, program: &str, failure: Option<String>) {
        let _ = self
            .0
            .send(Event::LaunchResult(program.to_owned(), failure.is_none()));
    }
    fn notify_icon(&mut self, icon: &NotifyIcon) {
        let _ = self.0.send(Event::NotifyIcon(icon.clone()));
    }
    fn notify_icon_deleted(&mut self, window_id: u32, id: u32) {
        let _ = self.0.send(Event::NotifyIconDeleted(window_id, id));
    }
    fn balloon(&mut self, balloon: &Balloon) {
        let _ = self.0.send(Event::Balloon(balloon.clone()));
    }
    fn display_required(&mut self, required: bool) {
        let _ = self.0.send(Event::DisplayRequired(required));
    }
    // The mock host moves windows itself.
    fn move_size_started(&mut self, _: u32, _: MoveSize) {}
    fn move_size_ended(&mut self, _: u32) {}
}

/// What the app would hold: each window's state and the pixels painted into it.
#[derive(Default)]
struct Screen {
    windows: BTreeMap<u32, (Window, Option<Rect>)>,
    canvases: BTreeMap<u32, Canvas>,
    connected: bool,
    reconnects: usize,
    graphics: bool,
    launched: Vec<(String, bool)>,
    active: Option<u32>,
    application_ids: BTreeMap<u32, String>,
    notify_icons: BTreeMap<(u32, u32), NotifyIcon>,
    balloons: Vec<Balloon>,
    display_required: bool,
    helper: Vec<Message>,
}

#[derive(Default)]
struct Canvas {
    size: (u32, u32),
    last_region: Option<Rect>,
    /// Premultiplied `0xAARRGGBB` per pixel; `None` where nothing was painted yet.
    pixels: Vec<Option<u32>>,
}

impl Canvas {
    fn paint(&mut self, content: (u32, u32), region: Rect, bgra: &[u8]) {
        if self.size != content {
            self.size = content;
            self.pixels = vec![None; (content.0 * content.1) as usize];
        }
        self.last_region = Some(region);
        assert_eq!(bgra.len(), (region.width * region.height * 4) as usize);
        for (index, pixel) in bgra.chunks_exact(4).enumerate() {
            let x = region.x as u32 + index as u32 % region.width;
            let y = region.y as u32 + index as u32 / region.width;
            self.pixels[(y * content.0 + x) as usize] =
                Some(u32::from_le_bytes(pixel.try_into().unwrap()));
        }
    }

    fn at(&self, x: i32, y: i32) -> Option<u32> {
        self.pixels
            .get((y as u32 * self.size.0 + x as u32) as usize)
            .copied()
            .flatten()
    }
}

impl Screen {
    fn apply(&mut self, event: Event) {
        match event {
            Event::State(SessionState::Connected, _) => self.connected = true,
            Event::State(SessionState::Reconnecting, _) => {
                assert!(!self.windows.is_empty(), "windows stay during reconnect");
                // Only pixels painted after the reconnection count from here on.
                self.canvases.clear();
                assert_eq!(self.active, None);
                self.connected = false;
                self.reconnects += 1;
            }
            Event::State(state, message) => panic!("unexpected session state {state:?}: {message}"),
            Event::Trusted(_) => {}
            Event::Upserted(window, visible) => {
                self.windows.insert(window.id, (window, visible));
            }
            Event::Deleted(id) => {
                self.windows.remove(&id);
                self.canvases.remove(&id);
            }
            Event::Pixels {
                id,
                content,
                region,
                bgra,
            } => {
                if !self.graphics {
                    assert!(
                        bgra.chunks_exact(4).all(|pixel| pixel[3] == 255),
                        "bitmap pixels are opaque"
                    );
                }
                self.canvases
                    .entry(id)
                    .or_default()
                    .paint(content, region, &bgra);
            }
            Event::Active(id) => self.active = id,
            Event::ApplicationId(id, application_id) => {
                self.application_ids.insert(id, application_id);
            }
            Event::LaunchResult(program, ok) => self.launched.push((program, ok)),
            Event::NotifyIcon(icon) => {
                self.notify_icons.insert((icon.window_id, icon.id), icon);
            }
            Event::NotifyIconDeleted(window_id, id) => {
                self.notify_icons.remove(&(window_id, id)).unwrap();
            }
            Event::Balloon(balloon) => self.balloons.push(balloon),
            Event::DisplayRequired(required) => self.display_required = required,
            Event::Helper(message) => self.helper.push(message),
        }
    }

    fn pixel(&self, id: u32, x: i32, y: i32) -> Option<u32> {
        self.canvases.get(&id)?.at(x, y)
    }

    /// Whether a window pixel has `color`, give or take what a lossy codec changes.
    fn shows(&self, id: u32, (x, y): (i32, i32), color: u32) -> bool {
        self.pixel(id, x, y).is_some_and(|pixel| {
            (0..3).all(|channel| {
                let shift = channel * 8;
                ((pixel >> shift) & 0xFF).abs_diff((color >> shift) & 0xFF) <= 8
            })
        })
    }
}

/// Applies events until `done` holds, failing after ten seconds.
fn wait_until(
    events: &Receiver<Event>,
    screen: &mut Screen,
    what: &str,
    done: impl Fn(&Screen) -> bool,
) {
    wait_for(events, screen, what, Duration::from_secs(10), done);
}

/// Applies events until `done` holds, failing after `timeout`.
fn wait_for(
    events: &Receiver<Event>,
    screen: &mut Screen,
    what: &str,
    timeout: Duration,
    done: impl Fn(&Screen) -> bool,
) {
    let deadline = Instant::now() + timeout;
    while !done(screen) {
        // What `done` looks at can also change without an event, such as a file.
        let remaining = deadline.saturating_duration_since(Instant::now());
        match events.recv_timeout(remaining.min(Duration::from_millis(250))) {
            Ok(event) => screen.apply(event),
            Err(RecvTimeoutError::Timeout) if !remaining.is_zero() => {}
            Err(_) => panic!(
                "timed out waiting until {what}; connected: {}, active: {:?}, windows: {:?}, launched: {:?}",
                screen.connected,
                screen.active,
                screen
                    .windows
                    .values()
                    .map(|(window, _)| (window.id, &window.title, window.frame))
                    .collect::<Vec<_>>(),
                screen.launched
            ),
        }
    }
}

struct MockHost {
    port: u16,
    handle: RdpServerHandle,
}

impl Drop for MockHost {
    fn drop(&mut self) {
        let _ = self.handle.shutdown("test finished");
    }
}

/// `KAFES_LOG=debug cargo test -- --nocapture` shows both sides of the connection.
fn init_logging() {
    if let Ok(filter) = tracing_subscriber::EnvFilter::try_from_env("KAFES_LOG") {
        use tracing_subscriber::prelude::*;
        let _ = tracing_subscriber::registry()
            .with(filter)
            .with(
                tracing_subscriber::fmt::layer()
                    .with_test_writer()
                    .compact(),
            )
            .try_init();
    }
}

fn start_mock_host(graphics: bool) -> MockHost {
    init_logging();
    let (ready, running) = channel();
    std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        runtime.block_on(async {
            let mut server = if graphics {
                kafes_mockhost::build_with_graphics(0)
            } else {
                kafes_mockhost::build(0)
            }
            .unwrap();
            // IronRDP generates fresh random bits at logon.
            server.set_auto_reconnect_cookie(Some(ServerAutoReconnect {
                logon_id: 1,
                random_bits: [0; 16],
            }));
            let handle = server.handle().clone();
            // Query the bound socket, avoiding a probe connection or a race for a free port.
            let (result, ()) = tokio::join!(server.run(), async {
                let port = handle.local_addr().await.unwrap().unwrap().port();
                ready.send(MockHost { port, handle }).unwrap();
            });
            result.unwrap();
        });
    });
    running
        .recv_timeout(Duration::from_secs(10))
        .expect("the mock host did not start")
}

fn settings(port: u16, program: Option<&str>) -> Settings {
    Settings {
        host: format!("127.0.0.1:{port}"),
        tailcat: None,
        entra: None,
        username: "kafes".to_owned(),
        password: "kafes".to_owned(),
        domain: None,
        desktop_width: 1600,
        desktop_height: 1000,
        scale_percent: 100,
        mode: Mode::Apps {
            work_area: Rect {
                width: 1600,
                height: 1000,
                ..Rect::default()
            },
            launch: program.map(launch),
        },
        command_key: CommandKey::Control,
        // The pasteboard needs the main thread, which a test does not run on.
        clipboard: kafes_core::session::ClipboardMode::Off,
        audio: false,
        remove_echo: false,
        video: false,
        window_pictures: false,
        sharing: Default::default(),
        keyboard_layout: 0,
        insecure: true,
        server_trust: ServerTrust::FirstUse,
    }
}

/// Connects with `server_trust` and returns the trust the session reported, if any, and
/// the state it settled in.
fn connect_with(
    port: u16,
    server_trust: ServerTrust,
) -> (Option<ServerTrust>, SessionState, String) {
    let (sender, events) = channel();
    let mut config = settings(port, None);
    config.server_trust = server_trust;
    let _session = Session::start(config, ChannelSink(sender)).unwrap();
    let mut trusted = None;
    loop {
        match events.recv_timeout(Duration::from_secs(10)) {
            Ok(Event::Trusted(trust)) => trusted = Some(trust),
            Ok(Event::State(state, message)) => return (trusted, state, message),
            Ok(_) => {}
            Err(_) => panic!("timed out waiting for the session to connect or fail"),
        }
    }
}

#[test]
fn server_certificate_is_trusted_on_first_use_and_then_only_that_one() {
    let host = start_mock_host(false);
    let port = host.port;

    // The mock host's self-signed certificate is accepted the first time and reported.
    let (trusted, state, _) = connect_with(port, ServerTrust::FirstUse);
    assert_eq!(state, SessionState::Connected);
    let Some(ServerTrust::Fingerprint(fingerprint)) = trusted else {
        panic!("first use reported {trusted:?}");
    };

    // The remembered fingerprint connects again.
    let (trusted, state, _) = connect_with(port, ServerTrust::Fingerprint(fingerprint.clone()));
    assert_eq!(state, SessionState::Connected);
    assert_eq!(trusted, Some(ServerTrust::Fingerprint(fingerprint.clone())));

    // Another certificate, or one no authority vouches for, ends the session with the
    // fingerprint the server presented.
    let other = ServerTrust::fingerprint(&"0".repeat(64)).unwrap();
    for trust in [other, ServerTrust::Authority] {
        let (trusted, state, message) = connect_with(port, trust.clone());
        assert_eq!(
            (trusted, state),
            (None, SessionState::CertificateRefused),
            "{trust:?}"
        );
        assert_eq!(message, fingerprint, "{trust:?}");
    }
}

fn point(value: i32) -> u16 {
    u16::try_from(value).unwrap()
}

#[test]
fn window_lifecycle_against_the_mock_host() {
    let host = start_mock_host(false);
    let port = host.port;
    let (sender, events) = channel();
    let session = Session::start(
        settings(port, Some(r"C:\Windows\System32\notepad.exe")),
        ChannelSink(sender),
    )
    .unwrap();
    let mut screen = Screen::default();

    // The launched program opens one window, and its pixels arrive.
    wait_until(
        &events,
        &mut screen,
        "the first window is painted and active",
        |screen| {
            screen.windows.len() == 1
                && screen.windows.keys().all(|id| {
                    screen.active == Some(*id)
                        && screen.shows(*id, (10, 10), layout::ACTIVE_TITLE_BAR)
                        && screen.shows(*id, (630, 10), layout::CLOSE_BOX)
                })
        },
    );
    assert!(screen.connected);
    assert_eq!(
        screen.launched,
        [(r"C:\Windows\System32\notepad.exe".to_owned(), true)]
    );
    let (main, visible) = screen.windows.values().next().cloned().unwrap();
    assert!(main.title.contains("notepad.exe"), "title: {}", main.title);
    assert_eq!(main.owner_id, None);
    let frame = Rect {
        x: 120,
        y: 120,
        width: 640,
        height: 420,
    };
    assert_eq!((main.frame, visible), (frame, Some(frame)));

    // Dragging the title bar moves the window on the server, which reports the new frame.
    session.mouse_button(point(frame.x + 50), point(frame.y + 10), 0, true);
    session.mouse_move(point(frame.x + 150), point(frame.y + 110));
    session.mouse_button(point(frame.x + 150), point(frame.y + 110), 0, false);
    wait_until(&events, &mut screen, "the window moved", |screen| {
        screen.windows[&main.id].0.frame.x == 220
    });
    let moved = screen.windows[&main.id].0.frame;
    assert_eq!(
        (moved.x, moved.y, moved.width, moved.height),
        (220, 220, 640, 420)
    );

    // A key press reaches the active window, which draws a square for it.
    let square = (14, layout::TITLE_BAR_HEIGHT + 14);
    assert!(!screen.shows(main.id, square, layout::KEY_SQUARE));
    session.key(0x00, true);
    session.key(0x00, false);
    wait_until(&events, &mut screen, "the key press is drawn", |screen| {
        screen.shows(main.id, square, layout::KEY_SQUARE)
    });

    // A right click opens a popup owned by the window; clicking the popup closes it.
    let (popup_x, popup_y) = (moved.x + 300, moved.y + 200);
    session.mouse_button(point(popup_x), point(popup_y), 2, true);
    session.mouse_button(point(popup_x), point(popup_y), 2, false);
    wait_until(&events, &mut screen, "the popup opened", |screen| {
        screen.windows.len() == 2
    });
    let popup = screen
        .windows
        .values()
        .map(|(window, _)| window.clone())
        .find(|window| window.id != main.id)
        .unwrap();
    assert_eq!(popup.owner_id, Some(main.id));
    assert_ne!(popup.extended_style & WS_EX_TOOLWINDOW, 0);
    assert_eq!((popup.frame.x, popup.frame.y), (popup_x, popup_y));
    assert_eq!(
        screen.active,
        Some(main.id),
        "a popup does not take activation"
    );

    session.mouse_button(point(popup_x + 5), point(popup_y + 5), 0, true);
    session.mouse_button(point(popup_x + 5), point(popup_y + 5), 0, false);
    wait_until(&events, &mut screen, "the popup closed", |screen| {
        screen.windows.len() == 1
    });

    // Typed text goes out as Unicode key presses: two characters, two more squares.
    session.text("é漢");
    let third_square = (14 + 2 * 16, layout::TITLE_BAR_HEIGHT + 14);
    wait_until(&events, &mut screen, "the typed text is drawn", |screen| {
        screen.shows(main.id, third_square, layout::KEY_SQUARE)
    });

    // A resize from the Mac side is applied by the server, which has the last word on the
    // size, and the window is repainted at its new size.
    session.move_window(
        main.id,
        Rect {
            x: 300,
            y: 260,
            width: 800,
            height: 50,
        },
    );
    let resized = Rect {
        x: 300,
        y: 260,
        width: 800,
        height: layout::MIN_SIZE.1,
    };
    wait_until(
        &events,
        &mut screen,
        "the window is resized and repainted",
        |screen| {
            screen.windows[&main.id].0.frame == resized
                && screen.shows(main.id, (790, 10), layout::CLOSE_BOX)
        },
    );

    // The server names the program that owns a window, which is how the app groups
    // windows into Mac apps.
    session.request_application_id(main.id);
    wait_until(
        &events,
        &mut screen,
        "the window's application ID",
        |screen| screen.application_ids.get(&main.id).map(String::as_str) == Some("notepad.exe"),
    );

    // Closing from the Mac side asks the server, which deletes the window.
    session.window_command(main.id, SC_CLOSE.try_into().unwrap());
    wait_until(&events, &mut screen, "the window closed", |screen| {
        screen.windows.is_empty()
    });

    // A second program can be started in the same session.
    assert!(session.launch(&launch("||calc")));
    wait_until(
        &events,
        &mut screen,
        "the second program's window opened",
        |screen| {
            screen
                .windows
                .values()
                .any(|(window, _)| window.title.contains("calc"))
        },
    );

    drop(session);
}

fn launch(program: &str) -> Launch {
    Launch {
        program: program.to_owned(),
        arguments: String::new(),
        working_directory: String::new(),
        is_app_user_model_id: false,
    }
}

#[test]
fn closing_a_window_in_the_background_activates_it_first() {
    let host = start_mock_host(false);
    let port = host.port;
    let (sender, events) = channel();
    let session = Session::start(settings(port, Some("first.exe")), ChannelSink(sender)).unwrap();
    let mut screen = Screen::default();
    wait_until(&events, &mut screen, "the first window opened", |screen| {
        screen.windows.len() == 1
    });
    let first = *screen.windows.keys().next().unwrap();
    assert!(session.launch(&launch("second.exe")));
    wait_until(
        &events,
        &mut screen,
        "the second window opened and took activation",
        |screen| screen.windows.len() == 2 && screen.active.is_some_and(|id| id != first),
    );

    // Windows apps may not ask to save changes from the background, so the window comes
    // to the front before it is asked to close.
    session.window_command(first, SC_CLOSE.try_into().unwrap());
    let mut activated = false;
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        let event = events
            .recv_timeout(remaining)
            .expect("timed out waiting for the window to close");
        match &event {
            Event::Active(Some(id)) if *id == first => activated = true,
            Event::Deleted(id) if *id == first => break,
            _ => {}
        }
        screen.apply(event);
    }
    assert!(activated, "the window was activated before it closed");
    drop(session);
}

#[test]
fn graphics_surfaces_preserve_alpha_and_partial_updates_across_a_reset() {
    let host = start_mock_host(true);
    let (sender, events) = channel();
    let session =
        Session::start(settings(host.port, Some("first.exe")), ChannelSink(sender)).unwrap();
    let mut screen = Screen {
        graphics: true,
        ..Screen::default()
    };
    // A 50% opaque border of RGB (64,64,64) becomes (32,32,32) after premultiplication.
    let border = Some(0x8020_2020);
    wait_until(&events, &mut screen, "per-window alpha", |screen| {
        screen
            .active
            .is_some_and(|id| screen.pixel(id, 0, 0) == border)
    });
    let first = screen.active.unwrap();
    assert_eq!(
        screen.pixel(first, 10, 10),
        Some(0xFF00_0000 | layout::ACTIVE_TITLE_BAR)
    );

    session.key(0x00, true);
    session.key(0x00, false);
    wait_until(
        &events,
        &mut screen,
        "the partial square update",
        |screen| screen.pixel(first, 14, 42) == Some(0xFF00_0000 | layout::KEY_SQUARE),
    );
    assert_eq!(
        screen.canvases[&first].last_region,
        Some(Rect {
            x: 12,
            y: 40,
            width: 12,
            height: 12
        })
    );
    assert_eq!(screen.pixel(first, 0, 0), border);

    // Overlapping windows must have distinct content, even at the same desktop point.
    assert!(session.launch(&launch("second.exe")));
    wait_until(&events, &mut screen, "second surface", |screen| {
        screen
            .active
            .is_some_and(|id| id != first && screen.pixel(id, 0, 0) == border)
    });
    let second = screen.active.unwrap();
    assert_ne!(screen.pixel(first, 50, 50), screen.pixel(second, 10, 10));
    // A resize triggers ResetGraphics. Discard the old second canvas so only new
    // updates can prove that the host recreated both mappings.
    screen.canvases.remove(&second);
    let resized = Rect {
        x: 130,
        y: 150,
        width: 1200,
        height: 720,
    };
    session.move_window(first, resized);
    wait_until(
        &events,
        &mut screen,
        "both surfaces after reset",
        |screen| {
            screen.windows[&first].0.frame == resized
                && screen.pixel(first, 1199, 719) == border
                && screen.pixel(second, 0, 0) == border
        },
    );
    assert_eq!(
        screen.pixel(first, 14, 42),
        Some(0xFF00_0000 | layout::KEY_SQUARE)
    );
    assert_eq!(
        screen.pixel(second, 10, 10),
        Some(0xFF00_0000 | layout::ACTIVE_TITLE_BAR)
    );
}

/// How often the network benchmarks press a key or turn the wheel.
const BENCH_PACE: Duration = Duration::from_millis(100);
const BENCH_STEPS: usize = 400;

/// Connects to the mock host at the address in `variable`, or to a new one on this Mac, and waits
/// for the window of `program`. Dropping the host ends it.
fn connect_benchmark(
    variable: &str,
    graphics: bool,
    program: &str,
) -> (Option<MockHost>, Session, Receiver<Event>, Screen, u32) {
    let host = std::env::var(variable)
        .is_err()
        .then(|| start_mock_host(graphics));
    let mut config = settings(host.as_ref().map_or(0, |host| host.port), Some(program));
    if let Ok(address) = std::env::var(variable) {
        config.host = address;
    }
    let (sender, events) = channel();
    let session = Session::start(config, ChannelSink(sender)).unwrap();
    let mut screen = Screen {
        graphics,
        ..Screen::default()
    };
    let timeout = Duration::from_secs(60);
    wait_for(&events, &mut screen, "a window", timeout, |screen| {
        screen
            .active
            .is_some_and(|id| screen.pixel(id, 10, 10).is_some())
    });
    let id = screen.active.unwrap();
    (host, session, events, screen, id)
}

/// The longest time without a new picture.
fn longest_gap(arrivals: &[Instant]) -> u128 {
    let gaps = arrivals.windows(2).map(|pair| pair[1] - pair[0]);
    gaps.max().unwrap_or_default().as_millis()
}

/// Types at a steady pace and prints how late each key shows. Bitmap mode does not wait for the
/// client between pictures, so this is the delay of the connection alone.
/// `scripts/bench-network.sh` adds delay and packet loss; see `docs/building.md`.
#[test]
#[ignore = "manual benchmark"]
fn measure_typing() {
    let (_host, session, events, mut screen, id) =
        connect_benchmark("KAFES_BENCH_TYPING", false, "notepad.exe");
    let columns = (640 - 24) / 16;
    let start = Instant::now();
    let deadline = start + BENCH_PACE * BENCH_STEPS as u32 + Duration::from_secs(60);
    let (mut sent, mut arrivals) = (Vec::new(), Vec::new());
    while arrivals.len() < BENCH_STEPS {
        let typing = sent.len() < BENCH_STEPS;
        let next = if typing {
            start + BENCH_PACE * sent.len() as u32
        } else {
            deadline
        };
        match events.recv_timeout(next.saturating_duration_since(Instant::now())) {
            Ok(event) => screen.apply(event),
            Err(RecvTimeoutError::Timeout) if typing => {
                sent.push(Instant::now());
                session.text("a");
            }
            Err(error) => panic!("only {} keys came back: {error}", arrivals.len()),
        }
        while arrivals.len() < sent.len() {
            let index = arrivals.len() as i32;
            let square = (14 + 16 * (index % columns), 42 + 16 * (index / columns));
            if !screen.shows(id, square, layout::KEY_SQUARE) {
                break;
            }
            arrivals.push(Instant::now());
        }
    }
    let mut delays: Vec<_> = arrivals
        .iter()
        .zip(&sent)
        .map(|(arrival, sent)| (*arrival - *sent).as_millis())
        .collect();
    delays.sort_unstable();
    let percentile = |percent: usize| delays[(delays.len() - 1) * percent / 100];
    println!(
        "NETWORK typing: p50 {} ms, p95 {} ms, p99 {} ms, longest gap {} ms",
        percentile(50),
        percentile(95),
        percentile(99),
        longest_gap(&arrivals)
    );
}

/// Redraws a small window at a steady pace, 96 KB each time, and prints how many pictures arrive.
/// As in Windows, the mock host skips pictures while the client is behind.
#[test]
#[ignore = "manual benchmark; needs KAFES_BENCH_ALPHA=opaque"]
fn measure_scrolling() {
    let (_host, session, events, mut screen, id) =
        connect_benchmark("KAFES_BENCH_SCROLLING", true, "redraw.exe");
    let (width, height) = layout::MIN_SIZE;
    session.move_window(
        id,
        Rect {
            x: 120,
            y: 120,
            width,
            height,
        },
    );
    let timeout = Duration::from_secs(60);
    wait_for(&events, &mut screen, "a small window", timeout, |screen| {
        screen.canvases.get(&id).is_some_and(|canvas| {
            canvas.size == (width, height) && canvas.pixels.iter().all(Option::is_some)
        })
    });
    let start = Instant::now();
    let mut arrivals = vec![start];
    let mut turns = 0;
    while turns < BENCH_STEPS {
        let next = start + BENCH_PACE * turns as u32;
        match events.recv_timeout(next.saturating_duration_since(Instant::now())) {
            Ok(event) => {
                if let Event::Pixels { region, .. } = &event
                    && (region.width, region.height) == (width, height)
                {
                    arrivals.push(Instant::now());
                }
                screen.apply(event);
            }
            Err(RecvTimeoutError::Timeout) => {
                turns += 1;
                session.mouse_wheel(true, -120);
            }
            Err(error) => panic!("the session ended: {error}"),
        }
    }
    assert!(arrivals.len() > 1, "KAFES_BENCH_ALPHA=opaque is not set");
    let pictures = arrivals.len() - 1;
    arrivals.push(Instant::now());
    println!(
        "NETWORK scrolling: {:.1} of 10 pictures per second, longest gap {} ms",
        pictures as f64 / start.elapsed().as_secs_f64(),
        longest_gap(&arrivals)
    );
}

/// The bar's size follows the display, so no single size may identify it.
#[test]
fn the_snap_bar_never_shows_whatever_the_display() {
    const WS_EX_TOPMOST: u32 = 0x8;
    let host = start_mock_host(false);
    let (sender, events) = channel();
    let session =
        Session::start(settings(host.port, Some("first.exe")), ChannelSink(sender)).unwrap();
    let mut screen = Screen::default();
    wait_until(&events, &mut screen, "the first window", |screen| {
        screen.active.is_some()
    });
    let areas = [
        None,
        Some((0, 33, 1512, 879)),
        Some((106, 50, 1400, 900)),
        Some((0, 25, 1600, 600)),
    ];
    for area in areas {
        if let Some((x, y, width, height)) = area {
            session.set_work_area(Rect {
                x,
                y,
                width,
                height,
            });
        }
        let before = screen.windows.len();
        assert!(session.launch(&launch("snapbar.exe")));
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let event = events
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .expect("timed out waiting for the Snap bar");
            let mut lowered = false;
            if let Event::Upserted(window, visible) = &event
                && window.title.is_empty()
            {
                assert_eq!(*visible, None, "{area:?}");
                lowered = window.extended_style & WS_EX_TOPMOST == 0;
            }
            screen.apply(event);
            if lowered {
                break;
            }
        }
        assert_eq!(screen.windows.len(), before + 1);
    }
}

#[test]
fn windows_stay_when_the_desktop_grows() {
    for graphics in [false, true] {
        let host = start_mock_host(graphics);
        let (sender, events) = channel();
        let session = Session::start(
            settings(host.port, Some("displays.exe")),
            ChannelSink(sender),
        )
        .unwrap();
        let mut screen = Screen {
            graphics,
            ..Screen::default()
        };
        wait_until(&events, &mut screen, "the first window", |screen| {
            screen.active.is_some()
        });
        let id = screen.active.unwrap();
        let frame = Rect {
            x: 1500,
            y: 100,
            width: 640,
            height: 400,
        };
        session.move_window(id, frame);
        wait_until(&events, &mut screen, "a window half outside", |screen| {
            screen.windows[&id].1.is_some_and(|part| part.width == 100)
        });

        screen.canvases.clear();
        assert!(session.resize_desktop(3000, 1200, 100));
        wait_until(&events, &mut screen, "the whole window", |screen| {
            screen.windows[&id].1 == Some(frame) && screen.pixel(id, 620, 200).is_some()
        });
        assert_eq!(screen.windows[&id].0.frame, frame);
        assert!(screen.connected);
        assert_eq!(screen.reconnects, 0);
    }
}

#[test]
fn reconnect_recreates_the_same_window_without_relaunching() {
    let host = start_mock_host(true);
    exercise_reconnect(&host, settings(host.port, Some("resume.exe")));
}

#[test]
#[ignore = "requires the bundled helper and a Tailcat CLI with its local test relay"]
fn tailcat_reconnect() {
    use std::io::{BufRead as _, BufReader};
    use std::process::{Child, Command, Stdio};

    struct Server(Child);
    impl Drop for Server {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    let host = start_mock_host(true);
    let helper = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../build/Kafes.app/Contents/Helpers/KafesTailcat");
    let client = Command::new(&helper).arg("generate").output().unwrap();
    assert!(client.status.success());
    let identity: serde_json::Value = serde_json::from_slice(&client.stdout).unwrap();
    let key = identity["public_key"].as_str().unwrap();
    let mut server = Server(
        Command::new(std::env::var_os("KAFES_TEST_TAILCAT").unwrap())
            .env("TS_DEBUG_TAILCAT_LOCAL_DERP", "1")
            .args(["--json", "serve", "--key=new"])
            .arg(format!("--allow={key}"))
            .arg(host.port.to_string())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let mut line = String::new();
    BufReader::new(server.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let info: serde_json::Value = serde_json::from_str(&line).unwrap();
    let address = info["listenAddr"].as_str().unwrap();
    let mut config = settings(host.port, Some("resume.exe"));
    // Neither attempt can succeed by dialing the logical name directly.
    config.host = format!("pc.invalid:{}", host.port);
    config.tailcat = Some(kafes_core::tailcat::Tunnel {
        pairing: false,
        helper,
        input: format!("{address}\n{identity}\n"),
    });
    exercise_reconnect(&host, config);

    // The mock host takes one connection at a time, so this one waits for the end of the tunnel.
    let (sender, events) = channel();
    let _session = Session::start(settings(host.port, None), ChannelSink(sender)).unwrap();
    wait_until(
        &events,
        &mut Screen::default(),
        "the PC to be free again",
        |screen| screen.connected,
    );
}

/// Real Windows through a real Tailcat server, as the `real-windows` workflow sets up.
#[test]
#[ignore = "requires a Windows host serving Remote Desktop through Tailcat"]
fn real_windows_starts_notepad_through_tailcat() {
    init_logging();
    let var = |name: &str| std::env::var(name).unwrap_or_else(|_| panic!("{name} is not set"));
    let helper = std::path::PathBuf::from(var("KAFES_TEST_TAILCAT_HELPER"))
        .canonicalize()
        .unwrap();
    let identity: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(var("KAFES_TEST_TAILCAT_IDENTITY")).unwrap())
            .unwrap();
    let mut config = settings(3389, Some("notepad.exe"));
    // The tunnel carries the connection. TLS and NLA still use the PC's own name.
    config.host = var("KAFES_TEST_WINDOWS_HOST");
    config.username = var("KAFES_TEST_WINDOWS_USER");
    config.password = var("KAFES_TEST_WINDOWS_PASSWORD");
    config.insecure = false;
    config.tailcat = Some(kafes_core::tailcat::Tunnel {
        pairing: true,
        helper,
        input: format!("{}\n{identity}\n", var("KAFES_TEST_TAILCAT_ADDRESS")),
    });
    let files = std::env::temp_dir().join(format!("kafes-files-{}", std::process::id()));
    std::fs::create_dir_all(files.join("one")).unwrap();
    config.sharing.files = Some(files.to_str().unwrap().to_owned());
    config.sharing.notifications = true;

    let (sender, events) = channel();
    let start = Instant::now();
    let session = Session::start(config.clone(), ChannelSink(sender)).unwrap();
    let mut screen = Screen {
        graphics: true,
        ..Screen::default()
    };
    let notepad = |screen: &Screen| {
        screen
            .windows
            .values()
            .find(|(window, _)| window.title.contains("Notepad"))
            .map(|(window, _)| window.id)
    };
    wait_for(
        &events,
        &mut screen,
        "an active Notepad window",
        Duration::from_secs(180),
        |screen| {
            screen.connected
                && notepad(screen).is_some_and(|id| {
                    screen.active == Some(id) && screen.canvases.contains_key(&id)
                })
        },
    );
    let active = start.elapsed();
    let id = notepad(&screen).unwrap();
    // A new window starts with the cached desktop behind it. Only a change larger
    // than a blinking caret shows that Notepad's own graphics arrive.
    let before = &screen.canvases[&id];
    let (size, before) = (before.size, before.pixels.clone());
    let typing = Instant::now();
    session.text("Kafes on real Windows");
    wait_for(
        &events,
        &mut screen,
        "Notepad to repaint after typing",
        Duration::from_secs(60),
        |screen| {
            screen.canvases.get(&id).is_some_and(|canvas| {
                canvas.size == size
                    && before
                        .iter()
                        .zip(&canvas.pixels)
                        .filter(|(before, after)| differ(**before, **after))
                        .count()
                        >= 200
            })
        },
    );
    eprintln!(
        "Real Windows: session start to active Notepad canvas {active:?}, text to observed repaint {:?}",
        typing.elapsed()
    );

    // Mac files reach a named program and the Windows default for their type, and back.
    for (program, name) in [
        ("notepad.exe", "Kafes named.txt"),
        ("explorer.exe", "Kafes default.txt"),
    ] {
        let file = files.join("one").join(name);
        std::fs::write(&file, "from the Mac").unwrap();
        assert!(session.launch(&Launch {
            arguments: format!("\"\\\\tsclient\\Kafes\\one\\{name}\""),
            ..launch(program)
        }));
        let stem = name.trim_end_matches(".txt");
        let opened = |screen: &Screen| {
            let mut windows = screen.windows.values();
            windows
                .find(|(window, _)| window.title.contains(stem))
                .map(|(window, _)| window.id)
        };
        let timeout = Duration::from_secs(120);
        wait_for(
            &events,
            &mut screen,
            &format!("{name} in a window"),
            timeout,
            |screen| opened(screen).is_some(),
        );
        // Windows may leave a new program behind the window in use. A click brings it forward.
        let id = opened(&screen).unwrap();
        session.activate_window(id, true);
        wait_for(
            &events,
            &mut screen,
            &format!("{name} in an active window"),
            timeout,
            |screen| screen.active == Some(id),
        );
        session.text("Windows, ");
        // Control and S by their Mac key codes.
        for (code, pressed) in [(0x3B, true), (0x01, true), (0x01, false), (0x3B, false)] {
            session.key(code, pressed);
        }
        wait_for(
            &events,
            &mut screen,
            &format!("{name} saved to the Mac"),
            Duration::from_secs(60),
            |_| {
                std::fs::read_to_string(&file)
                    .is_ok_and(|text| text.contains("Windows, from the Mac"))
                    && !is_being_written(&file)
            },
        );
    }
    exercise_real_helper(&session, &events, &mut screen, &files);
    exercise_real_notifications(&session, &events, &mut screen, &files);
    exercise_real_display_request(&session, &events, &mut screen);
    exercise_real_tray(&session, &events, &mut screen);
    drop(session);
    exercise_real_sign_out(&config, &files);
    std::fs::remove_dir_all(files).unwrap();
}

#[test]
fn notifications_of_windows_apps_arrive_only_when_wanted() {
    let host = start_mock_host(true);
    for wanted in [true, false] {
        let (sender, events) = channel();
        let mut config = settings(host.port, Some("notes.exe"));
        config.sharing.notifications = wanted;
        let _session = Session::start(config, ChannelSink(sender)).unwrap();
        let mut screen = Screen {
            graphics: true,
            ..Screen::default()
        };
        wait_until(
            &events,
            &mut screen,
            "a window and a notification",
            |screen| screen.active.is_some() && (!wanted || screen.helper.len() == 2),
        );
        if !wanted {
            assert!(screen.helper.is_empty());
            continue;
        }
        assert_eq!(screen.helper[0], Message::Removed(1));
        let Message::Posted(notification) = &screen.helper[1] else {
            panic!("{:?}", screen.helper[1]);
        };
        assert_eq!((notification.id, &*notification.title), (2, "Hello"));
        assert_eq!(notification.app_id, "Mock.App");
        assert_eq!(notification.body.len(), 2000);
    }
}

/// Starts a command of the helper as the apps do, and returns its answer.
fn ask_helper(
    session: &Session,
    events: &Receiver<Event>,
    screen: &mut Screen,
    files: &std::path::Path,
    command: &str,
    rest: &str,
) -> String {
    let file = files.join(format!("{command}.txt"));
    let _ = std::fs::remove_file(&file);
    assert!(session.launch(&Launch {
        arguments: format!("{command} \\\\tsclient\\Kafes\\{command}.txt {rest}"),
        ..launch("C:\\Program Files\\Kafes Helper\\KafesHelper.exe")
    }));
    let started = Instant::now();
    wait_for(
        events,
        screen,
        &format!("the helper to answer {command}"),
        Duration::from_secs(120),
        |_| std::fs::read(&file).is_ok_and(|answer| !answer.is_empty()) && !is_being_written(&file),
    );
    let answer = std::fs::read_to_string(&file).unwrap();
    println!(
        "The helper answered {command} with {} bytes after {:?}",
        answer.len(),
        started.elapsed()
    );
    answer
}

/// What the apps ask the installed helper, in a session of Remote Desktop.
fn exercise_real_helper(
    session: &Session,
    events: &Receiver<Event>,
    screen: &mut Screen,
    files: &std::path::Path,
) {
    let apps = ask_helper(session, events, screen, files, "apps", "large");
    assert!(
        apps.contains("\"AppID\":\"Microsoft.Windows.Explorer\""),
        "{apps:.500}"
    );
    assert!(apps.contains("\"Icon\":\"iVBORw0KGgo"), "{apps:.500}");
    let sessions = ask_helper(session, events, screen, files, "sessions", "");
    assert!(sessions.starts_with("OK"), "{sessions}");
}

/// Leaves a session with the whole desktop, and signs out of it from one for apps.
fn exercise_real_sign_out(config: &Settings, files: &std::path::Path) {
    let connect = |config: Settings, description: &str| {
        let (sender, events) = channel();
        let session = Session::start(config, ChannelSink(sender)).unwrap();
        let mut screen = Screen {
            graphics: true,
            ..Screen::default()
        };
        let timeout = Duration::from_secs(180);
        wait_for(&events, &mut screen, description, timeout, |screen| {
            screen.connected && !screen.canvases.is_empty()
        });
        (session, events, screen)
    };
    let desktop = Settings {
        mode: Mode::Desktop,
        ..config.clone()
    };
    let (session, ..) = connect(desktop, "the whole desktop");
    std::thread::sleep(Duration::from_secs(15));
    drop(session);

    let (session, events, mut screen) = connect(config.clone(), "the apps again");
    let mut ask = |command: &str, rest: &str| {
        ask_helper(&session, &events, &mut screen, files, command, rest)
    };
    let others = |answer: &str| -> Vec<String> {
        answer
            .split(' ')
            .filter(|word| word.parse::<u32>().is_ok())
            .map(str::to_owned)
            .collect()
    };
    // This can start before Windows has the folder of the Mac again.
    let found = others(&ask("sessions", ""));
    assert_eq!(found.len(), 1, "only the one with the desktop");
    // These are the session in use, those of Windows and of other people, and nobody's.
    let wrong: Vec<String> = (0..200)
        .map(|id: u32| id.to_string())
        .filter(|id| !found.contains(id))
        .collect();
    assert_eq!(others(&ask("sign-out", &wrong.join(" "))), found);
    assert!(others(&ask("sign-out", &found[0])).is_empty());
    assert!(others(&ask("sessions", "")).is_empty());
}

/// Lets the helper see notifications, as the user does in the settings of Windows, and posts
/// one from another program.
fn exercise_real_notifications(
    session: &Session,
    events: &Receiver<Event>,
    screen: &mut Screen,
    files: &std::path::Path,
) {
    const SCRIPT: &str = "$key = 'HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\userNotificationListener'; \
        [void](New-Item -Force $key); Set-ItemProperty $key Value Allow; \
        Set-Content '\\\\tsclient\\Kafes\\allowed.txt' OK; \
        while (-not (Test-Path '\\\\tsclient\\Kafes\\started.txt')) { Start-Sleep 1 }; \
        Start-Sleep 5; \
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]; \
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]; \
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument; \
        $xml.LoadXml('<toast><visual><binding template=''ToastGeneric''><text>Kafes toast</text><text>First</text><text>Second</text></binding></visual></toast>'); \
        $app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WindowsPowerShell\\v1.0\\powershell.exe'; \
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($app).Show((New-Object Windows.UI.Notifications.ToastNotification $xml)); \
        Start-Sleep 10; \
        [Windows.UI.Notifications.ToastNotificationManager]::History.Clear($app); \
        Start-Sleep 5; \
        $process = Get-Process KafesHelper -ErrorAction SilentlyContinue; \
        $state = if ($process) { 'used ' + $process.TotalProcessorTime.TotalMilliseconds + ' ms' } else { 'is gone' }; \
        Set-Content '\\\\tsclient\\Kafes\\helper.txt' $state";
    assert!(session.launch(&Launch {
        arguments: format!("-NoProfile -WindowStyle Hidden -Command \"{SCRIPT}\""),
        ..launch("powershell.exe")
    }));
    let timeout = Duration::from_secs(120);
    let has_line = |name: &str| {
        let file = files.join(name);
        move || std::fs::read_to_string(&file).is_ok_and(|text| text.ends_with('\n'))
    };
    let allowed = has_line("allowed.txt");
    wait_for(events, screen, "the permission", timeout, |_| allowed());
    let answer = ask_helper(
        session,
        events,
        screen,
        files,
        "notifications",
        "4000000000",
    );
    assert_eq!(answer, "OK");
    std::fs::write(files.join("started.txt"), "").unwrap();
    let posted = |screen: &Screen| {
        screen.helper.iter().find_map(|message| match message {
            Message::Posted(notification) if notification.title == "Kafes toast" => {
                Some(notification.clone())
            }
            _ => None,
        })
    };
    let ended = has_line("helper.txt");
    wait_for(
        events,
        screen,
        "the helper to end its test",
        timeout,
        |_| ended(),
    );
    let state = std::fs::read_to_string(files.join("helper.txt")).unwrap();
    println!("The helper {}", state.trim());
    let Some(notification) = posted(screen) else {
        panic!("no notification, only {:?}, {state}", screen.helper);
    };
    println!("{notification:?}");
    assert_eq!(notification.body, "First\nSecond");
    assert!(notification.app_id.ends_with("powershell.exe"));
    assert!(screen.helper.contains(&Message::Removed(notification.id)));
    // One from an earlier connection that is gone by now.
    assert!(screen.helper.contains(&Message::Removed(4_000_000_000)));
}

#[test]
fn a_tray_icon_reports_its_clicks_and_returns_after_a_reconnection() {
    let host = start_mock_host(true);
    let (sender, events) = channel();
    let session =
        Session::start(settings(host.port, Some("tray.exe")), ChannelSink(sender)).unwrap();
    let mut screen = Screen {
        graphics: true,
        ..Screen::default()
    };
    let tooltip = |screen: &Screen| {
        screen
            .notify_icons
            .values()
            .next()
            .map(|i| i.tooltip.clone())
    };
    wait_until(
        &events,
        &mut screen,
        "a tray icon and its balloon",
        |screen| tooltip(screen).as_deref() == Some("tray.exe") && !screen.balloons.is_empty(),
    );
    assert!(screen.windows.is_empty());
    assert_eq!(screen.balloons[0].title, "Mock host");
    let icon = screen.notify_icons.values().next().unwrap().clone();
    assert_eq!(icon.version, 4);
    assert_eq!(icon.icon.unwrap().rgba[..4], [0x26, 0x62, 0xD9, 0xFF]);
    session.mouse_move(300, 10);
    session.notify_event(icon.window_id, icon.id, NotifyEventMessage::ContextMenu);
    let clicked = Some("ContextMenu at 300,10");
    wait_until(&events, &mut screen, "the click to arrive", |screen| {
        tooltip(screen).as_deref() == clicked
    });

    assert!(session.launch(&launch("resume.exe")));
    wait_until(&events, &mut screen, "a window", |screen| {
        !screen.windows.is_empty()
    });
    host.handle.quit("interrupt transport").unwrap();
    wait_until(&events, &mut screen, "the icon gone", |screen| {
        screen.reconnects > 0 && screen.notify_icons.is_empty()
    });
    wait_until(&events, &mut screen, "the icon restored", |screen| {
        screen.connected && tooltip(screen).as_deref() == clicked
    });
    assert_eq!(screen.balloons.len(), 1);
}

/// Keeps the display on for a while, as a video does.
fn exercise_real_display_request(session: &Session, events: &Receiver<Event>, screen: &mut Screen) {
    // ES_CONTINUOUS | ES_DISPLAY_REQUIRED. Windows drops the request when the program ends.
    const SCRIPT: &str = "$power = Add-Type -PassThru -Name Power -MemberDefinition \
            '[DllImport(\\\"kernel32\\\")] public static extern uint SetThreadExecutionState(uint state);'; \
        $power::SetThreadExecutionState(2147483650); \
        Start-Sleep 5";
    assert!(session.launch(&Launch {
        arguments: format!("-NoProfile -WindowStyle Hidden -Command \"{SCRIPT}\""),
        ..launch("powershell.exe")
    }));
    let timeout = Duration::from_secs(120);
    for required in [true, false] {
        wait_for(events, screen, "the display request", timeout, |screen| {
            screen.display_required == required
        });
    }
}

/// Shows an icon and a balloon from a program of its own, and clicks the icon.
fn exercise_real_tray(session: &Session, events: &Receiver<Event>, screen: &mut Screen) {
    const SCRIPT: &str = "Add-Type -AssemblyName System.Windows.Forms, System.Drawing; \
        $icon = New-Object Windows.Forms.NotifyIcon; \
        $icon.Icon = [Drawing.SystemIcons]::Information; \
        $icon.Text = 'Kafes tray'; \
        $icon.add_MouseClick({ param($from, $event) $icon.Text = 'Kafes got ' + $event.Button }); \
        $icon.Visible = $true; \
        $icon.ShowBalloonTip(10000, 'Kafes balloon', 'From Windows', 'Info'); \
        $end = New-Object Windows.Forms.Timer; \
        $end.Interval = 600000; \
        $end.add_Tick({ $icon.Dispose(); [Windows.Forms.Application]::Exit() }); \
        $end.Start(); \
        [Windows.Forms.Application]::Run()";
    assert!(session.launch(&Launch {
        arguments: format!("-NoProfile -WindowStyle Hidden -Command \"{SCRIPT}\""),
        ..launch("powershell.exe")
    }));
    let icon = |screen: &Screen, tooltip: &str| {
        let mut icons = screen.notify_icons.values();
        icons.find(|icon| icon.tooltip == tooltip).cloned()
    };
    let timeout = Duration::from_secs(120);
    wait_for(
        events,
        screen,
        "a tray icon and its balloon",
        timeout,
        |s| {
            icon(s, "Kafes tray").is_some_and(|icon| icon.icon.is_some())
                && s.balloons
                    .iter()
                    .any(|balloon| balloon.title == "Kafes balloon")
        },
    );
    let shown = icon(screen, "Kafes tray").unwrap();
    for (button, down, up) in [
        (
            "Left",
            NotifyEventMessage::LeftButtonDown,
            NotifyEventMessage::LeftButtonUp,
        ),
        (
            "Right",
            NotifyEventMessage::RightButtonDown,
            NotifyEventMessage::RightButtonUp,
        ),
    ] {
        session.notify_event(shown.window_id, shown.id, down);
        session.notify_event(shown.window_id, shown.id, up);
        wait_for(events, screen, "the click to arrive", timeout, |s| {
            s.notify_icons
                .get(&(shown.window_id, shown.id))
                .is_some_and(|icon| icon.tooltip == format!("Kafes got {button}"))
        });
    }
}

/// Whether Windows has yet to close a file it wrote to.
fn is_being_written(file: &std::path::Path) -> bool {
    let names = std::process::Command::new("xattr").arg(file).output();
    String::from_utf8_lossy(&names.unwrap().stdout).contains("dev.kafes.writing")
}

/// Whether two pixels differ by more than a lossy codec or font smoothing would.
fn differ(before: Option<u32>, after: Option<u32>) -> bool {
    match (before, after) {
        (Some(before), Some(after)) => (0..3).any(|channel| {
            let shift = channel * 8;
            ((before >> shift) & 0xFF).abs_diff((after >> shift) & 0xFF) > 48
        }),
        (before, after) => before.is_some() != after.is_some(),
    }
}

fn exercise_reconnect(host: &MockHost, config: Settings) {
    let (sender, events) = channel();
    let session = Session::start(config, ChannelSink(sender)).unwrap();
    let mut screen = Screen {
        graphics: true,
        ..Screen::default()
    };
    wait_until(&events, &mut screen, "first connection", |screen| {
        screen
            .active
            .is_some_and(|id| screen.pixel(id, 0, 0) == Some(0x8020_2020))
    });
    let id = screen.active.unwrap();
    session.text("a");
    wait_until(&events, &mut screen, "known window contents", |screen| {
        screen.shows(id, (14, 42), layout::KEY_SQUARE)
    });
    host.handle.quit("interrupt transport").unwrap();
    wait_until(&events, &mut screen, "the same window restored", |screen| {
        screen.reconnects > 0
            && screen.connected
            && screen.active == Some(id)
            && screen.shows(id, (14, 42), layout::KEY_SQUARE)
            && screen.pixel(id, 0, 0) == Some(0x8020_2020)
    });
    assert_eq!(screen.windows.len(), 1);
    assert_eq!(screen.launched, [("resume.exe".into(), true)]);
    session.text("b");
    wait_until(&events, &mut screen, "input after reconnect", |screen| {
        screen.shows(id, (30, 42), layout::KEY_SQUARE)
    });
}
