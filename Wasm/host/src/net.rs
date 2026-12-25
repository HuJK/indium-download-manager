//! Sockets for programs that have none of their own: scripts. The app has looked up the name and asked its firewall before
//! anything comes here, and asks it again about whoever connects or sends something.

use crate::app::Refusal;
use crate::{caught, system};
use bytes::Bytes;
use futures::FutureExt;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::ffi::c_void;
use std::fs::{File, OpenOptions};
use std::io::{ErrorKind, Read, Seek, SeekFrom, Write};
use std::net::{IpAddr, SocketAddr};
use std::panic::AssertUnwindSafe;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, RwLock};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadHalf, WriteHalf};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::runtime::Runtime;
use tokio::task::{AbortHandle, block_in_place};

/// `json` says how it went; `data` is what was read.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Callbacks {
    pub context: *mut c_void,
    pub done: extern "C" fn(*mut c_void, id: u64, ok: bool, json: *const u8, json_length: usize, data: *const u8, length: usize),
    pub ended: extern "C" fn(*mut c_void),
}

unsafe impl Send for Callbacks {}
unsafe impl Sync for Callbacks {}

/// Between a file and a socket: so much, or so long, until the program hears how far it is.
const PIECE: u64 = 16 << 20;
const MOMENT: Duration = Duration::from_millis(300);
const CONNECT: Duration = Duration::from_secs(20);

static RUNTIME: LazyLock<Runtime> =
    LazyLock::new(|| tokio::runtime::Builder::new_multi_thread().worker_threads(2).thread_name("indium.net").enable_all().build().expect("threads for sockets"));

trait Pipe: AsyncRead + AsyncWrite + Send + Unpin {}
impl<T: AsyncRead + AsyncWrite + Send + Unpin> Pipe for T {}
type Half<T> = tokio::sync::Mutex<Option<T>>;

enum Thing {
    Stream { read: Half<ReadHalf<Box<dyn Pipe>>>, write: Half<WriteHalf<Box<dyn Pipe>>> },
    Listener(TcpListener),
    Datagrams(UdpSocket),
}

pub struct Net {
    callbacks: Callbacks,
    things: Mutex<HashMap<u64, Arc<Thing>>>,
    running: Mutex<HashMap<u64, AbortHandle>>,
    next: AtomicU64,
    /// Read while the app is told something: after `ended` it is told nothing.
    over: RwLock<bool>,
}

type Outcome = Result<(Value, Bytes), Refusal>;

fn said(value: Value) -> Outcome {
    Ok((value, Bytes::new()))
}

fn failed(error: std::io::Error) -> Refusal {
    let name = match error.kind() {
        ErrorKind::TimedOut => "TimeoutError",
        ErrorKind::NotFound => "NotFoundError",
        _ => "NetworkError",
    };
    Refusal::new(name, error.to_string())
}

fn gone() -> Refusal {
    Refusal::new("InvalidStateError", "the socket is closed")
}

fn end(address: SocketAddr) -> Value {
    json!({ "address": address.ip().to_canonical().to_string(), "port": address.port() })
}

fn number(params: &Value, key: &str) -> Option<u64> {
    params[key].as_f64().filter(|n| *n >= 0.0).map(|n| n as u64)
}

impl Net {
    pub fn new(callbacks: Callbacks) -> Arc<Self> {
        Arc::new(Self { callbacks, things: Mutex::default(), running: Mutex::default(), next: AtomicU64::new(1), over: RwLock::new(false) })
    }

    pub fn ask(self: &Arc<Self>, id: u64, method: String, params: Value, data: Bytes) {
        let net = self.clone();
        // Held until it is known, so that it cannot be over before.
        let mut running = self.running.lock().unwrap();
        let task = RUNTIME.spawn(async move {
            let outcome = AssertUnwindSafe(net.run(&method, &params, data)).catch_unwind().await.unwrap_or_else(|panic| Err(Refusal::new("Error", caught::why(&*panic))));
            if net.running.lock().unwrap().remove(&id).is_none() {
                return;
            }
            let (ok, value, data) = match outcome {
                Ok((value, data)) => (true, value, data),
                Err(refusal) => (false, refusal.json(), Bytes::new()),
            };
            let text = value.to_string();
            let over = net.over.read().unwrap();
            if *over {
                return;
            }
            (net.callbacks.done)(net.callbacks.context, id, ok, text.as_ptr(), text.len(), data.as_ptr(), data.len());
        });
        running.insert(id, task.abort_handle());
    }

    /// Nobody waits for it any more; nothing comes of it.
    pub fn cancel(&self, id: u64) {
        if let Some(task) = self.running.lock().unwrap().remove(&id) {
            task.abort();
        }
    }

    pub fn close(&self) {
        for (_, task) in self.running.lock().unwrap().drain() {
            task.abort();
        }
        self.things.lock().unwrap().clear();
        *self.over.write().unwrap() = true;
        (self.callbacks.ended)(self.callbacks.context);
    }

    fn keep(&self, thing: Thing) -> u64 {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        self.things.lock().unwrap().insert(id, Arc::new(thing));
        id
    }

    fn stream(&self, stream: TcpStream, tls: Option<Box<dyn Pipe>>) -> Result<Value, Refusal> {
        let (remote, local) = (stream_end(stream.peer_addr())?, stream_end(stream.local_addr())?);
        _ = stream.set_nodelay(true);
        let pipe: Box<dyn Pipe> = tls.unwrap_or_else(|| Box::new(stream));
        let (read, write) = tokio::io::split(pipe);
        let id = self.keep(Thing::Stream { read: Some(read).into(), write: Some(write).into() });
        Ok(json!({ "socket": id, "remote": remote, "local": local }))
    }

    async fn run(&self, method: &str, params: &Value, data: Bytes) -> Outcome {
        match method {
            "connect" => return self.connect(params).await,
            "listen" => {
                let listener = TcpListener::bind(place(params)?).await.map_err(failed)?;
                let local = stream_end(listener.local_addr())?;
                return said(json!({ "socket": self.keep(Thing::Listener(listener)), "local": local }));
            }
            "bind" => {
                let socket = UdpSocket::bind(place(params)?).await.map_err(failed)?;
                _ = socket.set_broadcast(true);
                let local = stream_end(socket.local_addr())?;
                return said(json!({ "socket": self.keep(Thing::Datagrams(socket)), "local": local }));
            }
            _ => {}
        }
        let id = number(params, "socket").unwrap_or(0);
        if method == "close" {
            self.things.lock().unwrap().remove(&id);
            return said(Value::Null);
        }
        let thing = self.things.lock().unwrap().get(&id).cloned().ok_or_else(gone)?;
        match (method, &*thing) {
            ("accept", Thing::Listener(listener)) => {
                let (stream, _) = listener.accept().await.map_err(failed)?;
                said(self.stream(stream, None)?)
            }
            ("send", Thing::Datagrams(socket)) => {
                let sent = socket.send_to(&data, place(params)?).await.map_err(failed)?;
                said(json!(sent))
            }
            ("receive", Thing::Datagrams(socket)) => {
                let mut buffer = vec![0; 65536];
                let (length, from) = socket.recv_from(&mut buffer).await.map_err(failed)?;
                buffer.truncate(length);
                Ok((end(from), buffer.into()))
            }
            ("read", Thing::Stream { read, .. }) => {
                let mut read = read.lock().await;
                let mut buffer = vec![0; number(params, "length").unwrap_or(65536).clamp(1, 1 << 20) as usize];
                let length = read.as_mut().ok_or_else(gone)?.read(&mut buffer).await.map_err(failed)?;
                buffer.truncate(length);
                Ok((json!({ "ended": length == 0 }), buffer.into()))
            }
            ("write", Thing::Stream { write, .. }) => {
                let mut write = write.lock().await;
                let write = write.as_mut().ok_or_else(gone)?;
                write.write_all(&data).await.map_err(failed)?;
                write.flush().await.map_err(failed)?;
                said(Value::Null)
            }
            ("end", Thing::Stream { write, .. }) => {
                if let Some(mut write) = write.lock().await.take() {
                    write.shutdown().await.map_err(failed)?;
                }
                said(Value::Null)
            }
            ("startTls", Thing::Stream { read, write }) => {
                let (mut read, mut write) = (read.lock().await, write.lock().await);
                let pipe = read.take().ok_or_else(gone)?.unsplit(write.take().ok_or_else(gone)?);
                let (r, w) = tokio::io::split(secure(pipe, params).await?);
                (*read, *write) = (Some(r), Some(w));
                said(Value::Null)
            }
            ("save", Thing::Stream { read, .. }) => save(read.lock().await.as_mut().ok_or_else(gone)?, params).await,
            ("sendFile", Thing::Stream { write, .. }) => send_file(write.lock().await.as_mut().ok_or_else(gone)?, params).await,
            _ => Err(Refusal::new("TypeError", format!("this socket has no {method}"))),
        }
    }

    /// `addresses`, one after another, the first that answers.
    async fn connect(&self, params: &Value) -> Outcome {
        let port = number(params, "port").and_then(|p| u16::try_from(p).ok()).ok_or_else(|| Refusal::new("TypeError", "no port"))?;
        let addresses = params["addresses"].as_array().into_iter().flatten().filter_map(|a| a.as_str()?.parse::<IpAddr>().ok());
        let mut last = Refusal::new("NetworkError", "no address to connect to");
        for address in addresses {
            let stream = match tokio::time::timeout(CONNECT, TcpStream::connect((address, port))).await {
                Ok(Ok(stream)) => stream,
                Ok(Err(error)) => {
                    last = failed(error);
                    continue;
                }
                Err(_) => {
                    last = Refusal::new("TimeoutError", "the connection timed out");
                    continue;
                }
            };
            if params["tls"].is_null() {
                return said(self.stream(stream, None)?);
            }
            let (remote, local) = (stream_end(stream.peer_addr())?, stream_end(stream.local_addr())?);
            _ = stream.set_nodelay(true);
            let (read, write) = tokio::io::split(secure(Box::new(stream), &params["tls"]).await?);
            let id = self.keep(Thing::Stream { read: Some(read).into(), write: Some(write).into() });
            return said(json!({ "socket": id, "remote": remote, "local": local }));
        }
        Err(last)
    }
}

fn stream_end(address: std::io::Result<SocketAddr>) -> Result<Value, Refusal> {
    address.map(end).map_err(failed)
}

fn place(params: &Value) -> Result<SocketAddr, Refusal> {
    let address = params["address"].as_str().and_then(|a| a.parse::<IpAddr>().ok()).ok_or_else(|| Refusal::new("TypeError", "no address"))?;
    let port = number(params, "port").unwrap_or(0);
    Ok(SocketAddr::new(address, u16::try_from(port).map_err(|_| Refusal::new("TypeError", "no such port"))?))
}

/// - params: `serverName`, and `alpn`, the protocols to offer.
async fn secure(pipe: Box<dyn Pipe>, params: &Value) -> Result<Box<dyn Pipe>, Refusal> {
    let bad = |message: String| Refusal::new("NetworkError", message);
    let mut config = system::tls().map_err(bad)?;
    let offered: Vec<Vec<u8>> = params["alpn"].as_array().into_iter().flatten().filter_map(|p| Some(p.as_str()?.as_bytes().to_vec())).collect();
    if !offered.is_empty() {
        Arc::make_mut(&mut config).alpn_protocols = offered;
    }
    let name = rustls::pki_types::ServerName::try_from(params["serverName"].as_str().unwrap_or_default().to_string()).map_err(|_| bad("invalid server name".into()))?;
    let connecting = tokio_rustls::TlsConnector::from(config).connect(name, pipe);
    match tokio::time::timeout(CONNECT, connecting).await {
        Ok(Ok(stream)) => Ok(Box::new(stream)),
        Ok(Err(error)) => Err(bad(error.to_string())),
        Err(_) => Err(Refusal::new("TimeoutError", "the TLS handshake timed out")),
    }
}

/// `path`, `offset`, `length`: from the socket into a file. `{ bytes, ended }`.
async fn save(read: &mut ReadHalf<Box<dyn Pipe>>, params: &Value) -> Outcome {
    let (path, offset) = (params["path"].as_str().unwrap_or_default(), number(params, "offset").unwrap_or(0));
    let mut file = block_in_place(|| -> std::io::Result<File> {
        let mut file = OpenOptions::new().write(true).create(true).truncate(false).open(path)?;
        file.seek(SeekFrom::Start(offset))?;
        Ok(file)
    })
    .map_err(failed)?;
    let (most, since) = (number(params, "length").unwrap_or(u64::MAX).min(PIECE), Instant::now());
    let (mut buffer, mut bytes) = (vec![0; 256 << 10], 0u64);
    while bytes < most && since.elapsed() < MOMENT {
        let room = (most - bytes).min(buffer.len() as u64) as usize;
        // What came is told even when nothing more does for a while.
        let length = match tokio::time::timeout(MOMENT, read.read(&mut buffer[..room])).await {
            Ok(length) => length.map_err(failed)?,
            Err(_) if bytes == 0 => continue_waiting(read, &mut buffer[..room]).await?,
            Err(_) => break,
        };
        if length == 0 {
            return said(json!({ "bytes": bytes, "ended": true }));
        }
        block_in_place(|| file.write_all(&buffer[..length])).map_err(failed)?;
        bytes += length as u64;
    }
    said(json!({ "bytes": bytes, "ended": false }))
}

async fn continue_waiting(read: &mut ReadHalf<Box<dyn Pipe>>, buffer: &mut [u8]) -> Result<usize, Refusal> {
    read.read(buffer).await.map_err(failed)
}

/// `path`, `offset`, `length`: from a file into the socket. `{ bytes, ended }`.
async fn send_file(write: &mut WriteHalf<Box<dyn Pipe>>, params: &Value) -> Outcome {
    let (path, offset) = (params["path"].as_str().unwrap_or_default(), number(params, "offset").unwrap_or(0));
    let mut file = block_in_place(|| -> std::io::Result<File> {
        let mut file = File::open(path)?;
        file.seek(SeekFrom::Start(offset))?;
        Ok(file)
    })
    .map_err(failed)?;
    let (most, since) = (number(params, "length").unwrap_or(u64::MAX).min(PIECE), Instant::now());
    let (mut buffer, mut bytes) = (vec![0; 256 << 10], 0u64);
    while bytes < most && since.elapsed() < MOMENT {
        let room = (most - bytes).min(buffer.len() as u64) as usize;
        let length = block_in_place(|| file.read(&mut buffer[..room])).map_err(failed)?;
        if length == 0 {
            write.flush().await.map_err(failed)?;
            return said(json!({ "bytes": bytes, "ended": true }));
        }
        write.write_all(&buffer[..length]).await.map_err(failed)?;
        bytes += length as u64;
    }
    write.flush().await.map_err(failed)?;
    said(json!({ "bytes": bytes, "ended": false }))
}
