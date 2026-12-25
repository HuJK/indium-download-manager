//! What the app asks of njMule's engine. See Bridge/ed2kbridge.h for the contract; everything the linker cannot reach
//! from here is dropped.

use njmule_engine::api::download_info::DownloadInfo;
use njmule_engine::api::ed2k_link::{Ed2kLink, FileLink};
use njmule_engine::api::engine_event::EngineEvent;
use njmule_engine::config::app_directories::AppDirectories;
use njmule_engine::config::preferences::Preferences;
use njmule_engine::config::update_mode::UpdateMode;
use njmule_engine::engine::Engine;
use njmule_engine::engine::switches::Switches;
use njmule_engine::security::task_rules::{self, Peer};
use serde_json::{Value, json};
use std::ffi::{CStr, CString, c_char, c_int};
use std::net::SocketAddr;
use std::panic::{self, AssertUnwindSafe};
use std::path::Path;
use std::sync::{Mutex, Once};
use std::time::Duration;
use tokio::sync::broadcast::error::RecvError;

type Allows = extern "C" fn(*const u8, c_int, *const u8, *const c_char, u16) -> c_int;
type Event = extern "C" fn(*const c_char);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct Hooks {
    allows: Option<Allows>,
    event: Option<Event>,
}

struct Running {
    runtime: tokio::runtime::Runtime,
    engine: Engine,
}

static RUNNING: Mutex<Option<Running>> = Mutex::new(None);
static HOOKS: Mutex<Hooks> = Mutex::new(Hooks { allows: None, event: None });

fn hooks() -> Hooks {
    *HOOKS.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn text(p: *const c_char) -> String {
    if p.is_null() { String::new() } else { unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned() }
}

fn given(value: impl Into<Vec<u8>>) -> *mut c_char {
    CString::new(value).map_or(std::ptr::null_mut(), CString::into_raw)
}

fn hex(hash: &[u8; 16]) -> String {
    hash.iter().map(|b| format!("{b:02x}")).collect()
}

fn info(d: &DownloadInfo) -> Value {
    json!({ "hash": hex(&d.hash), "name": d.name, "size": d.size, "completed": d.completed, "status": d.status.name(),
            "sources": d.sources, "transferring": d.transferring, "rate": d.bytes_per_second })
}

fn tell(value: &Value) {
    if let (Some(event), Ok(line)) = (hooks().event, CString::new(value.to_string())) {
        event(line.as_ptr());
    }
}

/// Who answers for a file which peers it may reach; asked by the engine, on its threads.
fn allows(file: &[u8; 16], peer: Peer<'_>) -> bool {
    let Some(ask) = hooks().allows else { return true };
    let none = std::ptr::null();
    match peer {
        Peer::Address(SocketAddr::V4(at)) => ask(file.as_ptr(), 4, at.ip().octets().as_ptr(), none, at.port()) != 0,
        Peer::Address(SocketAddr::V6(at)) => match at.ip().to_ipv4_mapped() {
            Some(ip) => ask(file.as_ptr(), 4, ip.octets().as_ptr(), none, at.port()) != 0,
            None => ask(file.as_ptr(), 6, at.ip().octets().as_ptr(), none, at.port()) != 0,
        },
        Peer::Name(host, port) => CString::new(host).is_ok_and(|host| ask(file.as_ptr(), 0, std::ptr::null(), host.as_ptr(), port) != 0),
    }
}

/// The app's settings on top of the engine's own. What has no place in the app is off: new versions, other programs,
/// messages, the router's ports (the app has no permission for multicast).
fn preferences(current: &Preferences, wanted: &Value) -> Preferences {
    let mut p = current.clone();
    let number = |name: &str| wanted.get(name).and_then(Value::as_u64).and_then(|n| u32::try_from(n).ok());
    p.upnp = false;
    p.update_mode = UpdateMode::Off;
    p.prevent_sleep = false;
    p.show_countries = false;
    p.mcp_enabled = false;
    p.auto_connect = false;
    p.auto_clear_completed = false;
    p.remember_downloaded_files = false;
    p.remember_cancelled_files = false;
    p.backup_copies = 0;
    p.log_level = "WARN".to_owned();
    if let Some(nick) = wanted.get("nick").and_then(Value::as_str) {
        p.nick = nick.to_owned();
    }
    if let Some(port) = number("port").and_then(|n| u16::try_from(n).ok()).filter(|port| *port > 0) {
        p.tcp_port = port;
        p.udp_port = port;
    }
    p.kad_enabled = wanted.get("kad").and_then(Value::as_bool).unwrap_or(true);
    p.max_download_kibps = number("downloadLimit").unwrap_or(0);
    p.max_upload_kibps = number("uploadLimit").unwrap_or(0);
    p.max_connections = number("maxConnections").filter(|n| *n > 0).unwrap_or(200);
    p.filter_lan_addresses = wanted.get("filterLAN").and_then(Value::as_bool).unwrap_or(true);
    p
}

fn with<T>(none: T, work: impl FnOnce(&Running) -> T) -> T {
    RUNNING.lock().unwrap_or_else(std::sync::PoisonError::into_inner).as_ref().map_or(none, work)
}

fn hash(p: *const u8) -> [u8; 16] {
    let mut out = [0; 16];
    out.copy_from_slice(unsafe { std::slice::from_raw_parts(p, 16) });
    out
}

fn report(event: &EngineEvent) {
    match event {
        EngineEvent::DownloadProgress(d) => tell(&json!({ "event": "progress", "download": info(d) })),
        EngineEvent::DownloadCompleted { download, file } => {
            tell(&json!({ "event": "completed", "download": info(download), "file": file.to_string_lossy() }));
        }
        EngineEvent::DownloadFailed { download, reason } => tell(&json!({ "event": "failed", "download": info(download), "reason": reason })),
        EngineEvent::ServerConnected { server, low_id, .. } => tell(&json!({ "event": "server", "name": server.name, "low": low_id })),
        EngineEvent::ServerDisconnected { reason, .. } => tell(&json!({ "event": "serverLost", "reason": reason })),
        EngineEvent::Log(line) => tell(&json!({ "event": "log", "text": line.message })),
        _ => {}
    }
}

/// A mistake in the engine (a panic) ends what was being done, not the whole app, which hears of each: `{ event: "broken" }`.
/// Most are in tasks of the engine's own. It may have lost one it needs, so it is to be started again.
fn listen() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        panic::set_hook(Box::new(|info| {
            let said = info.payload();
            let text = said.downcast_ref::<String>().map(String::as_str).or_else(|| said.downcast_ref::<&str>().copied()).unwrap_or("no reason given");
            let place = info.location().map(|l| format!(" ({}:{})", l.file(), l.line())).unwrap_or_default();
            tell(&json!({ "event": "broken", "reason": format!("{text}{place}") }));
        }));
    });
}

fn caught<T>(or: impl FnOnce() -> T, work: impl FnOnce() -> T) -> T {
    panic::catch_unwind(AssertUnwindSafe(work)).unwrap_or_else(|_| or())
}

const BROKEN: &str = "an error in the engine";

fn start(root: &str, wanted: &Value) -> Result<Running, String> {
    let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().map_err(|e| e.to_string())?;
    let dirs = AppDirectories::under_root(Path::new(root)).map_err(|e| e.to_string())?;
    let switches = Switches { default_lists: true, automatic_connections: false, updates: false, ..Switches::QUIET };
    let engine = runtime.block_on(Engine::start_with(dirs, switches)).map_err(|e| e.to_string())?;
    engine.change_preferences(&|current| Ok(preferences(current, wanted)))?;
    let subscription = engine.subscribe();
    runtime.spawn(async move {
        subscription.missed.iter().for_each(report);
        let mut live = subscription.live;
        loop {
            match live.recv().await {
                Ok(event) => report(&event),
                // Too many at once: what they said is in edk_status, too.
                Err(RecvError::Lagged(_)) => {}
                Err(RecvError::Closed) => break,
            }
        }
    });
    Ok(Running { runtime, engine })
}

/// Null, or what went wrong.
#[unsafe(no_mangle)]
pub extern "C" fn edk_start(root: *const c_char, settings: *const c_char, given_hooks: Hooks) -> *mut c_char {
    listen();
    caught(|| given(BROKEN), || {
        *HOOKS.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = given_hooks;
        task_rules::answer_with(allows);
        let mut running = RUNNING.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if running.is_some() {
            return std::ptr::null_mut();
        }
        match start(&text(root), &serde_json::from_str(&text(settings)).unwrap_or(Value::Null)) {
            Ok(started) => {
                *running = Some(started);
                std::ptr::null_mut()
            }
            Err(e) => given(e),
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn edk_stop() {
    caught(|| (), || {
        let stopped = RUNNING.lock().unwrap_or_else(std::sync::PoisonError::into_inner).take();
        if let Some(Running { runtime, engine }) = stopped {
            runtime.block_on(async { drop(tokio::time::timeout(Duration::from_secs(4), engine.stop()).await) });
            drop(engine);
            runtime.shutdown_timeout(Duration::from_secs(1));
        }
    })
}

/// Logs in to a server and joins Kad, whichever answers.
#[unsafe(no_mangle)]
pub extern "C" fn edk_connect() -> *mut c_char {
    caught(|| given(BROKEN), || {
        with(given("not running"), |r| {
            if r.engine.preferences().kad_enabled {
                r.runtime.block_on(r.engine.connect_kad());
            }
            match r.runtime.block_on(r.engine.connect_server(None)) {
                Ok(()) => std::ptr::null_mut(),
                Err(e) => given(format!("{e:?}")),
            }
        })
    })
}

/// Name, size and hash of a file link as JSON; null: it is none.
#[unsafe(no_mangle)]
pub extern "C" fn edk_link(link: *const c_char) -> *mut c_char {
    caught(std::ptr::null_mut, || {
        match Ed2kLink::parse(&text(link)) {
            Ok(Ed2kLink::File(f)) => given(json!({ "name": f.name, "size": f.size, "hash": hex(&f.hash) }).to_string()),
            _ => std::ptr::null_mut(),
        }
    })
}

fn known(r: &Running, wanted: [u8; 16]) -> bool {
    r.runtime.block_on(r.engine.downloads()).iter().any(|d| d.hash == wanted)
}

/// Adds a link, or goes on with the download there is of it.
#[unsafe(no_mangle)]
pub extern "C" fn edk_add(link: *const c_char) -> *mut c_char {
    caught(|| given(BROKEN), || {
        let file: FileLink = match Ed2kLink::parse(&text(link)) {
            Ok(Ed2kLink::File(file)) => file,
            Ok(_) => return given("only links to files can be downloaded"),
            Err(e) => return given(e.to_string()),
        };
        with(given("not running"), |r| {
            if known(r, file.hash) {
                r.runtime.block_on(r.engine.resume_download(file.hash));
                return std::ptr::null_mut();
            }
            r.runtime.block_on(r.engine.add_download(file.clone(), Some(false))).map_or_else(given, |_| std::ptr::null_mut())
        })
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn edk_pause(file: *const u8) {
    caught(|| (), || {
        // Stopped rather than paused: it forgets its sources, so changed rules are asked about all of them again.
        with((), |r| {
            r.runtime.block_on(r.engine.stop_download(hash(file)));
        });
    })
}

/// Takes a download away, with what there is of it; or a complete one off the list, its file left where it is.
#[unsafe(no_mangle)]
pub extern "C" fn edk_remove(file: *const u8) {
    caught(|| (), || {
        with((), |r| {
            if !r.runtime.block_on(r.engine.clear_completed_download(hash(file))) {
                r.runtime.block_on(r.engine.cancel_download(hash(file)));
            }
        });
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn edk_settings(settings: *const c_char) {
    caught(|| (), || {
        let wanted: Value = serde_json::from_str(&text(settings)).unwrap_or(Value::Null);
        with((), |r| drop(r.engine.change_preferences(&|current| Ok(preferences(current, &wanted)))));
    })
}

/// Tells a download of a peer (tests).
#[unsafe(no_mangle)]
pub extern "C" fn edk_add_source(file: *const u8, address: *const c_char) -> c_int {
    caught(|| 0, || {
        let Ok(address) = text(address).parse::<SocketAddr>() else { return 0 };
        with(0, |r| c_int::from(r.runtime.block_on(r.engine.add_source(hash(file), address))))
    })
}

/// Lets a task of the engine's runtime panic (tests).
#[unsafe(no_mangle)]
pub extern "C" fn edk_break() {
    caught(|| (), || with((), |r| drop(r.runtime.spawn(async { panic!("asked to") }))));
}

/// The downloads and how we are connected, as JSON.
#[unsafe(no_mangle)]
pub extern "C" fn edk_status() -> *mut c_char {
    caught(std::ptr::null_mut, || {
        with(std::ptr::null_mut(), |r| {
            let downloads: Vec<Value> = r.runtime.block_on(r.engine.downloads()).iter().map(info).collect();
            let status = r.runtime.block_on(r.engine.status());
            let server = status.as_ref().and_then(|s| s.server.as_ref()).map(|s| s.name.clone());
            let kad = status.as_ref().and_then(|s| s.kad.as_ref()).is_some_and(|k| k.connected);
            given(json!({ "downloads": downloads, "server": server, "kad": kad, "port": r.engine.listen_port(),
                          "low": status.as_ref().is_some_and(|s| s.low_id) }).to_string())
        })
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn edk_free(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}
