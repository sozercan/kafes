//! Serves shared folders and printers on a thread of their own. macOS can hold up any file
//! access, to ask the user for permission, to download a file from iCloud or to wake a disk,
//! and the session must keep drawing and taking input meanwhile.

use std::fmt;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::thread::JoinHandle;

use ironrdp::client::rdp::{
    RdpInputSender, RdpdrBackendFactory, RdpdrBackendFactoryResult, RdpdrBackendProduct,
};
use ironrdp::pdu::{PduError, PduResult, pdu_other_err};
use ironrdp::rdpdr::backend::RdpdrBackend;
use ironrdp::rdpdr::pdu::efs::{
    DeviceControlRequest, DeviceIoRequest, PrinterIoRequest, ServerDeviceAnnounceResponse,
    ServerDriveIoRequest,
};
use ironrdp::rdpdr::pdu::esc::{ScardCall, ScardIoCtlCode};
use ironrdp::svc::SvcMessage;
use ironrdp_core::impl_as_any;

/// How many requests can wait before the session waits too. It then reads nothing more from
/// Windows, which bounds the memory that requests and their replies take.
const MAX_UNANSWERED: usize = 32;

/// Moves each backend `F` builds to its own thread.
pub(crate) struct DeviceThreads<F> {
    pub(crate) factory: F,
    /// The session that sends the replies.
    pub(crate) session: RdpInputSender,
    /// Set when the user ends the session. Requests that did not start by then never do, so
    /// that the app does not wait for them.
    pub(crate) closing: Arc<AtomicBool>,
}

impl<F: RdpdrBackendFactory> RdpdrBackendFactory for DeviceThreads<F> {
    fn build_rdpdr_backend(&self) -> RdpdrBackendFactoryResult<RdpdrBackendProduct> {
        let product = self.factory.build_rdpdr_backend()?;
        let printers = product.printers().to_vec();
        let (backend, drives) = product.into_parts();
        let backend = DeviceThread::spawn(backend, self.session.clone(), self.closing.clone())?;
        Ok(RdpdrBackendProduct::new(Box::new(backend), drives).with_printers(printers))
    }
}

type Reply = PduResult<Vec<SvcMessage>>;
type Handler = Box<dyn FnOnce(&mut dyn RdpdrBackend) -> Reply + Send>;

enum Job {
    Request(Handler),
    Reset(Sender<PduResult<()>>),
}

/// Hands requests to a backend on another thread, which answers them in the order they came.
struct DeviceThread {
    /// `None` only while dropping.
    jobs: Option<Sender<Job>>,
    replies: Receiver<Reply>,
    unanswered: usize,
    thread: Option<JoinHandle<()>>,
}

impl DeviceThread {
    fn spawn(
        mut backend: Box<dyn RdpdrBackend>,
        session: RdpInputSender,
        closing: Arc<AtomicBool>,
    ) -> std::io::Result<Self> {
        let (jobs, queue) = mpsc::channel();
        let (reply, replies) = mpsc::channel();
        let thread = std::thread::Builder::new()
            .name("kafes-devices".to_owned())
            .spawn(move || {
                for job in queue {
                    if closing.load(Ordering::Relaxed) {
                        break;
                    }
                    let failed = match job {
                        Job::Request(handle) => {
                            let result = handle(&mut *backend);
                            let failed = result.is_err();
                            let _ = reply.send(result);
                            session.notify_rdpdr_completion();
                            failed
                        }
                        Job::Reset(done) => {
                            let result = backend.reset();
                            let failed = result.is_err();
                            let _ = done.send(result);
                            failed
                        }
                    };
                    // An error ends the session, so nothing after it may change a file.
                    if failed {
                        break;
                    }
                }
            })?;
        Ok(Self {
            jobs: Some(jobs),
            replies,
            unanswered: 0,
            thread: Some(thread),
        })
    }

    /// Returns whether the thread still takes jobs.
    fn send(&self, job: Job) -> bool {
        self.jobs
            .as_ref()
            .is_some_and(|jobs| jobs.send(job).is_ok())
    }

    /// Leaves the reply for later. Returns earlier replies if too many requests wait.
    fn request(
        &mut self,
        handle: impl FnOnce(&mut dyn RdpdrBackend) -> Reply + Send + 'static,
    ) -> Reply {
        if !self.send(Job::Request(Box::new(handle))) {
            // The reply that says why is still there.
            return self.poll_deferred_messages().and_then(|_| Err(stopped()));
        }
        self.unanswered += 1;
        if self.unanswered <= MAX_UNANSWERED {
            return Ok(Vec::new());
        }
        let reply = self.replies.recv().map_err(|_| stopped())?;
        self.unanswered -= 1;
        reply
    }
}

fn stopped() -> PduError {
    pdu_other_err!("the device thread stopped")
}

impl Drop for DeviceThread {
    /// Finishes what Windows asked for, so that the files are complete once the session is over.
    fn drop(&mut self) {
        self.jobs = None;
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl fmt::Debug for DeviceThread {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DeviceThread")
            .field("unanswered", &self.unanswered)
            .finish_non_exhaustive()
    }
}

impl_as_any!(DeviceThread);

impl RdpdrBackend for DeviceThread {
    /// Windows has forgotten what it asked before.
    fn reset(&mut self) -> PduResult<()> {
        let (done, result) = mpsc::channel();
        if !self.send(Job::Reset(done)) {
            return Err(stopped());
        }
        result.recv().map_err(|_| stopped())??;
        self.replies.try_iter().for_each(drop);
        self.unanswered = 0;
        Ok(())
    }

    /// The session polls on a timer while this is true, and an idle one should not.
    fn may_defer_messages(&self) -> bool {
        self.unanswered != 0
    }

    fn poll_deferred_messages(&mut self) -> Reply {
        let mut messages = Vec::new();
        loop {
            match self.replies.try_recv() {
                Ok(reply) => {
                    self.unanswered -= 1;
                    messages.extend(reply?);
                }
                Err(TryRecvError::Empty) => return Ok(messages),
                Err(TryRecvError::Disconnected) => return Err(stopped()),
            }
        }
    }

    fn handle_server_device_announce_response(
        &mut self,
        pdu: ServerDeviceAnnounceResponse,
    ) -> PduResult<()> {
        // Not counted against MAX_UNANSWERED, since `Rdpdr` accepts one response per device.
        let job = Job::Request(Box::new(move |backend| {
            backend.handle_server_device_announce_response(pdu)?;
            Ok(Vec::new())
        }));
        if !self.send(job) {
            return Err(stopped());
        }
        self.unanswered += 1;
        Ok(())
    }

    fn handle_scard_call(
        &mut self,
        req: DeviceControlRequest<ScardIoCtlCode>,
        call: ScardCall,
    ) -> Reply {
        self.request(move |backend| backend.handle_scard_call(req, call))
    }

    fn handle_drive_io_request(&mut self, req: ServerDriveIoRequest) -> Reply {
        self.request(move |backend| backend.handle_drive_io_request(req))
    }

    fn handle_printer_io_request(&mut self, req: PrinterIoRequest) -> Reply {
        self.request(move |backend| backend.handle_printer_io_request(req))
    }

    fn reject_printer_write(&mut self, req: DeviceIoRequest) -> Reply {
        self.request(move |backend| backend.reject_printer_write(req))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::rdpdr::pdu::efs::{DeviceFlushBuffersRequest, MajorFunction, MinorFunction};
    use std::time::{Duration, Instant};

    /// Answers a flush with its completion ID once the test lets it.
    #[derive(Debug)]
    struct Slow {
        go: Receiver<()>,
        served: Sender<u32>,
    }

    impl_as_any!(Slow);

    impl RdpdrBackend for Slow {
        fn handle_server_device_announce_response(
            &mut self,
            _: ServerDeviceAnnounceResponse,
        ) -> PduResult<()> {
            Ok(())
        }

        fn handle_scard_call(
            &mut self,
            _: DeviceControlRequest<ScardIoCtlCode>,
            _: ScardCall,
        ) -> Reply {
            Ok(Vec::new())
        }

        fn handle_drive_io_request(&mut self, req: ServerDriveIoRequest) -> Reply {
            let ServerDriveIoRequest::DeviceFlushBuffersRequest(req) = req else {
                panic!("unexpected request");
            };
            self.go.recv().unwrap();
            let id = req.device_io_request.completion_id;
            self.served.send(id).unwrap();
            Ok(vec![SvcMessage::from(id.to_le_bytes().to_vec())])
        }
    }

    fn slow() -> (DeviceThread, Sender<()>, Receiver<u32>) {
        slow_until(Arc::default())
    }

    fn slow_until(closing: Arc<AtomicBool>) -> (DeviceThread, Sender<()>, Receiver<u32>) {
        let (go, wait) = mpsc::channel();
        let (served, finished) = mpsc::channel();
        let (session, _) = RdpInputSender::channel(1);
        let backend = Slow { go: wait, served };
        let thread = DeviceThread::spawn(Box::new(backend), session, closing).unwrap();
        (thread, go, finished)
    }

    fn flush(completion_id: u32) -> ServerDriveIoRequest {
        ServerDriveIoRequest::DeviceFlushBuffersRequest(DeviceFlushBuffersRequest {
            device_io_request: DeviceIoRequest {
                device_id: 1,
                file_id: 1,
                completion_id,
                major_function: MajorFunction::FlushBuffers,
                minor_function: MinorFunction::from(0),
            },
        })
    }

    #[test]
    fn a_slow_request_does_not_hold_up_the_session_and_replies_keep_their_order() {
        let (mut backend, go, _finished) = slow();
        for id in 1..=3 {
            assert!(
                backend
                    .handle_drive_io_request(flush(id))
                    .unwrap()
                    .is_empty()
            );
        }
        assert!(backend.poll_deferred_messages().unwrap().is_empty());
        assert!(backend.may_defer_messages());

        for _ in 0..3 {
            go.send(()).unwrap();
        }
        let mut replies = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(10);
        while backend.may_defer_messages() && Instant::now() < deadline {
            replies.extend(backend.poll_deferred_messages().unwrap());
        }
        let ids: Vec<_> = replies
            .iter()
            .map(|reply| reply.encode_unframed_pdu().unwrap()[0])
            .collect();
        assert_eq!(ids, [1, 2, 3]);
    }

    #[test]
    fn a_reset_drops_replies_windows_no_longer_waits_for() {
        let (mut backend, go, finished) = slow();
        backend.handle_drive_io_request(flush(1)).unwrap();
        go.send(()).unwrap();
        backend.reset().unwrap();
        assert_eq!(finished.try_recv(), Ok(1));
        assert!(!backend.may_defer_messages());
        assert!(backend.poll_deferred_messages().unwrap().is_empty());
    }

    #[test]
    fn requests_are_finished_when_the_session_ends() {
        let (mut backend, go, finished) = slow();
        for id in 1..=2 {
            backend.handle_drive_io_request(flush(id)).unwrap();
            go.send(()).unwrap();
        }
        drop(backend);
        assert_eq!(finished.try_iter().collect::<Vec<_>>(), [1, 2]);
    }

    #[test]
    fn requests_that_wait_are_dropped_when_the_user_ends_the_session() {
        let closing = Arc::new(AtomicBool::new(false));
        let (mut backend, go, finished) = slow_until(closing.clone());
        for id in 1..=2 {
            backend.handle_drive_io_request(flush(id)).unwrap();
        }
        // The first request may have started, and the second cannot have.
        closing.store(true, Ordering::Relaxed);
        let _ = go.send(());
        let _ = go.send(());
        drop(backend);
        assert!(!finished.try_iter().any(|id| id == 2));
    }

    #[test]
    fn the_session_waits_once_too_many_requests_do() {
        let (mut backend, go, _finished) = slow();
        let limit = u32::try_from(MAX_UNANSWERED).unwrap();
        for id in 1..=limit {
            assert!(
                backend
                    .handle_drive_io_request(flush(id))
                    .unwrap()
                    .is_empty()
            );
        }
        for _ in 0..=limit {
            go.send(()).unwrap();
        }
        let replies = backend.handle_drive_io_request(flush(limit + 1)).unwrap();
        assert_eq!(replies[0].encode_unframed_pdu().unwrap()[0], 1);
        assert_eq!(backend.unanswered, MAX_UNANSWERED);
    }

    #[test]
    fn an_error_ends_the_session_and_nothing_after_it_runs() {
        let (mut backend, go, finished) = slow();
        let (fail, wait) = mpsc::channel::<()>();
        backend
            .request(move |_| {
                wait.recv().unwrap();
                Err(pdu_other_err!("broken request"))
            })
            .unwrap();
        backend.handle_drive_io_request(flush(2)).unwrap();
        go.send(()).unwrap();
        fail.send(()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(10);
        let error = loop {
            assert!(Instant::now() < deadline, "the error was lost");
            if let Err(error) = backend.poll_deferred_messages() {
                break error;
            }
        };
        assert!(error.report().to_string().contains("broken request"));
        drop(backend);
        assert_eq!(finished.try_iter().count(), 0);
    }
}
