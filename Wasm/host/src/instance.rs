//! A plug-in's component, and an instance of it on a thread of its own.

use crate::app::{Answer, App, Refusal};
use crate::folders::Place;
use crate::json::{camel, describe, from_json, kebab, to_json};
use crate::system::{self, State};
use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use futures::stream::{FuturesUnordered, StreamExt};
use serde_json::{Map, Value, json};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock};
use std::time::Duration;
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};
use wasmtime::component::types::{ComponentFunc, ComponentItem};
use wasmtime::component::{Accessor, Component, ComponentType, Func, Instance, Lift, Linker, Lower, Type, Val, WasmList};
use wasmtime::{Config, Engine, Result, Store, StoreContextMut, UpdateDeadline, bail, error::Context as _};

const PACKAGE: &str = "indium:plugin/";
/// How often a program that computes lets the others go on.
const TICK: Duration = Duration::from_millis(20);

/// The app may make code while it runs (a Mac's, when its signature says so). Asked once, before the first program.
static TRANSLATES: AtomicBool = AtomicBool::new(cfg!(not(feature = "interpreter")));

pub fn translate(on: bool) {
    TRANSLATES.store(on, Ordering::Relaxed);
}

fn config() -> Config {
    let mut config = Config::new();
    config.wasm_component_model_async(true).epoch_interruption(true);
    #[cfg(feature = "interpreter")]
    {
        if !TRANSLATES.load(Ordering::Relaxed) {
            config.target("pulley64").expect("the interpreter is built in");
        }
        // No room set aside, no pages that fault: an app has little address space, and its signals are its own.
        config.memory_reservation(0).memory_guard_size(0).signals_based_traps(false);
    }
    config
}

static ENGINE: LazyLock<Engine> = LazyLock::new(|| Engine::new(&config()).expect("the engine's settings go together"));
static RUNNING: AtomicUsize = AtomicUsize::new(0);

pub struct Module {
    component: Component,
    linker: Linker<State>,
}

/// "indium:plugin/set-file-name@0.1.0" is "setFileName".
fn interface(name: &str) -> Option<String> {
    let name = name.strip_prefix(PACKAGE)?;
    Some(camel(name.split('@').next()?))
}

impl Module {
    /// - cache: where the compiled program is kept; it is made again when it does not fit this engine.
    pub fn load(path: &Path, cache: Option<&Path>) -> Result<Self> {
        // Safety: the file is the app's own, in a folder no plug-in can write.
        let kept = cache.filter(|c| c.exists()).and_then(|c| unsafe { Component::deserialize_file(&ENGINE, c) }.ok());
        let component = match kept {
            Some(component) => component,
            None => {
                let bytes = std::fs::read(path).with_context(|| format!("cannot read {}", path.display()))?;
                if bytes.get(4..8) == Some(&[1, 0, 0, 0]) {
                    bail!("this is a core module, not a component: build it for wasm32-wasip3");
                }
                let component = Component::new(&ENGINE, bytes)?;
                if let Some(cache) = cache {
                    let part = cache.with_extension("part");
                    if std::fs::write(&part, component.serialize()?).is_ok() {
                        _ = std::fs::rename(&part, cache);
                    }
                }
                component
            }
        };
        let mut linker = Linker::new(&ENGINE);
        system::add_to_linker(&mut linker)?;
        let ty = component.component_type();
        for (name, item) in ty.imports(&ENGINE) {
            let (Some(interface), ComponentItem::ComponentInstance(functions)) = (interface(name), item.ty) else { continue };
            let mut instance = linker.instance(name)?;
            for (function, item) in functions.exports(&ENGINE) {
                let ComponentItem::ComponentFunc(ty) = item.ty else { continue };
                let method: Arc<str> = format!("{interface}.{}", camel(function)).into();
                match &*method {
                    // With many bytes, which a list of values is not made for.
                    "file.read" => instance.func_wrap_concurrent(function, |accessor, (id, offset, length): (String, u64, u32)| {
                        Box::pin(many(accessor, "file.read", json!({ "id": id, "offset": offset, "length": length }), None))
                    })?,
                    "folder.read" => instance.func_wrap_concurrent(function, |accessor, (id, path, offset, length): (String, String, u64, u32)| {
                        Box::pin(many(accessor, "folder.read", json!({ "id": id, "path": path, "offset": offset, "length": length }), None))
                    })?,
                    "folder.write" => instance.func_wrap_concurrent(function, |accessor, (id, path, offset, data): (String, String, Option<u64>, Vec<u8>)| {
                        Box::pin(async move {
                            let (done,) = many(accessor, "folder.write", json!({ "id": id, "path": path, "offset": offset }), Some(data)).await?;
                            Ok((done.map(|_| ()),))
                        })
                    })?,
                    "crypto.digest" => instance.func_wrap(function, |store, (hash, data): (String, WasmList<u8>)| compute(&store, "crypto.digest", json!({ "hash": hash }), &data))?,
                    "crypto.hmac" => instance.func_wrap(function, |store, (hash, key, data): (String, Vec<u8>, WasmList<u8>)| {
                        compute(&store, "crypto.hmac", json!({ "hash": hash, "key": BASE64.encode(key) }), &data)
                    })?,
                    "crypto.encrypt" => instance.func_wrap(function, |store, (cipher, data): (Cipher, WasmList<u8>)| compute(&store, "crypto.encrypt", cipher.json(), &data))?,
                    "crypto.decrypt" => instance.func_wrap(function, |store, (cipher, data): (Cipher, WasmList<u8>)| compute(&store, "crypto.decrypt", cipher.json(), &data))?,
                    "http.fetch" => instance.func_wrap_concurrent(function, |accessor, args| Box::pin(fetch(accessor, args)))?,
                    _ if ty.async_() => instance.func_new_concurrent(function, move |accessor, ty, params, results| {
                        let method = method.clone();
                        Box::pin(async move {
                            let app = app(accessor);
                            let answer = app.ask(&method, arguments(&ty, params)).await;
                            give(&ty, answer, results, &app, &method);
                            Ok(())
                        })
                    })?,
                    _ => instance.func_new(function, move |store, ty, params, results| {
                        let app = store.data().app.clone();
                        give(&ty, app.ask_now(&method, &arguments(&ty, params)), results, &app, &method);
                        Ok(())
                    })?,
                }
            }
        }
        Ok(Self { component, linker })
    }

    /// The functions it takes and has, and their types.
    pub fn describe(&self) -> Value {
        fn functions<'a>(items: impl Iterator<Item = (&'a str, ComponentItem)>) -> Value {
            let mut out = Map::new();
            for (name, item) in items {
                let (Some(interface), ComponentItem::ComponentInstance(instance)) = (interface(name), item) else { continue };
                for (function, item) in instance.exports(&ENGINE) {
                    let ComponentItem::ComponentFunc(ty) = item.ty else { continue };
                    let params: Map<String, Value> = ty.params().map(|(n, t)| (camel(n), describe(&t))).collect();
                    let result = ty.results().next().map_or(Value::Null, |t| describe(&t));
                    out.insert(format!("{interface}.{}", camel(function)), json!({ "async": ty.async_(), "params": params, "result": result }));
                }
            }
            Value::Object(out)
        }
        let ty = self.component.component_type();
        json!({
            "imports": functions(ty.imports(&ENGINE).map(|(n, i)| (n, i.ty))),
            "exports": functions(ty.exports(&ENGINE).map(|(n, i)| (n, i.ty))),
        })
    }

    pub fn has(&self, method: &str) -> bool {
        self.export(method).is_some()
    }

    fn export(&self, method: &str) -> Option<wasmtime::component::ComponentExportIndex> {
        let (wanted, function) = method.split_once('.')?;
        let ty = self.component.component_type();
        let (name, _) = ty.exports(&ENGINE).find(|(name, _)| interface(name).as_deref() == Some(wanted))?;
        let instance = self.component.get_export_index(None, name)?;
        self.component.get_export_index(Some(&instance), &kebab(function))
    }
}

fn app(accessor: &Accessor<State>) -> Arc<App> {
    accessor.with(|mut access| access.get().app.clone())
}

fn arguments(ty: &ComponentFunc, params: &[Val]) -> Value {
    Value::Object(ty.params().zip(params).filter(|(_, v)| !matches!(v, Val::Option(None))).map(|((name, ty), v)| (camel(name), to_json(&ty, v))).collect())
}

fn give(ty: &ComponentFunc, answer: Answer, results: &mut [Val], app: &App, method: &str) {
    let (Some(ty), Some(slot)) = (ty.results().next(), results.first_mut()) else {
        if let Err(refusal) = answer {
            app.log("error", &format!("{method}: {}", refusal.message));
        }
        return;
    };
    *slot = match (&ty, answer) {
        (Type::Result(kinds), Ok(value)) => Val::Result(Ok(kinds.ok().map(|t| Box::new(from_json(&t, &value))))),
        (Type::Result(kinds), Err(refusal)) => Val::Result(Err(kinds.err().map(|t| Box::new(from_json(&t, &refusal.json()))))),
        (ty, Ok(value)) => from_json(ty, &value),
        (ty, Err(refusal)) => {
            app.log("error", &format!("{method}: {}", refusal.message));
            from_json(ty, &Value::Null)
        }
    };
}

// ---- The functions with many bytes, by their types ----

#[derive(ComponentType, Lift, Lower)]
#[component(record)]
struct WitError {
    name: String,
    message: String,
}

impl From<Refusal> for WitError {
    fn from(refusal: Refusal) -> Self {
        Self { name: refusal.name, message: refusal.message }
    }
}

#[derive(ComponentType, Lift, Lower)]
#[component(record)]
struct FetchRequest {
    url: String,
    method: Option<String>,
    headers: Vec<(String, String)>,
    body: Option<Vec<u8>>,
    credentials: Option<String>,
    redirect: Option<String>,
    proxy: Option<String>,
    fingerprint: Option<String>,
    #[component(name = "skip-verify")]
    skip_verify: Option<bool>,
    timeout: Option<f64>,
    task: Option<String>,
}

#[derive(ComponentType, Lift, Lower)]
#[component(record)]
struct FetchResponse {
    status: u16,
    url: String,
    redirected: bool,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

#[derive(ComponentType, Lift, Lower)]
#[component(record)]
struct PageRequest {
    method: String,
    path: String,
    query: Option<String>,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

#[derive(ComponentType, Lift, Lower)]
#[component(record)]
struct PageResponse {
    status: u16,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
}

#[derive(ComponentType, Lift)]
#[component(record)]
struct Cipher {
    name: String,
    key: Vec<u8>,
    iv: Vec<u8>,
    #[component(name = "counter-length")]
    counter_length: Option<u32>,
    #[component(name = "additional-data")]
    additional_data: Option<Vec<u8>>,
}

impl Cipher {
    fn json(self) -> Value {
        let more = self.additional_data.map(|d| BASE64.encode(d));
        json!({ "cipher": { "name": self.name, "key": BASE64.encode(self.key), "iv": BASE64.encode(self.iv), "counterLength": self.counter_length, "additionalData": more } })
    }
}

/// What the app computes at once, from where the bytes are in the program's memory.
fn compute(store: &StoreContextMut<State>, method: &str, mut params: Value, data: &WasmList<u8>) -> Result<(Result<Vec<u8>, WitError>,)> {
    let (app, data) = (&store.data().app, data.as_le_slice(store));
    let answer = if app.is_direct {
        app.ask_bytes(method, &params, data)
    } else {
        params["data"] = BASE64.encode(data).into();
        app.ask_now(method, &params).map(|v| bytes(&v))
    };
    Ok((answer.map_err(WitError::from),))
}

fn bytes(value: &Value) -> Vec<u8> {
    value.as_str().and_then(|s| BASE64.decode(s).ok()).unwrap_or_default()
}

fn text(value: &Value) -> String {
    value.as_str().unwrap_or_default().into()
}

/// Pairs, or an object.
fn pairs(value: &Value) -> Vec<(String, String)> {
    match value {
        Value::Object(object) => object.iter().map(|(k, v)| (k.clone(), text(v))).collect(),
        other => other.as_array().into_iter().flatten().map(|p| (text(&p[0]), text(&p[1]))).collect(),
    }
}

/// Bytes from the app or to it: as they are, on a thread that may wait for a disk; or as the interface has it for everyone, in JSON.
async fn many(accessor: &Accessor<State>, method: &'static str, mut params: Value, data: Option<Vec<u8>>) -> Result<(Result<Vec<u8>, WitError>,)> {
    let app = app(accessor);
    let answer = if app.is_direct {
        // The runtime waits for it before the instance is over.
        tokio::task::spawn_blocking(move || app.ask_bytes(method, &params, &data.unwrap_or_default())).await?
    } else {
        if let Some(data) = data {
            params["data"] = BASE64.encode(data).into();
        }
        app.ask(method, params).await.map(|v| bytes(&v))
    };
    Ok((answer.map_err(WitError::from),))
}

async fn fetch(accessor: &Accessor<State>, (r,): (FetchRequest,)) -> Result<(Result<FetchResponse, WitError>,)> {
    let mut request = json!({
        "url": r.url, "method": r.method, "headers": r.headers, "credentials": r.credentials, "redirect": r.redirect, "proxy": r.proxy,
        "fingerprint": r.fingerprint, "skipVerify": r.skip_verify, "timeout": r.timeout, "task": r.task,
    });
    if let Some(body) = r.body {
        request["body"] = BASE64.encode(body).into();
    }
    let answer = app(accessor).ask("http.fetch", json!({ "request": request })).await;
    let response = answer.map(|v| FetchResponse {
        status: v["status"].as_u64().unwrap_or(0) as u16,
        url: text(&v["url"]),
        redirected: v["redirected"] == true,
        headers: pairs(&v["headers"]),
        body: bytes(&v["body"]),
    });
    Ok((response.map_err(WitError::from),))
}

async fn page_request(accessor: &Accessor<State>, function: Func, params: &Value) -> Result<Answer> {
    let v = &params["request"];
    let request = PageRequest {
        method: text(&v["method"]),
        path: text(&v["path"]),
        query: v["query"].as_str().map(str::to_string),
        headers: pairs(&v["headers"]),
        body: bytes(&v["body"]),
    };
    let function = accessor.with(|access| function.typed::<(PageRequest,), (Result<PageResponse, WitError>,)>(access))?;
    let (answer,) = function.call_concurrent(accessor, (request,)).await?;
    Ok(match answer {
        Ok(r) => Ok(json!({ "status": r.status, "headers": r.headers, "body": BASE64.encode(r.body) })),
        Err(e) => Err(Refusal::new(&e.name, e.message)),
    })
}

// ---- An instance ----

pub struct Options {
    pub folders: Vec<(String, Place)>,
    pub argument: String,
    pub memory: usize,
}

enum Order {
    Call(u64, String, Value),
    /// What is to be seen at a path.
    Mount(u64, String, Option<Place>),
}

/// The app's end of an instance.
pub struct Handle {
    app: Arc<App>,
    orders: UnboundedSender<Order>,
}

impl Handle {
    pub fn start(module: Arc<Module>, options: Options, app: App) -> std::io::Result<Self> {
        let app = Arc::new(app);
        let (orders, inbox) = unbounded_channel();
        let mine = app.clone();
        // Its programs run on stacks of their own; this one is for the app's calls.
        std::thread::Builder::new().name(format!("wasm.{}", options.argument)).stack_size(2 << 20).spawn(move || {
            mine.began();
            tick();
            let result = crate::caught::catch(|| run(&module, options, &mine, inbox)).unwrap_or_else(|why| Err(wasmtime::Error::msg(why)));
            RUNNING.fetch_sub(1, Ordering::Relaxed);
            let error = result.err().filter(|_| !mine.stopped.load(Ordering::Relaxed)).map(|e| format!("{}\n{e:?}", e.root_cause()));
            mine.ended(error);
        })?;
        Ok(Self { app, orders })
    }

    pub fn call(&self, id: u64, method: String, params: Value) {
        _ = self.orders.send(Order::Call(id, method, params));
    }

    pub fn mount(&self, id: u64, path: String, place: Option<Place>) {
        _ = self.orders.send(Order::Mount(id, path, place));
    }

    pub fn answer(&self, id: u64, answer: Answer) {
        self.app.answered(id, answer);
    }

    /// Ends it, whatever it does.
    pub fn stop(self) {
        self.app.stopped.store(true, Ordering::Relaxed);
    }
}

/// Moves the engine's clock on while something runs.
fn tick() {
    if RUNNING.fetch_add(1, Ordering::Relaxed) > 0 {
        return;
    }
    _ = std::thread::Builder::new().name("wasm.clock".into()).stack_size(64 << 10).spawn(|| {
        while RUNNING.load(Ordering::Relaxed) > 0 {
            std::thread::sleep(TICK);
            ENGINE.increment_epoch();
        }
    });
}

fn run(module: &Module, options: Options, app: &Arc<App>, mut inbox: UnboundedReceiver<Order>) -> Result<()> {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build()?;
    runtime.block_on(async {
        let state = State::new(app.clone(), &options.folders, &options.argument, options.memory)?;
        let mut store = Store::new(&ENGINE, state);
        store.limiter(|state| &mut state.limits);
        store.set_epoch_deadline(1);
        store.epoch_deadline_callback(|state| {
            if state.data().app.stopped.load(Ordering::Relaxed) {
                bail!("stopped");
            }
            Ok(UpdateDeadline::Yield(1))
        });
        let instance = module.linker.instantiate_async(&mut store, &module.component).await?;
        store
            .run_concurrent(async |accessor| {
                let mut calls = FuturesUnordered::new();
                let mut clock = tokio::time::interval(TICK);
                loop {
                    tokio::select! {
                        order = inbox.recv() => match order {
                            // The app let go of it.
                            None => return Ok(()),
                            Some(Order::Mount(id, path, place)) => {
                                let result = accessor.with(|mut access| access.get().mount(&path, place));
                                app.returned(id, &result.map(|()| Value::Null).map_err(|e| Refusal::new("Error", format!("{e:#}"))));
                            }
                            Some(Order::Call(id, method, params)) => calls.push(async move {
                                let answer = call(accessor, module, &instance, &method, &params).await?;
                                app.returned(id, &answer);
                                Ok::<_, wasmtime::Error>(())
                            }),
                        },
                        Some(done) = calls.next(), if !calls.is_empty() => done?,
                        _ = clock.tick() => if app.stopped.load(Ordering::Relaxed) { return Ok(()) },
                    }
                }
            })
            .await?
    })
}

async fn call(accessor: &Accessor<State>, module: &Module, instance: &Instance, method: &str, params: &Value) -> Result<Answer> {
    let Some(function) = module.export(method).and_then(|index| accessor.with(|access| instance.get_func(access, index))) else {
        return Ok(Err(Refusal::new("NotFoundError", format!("the plug-in has no {method}"))));
    };
    if method == "daemon.request" {
        return page_request(accessor, function, params).await;
    }
    let ty = accessor.with(|access| function.ty(access));
    let args: Vec<Val> = ty.params().map(|(name, ty)| from_json(&ty, &params[camel(name)])).collect();
    let result = ty.results().next();
    let mut results = vec![Val::Bool(false); usize::from(result.is_some())];
    function.call_concurrent(accessor, &args, &mut results).await?;
    Ok(match (result, results.pop()) {
        (Some(Type::Result(kinds)), Some(Val::Result(result))) => match result {
            Ok(value) => Ok(kinds.ok().zip(value).map_or(Value::Null, |(t, v)| to_json(&t, &v))),
            Err(error) => Err(Refusal::read(&kinds.err().zip(error).map_or(Value::Null, |(t, v)| to_json(&t, &v)))),
        },
        (Some(ty), Some(value)) => Ok(to_json(&ty, &value)),
        _ => Ok(Value::Null),
    })
}
