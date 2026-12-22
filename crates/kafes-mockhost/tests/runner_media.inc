use std::sync::{Arc, Mutex};

#[derive(Clone, Default)]
struct AudioTiming(Arc<Mutex<AudioStats>>);

#[derive(Clone, Default)]
struct AudioStats {
    callback_seen: bool,
    warmed_up: bool,
    skipped_frames: u64,
    underruns: u64,
    dropped_samples: u64,
    waves: Vec<(Instant, u64)>,
}

fn audio_event(meta: &tracing::Metadata<'_>) -> bool {
    let field = |name: &str| meta.fields().field(name).is_some();
    match meta.target() {
        "ironrdp_rdpsnd::client" => field("delay_ms"),
        "ironrdp_rdpsnd_native::cpal" => {
            (field("target_ms") && field("skipped_frames") && field("underruns"))
                || field("dropped_samples")
                || field("latency")
        }
        _ => false,
    }
}

impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for AudioTiming {
    fn on_event(&self, event: &tracing::Event<'_>, _: tracing_subscriber::layer::Context<S>) {
        let mut stats = self.0.lock().unwrap();
        // A newly queued stream has to prove that its own device callback ran.
        if event.metadata().fields().field("latency").is_some() {
            stats.callback_seen = false;
        }
        event.record(&mut *stats);
        if stats.callback_seen && !stats.warmed_up {
            // The worker reports losses in batches. End warmup exactly at the first
            // callback report so that none of its interval straddles the baseline.
            *stats = AudioStats {
                callback_seen: true,
                warmed_up: true,
                ..AudioStats::default()
            };
        }
    }
}

impl tracing::field::Visit for AudioStats {
    fn record_debug(&mut self, _: &tracing::field::Field, _: &dyn std::fmt::Debug) {}

    fn record_u64(&mut self, field: &tracing::field::Field, value: u64) {
        // The device thread reports deltas only when the counters or target change.
        match field.name() {
            "target_ms" => self.callback_seen |= value != 0,
            "skipped_frames" => self.skipped_frames += value,
            "underruns" => self.underruns += value,
            "dropped_samples" => self.dropped_samples += value,
            "delay_ms" => self.waves.push((Instant::now(), value)),
            _ => {}
        }
    }
}

impl AudioStats {
    fn continuous(&self, start: Instant, end: Instant) -> bool {
        // The looping tone normally yields five confirmations per second. Bound
        // the gaps at both ends as well as between waves, allowing for jitter.
        let max_gap = Duration::from_secs(1);
        self.callback_seen
            && self.skipped_frames == 0
            && self.underruns == 0
            && self.dropped_samples == 0
            && self.waves.len() >= 10
            && self.waves[0].0 - start <= max_gap
            && end - self.waves.last().unwrap().0 <= max_gap
            && self.waves.windows(2).all(|w| w[1].0 - w[0].0 <= max_gap)
    }
}

#[test]
fn media_check_requires_callback_sustained_waves_and_no_losses() {
    use tracing_subscriber::prelude::*;
    let audio = AudioTiming::default();
    let subscriber = tracing_subscriber::registry().with(
        audio
            .clone()
            .with_filter(tracing_subscriber::filter::filter_fn(audio_event)),
    );
    tracing::subscriber::with_default(subscriber, || {
        let start = Instant::now();
        let duration = Duration::from_secs(6);
        let end = start + duration;
        let passes = || audio.0.lock().unwrap().continuous(start, end);
        let confirm = || tracing::trace!(target: "ironrdp_rdpsnd::client", delay_ms = 200_u16);
        let report = |skipped_frames: u64, underruns: u64| {
            tracing::debug!(target: "ironrdp_rdpsnd_native::cpal", target_ms = 60_u64, skipped_frames, underruns);
        };
        report(1, 1); // Warmup interval
        for _ in 0..9 {
            confirm();
        }
        assert!(!passes());
        confirm();
        assert!(!passes(), "one short burst");
        // Model a full phase without sleeping.
        for (index, wave) in audio.0.lock().unwrap().waves.iter_mut().enumerate() {
            wave.0 = start + Duration::from_millis(600 * index as u64);
        }
        assert!(passes());
        let clean = audio.0.lock().unwrap().clone();
        audio.0.lock().unwrap().waves[5].0 = start + Duration::from_millis(2400);
        assert!(!passes(), "interrupted tone");
        *audio.0.lock().unwrap() = clean.clone();
        assert!(!clean.continuous(start, end + duration), "missing tail");
        assert!(!clean.continuous(start - duration, end), "missing start");
        tracing::debug!(target: "ironrdp_rdpsnd_native::cpal", latency = ?duration);
        assert!(!passes(), "new stream without a callback");
        report(0, 0);
        assert!(passes());
        report(1, 0);
        assert!(!passes(), "skipped frames");
        *audio.0.lock().unwrap() = clean.clone();
        report(0, 1);
        assert!(!passes(), "underrun");
        *audio.0.lock().unwrap() = clean;
        tracing::warn!(target: "ironrdp_rdpsnd_native::cpal", dropped_samples = 1_usize);
        assert!(!passes(), "queue overflow");
    });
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

fn measure_windows_media(
    session: &Session,
    events: &Receiver<Event>,
    screen: &mut Screen,
    audio: &AudioTiming,
) {
    *audio.0.lock().unwrap() = AudioStats::default();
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
    let drain = |screen: &mut Screen| {
        let deadline = Instant::now() + Duration::from_millis(800);
        while let Some(wait) = deadline.checked_duration_since(Instant::now()) {
            let Ok(event) = events.recv_timeout(wait) else {
                break;
            };
            if !matches!(event, Event::Pixels { .. }) {
                screen.apply(event);
            }
        }
    };
    let ready_by = Instant::now() + Duration::from_secs(10);
    while !audio.0.lock().unwrap().callback_seen {
        assert!(
            Instant::now() < ready_by,
            "no playback device callback for the tone"
        );
        drain(screen);
    }
    for phase in ["idle", "animated"] {
        if phase == "animated" {
            key(2); // D starts the animation.
            drain(screen);
        }
        let mut elapsed = Vec::new();
        let mut bytes = 0_u64;
        let mut seen = 0;
        audio.0.lock().unwrap().waves.clear();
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
        if phase == "animated" {
            // The wave timing window ends here. Keep the tone running for 800 ms
            // to collect the 500 ms interval containing the last trial. Any loss
            // reported while the tone is still playing fails the audio check.
            drain(screen);
        }
        let mut stats = audio.0.lock().unwrap().clone();
        stats.waves.retain(|p| p.0 >= start && p.0 <= end);
        let waves = &stats.waves;
        eprintln!(
            "KAFES_LIVE phase={phase} elapsed_ms={} pixel_payload_bytes={bytes} updates={seen} waves={} device_callback_seen={} skipped_frames={} underruns={} dropped_samples={} acoustic_playback=unmeasured",
            (end - start).as_millis(),
            waves.len(),
            stats.callback_seen,
            stats.skipped_frames,
            stats.underruns,
            stats.dropped_samples
        );
        timings(&format!("{phase} input_to_pixels_us"), elapsed);
        assert!(
            stats.continuous(start, end),
            "missing or interrupted playback during {phase}"
        );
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
    session.window_command(id, SC_CLOSE.try_into().unwrap());
}
