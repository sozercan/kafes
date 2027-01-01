//! The apps in the Start menu, with their icons.

use std::path::{Path, PathBuf};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use windows::Win32::Foundation::{GENERIC_READ, SIZE};
use windows::Win32::Graphics::Gdi::HPALETTE;
use windows::Win32::Graphics::Imaging::{
    CLSID_WICImagingFactory, GUID_ContainerFormatPng, GUID_WICPixelFormat32bppBGRA,
    IWICBitmapSource, IWICImagingFactory, WICBitmapEncoderNoCache, WICBitmapInterpolationModeFant,
    WICBitmapUsePremultipliedAlpha, WICConvertBitmapSource, WICDecodeMetadataCacheOnDemand,
};
use windows::Win32::Storage::FileSystem::GetDriveTypeW;
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, CoCreateInstance, CoInitializeEx,
    CoTaskMemFree, STATFLAG_NONAME, STREAM_SEEK_SET,
};
use windows::Win32::System::WindowsProgramming::DRIVE_FIXED;
use windows::Win32::UI::Shell::PropertiesSystem::PSGetPropertyKeyFromName;
use windows::Win32::UI::Shell::{
    BHID_EnumItems, FOLDERID_AppsFolder, IEnumShellItems, IShellItem, IShellItem2,
    IShellItemImageFactory, KF_FLAG_DEFAULT, SHCreateMemStream, SHGetKnownFolderItem,
    SIGDN_NORMALDISPLAY, SIGDN_PARENTRELATIVEPARSING, SIIGBF_ICONONLY,
};
use windows::core::{HSTRING, Interface as _, Owned, PWSTR};

use crate::Result;

/// The most that Kafes takes.
const LARGEST: usize = 1 << 22;

#[derive(serde::Serialize)]
#[serde(rename_all = "PascalCase")]
struct App {
    name: String,
    #[serde(rename = "AppID")]
    id: String,
    /// A PNG.
    icon: Option<String>,
}

/// A JSON list. iOS shows `large` icons.
pub fn list(large: bool) -> Result<Vec<u8>> {
    let mut apps = Vec::new();
    // SAFETY: The calls follow the rules of COM, on one thread.
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
        let icons = Icons::new(large)?;
        let folder: IShellItem = SHGetKnownFolderItem(&FOLDERID_AppsFolder, KF_FLAG_DEFAULT, None)?;
        let items: IEnumShellItems = folder.BindToHandler(None, &BHID_EnumItems)?;
        loop {
            let mut next = [None];
            let mut count = 0;
            if items.Next(&mut next, Some(&mut count)).is_err() || count == 0 {
                break;
            }
            let [Some(item)] = next else { break };
            let Ok(item) = item.cast::<IShellItem2>() else {
                continue;
            };
            let text = |kind| item.GetDisplayName(kind).ok().and_then(|text| take(text));
            let (Some(name), Some(id)) =
                (text(SIGDN_NORMALDISPLAY), text(SIGDN_PARENTRELATIVEPARSING))
            else {
                continue;
            };
            let icon = icons.of(&item).ok().map(|png| STANDARD.encode(png));
            apps.push(App { name, id, icon });
        }
    }
    if apps.is_empty() {
        return Err("Windows lists no apps.".into());
    }
    let json = serde_json::to_vec(&apps)?;
    if json.len() <= LARGEST {
        return Ok(json);
    }
    for app in &mut apps {
        app.icon = None;
    }
    Ok(serde_json::to_vec(&apps)?)
}

/// Copies and frees a text from the shell.
unsafe fn take(text: PWSTR) -> Option<String> {
    // SAFETY: The shell allocated the text, which ends with a null.
    unsafe {
        let copy = text.to_string();
        CoTaskMemFree(Some(text.0.cast()));
        copy.ok()
    }
}

struct Icons {
    factory: IWICImagingFactory,
    side: u32,
    kinds: &'static [&'static str],
}

/// A packaged app has its icon in several sizes, and with a plate behind it.
const KINDS: [&str; 11] = [
    "targetsize-256_altform-unplated.",
    "altform-unplated_targetsize-256.",
    "targetsize-96_altform-unplated.",
    "scale-400.",
    "targetsize-32_altform-unplated.",
    "altform-unplated_targetsize-32.",
    "targetsize-48_altform-unplated.",
    "altform-unplated_targetsize-48.",
    "scale-200.",
    "scale-100.",
    "",
];

impl Icons {
    unsafe fn new(large: bool) -> Result<Self> {
        Ok(Self {
            // SAFETY: COM is ready.
            factory: unsafe {
                CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER)
            }?,
            // 32 pixels fill a menu on a Retina display.
            side: if large { 96 } else { 32 },
            kinds: if large { &KINDS } else { &KINDS[4..] },
        })
    }

    unsafe fn of(&self, item: &IShellItem2) -> Result<Vec<u8>> {
        // SAFETY: COM is ready, and the handle of the bitmap is freed once.
        unsafe {
            if let Some(path) = self.packaged(item) {
                let file = self.factory.CreateDecoderFromFilename(
                    &HSTRING::from(path.as_path()),
                    None,
                    GENERIC_READ,
                    WICDecodeMetadataCacheOnDemand,
                )?;
                return self.png(&file.GetFrame(0)?.cast()?);
            }
            // The icon of a program on another computer can take very long.
            if let Some(program) = property(item, "System.Link.TargetParsingPath")
                && !is_local(&program)
            {
                return Err("It is on another computer.".into());
            }
            let side = self.side as i32;
            let bitmap = Owned::new(
                item.cast::<IShellItemImageFactory>()?
                    .GetImage(SIZE { cx: side, cy: side }, SIIGBF_ICONONLY)?,
            );
            let source = self.factory.CreateBitmapFromHBITMAP(
                *bitmap,
                HPALETTE::default(),
                WICBitmapUsePremultipliedAlpha,
            )?;
            self.png(&source.cast()?)
        }
    }

    unsafe fn packaged(&self, item: &IShellItem2) -> Option<PathBuf> {
        // SAFETY: COM is ready.
        let (folder, logo) = unsafe {
            (
                property(item, "System.AppUserModel.PackageInstallPath")?,
                property(item, "System.Tile.SmallLogoPath")?,
            )
        };
        let logo = Path::new(&folder).join(logo);
        self.kinds
            .iter()
            .map(|kind| logo.with_extension(format!("{kind}png")))
            .find(|path| path.is_file())
    }

    /// No larger than Kafes shows it.
    unsafe fn png(&self, source: &IWICBitmapSource) -> Result<Vec<u8>> {
        // SAFETY: COM is ready, and the buffers have the sizes that Windows is told.
        unsafe {
            let mut source = WICConvertBitmapSource(&GUID_WICPixelFormat32bppBGRA, source)?;
            let (mut width, mut height) = (0, 0);
            source.GetSize(&mut width, &mut height)?;
            let longest = width.max(height);
            if longest > self.side {
                let scaler = self.factory.CreateBitmapScaler()?;
                let fit = |length: u32| (length * self.side / longest).max(1);
                (width, height) = (fit(width), fit(height));
                scaler.Initialize(&source, width, height, WICBitmapInterpolationModeFant)?;
                source = scaler.cast()?;
            }
            let stream = SHCreateMemStream(None).ok_or("There is no memory.")?;
            let encoder = self
                .factory
                .CreateEncoder(&GUID_ContainerFormatPng, std::ptr::null())?;
            encoder.Initialize(&stream, WICBitmapEncoderNoCache)?;
            let mut frame = None;
            encoder.CreateNewFrame(&mut frame, std::ptr::null_mut())?;
            let frame = frame.ok_or("There is no frame.")?;
            frame.Initialize(None)?;
            frame.SetSize(width, height)?;
            let mut format = GUID_WICPixelFormat32bppBGRA;
            frame.SetPixelFormat(&mut format)?;
            frame.WriteSource(&source, std::ptr::null())?;
            frame.Commit()?;
            encoder.Commit()?;

            let mut status = Default::default();
            stream.Stat(&mut status, STATFLAG_NONAME)?;
            stream.Seek(0, STREAM_SEEK_SET, None)?;
            let mut png = vec![0; usize::try_from(status.cbSize)?];
            let mut read = 0;
            stream
                .Read(png.as_mut_ptr().cast(), png.len() as u32, Some(&mut read))
                .ok()?;
            png.truncate(read as usize);
            Ok(png)
        }
    }
}

unsafe fn property(item: &IShellItem2, name: &str) -> Option<String> {
    let mut key = Default::default();
    // SAFETY: COM is ready, and the strings outlive the calls.
    unsafe {
        PSGetPropertyKeyFromName(&HSTRING::from(name), &mut key).ok()?;
        item.GetString(&key)
            .ok()
            .and_then(|text| take(text))
            .filter(|text| !text.is_empty())
    }
}

fn is_local(program: &str) -> bool {
    // File Explorer and the Control Panel are parts of Windows, which have an ID and no path.
    if program.starts_with("::{") && !program.contains('\\') {
        return true;
    }
    let Some(drive) = program.get(..3).filter(|drive| drive.ends_with(":\\")) else {
        return false;
    };
    // SAFETY: The text ends with a null and outlives the call.
    unsafe { GetDriveTypeW(&HSTRING::from(drive)) == DRIVE_FIXED }
}
