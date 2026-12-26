//! What an instance has of the system: WASI, held to the app's rules. Connections are allowed by the app one by one, names
//! are looked up by the app, HTTP requests are made by the app, and what is printed goes to the plug-in's log.

use crate::app::{App, Refusal};
use crate::folders::{self, Place, Shown};
use crate::names;
use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use bytes::Bytes;
use http_body_util::{BodyExt, Full};
use serde_json::json;
use std::io;
use std::path::Path;
use std::pin::Pin;
use std::sync::{Arc, LazyLock, Mutex};
use std::task::{Context, Poll};
use tokio::io::AsyncWrite;
use wasmtime::component::{Linker, ResourceTable};
use wasmtime::{StoreLimits, StoreLimitsBuilder};
use wasmtime_wasi::cli::{IsTerminal, StdoutStream};
use wasmtime_wasi::sockets::SocketAddrUse;
use wasmtime_wasi::{WasiCtx, WasiCtxBuilder, WasiCtxView, WasiView};
use wasmtime_wasi_http::{RequestOptions, WasiBody, WasiHttpCtx, WasiHttpCtxView, WasiHttpHooks, WasiHttpView};
use wasmtime_wasi_tls::{TlsProvider, TlsStream, TlsTransport, WasiTlsCtx, WasiTlsCtxBuilder, WasiTlsCtxView, WasiTlsView};

pub struct State {
    pub app: Arc<App>,
    pub limits: StoreLimits,
    wasi: WasiCtx,
    pub table: ResourceTable,
    pub shown: Shown,
    http: WasiHttpCtx,
    requests: Requests,
    tls: WasiTlsCtx,
}

impl State {
    /// - places: folders, by the names the program knows them by.
    pub fn new(app: Arc<App>, places: &[(String, Place)], argument: &str, memory: usize) -> wasmtime::Result<Self> {
        let mut wasi = WasiCtxBuilder::new();
        wasi.arg(argument).stdout(Lines::new(&app, "info")).stderr(Lines::new(&app, "warn"));
        for (name, place) in places {
            wasi.preopened_dir(Path::new(&place.path), name, place.perms())?;
        }
        // Files are read and written here, on the instance's own thread: what `folders::AtOnce` needs.
        wasi.allow_blocking_current_thread(true);
        // Names only through the app (`names`), which holds them to the firewall.
        wasi.allow_tcp(true).allow_udp(true).allow_ip_name_lookup(false);
        let asked = app.clone();
        wasi.socket_addr_check(move |address, reason| {
            let reason = match reason {
                SocketAddrUse::TcpBind => "tcpBind",
                SocketAddrUse::TcpListen => "tcpListen",
                SocketAddrUse::TcpAccept => "tcpAccept",
                SocketAddrUse::TcpConnect => "tcpConnect",
                SocketAddrUse::UdpBind => "udpBind",
                SocketAddrUse::UdpSend => "udpSend",
                SocketAddrUse::UdpReceive => "udpReceive",
            };
            let answer = asked.ask_now("socket.allow", &json!({ "use": reason, "address": address.ip().to_string(), "port": address.port() }));
            Box::pin(async move { answer.is_ok_and(|v| v == true) })
        });
        Ok(Self {
            limits: StoreLimitsBuilder::new().memory_size(memory).build(),
            wasi: wasi.build(),
            table: ResourceTable::new(),
            shown: Shown::new(places),
            http: WasiHttpCtx::new(),
            requests: Requests(app.clone()),
            tls: WasiTlsCtxBuilder::new().provider(Box::new(Tls)).build(),
            app,
        })
    }
}

impl WasiView for State {
    fn ctx(&mut self) -> WasiCtxView<'_> {
        WasiCtxView { ctx: &mut self.wasi, table: &mut self.table }
    }
}

impl WasiHttpView for State {
    fn http(&mut self) -> WasiHttpCtxView<'_> {
        WasiHttpCtxView { hooks: &mut self.requests, table: &mut self.table, ctx: &mut self.http }
    }
}

impl WasiTlsView for State {
    fn tls(&mut self) -> WasiTlsCtxView<'_> {
        WasiTlsCtxView { table: &mut self.table, ctx: &mut self.tls }
    }
}

pub fn add_to_linker(linker: &mut Linker<State>) -> wasmtime::Result<()> {
    wasmtime_wasi::p3::add_to_linker(linker)?;
    wasmtime_wasi_http::p3::add_to_linker(linker)?;
    wasmtime_wasi_tls::p3::add_to_linker(linker)?;
    // What a language's own library may still be made for.
    wasmtime_wasi::p2::add_to_linker_async(linker)?;
    wasmtime_wasi_http::p2::add_only_http_to_linker_async(linker)?;
    linker.allow_shadowing(true);
    folders::add_to_linker(linker)?;
    names::add_to_linker(linker)
}

/// `wasi:http`: the app makes the request, as it does for `http.fetch`.
struct Requests(Arc<App>);

type HttpResult<T> = Result<T, wasmtime_wasi_http::Error>;
type Rest = Box<dyn Future<Output = HttpResult<()>> + Send>;

impl WasiHttpHooks for Requests {
    fn send_request(&mut self, request: http::Request<WasiBody>, _: Option<RequestOptions>, _: Rest) -> Box<dyn Future<Output = HttpResult<(http::Response<WasiBody>, Rest)>> + Send> {
        let app = self.0.clone();
        Box::new(async move {
            let (head, body) = request.into_parts();
            let body = body.collect().await?.to_bytes();
            let headers: Vec<_> = head.headers.iter().map(|(name, value)| json!([name.as_str(), String::from_utf8_lossy(value.as_bytes())])).collect();
            let mut request = json!({ "url": head.uri.to_string(), "method": head.method.as_str(), "headers": headers, "redirect": "manual" });
            if !body.is_empty() {
                request["body"] = BASE64.encode(&body).into();
            }
            let answer = app.ask("http.fetch", json!({ "request": request })).await.map_err(failed)?;
            let mut response = http::Response::builder().status(answer["status"].as_u64().unwrap_or(0) as u16);
            for header in answer["headers"].as_array().into_iter().flatten() {
                if let (Some(name), Some(value)) = (header[0].as_str(), header[1].as_str()) {
                    response = response.header(name, value);
                }
            }
            let bytes = Bytes::from(BASE64.decode(answer["body"].as_str().unwrap_or_default()).unwrap_or_default());
            let body = Full::new(bytes).map_err(|never| match never {}).boxed_unsync();
            let response = response.body(body).map_err(|e| failed(Refusal::new("TypeError", e.to_string())))?;
            Ok((response, Box::new(async { Ok(()) }) as Rest))
        })
    }
}

fn failed(refusal: Refusal) -> wasmtime_wasi_http::Error {
    use wasmtime_wasi_http::p3::bindings::http::types::ErrorCode;
    match refusal.name.as_str() {
        "NotAllowedError" => ErrorCode::HttpRequestDenied.into(),
        _ => ErrorCode::InternalError(Some(refusal.message)).into(),
    }
}

/// TLS with the system's own judgement of certificates.
pub fn tls() -> Result<Arc<rustls::ClientConfig>, String> {
    static CONFIG: LazyLock<Result<Arc<rustls::ClientConfig>, String>> = LazyLock::new(|| {
        // (Deprecated for having no post-quantum key exchange; the other one is several times as large.)
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let builder = rustls::ClientConfig::builder_with_provider(provider).with_safe_default_protocol_versions().map_err(|e| e.to_string())?;
        #[cfg(target_os = "android")]
        let builder = builder.with_root_certificates(trusted()?);
        #[cfg(not(target_os = "android"))]
        let builder = rustls_platform_verifier::BuilderVerifierExt::with_platform_verifier(builder).map_err(|e| e.to_string())?;
        Ok(Arc::new(builder.with_no_client_auth()))
    });
    CONFIG.clone()
}

/// The certificates the system trusts, one to a file: in a part that is updated by itself since Android 14.
#[cfg(target_os = "android")]
fn trusted() -> Result<rustls::RootCertStore, String> {
    use rustls::pki_types::{CertificateDer, pem::PemObject as _};
    let folder = ["/apex/com.android.conscrypt/cacerts", "/system/etc/security/cacerts"].into_iter().find_map(|path| std::fs::read_dir(path).ok());
    let mut roots = rustls::RootCertStore::empty();
    roots.add_parsable_certificates(folder.into_iter().flatten().flatten().filter_map(|file| CertificateDer::from_pem_file(file.path()).ok()));
    if roots.is_empty() { Err("the system's certificates cannot be read".into()) } else { Ok(roots) }
}

/// `wasi:tls`.
struct Tls;

struct Secure(tokio_rustls::client::TlsStream<Box<dyn TlsTransport>>);

impl TlsProvider for Tls {
    fn connect(&self, server: String, transport: Box<dyn TlsTransport>) -> Pin<Box<dyn Future<Output = Result<Box<dyn TlsStream>, wasmtime_wasi_tls::Error>> + Send>> {
        Box::pin(async move {
            let config = tls().map_err(wasmtime_wasi_tls::Error::msg)?;
            let name = rustls::pki_types::ServerName::try_from(server).map_err(|_| wasmtime_wasi_tls::Error::msg("invalid server name"))?;
            let stream = tokio_rustls::TlsConnector::from(config).connect(name, transport).await.map_err(|e| wasmtime_wasi_tls::Error::msg(e.to_string()))?;
            Ok(Box::new(Secure(stream)) as Box<dyn TlsStream>)
        })
    }
}

impl TlsStream for Secure {}

impl tokio::io::AsyncRead for Secure {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buffer: &mut tokio::io::ReadBuf<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_read(cx, buffer)
    }
}

impl AsyncWrite for Secure {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, data: &[u8]) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.0).poll_write(cx, data)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_shutdown(cx)
    }
}

/// What the program prints, a line at a time.
#[derive(Clone)]
struct Lines {
    app: Arc<App>,
    level: &'static str,
    rest: Arc<Mutex<Vec<u8>>>,
}

impl Lines {
    fn new(app: &Arc<App>, level: &'static str) -> Self {
        Self { app: app.clone(), level, rest: Arc::default() }
    }
}

impl IsTerminal for Lines {
    fn is_terminal(&self) -> bool {
        false
    }
}

impl StdoutStream for Lines {
    fn async_stream(&self) -> Box<dyn AsyncWrite + Send + Sync> {
        Box::new(self.clone())
    }
}

impl AsyncWrite for Lines {
    fn poll_write(self: Pin<&mut Self>, _: &mut Context<'_>, data: &[u8]) -> Poll<io::Result<usize>> {
        const LONGEST: usize = 16 << 10;
        let mut rest = self.rest.lock().unwrap();
        for part in data.split_inclusive(|b| *b == b'\n') {
            rest.extend_from_slice(part);
            if part.ends_with(b"\n") || rest.len() > LONGEST {
                let line = std::mem::take(&mut *rest);
                self.app.log(self.level, String::from_utf8_lossy(&line).trim_end());
            }
        }
        Poll::Ready(Ok(data.len()))
    }
    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}
