//! Unpack After Download: an engine area in WebAssembly (a component for WASI 0.3). The app fetches the archive as a
//! subtask, so it goes on in the background; then this program unpacks it into the task's folder and reports the files.
//!
//! .gz (one file), .tar.gz / .tgz, .tar and .zip. Entries keep their folders; when an archive does not have one top folder
//! of its own, its entries go into a folder named after the archive.

wit_bindgen::generate!({ world: "task-program", path: "wit", generate_all });

use exports::indium::plugin::engine::{Answer, Begin, Change, ChildNews, Guest, Offer, PageDetail, StopReason, TaskFile, WantedFile, WebPage};
use flate2::bufread::MultiGzDecoder;
use indium::plugin::types::{Any, Error, FileSpec, Request, Subtask, TaskState};
use indium::plugin::{context, report, subtasks};
use std::collections::HashMap;
use std::fmt::Display;
use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

const ARCHIVE: &str = "archive.download";
const STAGING: &str = ".unpack";
/// What an archive may unpack to.
const MOST_BYTES: u64 = 8 << 30;
const MOST_FILES: usize = 100_000;

/// One program runs one task: what belongs to it can be anywhere.
static STOPPED: AtomicBool = AtomicBool::new(false);
static ARCHIVE_NAME: Mutex<String> = Mutex::new(String::new());

/// The texts of locales/<language>.json, by the English in the code; `%s` is what it is about.
fn t(english: &str) -> String {
    static TEXTS: LazyLock<HashMap<String, String>> = LazyLock::new(|| context::texts().into_iter().collect());
    TEXTS.get(english).cloned().unwrap_or_else(|| english.into())
}

/// The user reads it as it is.
fn failure(english: &str, about: impl Display) -> Error {
    Error { name: "MessageError".into(), message: t(english).replacen("%s", &about.to_string(), 1) }
}

struct Unpack;

impl Guest for Unpack {
    /// An address is taken as it is: what is in the archive is only known once it is here.
    async fn add(_: Offer, _: Vec<(String, Any)>) -> Result<Answer, Error> {
        Ok(Answer::AsIs)
    }

    async fn start(begin: Begin) -> Result<(), Error> {
        let Some(request) = begin.descriptor.requests.first() else { return Err(failure("There is no download address", "")) };
        *ARCHIVE_NAME.lock().unwrap() = begin.descriptor.name.clone().unwrap_or_else(|| "download".into());
        let stage = |id: &str, title, weight| report::Stage { id: id.into(), title: t(title), weight };
        report::stages(&begin.task, &[stage("download", "Downloading", 80.0), stage("unpack", "Unpacking", 20.0)]);
        // The subtask of an earlier run, if there was one: when it is done, unpack what it fetched.
        match begin.children.first() {
            None => fetch(&begin.task, request).await,
            Some(child) if child.state == TaskState::Completed => unpack(&begin.task, &begin.folder).await,
            Some(child) if child.state == TaskState::Failed => Err(failure("Download failed: %s", child.error.as_deref().unwrap_or_default())),
            // It goes on; `child` hears of it.
            Some(_) => Ok(()),
        }
    }

    async fn child(task: String, news: ChildNews, child: Subtask) -> Result<(), Error> {
        match news {
            ChildNews::Progress => tell(&task, "download", None, Some(child.received), child.expected),
            ChildNews::Finished => return unpack(&task, "/task").await,
            ChildNews::Failed => return Err(failure("Download failed: %s", child.error.unwrap_or_default())),
            ChildNews::State => {}
        }
        Ok(())
    }

    async fn stop(_: String, _: StopReason) {
        STOPPED.store(true, Ordering::Relaxed);
    }

    async fn update(_: String, _: Change, _: Vec<TaskFile>) -> Result<(), Error> {
        Ok(())
    }
    async fn page(_: Option<String>, _: WebPage, _: PageDetail) -> Result<(), Error> {
        Ok(())
    }
    async fn priority(_: String, _: Vec<WantedFile>) -> Result<(), Error> {
        Ok(())
    }
    async fn settings(_: Vec<(String, Any)>, _: Vec<String>) {}
}

export!(Unpack);

async fn fetch(task: &str, request: &Request) -> Result<(), Error> {
    let file = FileSpec { name: Some(ARCHIVE.into()), path: None, size: None, request: Some(request.clone()), ref_: None, labels: vec![] };
    subtasks::create(task.into(), subtasks::Order { files: vec![file], engine: None, options: vec![], firewall: None }).await?;
    Ok(())
}

fn tell(task: &str, stage: &str, fraction: Option<f64>, received: Option<u64>, expected: Option<u64>) {
    report::progress(task, &report::Amounts { stage: Some(stage.into()), fraction, received, expected, rate: None, upload_rate: None, phase: None, info: vec![] });
}

/// The archive, and how much of it has been read: what is in it is only known at its end.
struct Archive {
    file: File,
    read: Arc<AtomicU64>,
}

impl Read for Archive {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        let count = self.file.read(buffer)?;
        self.read.fetch_add(count as u64, Ordering::Relaxed);
        Ok(count)
    }
}

impl Seek for Archive {
    fn seek(&mut self, to: SeekFrom) -> std::io::Result<u64> {
        self.file.seek(to)
    }
}

async fn unpack(task: &str, folder: &str) -> Result<(), Error> {
    let name = ARCHIVE_NAME.lock().unwrap().clone();
    tell(task, "unpack", Some(0.0), None, None);
    let mut out = Out { task, folder: Path::new(folder), files: vec![], bytes: 0, size: 0, read: Default::default(), told: Instant::now(), rested: Instant::now() };
    // What a stop left half way.
    _ = fs::remove_dir_all(out.folder.join(STAGING));
    let archive = out.folder.join(ARCHIVE);
    // A program can end at any moment, also between its last step and the app's hearing of it: then all of it is here.
    if !archive.exists() {
        let mut files = vec![];
        list(out.folder, "", &mut files);
        if !files.is_empty() {
            report::files(task, &files);
            report::state(task, &report::TaskStatus::Completed);
            return Ok(());
        }
    }
    if !out.all(&archive, &name).await? {
        return Ok(()); // told to stop
    }
    let files = out.place(base(&name))?;
    _ = fs::remove_file(archive);
    report::files(task, &files);
    report::state(task, &report::TaskStatus::Completed);
    Ok(())
}

struct Out<'a> {
    task: &'a str,
    folder: &'a Path,
    files: Vec<(String, u64)>,
    bytes: u64,
    /// Of the archive, and what of it has been read.
    size: u64,
    read: Arc<AtomicU64>,
    told: Instant,
    rested: Instant,
}

impl Out<'_> {
    /// False: it was told to stop.
    async fn all(&mut self, archive: &Path, name: &str) -> Result<bool, Error> {
        let broken = |e: std::io::Error| failure("The archive is damaged: %s", e);
        let file = File::open(archive).map_err(broken)?;
        self.size = file.metadata().map_err(broken)?.len();
        let mut file = BufReader::with_capacity(1 << 20, Archive { file, read: self.read.clone() });
        let head = file.fill_buf().map_err(broken)?;
        if head.starts_with(b"PK\x03\x04") || head.starts_with(b"PK\x05\x06") {
            return self.zip(file).await;
        }
        if head.starts_with(&[0x1f, 0x8b]) {
            let gzip = MultiGzDecoder::new(file);
            // One file: the name gzip kept, or the archive's without its ending.
            let inner = gzip.header().and_then(|h| h.filename()).map(|n| String::from_utf8_lossy(n).into_owned());
            let inner = inner.unwrap_or_else(|| Path::new(name).file_stem().unwrap_or_default().to_string_lossy().into_owned());
            let mut gzip = BufReader::with_capacity(1 << 20, gzip);
            if is_tar(gzip.fill_buf().map_err(broken)?) {
                return self.tar(gzip).await;
            }
            return self.save(&inner, &mut gzip).await;
        }
        if is_tar(head) {
            return self.tar(file).await;
        }
        Err(failure("Unknown kind of archive (.gz, .tar.gz, .tgz, .tar and .zip are supported)", ""))
    }

    async fn zip(&mut self, file: impl Read + Seek) -> Result<bool, Error> {
        let mut zip = zip::ZipArchive::new(file).map_err(|e| failure("Not a valid zip: %s", e))?;
        for i in 0..zip.len() {
            let mut entry = zip.by_index(i).map_err(|e| failure("The archive is damaged: %s", e))?;
            let name = entry.name().map_or_else(|_| format!("{i}"), |n| n.into_owned());
            if entry.is_file() && !self.save(&name, &mut entry).await? {
                return Ok(false);
            }
        }
        Ok(true)
    }

    async fn tar(&mut self, stream: impl Read) -> Result<bool, Error> {
        let broken = |e: std::io::Error| failure("The archive is damaged: %s", e);
        for entry in tar::Archive::new(stream).entries().map_err(broken)? {
            let mut entry = entry.map_err(broken)?;
            let name = String::from_utf8_lossy(&entry.path_bytes()).into_owned();
            if entry.header().entry_type().is_file() && !self.save(&name, &mut entry).await? {
                return Ok(false);
            }
        }
        Ok(true)
    }

    /// Writes one file to the staging folder: a tar is read once, and where its files go is only known at its end.
    async fn save(&mut self, name: &str, from: &mut impl Read) -> Result<bool, Error> {
        let Some(name) = clean(name) else { return Ok(true) };
        if self.files.len() == MOST_FILES {
            return Err(failure("Too many files in the archive", ""));
        }
        let failed = |e: std::io::Error| failure("Unpacking failed: %s", e);
        let target = self.folder.join(STAGING).join(&name);
        fs::create_dir_all(target.parent().unwrap()).map_err(failed)?;
        let (mut file, mut buffer, mut size) = (File::create(&target).map_err(failed)?, vec![0; 256 << 10], 0);
        loop {
            let length = from.read(&mut buffer).map_err(failed)?;
            if length == 0 {
                break;
            }
            file.write_all(&buffer[..length]).map_err(failed)?;
            size += length as u64;
            self.bytes += length as u64;
            if self.bytes > MOST_BYTES {
                return Err(failure("Stopped: more than 8 GB after unpacking", ""));
            }
            if !self.goes_on().await {
                return Ok(false);
            }
        }
        self.files.push((name, size));
        Ok(self.goes_on().await)
    }

    /// Says how far it is, and lets `stop` be heard: while this program computes, none of its other functions runs.
    async fn goes_on(&mut self) -> bool {
        if self.told.elapsed() > Duration::from_millis(250) {
            self.told = Instant::now();
            tell(self.task, "unpack", Some(self.read.load(Ordering::Relaxed) as f64 / self.size.max(1) as f64), None, None);
        }
        if self.rested.elapsed() > Duration::from_millis(50) {
            wit_bindgen::yield_async().await;
            self.rested = Instant::now();
        }
        !STOPPED.load(Ordering::Relaxed)
    }

    /// Moves the files to where they belong: under `base`, when the archive has no single top folder of its own.
    fn place(&self, base: Option<&str>) -> Result<Vec<report::File>, Error> {
        if self.files.is_empty() {
            return Err(failure("The archive is empty", ""));
        }
        let failed = |e: std::io::Error| failure("Unpacking failed: %s", e);
        let mut tops = self.files.iter().map(|(name, _)| name.split_once('/').map(|(top, _)| top));
        let first = tops.next().flatten();
        let prefix = base.filter(|_| first.is_none() || tops.any(|top| top != first)).unwrap_or_default();
        let mut placed = vec![];
        for (name, size) in &self.files {
            let path = if prefix.is_empty() { name.clone() } else { format!("{prefix}/{name}") };
            let target = self.folder.join(&path);
            fs::create_dir_all(target.parent().unwrap()).map_err(failed)?;
            fs::rename(self.folder.join(STAGING).join(name), target).map_err(failed)?;
            placed.push(report::File { path, size: Some(*size), received: Some(*size), ready: None, film: None, origin: None });
        }
        _ = fs::remove_dir_all(self.folder.join(STAGING));
        Ok(placed)
    }
}

/// The files of a folder, with their paths in it.
fn list(folder: &Path, path: &str, files: &mut Vec<report::File>) {
    for entry in fs::read_dir(folder).into_iter().flatten().flatten() {
        let (name, Ok(about)) = (entry.file_name().to_string_lossy().into_owned(), entry.metadata()) else { continue };
        let path = if path.is_empty() { name } else { format!("{path}/{name}") };
        if about.is_dir() {
            list(&entry.path(), &path, files);
        } else {
            files.push(report::File { path, size: Some(about.len()), received: Some(about.len()), ready: None, film: None, origin: None });
        }
    }
}

fn is_tar(head: &[u8]) -> bool {
    head.get(257..262) == Some(b"ustar")
}

/// Keeps a name inside the folder: no "..", and no empty parts.
fn clean(name: &str) -> Option<String> {
    let name = name.replace('\\', "/");
    let parts: Vec<&str> = name.split('/').filter(|p| !p.is_empty() && *p != ".").collect();
    let first = parts.first()?;
    (!parts.contains(&"..") && *first != STAGING && *first != ARCHIVE).then(|| parts.join("/"))
}

/// The name without what says that it is an archive. None: a single file, which needs no folder.
fn base(name: &str) -> Option<&str> {
    let lower = name.to_lowercase();
    let ending = [".tar.gz", ".tgz", ".tar", ".zip"].into_iter().find(|e| lower.ends_with(e))?;
    name.get(..name.len() - ending.len())
}
