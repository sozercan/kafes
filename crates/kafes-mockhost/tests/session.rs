//! End to end: the Kafes session core against the mock host, over a real TCP and TLS connection.

use std::collections::BTreeMap;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::{Duration, Instant};

use kafes_core::keymap::CommandKey;
use kafes_core::session::{Cursor, Launch, MoveSize, Session, SessionState, Settings, Sink};
use kafes_core::trust::ServerTrust;
use kafes_core::windows::{Icon, Rect, Window};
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
}

struct ChannelSink(Sender<Event>);

impl Sink for ChannelSink {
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
    fn launch_result(&mut self, program: &str, ok: bool, _: &str) {
        let _ = self.0.send(Event::LaunchResult(program.to_owned(), ok));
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
    launched: Vec<(String, bool)>,
    active: Option<u32>,
    application_ids: BTreeMap<u32, String>,
}

#[derive(Default)]
struct Canvas {
    size: (u32, u32),
    /// `0x00RRGGBB` per pixel; `None` where nothing was painted yet.
    pixels: Vec<Option<u32>>,
}

impl Canvas {
    fn paint(&mut self, content: (u32, u32), region: Rect, bgra: &[u8]) {
        if self.size != content {
            self.size = content;
            self.pixels = vec![None; (content.0 * content.1) as usize];
        }
        assert_eq!(bgra.len(), (region.width * region.height * 4) as usize);
        for (index, pixel) in bgra.chunks_exact(4).enumerate() {
            let x = region.x as u32 + index as u32 % region.width;
            let y = region.y as u32 + index as u32 / region.width;
            assert_eq!(pixel[3], 0xFF, "window pixels are opaque");
            self.pixels[(y * content.0 + x) as usize] =
                Some(u32::from(pixel[2]) << 16 | u32::from(pixel[1]) << 8 | u32::from(pixel[0]));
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
            } => self
                .canvases
                .entry(id)
                .or_default()
                .paint(content, region, &bgra),
            Event::Active(id) => self.active = id,
            Event::ApplicationId(id, application_id) => {
                self.application_ids.insert(id, application_id);
            }
            Event::LaunchResult(program, ok) => self.launched.push((program, ok)),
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
    let deadline = Instant::now() + Duration::from_secs(10);
    while !done(screen) {
        let remaining = deadline.saturating_duration_since(Instant::now());
        match events.recv_timeout(remaining) {
            Ok(event) => screen.apply(event),
            Err(_) => panic!(
                "timed out waiting until {what}; connected: {}, windows: {:?}, launched: {:?}",
                screen.connected,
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

fn start_mock_host() -> u16 {
    let port = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    std::thread::spawn(move || {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        runtime.block_on(async {
            let mut server = kafes_mockhost::build(port).unwrap();
            server.run().await.unwrap();
        });
    });
    let deadline = Instant::now() + Duration::from_secs(10);
    while std::net::TcpStream::connect(("127.0.0.1", port)).is_err() {
        assert!(Instant::now() < deadline, "the mock host did not start");
        std::thread::sleep(Duration::from_millis(20));
    }
    port
}

fn settings(port: u16, server_trust: ServerTrust) -> Settings {
    Settings {
        host: format!("127.0.0.1:{port}"),
        username: "kafes".to_owned(),
        password: "kafes".to_owned(),
        domain: None,
        desktop_width: 1600,
        desktop_height: 1000,
        scale_percent: 100,
        work_area: Rect {
            x: 0,
            y: 0,
            width: 1600,
            height: 1000,
        },
        command_key: CommandKey::Control,
        // The pasteboard needs the main thread, which a test does not run on.
        share_clipboard: false,
        insecure: true,
        server_trust,
    }
}

/// Connects with `server_trust` and returns the trust the session reported, if any, and
/// the state it settled in.
fn connect_with(
    port: u16,
    server_trust: ServerTrust,
) -> (Option<ServerTrust>, SessionState, String) {
    let (sender, events) = channel();
    let _session = Session::start(settings(port, server_trust), None, ChannelSink(sender)).unwrap();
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
    let port = start_mock_host();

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
    // `KAFES_LOG=debug cargo test -- --nocapture` shows both sides of the connection.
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
    let port = start_mock_host();
    let (sender, events) = channel();
    let session = Session::start(
        settings(port, ServerTrust::FirstUse),
        Some(Launch {
            program: r"C:\Windows\System32\notepad.exe".to_owned(),
            arguments: String::new(),
            working_directory: String::new(),
            is_app_user_model_id: false,
        }),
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
    assert!(session.launch(&Launch {
        program: "||calc".to_owned(),
        arguments: String::new(),
        working_directory: String::new(),
        is_app_user_model_id: false,
    }));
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

#[test]
fn closing_a_window_in_the_background_activates_it_first() {
    let port = start_mock_host();
    let (sender, events) = channel();
    let launch = |program: &str| Launch {
        program: program.to_owned(),
        arguments: String::new(),
        working_directory: String::new(),
        is_app_user_model_id: false,
    };
    let session = Session::start(
        settings(port, ServerTrust::FirstUse),
        Some(launch("first.exe")),
        ChannelSink(sender),
    )
    .unwrap();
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
