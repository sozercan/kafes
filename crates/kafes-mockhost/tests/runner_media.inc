use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

// A wave confirmation alone does not mean an output device opened.
// The native playout callback is the sole writer of a nonzero target.
static SAW_DEVICE_PERIOD: AtomicBool = AtomicBool::new(false);

static WAVES: Mutex<Vec<(Instant, u64)>> = Mutex::new(Vec::new());

struct AudioTiming;
impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for AudioTiming {
    fn on_event(&self, event: &tracing::Event<'_>, _: tracing_subscriber::layer::Context<S>) {
        struct Delay;
        impl tracing::field::Visit for Delay {
            fn record_debug(&mut self, _: &tracing::field::Field, _: &dyn std::fmt::Debug) {}
            fn record_u64(&mut self, field: &tracing::field::Field, value: u64) {
                if field.name() == "target_ms" && value > 0 {
                    SAW_DEVICE_PERIOD.store(true, Ordering::Relaxed);
                }
                if field.name() == "delay_ms" {
                    WAVES.lock().unwrap().push((Instant::now(), value));
                }
            }
        }
        event.record(&mut Delay);
    }
}

fn timings(label: &str, mut values: Vec<u64>) {
    if values.is_empty() {
        eprintln!("KAFES_LIVE {label} no samples");
        return;
    }
    values.sort_unstable();
    let count = values.len();
    eprintln!(
        "KAFES_LIVE {label} count={count} median={} p95={} max={}",
        values[count / 2],
        values[count * 95 / 100],
        values[count - 1]
    );
}

fn measure_windows_media(session: &Session, events: &Receiver<Event>, screen: &mut Screen) {
    let probe = |screen: &Screen| {
        screen
            .windows
            .values()
            .find(|(window, _)| window.title.starts_with("Kafes media check"))
            .map(|(window, _)| window.id)
    };
    assert!(session.launch(&launch(r"C:\KafesMediaCheck.exe")));
    wait_for(
        events,
        screen,
        "media check",
        Duration::from_secs(45),
        |s| probe(s).is_some_and(|id| s.canvases.contains_key(&id)),
    );
    let id = probe(screen).unwrap();
    session.activate_window(id, true);
    let key = |code| {
        session.key(code, true);
        session.key(code, false);
    };
    for phase in ["idle", "animated"] {
        if phase == "animated" {
            key(2); // D starts the animation.
        }
        let mut elapsed = Vec::new();
        let mut bytes = 0_u64;
        let mut seen = 0;
        let warmup = Instant::now() + Duration::from_millis(800);
        while let Some(wait) = warmup.checked_duration_since(Instant::now()) {
            let Ok(event) = events.recv_timeout(wait) else {
                break;
            };
            if !matches!(event, Event::Pixels { .. }) {
                screen.apply(event);
            }
        }
        WAVES.lock().unwrap().clear();
        let start = Instant::now();
        for trial in 0..40 {
            let sent = Instant::now();
            key(trial % 2); // A draws green and S draws magenta.
            let mut deadline = sent + Duration::from_secs(10);
            let mut matched = false;
            while let Some(wait) = deadline.checked_duration_since(Instant::now()) {
                let Ok(event) = events.recv_timeout(wait) else {
                    break;
                };
                let received = sent.elapsed();
                let Event::Pixels {
                    id: window, bgra, ..
                } = event
                else {
                    screen.apply(event);
                    continue;
                };
                if window != id {
                    continue;
                }
                bytes += bgra.len() as u64;
                seen += 1;
                if matched {
                    continue;
                }
                let marker = bgra
                    .chunks_exact(4)
                    .filter(|p| {
                        if trial % 2 == 0 {
                            p[1] > 175 && p[0] < 80 && p[2] < 80
                        } else {
                            p[1] < 80 && p[0] > 175 && p[2] > 175
                        }
                    })
                    .take(100)
                    .count();
                if marker == 100 {
                    if trial >= 4 {
                        elapsed.push(received.as_micros() as u64);
                    }
                    matched = true;
                    deadline = Instant::now() + Duration::from_millis(100);
                }
            }
            assert!(matched, "missing marker in {phase} trial {trial}");
        }
        let end = Instant::now();
        let waves = std::mem::take(&mut *WAVES.lock().unwrap())
            .into_iter()
            .filter(|p| p.0 >= start && p.0 <= end)
            .collect::<Vec<_>>();
        eprintln!(
            "KAFES_LIVE phase={phase} elapsed_ms={} pixel_payload_bytes={bytes} updates={seen} waves={}",
            (end - start).as_millis(),
            waves.len()
        );
        timings(&format!("{phase} input_to_pixels_us"), elapsed);
        if !SAW_DEVICE_PERIOD.load(Ordering::Relaxed) || waves.len() < 2 {
            eprintln!(
                "KAFES_LIVE {phase} graphics only. No device callback or insufficient wave confirmations."
            );
            continue;
        }
        eprintln!(
            "KAFES_LIVE {phase} first_confirmation_ms={} last_confirmation_ms={}",
            (waves[0].0 - start).as_millis(),
            (waves.last().unwrap().0 - start).as_millis()
        );
        timings(
            &format!("{phase} confirmation_interval_us"),
            waves
                .windows(2)
                .map(|p| (p[1].0 - p[0].0).as_micros() as u64)
                .collect(),
        );
        timings(
            &format!("{phase} rdpsnd_confirmation_delay_ms"),
            waves.iter().map(|p| p.1).collect(),
        );
    }
    eprintln!(
        "KAFES_LIVE device_callback_seen={} acoustic_playback=unmeasured",
        SAW_DEVICE_PERIOD.load(Ordering::Relaxed)
    );
    session.window_command(id, SC_CLOSE.try_into().unwrap());
}
