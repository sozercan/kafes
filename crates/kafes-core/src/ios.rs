//! What the iOS app does not share with Windows yet: the clipboard, the camera, and drives
//! and printers. The session refuses these settings, so nothing here can be constructed.

pub(crate) mod clipboard {
    use ironrdp::client::rdp::RdpInputSender;
    use ironrdp::cliprdr::backend::CliprdrBackendFactory;

    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub enum ClipboardMode {
        Off,
        Text,
        Full,
    }

    pub(crate) type Wake = Box<dyn Fn() + Send>;

    #[derive(Clone)]
    pub(crate) struct ClipboardWaker;

    impl ClipboardWaker {
        pub(crate) fn new(_: Option<Wake>) -> Self {
            Self
        }

        pub(crate) fn rearm(&self) {}

        pub(crate) fn stop(&self) {}
    }

    pub(crate) enum NativeClipboard {}

    impl NativeClipboard {
        pub(crate) fn poll(&mut self) {
            match *self {}
        }
    }

    pub(crate) fn open(
        _: ClipboardMode,
        _: RdpInputSender,
        _: ClipboardWaker,
    ) -> Option<(NativeClipboard, Box<dyn CliprdrBackendFactory + Send>)> {
        None
    }
}

pub(crate) mod drives {
    use ironrdp::client::rdp::{
        RdpdrBackendFactory, RdpdrBackendFactoryResult, RdpdrBackendProduct,
    };

    pub(crate) enum Devices {}

    impl RdpdrBackendFactory for Devices {
        fn build_rdpdr_backend(&self) -> RdpdrBackendFactoryResult<RdpdrBackendProduct> {
            match *self {}
        }
    }
}
