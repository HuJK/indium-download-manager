//! The app, as an instance sees it: what it asks, and the answers that come back.

use serde_json::{Value, json};
use std::collections::HashMap;
use std::ffi::{CString, c_char, c_void};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use tokio::sync::oneshot;

/// All are called on the instance's thread, `ask_bytes` also on others, and must come back soon.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct Callbacks {
    pub context: *mut c_void,
    /// The first thing on the instance's thread.
    pub began: extern "C" fn(*mut c_void),
    /// A question whose answer comes with `indium_wasm_answer`.
    pub ask: extern "C" fn(*mut c_void, id: u64, method: *const c_char, params: *const u8, length: usize),
    /// Nobody waits for the answer to this one any more.
    pub cancel: extern "C" fn(*mut c_void, id: u64),
    /// A question that is answered at once: JSON from malloc, NULL for null.
    pub ask_now: extern "C" fn(*mut c_void, method: *const c_char, params: *const u8, length: usize, answer: *mut usize) -> *mut u8,
    /// The same with bytes, both ways; not ok: the error as JSON.
    pub ask_bytes: extern "C" fn(*mut c_void, method: *const c_char, params: *const u8, length: usize, data: *const u8, data_length: usize, ok: *mut bool, answer: *mut usize) -> *mut u8,
    /// How a call of the app's own (`indium_wasm_call`) ended.
    pub returned: extern "C" fn(*mut c_void, id: u64, ok: bool, value: *const u8, length: usize),
    /// The instance is over; nothing is called after this. NULL: as the app wanted.
    pub ended: extern "C" fn(*mut c_void, error: *const c_char),
}

unsafe impl Send for Callbacks {}
unsafe impl Sync for Callbacks {}

unsafe extern "C" {
    fn free(pointer: *mut c_void);
}

/// `{ name, message }`.
#[derive(Clone, Debug)]
pub struct Refusal {
    pub name: String,
    pub message: String,
}

impl Refusal {
    pub fn new(name: &str, message: impl Into<String>) -> Self {
        Self { name: name.into(), message: message.into() }
    }

    pub fn read(value: &Value) -> Self {
        Self::new(value["name"].as_str().unwrap_or("Error"), value["message"].as_str().or(value.as_str()).unwrap_or_default())
    }

    pub fn json(&self) -> Value {
        json!({ "name": self.name, "message": self.message })
    }
}

pub type Answer = Result<Value, Refusal>;

pub struct App {
    callbacks: Callbacks,
    waiting: Mutex<HashMap<u64, oneshot::Sender<Answer>>>,
    next: AtomicU64,
    /// The app wants it to end: at once, wherever it is.
    pub stopped: AtomicBool,
    /// Many bytes go to the app as they are (`ask_bytes`), not in JSON.
    pub is_direct: bool,
}

fn c_string(text: &str) -> CString {
    CString::new(text.replace('\0', "")).unwrap_or_default()
}

impl App {
    pub fn new(callbacks: Callbacks) -> Self {
        Self { callbacks, waiting: Mutex::default(), next: AtomicU64::new(1), stopped: AtomicBool::new(false), is_direct: true }
    }

    /// Dropping what this gives back tells the app that nobody waits any more.
    pub async fn ask(&self, method: &str, params: Value) -> Answer {
        struct Waiting<'a>(&'a App, u64);
        impl Drop for Waiting<'_> {
            fn drop(&mut self) {
                if self.0.waiting.lock().unwrap().remove(&self.1).is_some() {
                    (self.0.callbacks.cancel)(self.0.callbacks.context, self.1);
                }
            }
        }
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (sender, receiver) = oneshot::channel();
        self.waiting.lock().unwrap().insert(id, sender);
        let waiting = Waiting(self, id);
        let (name, text) = (c_string(method), params.to_string());
        (self.callbacks.ask)(self.callbacks.context, id, name.as_ptr(), text.as_ptr(), text.len());
        let answer = receiver.await;
        drop(waiting);
        answer.unwrap_or_else(|_| Err(Refusal::new("AbortError", "the app did not answer")))
    }

    pub fn answered(&self, id: u64, answer: Answer) {
        if let Some(sender) = self.waiting.lock().unwrap().remove(&id) {
            _ = sender.send(answer);
        }
    }

    /// `{ value }` or `{ error }`.
    pub fn ask_now(&self, method: &str, params: &Value) -> Answer {
        let (name, text) = (c_string(method), params.to_string());
        let mut length = 0;
        let answer = (self.callbacks.ask_now)(self.callbacks.context, name.as_ptr(), text.as_ptr(), text.len(), &mut length);
        if answer.is_null() {
            return Ok(Value::Null);
        }
        let value: Value = serde_json::from_slice(unsafe { std::slice::from_raw_parts(answer, length) }).unwrap_or(Value::Null);
        unsafe { free(answer.cast()) };
        match value.get("error") {
            Some(error) if !error.is_null() => Err(Refusal::read(error)),
            _ => Ok(value.get("value").cloned().unwrap_or(Value::Null)),
        }
    }

    pub fn ask_bytes(&self, method: &str, params: &Value, data: &[u8]) -> Result<Vec<u8>, Refusal> {
        let (name, text) = (c_string(method), params.to_string());
        let (mut ok, mut length) = (false, 0);
        let answer = (self.callbacks.ask_bytes)(self.callbacks.context, name.as_ptr(), text.as_ptr(), text.len(), data.as_ptr(), data.len(), &mut ok, &mut length);
        let bytes = if answer.is_null() { Vec::new() } else { unsafe { std::slice::from_raw_parts(answer, length) }.to_vec() };
        unsafe { free(answer.cast()) };
        if ok { Ok(bytes) } else { Err(Refusal::read(&serde_json::from_slice(&bytes).unwrap_or(Value::Null))) }
    }

    pub fn returned(&self, id: u64, answer: &Answer) {
        let (ok, text) = match answer {
            Ok(value) => (true, value.to_string()),
            Err(refusal) => (false, refusal.json().to_string()),
        };
        (self.callbacks.returned)(self.callbacks.context, id, ok, text.as_ptr(), text.len());
    }

    pub fn log(&self, level: &str, message: &str) {
        _ = self.ask_now("log.write", &json!({ "level": level, "message": message }));
    }

    pub fn began(&self) {
        (self.callbacks.began)(self.callbacks.context);
    }

    pub fn ended(&self, error: Option<String>) {
        let error = error.map(|e| c_string(&e));
        (self.callbacks.ended)(self.callbacks.context, error.as_ref().map_or(std::ptr::null(), |e| e.as_ptr()));
    }
}
