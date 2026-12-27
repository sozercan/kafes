//! The drives a session shares. IronRDP's backend serves one folder, so opened Mac files
//! have a backend of their own beside the folder and printer the user shares.

use std::collections::HashMap;
use std::fs::File;
use std::ops::Range;
use std::os::fd::AsRawFd as _;
use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};

use ironrdp::client::rdp::{RdpdrBackendFactory, RdpdrBackendFactoryResult, RdpdrBackendProduct};
use ironrdp::pdu::PduResult;
use ironrdp::rdpdr::backend::RdpdrBackend;
use ironrdp::rdpdr::pdu::RdpdrPdu;
use ironrdp::rdpdr::pdu::efs::{
    ClientDriveSetInformationResponse, CreateDisposition, DesiredAccess, DeviceCloseRequest,
    DeviceControlRequest, DeviceCreateResponse, DeviceIoRequest, DeviceIoResponse,
    DeviceWriteResponse, FileInformationClass, Information, MajorFunction, NtStatus,
    PrinterIoRequest, ServerDeviceAnnounceResponse, ServerDriveIoRequest,
};
use ironrdp::rdpdr::pdu::esc::{ScardCall, ScardIoCtlCode};
use ironrdp::svc::SvcMessage;
use ironrdp_core::impl_as_any;
use ironrdp_rdpdr_native::backend::NixRdpdrBackendFactory;

const FOLDER_DEVICE: u32 = 1;
const FILES_DEVICE: u32 = 2;

/// Windows shows the folder as `\\tsclient\<name>`.
const FOLDER_NAME: &str = if cfg!(target_os = "ios") {
    "Files"
} else {
    "Mac"
};

/// Marks a file Windows has not finished writing. Only its close request ends a save, so the
/// mark stays when the connection breaks off, and the app then leaves the original alone.
const WRITING: &core::ffi::CStr = c"dev.kafes.writing";

pub(crate) struct Devices {
    shared: NixRdpdrBackendFactory,
    files: Option<(PathBuf, NixRdpdrBackendFactory)>,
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
                Some(folder) => drive(folder, FOLDER_DEVICE, FOLDER_NAME)?,
                None => NixRdpdrBackendFactory::new(String::new()),
            },
            files: files
                .map(|path| drive(path, FILES_DEVICE, "Kafes").map(|drive| (path.into(), drive)))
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
        let Some((root, files)) = &self.files else {
            return Ok(shared);
        };
        let printers = shared.printers().to_vec();
        let (shared, mut drives) = shared.into_parts();
        let (files, files_drive) = files.build_rdpdr_backend()?.into_parts();
        drives.extend(files_drive);
        let backend = Backend {
            shared,
            files,
            root: root.clone(),
            open: HashMap::new(),
            failed: HashMap::new(),
            broken: HashMap::new(),
        };
        Ok(RdpdrBackendProduct::new(Box::new(backend), drives).with_printers(printers))
    }
}

/// Sends each request to the backend of its device, which knows only its own open files.
#[derive(Debug)]
struct Backend {
    shared: Box<dyn RdpdrBackend>,
    files: Box<dyn RdpdrBackend>,
    root: PathBuf,
    /// The opened files Windows may write to, by file ID.
    open: HashMap<u32, Writer>,
    /// Files the Mac could not store part of, until every program is done with them, and where
    /// that part ends. A save that never gets that far again is cut short.
    failed: HashMap<(u64, u64), u64>,
    /// Files an earlier save left incomplete, and what has been written of each since. Only
    /// writing all of it makes one whole again.
    broken: HashMap<(u64, u64), Written>,
}

/// The parts of a file that were written, from start to exclusive end. No two touch.
#[derive(Debug, Default)]
struct Written(std::collections::BTreeMap<u64, u64>);

impl Written {
    fn add(&mut self, mut part: Range<u64>) {
        // Sequential writes can extend the last part in place.
        if let Some(mut last) = self.0.last_entry()
            && *last.key() <= part.start
            && part.start <= *last.get()
        {
            *last.get_mut() = (*last.get()).max(part.end);
            return;
        }

        // Only the immediate predecessor can reach the new part from the left.
        if let Some((&start, &end)) = self.0.range(..part.start).next_back()
            && end >= part.start
        {
            part.start = start;
        }
        // Extending the end cannot reach another part, since the old parts were apart.
        for (_, end) in self.0.extract_if(part.start..=part.end, |_, _| true) {
            part.end = part.end.max(end);
        }
        self.0.insert(part.start, part.end);
    }

    /// An empty part at the start covers a file that was emptied on purpose.
    fn covers(&self, length: u64) -> bool {
        self.0.get(&0).is_some_and(|&end| end >= length)
    }
}

#[derive(Debug)]
struct Writer {
    file: File,
    /// The device and inode. A program can open the same file more than once.
    identity: (u64, u64),
    writing: bool,
}

impl Writer {
    /// Nothing may change a file that has no mark: a save that breaks off would look complete.
    fn mark(&mut self) -> bool {
        self.writing = self.writing || mark(&self.file, 0).is_ok();
        self.writing
    }
}

fn mark(file: &File, options: core::ffi::c_int) -> std::io::Result<()> {
    // SAFETY: the name is NUL-terminated and an empty value needs no pointer.
    let result = unsafe {
        libc::fsetxattr(
            file.as_raw_fd(),
            WRITING.as_ptr(),
            core::ptr::null(),
            0,
            0,
            options,
        )
    };
    if result == 0 {
        Ok(())
    } else {
        Err(std::io::Error::last_os_error())
    }
}

fn is_marked(file: &File) -> bool {
    // SAFETY: the name is NUL-terminated, and no value is read.
    let size = unsafe {
        libc::fgetxattr(
            file.as_raw_fd(),
            WRITING.as_ptr(),
            core::ptr::null_mut(),
            0,
            0,
            0,
        )
    };
    size >= 0
}

fn unmark(file: &File) {
    // SAFETY: the name is NUL-terminated.
    unsafe { libc::fremovexattr(file.as_raw_fd(), WRITING.as_ptr(), 0) };
}

impl Backend {
    fn opened_file_request(&mut self, req: ServerDriveIoRequest) -> PduResult<Vec<SvcMessage>> {
        use ServerDriveIoRequest as Request;
        let writable = DesiredAccess::FILE_WRITE_DATA_OR_FILE_ADD_FILE
            | DesiredAccess::FILE_APPEND_DATA_OR_FILE_ADD_SUBDIRECTORY
            | DesiredAccess::GENERIC_WRITE
            | DesiredAccess::GENERIC_ALL
            | DesiredAccess::MAXIMUM_ALLOWED;
        // These empty a file whatever access they ask for.
        let empties = [
            CreateDisposition::FILE_SUPERSEDE,
            CreateDisposition::FILE_OVERWRITE,
            CreateDisposition::FILE_OVERWRITE_IF,
        ];
        // So do these create one.
        let creates = [
            CreateDisposition::FILE_CREATE,
            CreateDisposition::FILE_OPEN_IF,
        ];
        match &req {
            Request::ServerCreateDriveRequest(create)
                if create.desired_access.intersects(writable)
                    || empties.contains(&create.create_disposition)
                    || creates.contains(&create.create_disposition) =>
            {
                let path = create.path.trim_start_matches('\\').replace('\\', "/");
                let empties = empties.contains(&create.create_disposition);
                let is_new = self.root.join(&path).symlink_metadata().is_err();
                let request = create.device_io_request.clone();
                let refused = refusal(&req);
                let marked = if empties {
                    match self.mark_existing(&path) {
                        Ok(marked) => marked,
                        Err(_) => return Ok(refused),
                    }
                } else {
                    None
                };
                let reply = self.files.handle_drive_io_request(req)?;
                let Some(file_id) = opened_id(&reply) else {
                    if let Some(file) = marked {
                        unmark(&file);
                    }
                    return Ok(reply);
                };
                // The backend refused any path that leads outside the folder.
                let opened = File::open(self.root.join(&path))
                    .and_then(|file| file.metadata().map(|metadata| (file, metadata)));
                let writer = match opened {
                    Ok((_, metadata)) if !metadata.is_file() => return Ok(reply),
                    Ok((file, metadata)) => {
                        let mut writer = Writer {
                            file,
                            identity: (metadata.dev(), metadata.ino()),
                            writing: false,
                        };
                        (!(is_new || empties) || writer.mark()).then_some(writer)
                    }
                    Err(_) => None,
                };
                let Some(writer) = writer else {
                    // Without a mark, the app would take what is there for a save.
                    if is_new {
                        let _ = std::fs::remove_file(self.root.join(&path));
                    }
                    let close = DeviceCloseRequest {
                        device_io_request: DeviceIoRequest {
                            file_id,
                            major_function: MajorFunction::Close,
                            ..request
                        },
                    };
                    self.files.handle_drive_io_request(close.into())?;
                    return Ok(refused);
                };
                let identity = writer.identity;
                if is_new || empties {
                    self.broken.remove(&identity);
                } else if is_marked(&writer.file) && !self.has_writer(identity) {
                    self.broken.entry(identity).or_default();
                }
                self.open.insert(file_id, writer);
                Ok(reply)
            }
            // An empty write saves nothing, so it must not make a broken save look complete.
            Request::DeviceWriteRequest(write) if !write.write_data.is_empty() => {
                let file_id = write.device_io_request.file_id;
                let start = write.offset;
                let end = start.saturating_add(write.write_data.len() as u64);
                let reply = self.changing_request(file_id, end, req)?;
                if let Some(writer) = self.open.get(&file_id)
                    && let Some(written) = self.broken.get_mut(&writer.identity)
                    && status(&reply) == Some(0)
                {
                    written.add(start..end);
                }
                Ok(reply)
            }
            Request::ServerDriveSetInformationRequest(set) => {
                let FileInformationClass::EndOfFile(end) = &set.set_buffer else {
                    return self.files.handle_drive_io_request(req);
                };
                let file_id = set.device_io_request.file_id;
                let end = u64::try_from(end.end_of_file).unwrap_or(0);
                let length = |backend: &Self| {
                    let metadata = backend.open.get(&file_id)?.file.metadata();
                    metadata.ok().map(|metadata| metadata.len())
                };
                let before = length(self);
                let reply = self.changing_request(file_id, end, req)?;
                // What a broken save left empty says nothing when it is emptied again.
                if before != Some(0)
                    && length(self) == Some(0)
                    && let Some(writer) = self.open.get(&file_id)
                    && let Some(written) = self.broken.get_mut(&writer.identity)
                {
                    written.add(0..0);
                }
                Ok(reply)
            }
            Request::DeviceCloseRequest(close) => {
                let writer = self.open.remove(&close.device_io_request.file_id);
                let reply = self.files.handle_drive_io_request(req)?;
                if let Some(writer) = writer
                    && !self.has_writer(writer.identity)
                    && self.is_whole(&writer)
                    && writer.writing
                {
                    unmark(&writer.file);
                }
                Ok(reply)
            }
            _ => self.files.handle_drive_io_request(req),
        }
    }

    fn has_writer(&self, identity: (u64, u64)) -> bool {
        self.open
            .values()
            .any(|other| other.writing && other.identity == identity)
    }

    /// Whether nothing of a broken save is left in a file that every program is done with.
    fn is_whole(&mut self, writer: &Writer) -> bool {
        let failed = self.failed.remove(&writer.identity);
        let Some(written) = self.broken.get_mut(&writer.identity) else {
            return true;
        };
        let whole = writer.writing
            && writer
                .file
                .metadata()
                .is_ok_and(|metadata| written.covers(metadata.len().max(failed.unwrap_or(0))));
        if whole || !is_marked(&writer.file) {
            // Without a mark, nothing has changed it.
            self.broken.remove(&writer.identity);
        } else if failed.is_some() {
            // The next save cannot tell what is missing, so it has to write everything.
            *written = Written::default();
        }
        whole
    }

    /// Marks a file that opening it is about to empty. Returns it if it had no mark.
    fn mark_existing(&self, path: &str) -> std::io::Result<Option<File>> {
        // The backend has yet to check the path. What does not lead to a file here, it refuses
        // or creates.
        let root = self.root.canonicalize()?;
        let Ok(path) = root.join(path).canonicalize() else {
            return Ok(None);
        };
        if !path.starts_with(&root) || !path.is_file() {
            return Ok(None);
        }
        let file = File::options()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(path)?;
        match mark(&file, libc::XATTR_CREATE) {
            Ok(()) => Ok(Some(file)),
            Err(error) if error.raw_os_error() == Some(libc::EEXIST) => Ok(None),
            Err(error) => Err(error),
        }
    }

    fn changing_request(
        &mut self,
        file_id: u32,
        end: u64,
        req: ServerDriveIoRequest,
    ) -> PduResult<Vec<SvcMessage>> {
        let refused = self
            .open
            .get_mut(&file_id)
            .is_some_and(|writer| !writer.mark());
        let reply = if refused {
            refusal(&req)
        } else {
            self.files.handle_drive_io_request(req)?
        };
        if let Some(writer) = self.open.get(&file_id)
            && status(&reply).is_some_and(|status| status != 0)
        {
            let failed = self.failed.entry(writer.identity).or_default();
            *failed = end.max(*failed);
            // Also for a program that opened the file before and saves to it later.
            self.broken.insert(writer.identity, Written::default());
        }
        Ok(reply)
    }
}

/// Tells Windows that a request to change a file failed.
fn refusal(req: &ServerDriveIoRequest) -> Vec<SvcMessage> {
    use ServerDriveIoRequest as Request;
    let status = NtStatus::UNSUCCESSFUL;
    let reply = |request: &DeviceIoRequest| DeviceIoResponse::new(request.clone(), status);
    let pdu = match req {
        Request::ServerCreateDriveRequest(req) => {
            RdpdrPdu::DeviceCreateResponse(DeviceCreateResponse {
                device_io_reply: reply(&req.device_io_request),
                file_id: 0,
                information: Information::empty(),
            })
        }
        Request::DeviceWriteRequest(req) => RdpdrPdu::DeviceWriteResponse(DeviceWriteResponse {
            device_io_reply: reply(&req.device_io_request),
            length: 0,
        }),
        Request::ServerDriveSetInformationRequest(req) => {
            match ClientDriveSetInformationResponse::new(req, status) {
                Ok(response) => RdpdrPdu::ClientDriveSetInformationResponse(response),
                Err(_) => return Vec::new(),
            }
        }
        _ => return Vec::new(),
    };
    vec![SvcMessage::from(pdu)]
}

/// The file ID of a successful Device Create Response ([MS-RDPEFS] 2.2.1.5.1).
///
/// [MS-RDPEFS]: https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-rdpefs/99e5fca5-b37a-41e4-bc69-8d7da7860f76
fn opened_id(reply: &[SvcMessage]) -> Option<u32> {
    (status(reply)? == 0).then(|| field(reply, 16))?
}

/// The status of a Device I/O Response. The shared header, the device ID and the completion ID
/// come before it.
fn status(reply: &[SvcMessage]) -> Option<u32> {
    field(reply, 12)
}

fn field(reply: &[SvcMessage], at: usize) -> Option<u32> {
    let bytes = reply.first()?.encode_unframed_pdu().ok()?;
    Some(u32::from_le_bytes(bytes.get(at..at + 4)?.try_into().ok()?))
}

impl_as_any!(Backend);

impl RdpdrBackend for Backend {
    fn reset(&mut self) -> PduResult<()> {
        self.shared.reset()?;
        self.open.clear();
        self.failed.clear();
        self.broken.clear();
        self.files.reset()
    }

    // Every request is answered before its handler returns, so an idle session needs no polling.
    fn may_defer_messages(&self) -> bool {
        false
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
            self.opened_file_request(req)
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
        CreateOptions, DeviceCreateRequest, DeviceWriteRequest, FileAttributes,
        FileEndOfFileInformation, MinorFunction, ServerDriveSetInformationRequest, SharedAccess,
    };

    fn header(device_id: u32, file_id: u32, major_function: MajorFunction) -> DeviceIoRequest {
        DeviceIoRequest {
            device_id,
            file_id,
            completion_id: 7,
            major_function,
            minor_function: MinorFunction::from(0),
        }
    }

    /// The file ID Windows gets for opening `name` on `device`.
    fn open(
        backend: &mut dyn RdpdrBackend,
        device_id: u32,
        name: &str,
        desired_access: DesiredAccess,
        create_disposition: CreateDisposition,
    ) -> Option<u32> {
        let reply = backend
            .handle_drive_io_request(ServerDriveIoRequest::ServerCreateDriveRequest(
                DeviceCreateRequest {
                    device_io_request: header(device_id, 0, MajorFunction::Create),
                    desired_access,
                    allocation_size: 0,
                    file_attributes: FileAttributes::empty(),
                    shared_access: SharedAccess::empty(),
                    create_disposition,
                    create_options: CreateOptions::empty(),
                    path: format!("\\{name}"),
                },
            ))
            .unwrap();
        opened_id(&reply)
    }

    fn is_marked(path: &Path) -> bool {
        super::is_marked(&File::open(path).unwrap())
    }

    #[test]
    fn a_file_stays_marked_until_windows_closes_it() {
        let root = std::env::temp_dir().join(format!("kafes-writing-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let file = root.join("report.txt");
        std::fs::write(&file, "saved before").unwrap();
        let start = || {
            let devices = Devices::new(None, root.to_str()).unwrap();
            devices.build_rdpdr_backend().unwrap().into_parts().0
        };
        let write = || DesiredAccess::GENERIC_WRITE;
        let mut backend = start();
        let close_file = |backend: &mut dyn RdpdrBackend, id| {
            backend
                .handle_drive_io_request(ServerDriveIoRequest::DeviceCloseRequest(
                    DeviceCloseRequest {
                        device_io_request: header(FILES_DEVICE, id, MajorFunction::Close),
                    },
                ))
                .unwrap();
        };
        let write_file = |backend: &mut dyn RdpdrBackend, id, offset, data: &[u8]| {
            backend
                .handle_drive_io_request(ServerDriveIoRequest::DeviceWriteRequest(
                    DeviceWriteRequest {
                        device_io_request: header(FILES_DEVICE, id, MajorFunction::Write),
                        offset,
                        write_data: data.to_vec(),
                    },
                ))
                .unwrap();
        };
        let save = |backend: &mut dyn RdpdrBackend, disposition, close: bool| {
            let id = open(backend, FILES_DEVICE, "report.txt", write(), disposition).unwrap();
            write_file(backend, id, 0, b"half");
            assert!(is_marked(&file));
            if close {
                close_file(backend, id);
            }
            id
        };
        save(backend.as_mut(), CreateDisposition::FILE_OPEN, true);
        assert!(!is_marked(&file));
        // Two handles write to it, and both must be done.
        let first = save(backend.as_mut(), CreateDisposition::FILE_OPEN, false);
        save(backend.as_mut(), CreateDisposition::FILE_OPEN, true);
        assert!(is_marked(&file));
        close_file(backend.as_mut(), first);
        assert!(!is_marked(&file));
        // Deleted and created again by a program that only asks to read.
        for disposition in [
            CreateDisposition::FILE_CREATE,
            CreateDisposition::FILE_OPEN_IF,
        ] {
            std::fs::remove_file(&file).unwrap();
            let read = DesiredAccess::GENERIC_READ;
            let created = open(
                backend.as_mut(),
                FILES_DEVICE,
                "report.txt",
                read,
                disposition,
            )
            .unwrap();
            assert!(is_marked(&file));
            close_file(backend.as_mut(), created);
            assert!(!is_marked(&file));
        }
        // Emptied for a save that never comes.
        let overwrite = || CreateDisposition::FILE_OVERWRITE_IF;
        open(
            backend.as_mut(),
            FILES_DEVICE,
            "report.txt",
            write(),
            overwrite(),
        )
        .unwrap();
        assert!(is_marked(&file));
        drop(backend);
        assert!(is_marked(&file));
        backend = start();
        // A program only looks at it, and writes nothing.
        let looks = open(
            backend.as_mut(),
            FILES_DEVICE,
            "report.txt",
            write(),
            CreateDisposition::FILE_OPEN,
        )
        .unwrap();
        write_file(backend.as_mut(), looks, 0, b"");
        close_file(backend.as_mut(), looks);
        assert!(is_marked(&file));
        // Emptying it says something only if there is something in it.
        for (left, whole) in [("", false), ("half", true)] {
            std::fs::write(&file, left).unwrap();
            let id = open(
                backend.as_mut(),
                FILES_DEVICE,
                "report.txt",
                write(),
                CreateDisposition::FILE_OPEN,
            )
            .unwrap();
            let request = ServerDriveSetInformationRequest {
                device_io_request: header(FILES_DEVICE, id, MajorFunction::SetInformation),
                set_buffer: FileInformationClass::EndOfFile(FileEndOfFileInformation {
                    end_of_file: 0,
                }),
            };
            let request = ServerDriveIoRequest::ServerDriveSetInformationRequest(request);
            let reply = backend.handle_drive_io_request(request).unwrap();
            assert_eq!(status(&reply), Some(0));
            close_file(backend.as_mut(), id);
            assert_eq!(is_marked(&file), !whole);
        }
        save(backend.as_mut(), overwrite(), false);
        backend = start();
        // Writing part of what a broken save left does not make it whole. All of it does.
        std::fs::write(&file, "half of it").unwrap();
        save(backend.as_mut(), CreateDisposition::FILE_OPEN, true);
        assert!(is_marked(&file));
        std::fs::write(&file, "torn").unwrap();
        save(backend.as_mut(), CreateDisposition::FILE_OPEN, true);
        assert!(!is_marked(&file));
        // In any order.
        save(backend.as_mut(), overwrite(), false);
        backend = start();
        std::fs::write(&file, "eight by").unwrap();
        let id = open(
            backend.as_mut(),
            FILES_DEVICE,
            "report.txt",
            write(),
            CreateDisposition::FILE_OPEN,
        )
        .unwrap();
        for offset in [6, 2, 0, 4] {
            write_file(backend.as_mut(), id, offset, b"ab");
        }
        close_file(backend.as_mut(), id);
        assert!(!is_marked(&file));
        save(backend.as_mut(), overwrite(), false);
        backend = start();
        // The next complete save clears what the broken connection left.
        save(backend.as_mut(), overwrite(), true);
        assert!(!is_marked(&file));
        let other = save(backend.as_mut(), CreateDisposition::FILE_OPEN, false);
        // The Mac cannot store a write, here because no file reaches that far.
        let refused = open(
            backend.as_mut(),
            FILES_DEVICE,
            "report.txt",
            write(),
            CreateDisposition::FILE_OPEN,
        )
        .unwrap();
        let idle = open(
            backend.as_mut(),
            FILES_DEVICE,
            "report.txt",
            write(),
            CreateDisposition::FILE_OPEN,
        )
        .unwrap();
        write_file(backend.as_mut(), other, 4, b" of it");
        write_file(backend.as_mut(), refused, u64::MAX, b"lost");
        close_file(backend.as_mut(), refused);
        close_file(backend.as_mut(), other);
        assert!(is_marked(&file), "part of it is missing");
        write_file(backend.as_mut(), idle, 0, b"half");
        close_file(backend.as_mut(), idle);
        assert!(is_marked(&file), "part of it is still missing");
        // After a disconnect the mark survives, but the new session cannot count the
        // first four bytes written before it. Repair the rest in fragments, then reopen.
        drop(backend);
        backend = start();
        let repair = open(
            backend.as_mut(),
            FILES_DEVICE,
            "report.txt",
            write(),
            CreateDisposition::FILE_OPEN,
        )
        .unwrap();
        for offset in [8, 4, 6] {
            write_file(backend.as_mut(), repair, offset, b"ab");
        }
        close_file(backend.as_mut(), repair);
        assert!(is_marked(&file));
        save(backend.as_mut(), CreateDisposition::FILE_OPEN, true);
        assert!(!is_marked(&file));
        // Nothing was stored after the file was emptied, which is not an empty save.
        let emptied = open(
            backend.as_mut(),
            FILES_DEVICE,
            "report.txt",
            write(),
            overwrite(),
        )
        .unwrap();
        write_file(backend.as_mut(), emptied, u64::MAX, b"lost");
        close_file(backend.as_mut(), emptied);
        assert!(is_marked(&file));
        save(backend.as_mut(), overwrite(), true);
        assert!(!is_marked(&file));
        save(backend.as_mut(), overwrite(), false);
        backend.reset().unwrap();
        assert!(is_marked(&file));
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn written_parts_cover_a_file_only_without_gaps() {
        let mut written = Written::default();
        assert!(!written.covers(0));
        for (part, covered) in [
            (0..0, 0),
            (4..6, 0),
            (0..2, 2),
            (1..3, 3),
            (8..9, 3),
            (3..4, 6),
            (0..20, 20),
        ] {
            written.add(part);
            assert!(written.covers(covered) && !written.covers(covered + 1));
        }
        assert_eq!(written.0.len(), 1);
    }

    #[test]
    fn fragmented_writes_match_a_full_scan_after_each_write() {
        let mut written = Written::default();
        let mut expected = Vec::new();
        // Scatter short writes, then fill the gaps in a different order.
        let starts = (0..257).map(|i| (i * 97 % 257) * 8);
        let parts = [0..0, u64::MAX..u64::MAX, u64::MAX - 2..u64::MAX]
            .into_iter()
            .chain(starts.clone().map(|start| start..start + 3))
            .chain(starts.rev().map(|start| start + 2..start + 9))
            .chain([0..u64::MAX, 0..0]);
        for mut part in parts {
            written.add(part.clone());
            expected.retain(|&(start, end)| {
                if end < part.start || part.end < start {
                    return true;
                }
                part.start = part.start.min(start);
                part.end = part.end.max(end);
                false
            });
            expected.push((part.start, part.end));
            expected.sort_unstable();
            let actual: Vec<_> = written.0.iter().map(|(&a, &b)| (a, b)).collect();
            assert_eq!(actual, expected);
        }
    }

    #[test]
    fn a_program_can_write_everything_again_after_a_failure() {
        use std::os::unix::fs::PermissionsExt as _;
        let root = std::env::temp_dir().join(format!("kafes-retry-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let file = root.join("report.txt");
        let devices = Devices::new(None, root.to_str()).unwrap();
        let mut backend = devices.build_rdpdr_backend().unwrap().into_parts().0;
        // What the program writes after the Mac could not store the second half, and whether
        // that is all of it.
        for (retry, whole) in [
            (&[(0, b"half"), (4, b"more")][..], true),
            (&[(4, b"more")][..], false),
            (&[(0, b"half")][..], false),
            (&[][..], true),
        ] {
            std::fs::write(&file, "torn").unwrap();
            let mut save = |parts: &[(u64, &[u8; 4])], fails: bool| {
                let id = open(
                    backend.as_mut(),
                    FILES_DEVICE,
                    "report.txt",
                    DesiredAccess::GENERIC_WRITE,
                    CreateDisposition::FILE_OPEN,
                )
                .unwrap();
                let mut write = |offset, data: &[u8]| {
                    let reply = backend
                        .handle_drive_io_request(ServerDriveIoRequest::DeviceWriteRequest(
                            DeviceWriteRequest {
                                device_io_request: header(FILES_DEVICE, id, MajorFunction::Write),
                                offset,
                                write_data: data.to_vec(),
                            },
                        ))
                        .unwrap();
                    status(&reply) == Some(0)
                };
                if fails {
                    let access = std::fs::Permissions::from_mode;
                    std::fs::set_permissions(&file, access(0o400)).unwrap();
                    assert!(!write(4, b"more"));
                    std::fs::set_permissions(&file, access(0o600)).unwrap();
                }
                for (offset, data) in parts {
                    assert!(write(*offset, *data));
                }
                backend
                    .handle_drive_io_request(ServerDriveIoRequest::DeviceCloseRequest(
                        DeviceCloseRequest {
                            device_io_request: header(FILES_DEVICE, id, MajorFunction::Close),
                        },
                    ))
                    .unwrap();
            };
            save(retry, true);
            assert_eq!(is_marked(&file), !whole, "{retry:?}");
            if !whole {
                // A later save of a part cannot tell what is missing.
                save(&[(0, b"half")], false);
                assert_eq!(is_marked(&file), std::fs::read(&file).unwrap().len() > 4);
                save(&[(0, b"half"), (4, b"more")], false);
                assert!(!is_marked(&file));
            } else {
                // Nor does anything of the failure remain.
                save(&[(0, b"part")], false);
                assert!(!is_marked(&file));
            }
        }
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn nothing_changes_a_file_that_cannot_be_marked() {
        use std::os::unix::fs::PermissionsExt as _;
        let root = std::env::temp_dir().join(format!("kafes-unmarked-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let file = root.join("report.txt");
        std::fs::write(&file, "saved before").unwrap();
        let devices = Devices::new(None, root.to_str()).unwrap();
        let mut backend = devices.build_rdpdr_backend().unwrap().into_parts().0;
        let mut open = |disposition| {
            open(
                backend.as_mut(),
                FILES_DEVICE,
                "report.txt",
                DesiredAccess::GENERIC_WRITE,
                disposition,
            )
        };
        let id = open(CreateDisposition::FILE_OPEN).unwrap();
        // macOS takes no attribute for a read-only file, even through a handle from before.
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o400)).unwrap();
        assert_eq!(open(CreateDisposition::FILE_OVERWRITE_IF), None);
        let reply = backend
            .handle_drive_io_request(ServerDriveIoRequest::DeviceWriteRequest(
                DeviceWriteRequest {
                    device_io_request: header(FILES_DEVICE, id, MajorFunction::Write),
                    offset: 0,
                    write_data: b"half".to_vec(),
                },
            ))
            .unwrap();
        assert_ne!(status(&reply), Some(0));
        assert!(!is_marked(&file));
        assert_eq!(std::fs::read(&file).unwrap(), b"saved before");
        // Nor one Kafes cannot open itself to keep track of.
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o200)).unwrap();
        let mut create = |path: &str, access| {
            super::tests::open(
                backend.as_mut(),
                FILES_DEVICE,
                path,
                access,
                CreateDisposition::FILE_OPEN,
            )
        };
        assert_eq!(
            create(
                "report.txt",
                DesiredAccess::FILE_WRITE_DATA_OR_FILE_ADD_FILE
            ),
            None
        );
        assert!(
            create("", DesiredAccess::MAXIMUM_ALLOWED).is_some(),
            "a folder is no file"
        );
        std::fs::remove_dir_all(root).unwrap();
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
        assert_eq!(names, [FOLDER_NAME, "Kafes"]);
        let (mut backend, drives) = product.into_parts();
        let [mac, kafes] = [drives[0].device_id(), drives[1].device_id()];
        let mut opens = |drive, name| {
            let read = DesiredAccess::GENERIC_READ;
            open(
                backend.as_mut(),
                drive,
                name,
                read,
                CreateDisposition::FILE_OPEN,
            )
            .is_some()
        };
        assert!(opens(mac, "shared.txt") && opens(kafes, "opened.txt"));
        assert!(!opens(mac, "opened.txt") && !opens(kafes, "shared.txt"));
        std::fs::remove_dir_all(root).unwrap();
    }
}
