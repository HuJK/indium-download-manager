//! The probe as a WebAssembly component, for one task and (feature `daemon`) as a daemon: see ../../README.md.

#[cfg(feature = "daemon")]
wit_bindgen::generate!({ world: "daemon-program", path: "../../../../../../Wasm/wit", generate_all });
#[cfg(not(feature = "daemon"))]
wit_bindgen::generate!({ world: "task-program", path: "../../../../../../Wasm/wit", generate_all });

use exports::indium::plugin::engine::{Answer, Begin, Change, ChildNews, Guest, Listing, Offer, PageDetail, StopReason, TaskFile, TaskKind, WantedFile, WebPage};
use futures::channel::oneshot;
use indium::plugin::types::{Any, Error, FileSpec, Login, PickedFile, Request, Subtask, TaskState};
use indium::plugin::{context, crypto, file as picked, files, folder, http, jar, media, page as pages, prompt, report, storage, subtasks, web};
use serde_json::{Map, Value, json};
use std::collections::HashMap;
use std::io::{Read as _, Write as _};
use std::sync::Mutex;

/// What WASI itself has for the network, instead of the app's functions.
#[cfg(target_env = "p3")]
mod wasi {
    use super::{Error, Value, json};
    use wasip3::http::{client, types::{ErrorCode, Fields, Request, Response, Scheme}};
    use wasip3::sockets::types::{IpAddressFamily, IpSocketAddress, Ipv4SocketAddress, TcpSocket};
    use wasip3::{wit_future, wit_stream};

    mod bindings {
        wit_bindgen::generate!({ inline: "package probe:tls; world probe-tls { import wasi:tls/client@0.3.0-draft; }", path: "wit", generate_all });
    }
    use bindings::wasi::tls::client::Connector;

    pub async fn http(authority: &str, path: &str) -> Result<Value, Error> {
        let failed = |e: ErrorCode| Error { name: "Error".into(), message: format!("{e:?}") };
        let (_, trailers) = wit_future::new(|| Ok(None));
        let (request, _) = Request::new(Fields::new(), None, trailers, None);
        _ = request.set_scheme(Some(&Scheme::Http));
        _ = request.set_authority(Some(authority));
        _ = request.set_path_with_query(Some(path));
        let response = client::send(request).await.map_err(failed)?;
        let status = response.get_status_code();
        let (_, done) = wit_future::new(|| Ok(()));
        let (body, _) = Response::consume_body(response, done);
        Ok(json!({ "status": status, "body": String::from_utf8_lossy(&body.collect().await) }))
    }

    /// The app does the TLS; this program sees what is inside.
    pub async fn tls(port: u16, name: &str, address: (u8, u8, u8, u8)) -> Result<String, String> {
        let socket = TcpSocket::create(IpAddressFamily::Ipv4).map_err(|e| format!("{e:?}"))?;
        socket.connect(IpSocketAddress::Ipv4(Ipv4SocketAddress { port, address })).await.map_err(|e| format!("{e:?}"))?;
        let connector = Connector::new();
        let (mut clear, outgoing) = wit_stream::new();
        let (sealed, _closed) = connector.send(outgoing);
        let _sent = socket.send(sealed);
        let (incoming, _received) = socket.receive();
        let (mut opened, _ended) = connector.receive(incoming);
        Connector::connect(connector, name.into()).await.map_err(|e| e.to_debug_string())?;
        clear.write_all(format!("GET / HTTP/1.1\r\nHost: {name}\r\nConnection: close\r\n\r\n").into_bytes()).await;
        let first = opened.next().await.map(|b| b as char);
        Ok(format!("{first:?}"))
    }
}

/// The same with WASI 0.2, which has no TLS.
#[cfg(target_env = "p2")]
mod wasi {
    use super::{Error, Value, json};
    use wasip2::http::{outgoing_handler, types::{ErrorCode, Fields, OutgoingRequest, Scheme}};

    pub async fn http(authority: &str, path: &str) -> Result<Value, Error> {
        let failed = |e: ErrorCode| Error { name: "Error".into(), message: format!("{e:?}") };
        let request = OutgoingRequest::new(Fields::new());
        _ = request.set_scheme(Some(&Scheme::Http));
        _ = request.set_authority(Some(authority));
        _ = request.set_path_with_query(Some(path));
        let coming = outgoing_handler::handle(request, None).map_err(failed)?;
        coming.subscribe().block();
        let response = coming.get().unwrap().unwrap().map_err(failed)?;
        let (status, body) = (response.status(), response.consume().unwrap());
        let stream = body.stream().unwrap();
        let mut all = vec![];
        while let Ok(part) = stream.blocking_read(1 << 16) {
            all.extend(part);
        }
        Ok(json!({ "status": status, "body": String::from_utf8_lossy(&all) }))
    }

    pub async fn tls(_: u16, _: &str, _: (u8, u8, u8, u8)) -> Result<String, String> {
        Err("no TLS".into())
    }
}

struct Probe;

/// What a scenario waits for, by task and kind of event.
static WAITING: Mutex<Option<HashMap<String, oneshot::Sender<Value>>>> = Mutex::new(None);

fn next(task: &str, kind: &str) -> oneshot::Receiver<Value> {
    let (sender, receiver) = oneshot::channel();
    WAITING.lock().unwrap().get_or_insert_default().insert(format!("{task}{kind}"), sender);
    receiver
}

fn came(task: &str, kind: &str, value: Value) {
    if let Some(sender) = WAITING.lock().unwrap().get_or_insert_default().remove(&format!("{task}{kind}")) {
        _ = sender.send(value);
    }
}

async fn waited(receiver: oneshot::Receiver<Value>) -> Value {
    receiver.await.unwrap_or(Value::Null)
}

fn value(any: &Any) -> Value {
    serde_json::from_str(&any.json).unwrap()
}

fn any(value: &Value) -> Any {
    Any { json: value.to_string() }
}

fn object(list: &[(String, Any)]) -> Value {
    Value::Object(list.iter().map(|(k, v)| (k.clone(), value(v))).collect())
}

fn texts(list: &[(String, String)]) -> Value {
    Value::Object(list.iter().map(|(k, v)| (k.clone(), Value::from(v.as_str()))).collect())
}

fn setting(name: &str) -> String {
    object(&context::settings())[name].as_str().unwrap_or_default().into()
}

fn name_of<T>(result: Result<T, Error>) -> Value {
    result.err().map_or(Value::Null, |e| e.name.into())
}

fn io(error: std::io::Error) -> Error {
    Error { name: "Error".into(), message: error.to_string() }
}

fn state(state: TaskState) -> &'static str {
    match state {
        TaskState::Queued => "queued",
        TaskState::Downloading => "downloading",
        TaskState::Completed => "completed",
        TaskState::Paused => "paused",
        _ => "other",
    }
}

fn address(url: String) -> Request {
    Request { url, method: None, headers: vec![], body: None, cookies: None, proxy: None, fingerprint: None, skip_verify: None, labels: vec![] }
}

fn file(name: &str, request: Option<Request>) -> FileSpec {
    FileSpec { name: Some(name.into()).filter(|n: &String| !n.is_empty()), path: None, size: None, request, ref_: None, labels: vec![] }
}

fn told(phase: &str) -> report::Amounts {
    report::Amounts { stage: None, fraction: None, received: Some(0), expected: None, rate: None, upload_rate: None, phase: Some(phase.into()), info: vec![] }
}

fn field(name: &str, title: &str) -> prompt::Field {
    prompt::Field { name: name.into(), title: title.into(), type_: "string".into(), description: None, value: None, options: vec![], required: None }
}

fn question(title: &str, message: Option<&str>) -> prompt::Question {
    prompt::Question { id: None, title: Some(title.into()), message: message.map(Into::into) }
}

fn request(url: String) -> http::FetchRequest {
    http::FetchRequest {
        url, method: None, headers: vec![], body: None, credentials: None, redirect: None, proxy: None, fingerprint: None, skip_verify: None, timeout: None, task: None,
    }
}

fn load(url: &str) -> pages::Load {
    pages::Load { url: Some(url.into()), until: None, timeout: None, user_agent: None, record: None }
}

async fn scenario(name: &str, begin: &Begin) -> Result<Option<Value>, Error> {
    let task = &begin.task;
    Ok(Some(match name {
        "context" => json!({ "api": context::api_version(), "word": setting("word"), "languages": context::languages(), "language": context::language(), "texts": texts(&context::texts()) }),
        "begin" => {
            let files: Vec<_> = begin.files.iter().map(|f| json!({ "name": f.name, "path": f.path, "size": f.size })).collect();
            let kind = match begin.kind {
                TaskKind::File => "file",
                TaskKind::Folder => "folder",
                TaskKind::Unknown => "unknown",
            };
            json!({
                "files": files, "kind": kind, "name": begin.name, "saved": begin.saved.as_ref().map(value), "children": vec![0; begin.children.len()],
                "pages": vec![0; begin.pages.len()], "choose": begin.choose, "file": begin.file.as_ref().map(|f| f.name.clone()),
                "url": begin.descriptor.requests[0].url, "headers": texts(&begin.descriptor.requests[0].headers), "options": object(&begin.descriptor.options),
            })
        }
        "play" => {
            let event = next(task, "priority");
            report::set_file_name(task, "film.mkv");
            report::files(task, &[report::File { path: "film.mkv".into(), size: Some(100), received: Some(40), ready: Some(vec![(0, 40)]), film: None, origin: None }]);
            report::progress(
                task,
                &report::Amounts { received: Some(40), expected: Some(100), rate: Some(7), info: vec![("peers".into(), any(&"3".into()))], ..told("half") },
            );
            waited(event).await
        }
        "work" => {
            let stage = |id: &str, title: &str, weight| report::Stage { id: id.into(), title: title.into(), weight };
            report::stages(task, &[stage("get", "Getting", 80.0), stage("make", "Making", 20.0)]);
            report::fields(task, &[("depth".into(), report::Field { value: Some(any(&4.into())), enabled: Some(false), shown: None, title: Some("Deep".into()) })]);
            let origin = Request { headers: vec![("X-Probe".into(), "1".into())], ..address(format!("{}/film.mkv", setting("server"))) };
            report::files(task, &[report::File { path: "film.mkv".into(), size: Some(100), received: None, ready: None, film: None, origin: Some(origin) }]);
            report::state(task, &report::TaskStatus::Elsewhere);
            let mut heard = vec![];
            for i in 0..4 {
                let event = next(task, "update");
                report::progress(task, &report::Amounts { stage: Some("make".into()), fraction: Some(0.5), received: None, upload_rate: Some(5), ..told(&format!("heard {i}")) });
                heard.push(waited(event).await);
            }
            json!({ "heard": heard, "idle": begin.idle, "again": begin.again })
        }
        "folder" => {
            let at = |path: &str| format!("{}/{path}", begin.folder);
            std::fs::create_dir_all(at("sub")).map_err(io)?;
            std::fs::write(at("sub/a.txt"), "hello").map_err(io)?;
            std::fs::OpenOptions::new().append(true).open(at("sub/a.txt")).map_err(io)?.write_all(b" there").map_err(io)?;
            std::fs::rename(at("sub/a.txt"), at("b.txt")).map_err(io)?;
            json!({
                "text": std::fs::read_to_string(at("b.txt")).map_err(io)?, "size": std::fs::metadata(at("b.txt")).map_err(io)?.len(),
                "old": std::fs::exists(at("sub/a.txt")).map_err(io)?, "outside": std::fs::read_to_string(at("../outside")).is_err(),
            })
        }
        "names" => {
            let can = files::info(Some(task))?;
            std::fs::create_dir_all(format!("{}/.config", begin.folder)).map_err(io)?;
            std::fs::write(format!("{}/.config/a.txt", begin.folder), "dot").map_err(io)?;
            std::fs::write(format!("{}/b.txt", begin.folder), "one").map_err(io)?;
            let file = |path: &str| report::File { path: path.into(), size: Some(3), received: Some(3), ready: None, film: None, origin: None };
            report::files(task, &[file(".config/a.txt"), file("b.txt")]);
            json!({
                "colon": std::fs::write(format!("{}/a:b", begin.folder), "x").is_err(), "own": files::info(None)?.mode, "mode": can.mode, "names": can.names,
                "forbidden": can.forbidden, "reserved": can.reserved, "maxName": can.max_name,
            })
        }
        "storage" => {
            let before = storage::get("k")?;
            storage::set("k", "v")?;
            let (now, keys) = (storage::get("k")?, storage::keys()?);
            storage::remove("k")?;
            json!({ "before": before, "now": now, "keys": keys.into_iter().filter(|k| k == "k").collect::<Vec<_>>(), "after": storage::get("k")?, "full": storage::set("full", "v").err().map(|e| e.name) })
        }
        "crypto" => {
            let bytes = |n: u8, from: u8| (0..n).map(|i| i + from).collect::<Vec<u8>>();
            let hex = |b: &[u8]| b.iter().map(|x| format!("{x:02x}")).collect::<String>();
            let data = bytes(100, 0);
            let mut answer = json!({ "digest": hex(&crypto::digest("SHA-256", &data)?), "empty": hex(&crypto::digest("SHA-1", &[])?), "hmac": hex(&crypto::hmac("SHA-512", &bytes(20, 7), &data)?) });
            for (short, name, iv, counter_length, additional_data) in [("cbc", "AES-CBC", bytes(16, 1), None, None), ("ctr", "AES-CTR", vec![255; 16], Some(32), None), ("gcm", "AES-GCM", bytes(12, 0), None, Some(bytes(3, 0)))] {
                let cipher = crypto::Cipher { name: name.into(), key: bytes(32, 100), iv, counter_length, additional_data };
                let mut made = crypto::encrypt(&cipher, &data)?;
                answer[short] = json!([hex(&crypto::digest("SHA-1", &made)?), crypto::decrypt(&cipher, &made)? == data]);
                if short == "gcm" {
                    made[0] ^= 1;
                    answer["altered"] = crypto::decrypt(&cipher, &made).err().map(|e| e.name).into();
                }
            }
            answer["unknown"] = crypto::digest("MD5", &data).err().map(|e| e.name).into();
            answer
        }
        // Folders of the user's: with the functions of the handle, and with WASI's.
        "handles" => {
            let ask = |id: &str, title: &str, write: bool| {
                prompt::folder(Some(task.clone()), write, false, prompt::Question { id: Some(id.into()), title: Some(title.into()), message: None })
            };
            let (work, again, look) = (ask("work", "Work", true).await?.unwrap(), ask("work", "Work", true).await?.unwrap(), ask("look", "Look", false).await?.unwrap());
            let id = work.id.clone();
            let read = async |path: &str, offset: u64, length: u32| folder::read(id.clone(), path.into(), offset, length).await.map(|b| String::from_utf8(b).unwrap());
            let mut answer = json!({ "about": [work.kind, work.name, work.writable, look.writable], "same": again.id == id, "mode": folder::info(id.clone()).await?.mode });
            answer["list"] = folder::list(id.clone(), "".into()).await?.into_iter().map(|e| json!([e.name, e.folder, e.size])).collect();
            answer["part"] = read("sub/b.txt", 1, 2).await?.into();
            folder::write(id.clone(), "new/c.txt".into(), None, b"one".to_vec()).await?;
            folder::write(id.clone(), "new/c.txt".into(), Some(3), b"two".to_vec()).await?;
            answer["written"] = read("new/c.txt", 0, 100).await?.into();
            folder::move_(id.clone(), "a.txt".into(), "sub/a.txt".into()).await?;
            folder::make(id.clone(), "empty".into()).await?;
            answer["errors"] = json!([
                name_of(read("none", 0, 1).await), name_of(read("../out", 0, 1).await), name_of(read("link", 0, 9).await), name_of(folder::remove(id.clone(), "sub".into()).await),
                name_of(folder::remove(id.clone(), "empty".into()).await), name_of(folder::write(look.id.clone(), "x".into(), None, b"x".to_vec()).await), name_of(folder::remove(look.id.clone(), "r.txt".into()).await),
            ]);
            let (at, there) = (files::mount(id.clone()).await?, files::mount(look.id).await?);
            std::fs::write(format!("{at}/native.txt"), "from inside").map_err(io)?;
            answer["mounted"] = json!({
                "read": std::fs::read_to_string(format!("{at}/new/c.txt")).map_err(io)?, "moved": std::fs::exists(format!("{at}/sub/a.txt")).map_err(io)?, "back": read("native.txt", 0, 100).await?,
                "missing": std::fs::read(format!("{at}/none")).is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound), "look": std::fs::read_to_string(format!("{there}/r.txt")).map_err(io)?,
                "write": std::fs::write(format!("{there}/x.txt"), "x").is_err(), "remove": std::fs::remove_file(format!("{there}/r.txt")).is_err(),
            });
            answer["leaks"] = std::fs::read_to_string(format!("{at}/link")).is_ok_and(|t| t.contains("secret")).into();
            files::unmount(id.clone()).await?;
            answer["gone"] = std::fs::read(format!("{at}/native.txt")).is_err().into();
            answer["still"] = read("native.txt", 0, 100).await?.into();
            answer
        }
        // The user takes a folder back.
        "lost" => {
            let event = next(task, "priority");
            let about = prompt::Question { id: Some("work".into()), title: Some("Work".into()), message: None };
            let work = prompt::folder(Some(task.clone()), true, false, about).await?.unwrap();
            let at = files::mount(work.id.clone()).await?;
            report::progress(task, &told(&std::fs::read_to_string(format!("{at}/native.txt")).map_err(io)?));
            waited(event).await;
            json!({ "functions": name_of(folder::read(work.id, "native.txt".into(), 0, 1).await), "native": std::fs::read(format!("{at}/native.txt")).is_err() })
        }
        "subtask" => {
            let done = next(task, "finished");
            let order = subtasks::Order { files: vec![file("data.bin", Some(address(setting("server") + "/data.bin")))], engine: None, options: vec![], firewall: None };
            let child = subtasks::create(task.clone(), order).await?;
            let last = waited(done).await;
            json!({ "engine": child.engine, "first": state(child.state), "same": last["id"] == child.id.as_str(), "state": last["state"], "files": last["files"] })
        }
        "refused" => {
            let order = subtasks::Order { files: vec![file("", Some(address("file:///etc/passwd".into())))], engine: None, options: vec![], firewall: None };
            json!({
                "scheme": name_of(subtasks::create(task.clone(), order).await), "page": name_of(web::open(Some(task.clone()), load("https://elsewhere.test/")).await),
                "host": name_of(http::fetch(request("https://elsewhere.test/".into())).await),
            })
        }
        "page" => {
            let message = next(task, "message");
            let page = web::open(Some(task.clone()), load("https://a.test/page")).await?;
            let answer = pages::evaluate(page.id.clone(), "return arg.x".into(), any(&json!({ "x": [1, "two"] }))).await?;
            let event = waited(message).await;
            let pages = web::pages(Some(task.clone())).await?.len();
            pages::close(page.id).await?;
            json!({
                "url": page.url, "title": page.title, "value": value(&answer), "data": event["data"], "from": event["from"], "mainFrame": event["mainFrame"], "pages": pages,
                "left": web::pages(Some(task.clone())).await?.len(),
            })
        }
        "ask" => {
            let form = prompt::form(Some(task.clone()), vec![field("word", "Word")], question("Password", Some("Which?"))).await?;
            let names = ["a", "b", "c"];
            let offered = names.iter().map(|n| prompt::Offered { name: (*n).into(), path: (*n == "b").then(|| "sub".into()), size: (*n == "b").then_some(3) }).collect();
            let files = prompt::files(Some(task.clone()), offered).await?;
            let closed = prompt::form(Some(task.clone()), vec![field("word", "Word")], question("Again", None)).await?;
            json!({
                "form": form.map(|f| object(&f)), "files": files.map(|f| f.into_iter().map(|i| names[i as usize]).collect::<Vec<_>>()), "closed": closed.map(|f| object(&f)),
            })
        }
        "fetch" => {
            let mut asked = request(setting("server") + "/echo?q=1");
            (asked.method, asked.headers, asked.body) = (Some("POST".into()), vec![("X-Probe".into(), "yes".into())], Some(b"body".to_vec()));
            let response = http::fetch(asked).await?;
            let kind = response.headers.iter().find(|(name, _)| name.eq_ignore_ascii_case("content-type")).map(|(_, v)| v);
            json!({ "status": response.status, "type": kind, "body": String::from_utf8_lossy(&response.body) })
        }
        "jar" => {
            let here = async || jar::has("a.test".into(), "sid".into()).await;
            let before = here().await?;
            jar::save("mine".into()).await?;
            jar::clear().await?;
            let cleared = here().await?;
            jar::load("mine".into()).await?;
            let list = jar::list().await?;
            let cookies: Vec<_> = jar::read("https://a.test/".into()).await?.into_iter().map(|c| json!([c.name, c.value])).collect();
            jar::remove("mine".into()).await?;
            json!({
                "before": before, "cleared": cleared, "loaded": here().await?, "list": list, "cookies": cookies,
                "other": name_of(jar::read("https://elsewhere.test/".into()).await), "left": jar::list().await?,
            })
        }
        "media" => {
            let words = |list: &[&str]| list.iter().map(|w| w.to_string()).collect::<Vec<_>>();
            let probed = media::ffprobe(task.clone(), words(&["b.txt"]), None).await?;
            let run = media::start(task.clone(), words(&["-i", "b.txt", "out.mp4"]), None).await?;
            let mut last = None;
            while let Some(progress) = media::next(run.clone()).await? {
                last = progress.seconds;
            }
            json!({ "probed": value(&probed), "last": last, "failed": name_of(media::ffmpeg(task.clone(), words(&["fail"]), None).await) })
        }
        "socket" => {
            let place = setting("server").trim_start_matches("http://").to_string();
            let mut stream = std::net::TcpStream::connect(place).map_err(io)?;
            stream.write_all(b"GET /data.bin HTTP/1.0\r\nHost: probe\r\n\r\n").map_err(io)?;
            let mut all = String::new();
            stream.read_to_string(&mut all).map_err(io)?;
            let (head, body) = all.split_once("\r\n\r\n").unwrap_or_default();
            json!({ "answer": head.split(' ').nth(1), "body": body, "refused": std::net::TcpStream::connect("10.9.9.9:80").is_err() })
        }
        "settings" => {
            let event = next("", "settings");
            report::progress(task, &told("listening"));
            let mut event = waited(event).await;
            event["now"] = setting("word").into();
            event
        }
        "update" => {
            let event = next(task, "update");
            report::progress(task, &told("listening"));
            waited(event).await
        }
        "fail" => return Err(Error { name: "MessageError".into(), message: "told you".into() }),
        "login" => {
            report::state(task, &report::TaskStatus::NeedsLogin(Login { account: Some("site".into()), message: Some("again".into()) }));
            return Ok(None);
        }
        "stop" => {
            report::progress(task, &told("listening"));
            return Ok(None);
        }
        "wasi" => {
            let server = setting("server").trim_start_matches("http://").to_string();
            // Names the app looks up, or not.
            let is_there = |name: &str| std::net::ToSocketAddrs::to_socket_addrs(&(name, 80)).is_ok_and(|mut found| found.any(|a| a.ip().is_loopback()));
            json!({
                "http": wasi::http(&server, "/data.bin").await?, "refused": wasi::http("elsewhere.test", "/").await.is_err(),
                "names": [is_there("localhost"), is_there("elsewhere.test")],
            })
        }
        // A TLS server: `host` and `port` in the task's options.
        "tls" => {
            let options = object(&begin.descriptor.options);
            let (host, port) = (options["host"].as_str().unwrap_or_default(), options["port"].as_u64().unwrap_or(443) as u16);
            let found = std::net::ToSocketAddrs::to_socket_addrs(&(host, port)).map_err(io)?.find_map(|a| match a.ip() {
                std::net::IpAddr::V4(ip) => Some(ip.octets()),
                _ => None,
            });
            let [a, b, c, d] = found.unwrap_or_default();
            match wasi::tls(port, host, (a, b, c, d)).await {
                Ok(first) => json!({ "open": first }),
                Err(error) => json!({ "error": error }),
            }
        }
        // What goes wrong (`ProgramTests.testAComponentInTrouble`).
        "trap" => {
            eprintln!("last words");
            std::process::abort()
        }
        "spin" => {
            report::progress(task, &told("listening"));
            loop {
                std::hint::black_box(task);
            }
        }
        "greed" => {
            let mut all: Vec<Vec<u8>> = vec![];
            loop {
                let mut more: Vec<u8> = vec![];
                if more.try_reserve_exact(64 << 20).is_err() {
                    return Ok(Some(json!({ "refused": true, "had": all.len() < 64 })));
                }
                more.resize(64 << 20, 1);
                all.push(more);
            }
        }
        "link" => {
            #[allow(deprecated)]
            let link = std::fs::soft_link("/etc/passwd", format!("{}/link", begin.folder));
            std::fs::write(format!("{}/x", begin.folder), "x").map_err(io)?;
            json!({ "link": link.is_ok() || std::fs::symlink_metadata(format!("{}/link", begin.folder)).is_ok(), "above": std::fs::read_dir("/").map(|d| d.count()).unwrap_or(0) })
        }
        "many" => {
            for i in 0..3000 {
                std::fs::write(format!("{}/{i}", begin.folder), i.to_string()).map_err(io)?;
            }
            json!(std::fs::read_dir(&begin.folder).map_err(io)?.count())
        }
        _ => return Err(Error { name: "Error".into(), message: format!("no scenario {name}") }),
    }))
}

fn host(url: &str) -> &str {
    url.split("://").nth(1).unwrap_or_default().split('/').next().unwrap_or_default()
}

impl Guest for Probe {
    async fn add(offer: Offer, _: Vec<(String, Any)>) -> Result<Answer, Error> {
        if let Some(PickedFile { id, name, size, .. }) = offer.file {
            let (part, at) = (picked::read(id.clone(), 2, 3).await?, files::mount(id).await?);
            let native = std::fs::read_to_string(&at).map_err(io)?;
            let kept = std::fs::write(&at, "").is_err() && std::fs::remove_file(&at).is_err();
            let mut whole = file(&name, None);
            whole.size = Some(size);
            return Ok(Answer::Files(Listing { name: None, files: vec![whole, file(&String::from_utf8_lossy(&part), None), file(&format!("{native} {kept}"), None)] }));
        }
        Ok(match host(offer.url.as_deref().unwrap_or_default()) {
            "no" => Answer::No,
            "list" => {
                let (mut a, mut b) = (file("a.bin", Some(address("https://a.test/a.bin".into()))), file("b.bin", None));
                a.size = Some(5);
                a.request.as_mut().unwrap().headers = vec![("X-Probe".into(), "1".into())];
                (b.path, b.labels) = (Some("sub".into()), vec![("n".into(), "1".into())]);
                Answer::Files(Listing { name: Some("Album".into()), files: vec![a, b] })
            }
            "login" => Answer::NeedsLogin(Login { account: Some("site".into()), message: Some("sign in".into()) }),
            "settings" => Answer::NeedsSettings(None),
            "message" => return Err(Error { name: "MessageError".into(), message: "told you".into() }),
            _ => Answer::AsIs,
        })
    }

    async fn start(begin: Begin) -> Result<(), Error> {
        if begin.idle {
            return Ok(());
        }
        if let Some(value) = scenario(host(&begin.descriptor.requests[0].url), &begin).await? {
            report::save(&begin.task, &any(&value));
            report::state(&begin.task, &report::TaskStatus::Completed);
        }
        Ok(())
    }

    async fn update(task: String, change: Change, _: Vec<TaskFile>) -> Result<(), Error> {
        let event = match change {
            Change::Options(options) => json!({ "options": object(&options) }),
            Change::Descriptor(_) => return Ok(()),
            Change::Action(name) => {
                _ = storage::set("action", &name);
                format!("action {name}").into()
            }
            Change::LeftOut(files) => format!("leftOut {}", files.join(",")).into(),
            Change::Renamed(file) => format!("renamed {} {}", file.from, file.to).into(),
            Change::Again(files) => format!("again {}", files.join(",")).into(),
        };
        came(&task, "update", event);
        Ok(())
    }

    async fn child(task: String, news: ChildNews, child: Subtask) -> Result<(), Error> {
        if news == ChildNews::Finished {
            let files: Vec<_> = child.files.iter().map(|f| json!({ "path": f.path, "size": f.size, "received": f.received })).collect();
            came(&task, "finished", json!({ "id": child.id, "state": state(child.state), "files": files }));
        }
        Ok(())
    }

    async fn page(task: Option<String>, _: WebPage, detail: PageDetail) -> Result<(), Error> {
        if let PageDetail::Message(message) = detail {
            came(&task.unwrap_or_default(), "message", json!({ "data": value(&message.data), "from": message.url, "mainFrame": message.main_frame }));
        }
        Ok(())
    }

    async fn priority(task: String, files: Vec<WantedFile>) -> Result<(), Error> {
        came(&task, "priority", files.iter().map(|f| json!({ "path": f.path, "rank": f.rank, "ranges": f.ranges, "times": f.times })).collect());
        Ok(())
    }

    async fn stop(_: String, reason: StopReason) {
        let reason = match reason {
            StopReason::Pause => "pause".into(),
            StopReason::Background => "background".into(),
            StopReason::Cancel(gone) => {
                format!("cancel {} {} {}", gone.delete_files, gone.descriptor.map_or(String::new(), |d| d.requests[0].url.clone()), gone.saved.as_ref().map_or(Value::Null, value))
            }
        };
        _ = storage::set("stopped", &reason);
    }

    async fn settings(settings: Vec<(String, Any)>, changed: Vec<String>) {
        let mut event = Map::new();
        event.insert("word".into(), object(&settings)["word"].clone());
        event.insert("changed".into(), changed.into());
        came("", "settings", event.into());
    }
}

#[cfg(feature = "daemon")]
mod daemon {
    use super::*;
    use exports::indium::plugin::daemon::{BrowserEvent, Guest, KnownTask, PageRequest, PageResponse, Summary, TaskHandle};
    use indium::plugin::{browser, tab, task as managed, tasks};

    static KNOWN: Mutex<Vec<Value>> = Mutex::new(vec![]);
    static STATES: Mutex<Vec<&str>> = Mutex::new(vec![]);
    static HEARD: Mutex<Vec<Value>> = Mutex::new(vec![]);

    impl Guest for Probe {
        async fn tasks(tasks: Vec<KnownTask>) {
            *KNOWN.lock().unwrap() = tasks.iter().map(|t| json!({ "title": t.title, "state": t.state })).collect();
        }

        async fn request(request: PageRequest) -> Result<PageResponse, Error> {
            let answer = |status: u16, headers: Vec<(String, String)>, value: Value| Ok(PageResponse { status, headers, body: value.to_string().into_bytes() });
            match request.path.as_str() {
                "/api/known" => answer(200, vec![], json!({ "known": *KNOWN.lock().unwrap() })),
                "/api/echo" => {
                    let own = request.headers.iter().filter(|(name, _)| name == "x-probe").cloned().collect();
                    answer(201, own, json!({ "method": request.method, "query": request.query, "body": String::from_utf8_lossy(&request.body) }))
                }
                "/api/bytes" => Ok(PageResponse { status: 200, headers: vec![], body: vec![0, 255, 16] }),
                "/api/create" => {
                    let at = |name: &str| file(name, Some(address(format!("https://a.test/{name}"))));
                    let draft = tasks::Draft {
                        files: vec![at("a.bin"), at("b.bin")], name: Some("Made".into()), folder: None, engine: None, options: vec![("depth".into(), any(&2.into()))], origin: None,
                        request: Some("r1".into()),
                    };
                    let Some(made) = tasks::create(draft).await? else { return answer(200, vec![], json!({ "made": null })) };
                    let added = managed::add(made.id.clone(), vec![at("c.bin")]).await?;
                    let files: Vec<_> = managed::info(made.id).await?.files.into_iter().map(|f| f.name).collect();
                    let mine: Vec<_> = tasks::mine().await?.into_iter().map(|t| t.title).collect();
                    answer(200, vec![], json!({ "managed": made.managed, "added": added.len(), "files": files, "mine": mine }))
                }
                "/api/browser" => {
                    let tab = browser::tabs().await?.remove(0);
                    let answered = tab::evaluate(tab.id.clone(), "return arg".into(), any(&json!({ "a": [1] }))).await?;
                    browser::set_badge("go".into(), "3".into()).await?;
                    let found = tab::requests(tab.id).await?.remove(0);
                    answer(200, vec![], json!({
                        "heard": *HEARD.lock().unwrap(), "title": tab.title, "value": value(&answered),
                        "opened": browser::open(Some("https://a.test/new".into()), false).await?.url,
                        "found": [json!(found.ref_), json!(found.response.size), texts(&found.headers)["Referer"].clone()],
                        "wrong": name_of(browser::present().await), "records": browser::record("mse".into(), None).await?,
                    }))
                }
                "/api/states" => answer(200, vec![], json!({ "states": *STATES.lock().unwrap() })),
                _ => Err(Error { name: "MessageError".into(), message: "told you".into() }),
            }
        }

        async fn task(task: Summary) {
            STATES.lock().unwrap().push(state(task.state));
        }

        async fn browser(event: BrowserEvent) -> Result<bool, Error> {
            let mut heard = HEARD.lock().unwrap();
            match event {
                BrowserEvent::Download(e) => heard.push(json!(["download", e.ref_, e.response.type_, e.can.reissue, e.tab.id])),
                BrowserEvent::Message(e) => heard.push(json!(["message", value(&e.data), e.url, e.main_frame, e.tab.title])),
                BrowserEvent::OpenApp(e) => return Ok(e.url.starts_with("mail")),
                _ => return Ok(false),
            }
            Ok(true)
        }

        async fn answer(_: Option<String>, _: Option<TaskHandle>) {}
    }
}

export!(Probe);
