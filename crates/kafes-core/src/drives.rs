//! The drives a session shares. IronRDP's backend serves one folder, so opened Mac files
//! have a backend of their own beside the folder and printer the user shares.

use std::path::Path;

use ironrdp::client::rdp::{RdpdrBackendFactory, RdpdrBackendFactoryResult, RdpdrBackendProduct};
use ironrdp::pdu::PduResult;
use ironrdp::rdpdr::backend::RdpdrBackend;
use ironrdp::rdpdr::pdu::efs::{
    DeviceControlRequest, DeviceIoRequest, PrinterIoRequest, ServerDeviceAnnounceResponse,
    ServerDriveIoRequest,
};
use ironrdp::rdpdr::pdu::esc::{ScardCall, ScardIoCtlCode};
use ironrdp::svc::SvcMessage;
use ironrdp_core::impl_as_any;
use ironrdp_rdpdr_native::backend::NixRdpdrBackendFactory;

const FOLDER_DEVICE: u32 = 1;
const FILES_DEVICE: u32 = 2;

pub(crate) struct Devices {
    shared: NixRdpdrBackendFactory,
    files: Option<NixRdpdrBackendFactory>,
}

impl Devices {
    /// `folder` is what the user shares as "Mac". `files` holds the Mac files they opened in
    /// Windows apps, as `\\tsclient\Kafes`.
    pub(crate) fn new(folder: Option<&str>, files: Option<&str>) -> anyhow::Result<Self> {
        let drive = |path: &str, device, name: &str| {
            let folder = Path::new(path);
            anyhow::ensure!(
                folder.is_absolute() && folder.is_dir(),
                "the shared folder is unavailable"
            );
            Ok(NixRdpdrBackendFactory::new(path.to_owned()).with_drive(device, name.to_owned()))
        };
        Ok(Self {
            shared: match folder {
                Some(folder) => drive(folder, FOLDER_DEVICE, "Mac")?,
                None => NixRdpdrBackendFactory::new(String::new()),
            },
            files: files
                .map(|files| drive(files, FILES_DEVICE, "Kafes"))
                .transpose()?,
        })
    }

    pub(crate) fn with_printer(
        mut self,
        name: &str,
        target: ironrdp_rdpdr_native::printer::PrintTarget,
    ) -> Self {
        self.shared = self.shared.with_printer(name.to_owned(), target);
        self
    }
}

impl RdpdrBackendFactory for Devices {
    fn build_rdpdr_backend(&self) -> RdpdrBackendFactoryResult<RdpdrBackendProduct> {
        let shared = self.shared.build_rdpdr_backend()?;
        let Some(files) = &self.files else {
            return Ok(shared);
        };
        let printers = shared.printers().to_vec();
        let (shared, mut drives) = shared.into_parts();
        let (files, files_drive) = files.build_rdpdr_backend()?.into_parts();
        drives.extend(files_drive);
        Ok(
            RdpdrBackendProduct::new(Box::new(Backend { shared, files }), drives)
                .with_printers(printers),
        )
    }
}

/// Sends each request to the backend of its device, which knows only its own open files.
#[derive(Debug)]
struct Backend {
    shared: Box<dyn RdpdrBackend>,
    files: Box<dyn RdpdrBackend>,
}

impl_as_any!(Backend);

impl RdpdrBackend for Backend {
    fn reset(&mut self) -> PduResult<()> {
        self.shared.reset()?;
        self.files.reset()
    }

    fn handle_server_device_announce_response(
        &mut self,
        pdu: ServerDeviceAnnounceResponse,
    ) -> PduResult<()> {
        self.shared.handle_server_device_announce_response(pdu)
    }

    fn handle_scard_call(
        &mut self,
        req: DeviceControlRequest<ScardIoCtlCode>,
        call: ScardCall,
    ) -> PduResult<Vec<SvcMessage>> {
        self.shared.handle_scard_call(req, call)
    }

    fn handle_drive_io_request(&mut self, req: ServerDriveIoRequest) -> PduResult<Vec<SvcMessage>> {
        if device(&req) == FILES_DEVICE {
            self.files.handle_drive_io_request(req)
        } else {
            self.shared.handle_drive_io_request(req)
        }
    }

    fn handle_printer_io_request(&mut self, req: PrinterIoRequest) -> PduResult<Vec<SvcMessage>> {
        self.shared.handle_printer_io_request(req)
    }

    fn reject_printer_write(&mut self, req: DeviceIoRequest) -> PduResult<Vec<SvcMessage>> {
        self.shared.reject_printer_write(req)
    }
}

fn device(req: &ServerDriveIoRequest) -> u32 {
    use ServerDriveIoRequest as Request;
    match req {
        Request::ServerCreateDriveRequest(req) => &req.device_io_request,
        Request::ServerDriveQueryInformationRequest(req) => &req.device_io_request,
        Request::DeviceCloseRequest(req) => &req.device_io_request,
        Request::ServerDriveQueryDirectoryRequest(req) => &req.device_io_request,
        Request::ServerDriveNotifyChangeDirectoryRequest(req) => &req.device_io_request,
        Request::ServerDriveQueryVolumeInformationRequest(req) => &req.device_io_request,
        Request::DeviceControlRequest(req) => &req.header,
        Request::DeviceReadRequest(req) => &req.device_io_request,
        Request::DeviceWriteRequest(req) => &req.device_io_request,
        Request::DeviceFlushBuffersRequest(req) => &req.device_io_request,
        Request::ServerDriveSetInformationRequest(req) => &req.device_io_request,
        Request::ServerDriveLockControlRequest(req) => &req.device_io_request,
        Request::ServerDriveQuerySecurityRequest(req) => &req.device_io_request,
        Request::ServerDriveSetSecurityRequest(req) => &req.device_io_request,
    }
    .device_id
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironrdp::rdpdr::pdu::efs::{
        CreateDisposition, CreateOptions, DesiredAccess, DeviceCreateRequest, FileAttributes,
        MajorFunction, MinorFunction, SharedAccess,
    };

    /// The status Windows gets for opening `name` on `device`.
    fn open(backend: &mut dyn RdpdrBackend, device_id: u32, name: &str) -> u32 {
        let reply = backend
            .handle_drive_io_request(ServerDriveIoRequest::ServerCreateDriveRequest(
                DeviceCreateRequest {
                    device_io_request: DeviceIoRequest {
                        device_id,
                        file_id: 0,
                        completion_id: 7,
                        major_function: MajorFunction::Create,
                        minor_function: MinorFunction::from(0),
                    },
                    desired_access: DesiredAccess::GENERIC_READ,
                    allocation_size: 0,
                    file_attributes: FileAttributes::empty(),
                    shared_access: SharedAccess::empty(),
                    create_disposition: CreateDisposition::FILE_OPEN,
                    create_options: CreateOptions::empty(),
                    path: format!("\\{name}"),
                },
            ))
            .unwrap();
        // Shared header, device ID and completion ID come before the status.
        let bytes = reply[0].encode_unframed_pdu().unwrap();
        u32::from_le_bytes(bytes[12..16].try_into().unwrap())
    }

    #[test]
    fn each_drive_reaches_only_its_own_folder() {
        let root = std::env::temp_dir().join(format!("kafes-drives-{}", std::process::id()));
        let folder = root.join("folder");
        let files = root.join("files");
        for (folder, name) in [(&folder, "shared.txt"), (&files, "opened.txt")] {
            std::fs::create_dir_all(folder).unwrap();
            std::fs::write(folder.join(name), name).unwrap();
        }
        let product = Devices::new(folder.to_str(), files.to_str())
            .unwrap()
            .build_rdpdr_backend()
            .unwrap();
        let names: Vec<_> = product.initial_drives().iter().map(|d| d.name()).collect();
        assert_eq!(names, ["Mac", "Kafes"]);
        let (mut backend, drives) = product.into_parts();
        let [mac, kafes] = [drives[0].device_id(), drives[1].device_id()];
        assert_eq!(open(backend.as_mut(), mac, "shared.txt"), 0);
        assert_eq!(open(backend.as_mut(), kafes, "opened.txt"), 0);
        assert_ne!(open(backend.as_mut(), mac, "opened.txt"), 0);
        assert_ne!(open(backend.as_mut(), kafes, "shared.txt"), 0);
        std::fs::remove_dir_all(root).unwrap();
    }
}
