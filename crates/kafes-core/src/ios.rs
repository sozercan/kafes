//! What the iOS app does not share with Windows yet: drives and printers. The session refuses these settings, so nothing here can be constructed.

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
