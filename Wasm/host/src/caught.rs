//! A mistake in here (a panic) ends what was being done, not the whole app.

use std::any::Any;
use std::cell::RefCell;
use std::panic::{self, AssertUnwindSafe};
use std::sync::Once;

thread_local! { static PLACE: RefCell<String> = const { RefCell::new(String::new()) }; }

/// Where a panic was is known only while it begins.
fn listen() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let before = panic::take_hook();
        panic::set_hook(Box::new(move |info| {
            _ = PLACE.try_with(|place| *place.borrow_mut() = info.location().map(|l| format!(" ({}:{})", l.file(), l.line())).unwrap_or_default());
            before(info);
        }));
    });
}

pub fn why(panic: &(dyn Any + Send)) -> String {
    let text = panic.downcast_ref::<String>().map(String::as_str).or_else(|| panic.downcast_ref::<&str>().copied()).unwrap_or("no reason given");
    format!("an error in the app's WebAssembly runtime: {text}{}", PLACE.try_with(|place| std::mem::take(&mut *place.borrow_mut())).unwrap_or_default())
}

pub fn catch<T>(work: impl FnOnce() -> T) -> Result<T, String> {
    listen();
    panic::catch_unwind(AssertUnwindSafe(work)).map_err(|panic| why(&*panic))
}

#[cfg(test)]
mod tests {
    use super::catch;

    #[test]
    fn says_what_and_where() {
        let none: Vec<u8> = Vec::new();
        let error = catch(|| none[std::hint::black_box(3)]).unwrap_err();
        assert!(error.contains("index out of bounds") && error.contains("caught.rs:"), "{error}");
        assert_eq!(catch(|| 5), Ok(5));
    }
}
