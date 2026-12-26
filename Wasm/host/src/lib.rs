//! Runs a plug-in's WebAssembly component for the app: Wasmtime behind the C interface of `../include/indium_wasm.h`.

mod app;
mod caught;
mod folders;
mod instance;
mod json;
mod names;
mod net;
mod system;

use app::{App, Callbacks, Refusal};
use folders::Place;
use instance::{Handle, Module, Options};
use serde_json::Value;
use std::ffi::{CStr, CString, c_char, c_void};
use std::path::Path;
use std::sync::Arc;

unsafe extern "C" {
    fn strdup(text: *const c_char) -> *mut c_char;
}

/// # Safety
/// The callers' texts end with a NUL, and are there while the call is.
unsafe fn text<'a>(pointer: *const c_char) -> Option<&'a str> {
    (!pointer.is_null()).then(|| unsafe { CStr::from_ptr(pointer) }.to_str().ok()).flatten()
}

/// For the caller to free().
fn give(text: &str) -> *mut c_char {
    let text = CString::new(text.replace('\0', "")).unwrap_or_default();
    unsafe { strdup(text.as_ptr()) }
}

unsafe fn json(pointer: *const u8, length: usize) -> Value {
    if pointer.is_null() {
        return Value::Null;
    }
    serde_json::from_slice(unsafe { std::slice::from_raw_parts(pointer, length) }).unwrap_or(Value::Null)
}

#[unsafe(no_mangle)]
pub extern "C" fn indium_wasm_translate(on: bool) {
    instance::translate(on);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_load(path: *const c_char, cache: *const c_char, error: *mut *mut c_char) -> *const c_void {
    let path = unsafe { text(path) }.unwrap_or_default();
    let loaded = caught::catch(|| Module::load(Path::new(path), unsafe { text(cache) }.map(Path::new)).map_err(|e| format!("{e:#}")));
    match loaded.and_then(|module| module) {
        Ok(module) => Arc::into_raw(Arc::new(module)).cast(),
        Err(e) => {
            if !error.is_null() {
                unsafe { *error = give(&e) };
            }
            std::ptr::null()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_unload(module: *const c_void) {
    if !module.is_null() {
        _ = caught::catch(|| drop(unsafe { Arc::from_raw(module.cast::<Module>()) }));
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_has(module: *const c_void, method: *const c_char) -> bool {
    let module = unsafe { &*module.cast::<Module>() };
    caught::catch(|| unsafe { text(method) }.is_some_and(|m| module.has(m))).unwrap_or(false)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_describe(module: *const c_void) -> *mut c_char {
    give(&caught::catch(|| unsafe { &*module.cast::<Module>() }.describe().to_string()).unwrap_or_default())
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_start(module: *const c_void, options: *const c_char, callbacks: Callbacks) -> *mut c_void {
    let module = module.cast::<Module>();
    unsafe { Arc::increment_strong_count(module) };
    let module = unsafe { Arc::from_raw(module) };
    let options: Value = unsafe { text(options) }.and_then(|t| serde_json::from_str(t).ok()).unwrap_or(Value::Null);
    let folders = options["folders"].as_object().into_iter().flatten().filter_map(|(name, place)| Some((name.clone(), Place::read(place)?)));
    let is_plain = options["plain"] == true;
    let options = Options {
        folders: folders.collect(),
        argument: options["name"].as_str().unwrap_or("plugin").into(),
        memory: options["memory"].as_u64().map_or(1 << 30, |m| m as usize),
    };
    let mut app = App::new(callbacks);
    app.is_direct = !is_plain;
    match caught::catch(|| Handle::start(module, options, app)) {
        Ok(Ok(handle)) => Box::into_raw(Box::new(handle)).cast(),
        _ => std::ptr::null_mut(),
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_call(instance: *mut c_void, id: u64, method: *const c_char, params: *const u8, length: usize) {
    let handle = unsafe { &*instance.cast::<Handle>() };
    _ = caught::catch(|| handle.call(id, unsafe { text(method) }.unwrap_or_default().into(), unsafe { json(params, length) }));
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_mount(instance: *mut c_void, id: u64, path: *const c_char, folder: *const c_char) {
    let handle = unsafe { &*instance.cast::<Handle>() };
    _ = caught::catch(|| handle.mount(id, unsafe { text(path) }.unwrap_or_default().into(), unsafe { text(folder) }.and_then(|t| Place::read(&serde_json::from_str(t).ok()?))));
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_answer(instance: *mut c_void, id: u64, ok: bool, value: *const u8, length: usize) {
    let handle = unsafe { &*instance.cast::<Handle>() };
    _ = caught::catch(|| {
        let value = unsafe { json(value, length) };
        handle.answer(id, if ok { Ok(value) } else { Err(Refusal::read(&value)) });
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_wasm_stop(instance: *mut c_void) {
    if !instance.is_null() {
        _ = caught::catch(|| unsafe { Box::from_raw(instance.cast::<Handle>()) }.stop());
    }
}

// ---- Sockets for scripts ----

/// Holds one count for the caller.
unsafe fn net(pointer: *const c_void) -> Arc<net::Net> {
    let pointer = pointer.cast::<net::Net>();
    unsafe { Arc::increment_strong_count(pointer) };
    unsafe { Arc::from_raw(pointer) }
}

#[unsafe(no_mangle)]
pub extern "C" fn indium_net_open(callbacks: net::Callbacks) -> *const c_void {
    Arc::into_raw(net::Net::new(callbacks)).cast()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_net_ask(pointer: *const c_void, id: u64, method: *const c_char, params: *const u8, params_length: usize, data: *const u8, length: usize) {
    let data = if data.is_null() { bytes::Bytes::new() } else { bytes::Bytes::copy_from_slice(unsafe { std::slice::from_raw_parts(data, length) }) };
    _ = caught::catch(|| unsafe { net(pointer).ask(id, text(method).unwrap_or_default().into(), json(params, params_length), data) });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_net_cancel(pointer: *const c_void, id: u64) {
    _ = caught::catch(|| unsafe { net(pointer) }.cancel(id));
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn indium_net_close(pointer: *const c_void) {
    _ = caught::catch(|| unsafe { Arc::from_raw(pointer.cast::<net::Net>()) }.close());
}
