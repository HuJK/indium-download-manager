//! `/tasks` of a daemon, and `/mnt`: the folders of the tasks it works for, and those of the user's it was given, come and go while
//! it runs, and WASI knows only folders that were there at the start. So what goes to `/tasks/<id>/...` is sent on to that task's
//! folder here, before Wasmtime's own functions. And what is made there is held to the folder's rules: no name that would be another one outside, and no links
//! (the program could not leave its folders through a symbolic one, but the app could).
//! For WASI 0.3, and for the 0.2 that some languages have underneath: the same functions, with types of their own.

use crate::system::State;
use bytes::Bytes;
use futures::FutureExt as _;
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use serde_json::Value;
use wasmtime::component::{Linker, Resource, ResourceTable};
use wasmtime_wasi::filesystem::{Descriptor, WasiFilesystemCtxView, WasiFilesystemView};
use wasmtime_wasi::p3::bindings::filesystem::preopens;
use wasmtime_wasi::p2::{DynInputStream, DynOutputStream, InputStream, OutputStream, Pollable, StreamError, StreamResult};
use wasmtime_wasi::{FsPerms, TrappableError, WasiCtxBuilder};

/// Where others are shown.
const ROOTS: [&str; 2] = ["/tasks", "/mnt"];

/// What names a disk keeps as they are (DMCore's `FolderAbilities`): a folder looks the same from inside and from outside, so
/// another one is refused.
#[derive(Default)]
pub struct Rules {
    forbidden: String,
    /// No dot and no space at the end, and none of DOS's devices.
    reserved: bool,
}

impl Rules {
    /// Whether the last name of the path cannot be made.
    fn refuse(&self, path: &str) -> bool {
        let name = path.trim_end_matches('/').rsplit('/').next().unwrap_or_default();
        if name.is_empty() || name == "." || name == ".." {
            return false;
        }
        if name.contains(|c| self.forbidden.contains(c) || (self.reserved && c < ' ')) {
            return true;
        }
        let stem = name.split('.').next().unwrap_or_default().to_uppercase();
        let is_device = matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL")
            || (stem.len() == 4 && (stem.starts_with("COM") || stem.starts_with("LPT")) && matches!(stem.as_bytes()[3], b'1'..=b'9'));
        self.reserved && (name.ends_with(['.', ' ']) || is_device)
    }
}

/// A folder of the host's for the program.
pub struct Place {
    pub path: String,
    pub rules: Arc<Rules>,
    read_only: bool,
}

impl Place {
    pub fn perms(&self) -> FsPerms {
        if self.read_only { FsPerms::ReadOnly } else { FsPerms::ReadWrite }
    }

    pub fn read(value: &Value) -> Option<Self> {
        let rules = Rules { forbidden: value["forbidden"].as_str().unwrap_or_default().into(), reserved: value["reserved"] == true };
        Some(Self { path: value["place"].as_str()?.into(), rules: Arc::new(rules), read_only: value["readOnly"] == true })
    }
}

#[derive(Default)]
pub struct Shown {
    /// `/tasks` and `/mnt` themselves, as the program has them.
    roots: HashMap<u32, &'static str>,
    /// By their whole path.
    folders: HashMap<String, Resource<Descriptor>>,
    /// For the folders the program starts with, by their names.
    given: HashMap<String, Arc<Rules>>,
    /// By folder the program has open. (A number may be used again: whatever is opened sets its own.)
    rules: HashMap<u32, Arc<Rules>>,
}

impl Shown {
    pub fn new(places: &[(String, Place)]) -> Self {
        Self { given: places.iter().map(|(name, place)| (name.clone(), place.rules.clone())).collect(), ..Self::default() }
    }
}

impl State {
    /// - place: the folder to be seen at this path; none: nothing any more.
    pub fn mount(&mut self, path: &str, place: Option<Place>) -> wasmtime::Result<()> {
        if let Some(old) = self.shown.folders.remove(path) {
            self.table.delete(old)?;
        }
        if let Some(place) = place {
            let mut one = WasiCtxBuilder::new();
            one.preopened_dir(Path::new(&place.path), path, place.perms())?;
            let mut one = one.build();
            let found = preopens::Host::get_directories(&mut WasiFilesystemCtxView { ctx: one.filesystem(), table: &mut self.table })?;
            for (folder, name) in found {
                self.shown.rules.insert(folder.rep(), place.rules.clone());
                self.shown.folders.insert(name, folder);
            }
        }
        Ok(())
    }

    /// The folder and the path in it that a path of the program's leads to, and the rules there.
    fn place(&self, folder: Folder, path: String) -> (Folder, String, Arc<Rules>) {
        let rules = |rep| self.shown.rules.get(&rep).cloned().unwrap_or_default();
        if let Some(root) = self.shown.roots.get(&folder.rep()) {
            let path = path.trim_start_matches("./");
            let (name, rest) = path.split_once('/').unwrap_or((path, ""));
            if let Some(found) = self.shown.folders.get(&format!("{root}/{name}")) {
                let rest = rest.trim_start_matches('/');
                return (Resource::new_borrow(found.rep()), if rest.is_empty() { ".".into() } else { rest.into() }, rules(found.rep()));
            }
        }
        let own = rules(folder.rep());
        (folder, path, own)
    }
}

/// The same once more, for another question.
fn again(folder: &Folder) -> Folder {
    Resource::new_borrow(folder.rep())
}

type Folder = Resource<Descriptor>;
type Told<T, E> = wasmtime::Result<(Result<T, E>,)>;

fn told<T, E: std::error::Error + Send + Sync + 'static>(result: Result<T, TrappableError<E>>) -> Told<T, E> {
    match result {
        Ok(value) => Ok((Ok(value),)),
        Err(error) => Ok((Err(error.downcast()?),)),
    }
}

/// The functions with one path, for a `$forward!` that makes each.
macro_rules! with_a_path {
    ($forward:ident, $types:ident) => {
        $forward!($types, "[method]descriptor.stat-at", stat_at, |folder, follow: PathFlags, [path]| DescriptorStat);
        $forward!($types, "[method]descriptor.set-times-at", set_times_at, |folder, follow: PathFlags, [path], read: NewTimestamp, changed: NewTimestamp| ());
        $forward!($types, "[method]descriptor.readlink-at", readlink_at, |folder, [path]| String);
        $forward!($types, "[method]descriptor.remove-directory-at", remove_directory_at, |folder, [path]| ());
        $forward!($types, "[method]descriptor.unlink-file-at", unlink_file_at, |folder, [path]| ());
        $forward!($types, "[method]descriptor.metadata-hash-at", metadata_hash_at, |folder, follow: PathFlags, [path]| MetadataHashValue);
    };
}

/// After Wasmtime's own, with shadowing allowed.
pub fn add_to_linker(linker: &mut Linker<State>) -> wasmtime::Result<()> {
    for version in ["0.2.12", "0.3.0"] {
        linker.instance(&format!("wasi:filesystem/preopens@{version}"))?.func_wrap("get-directories", |mut store, (): ()| {
            let state: &mut State = store.data_mut();
            let found = preopens::Host::get_directories(&mut state.filesystem())?;
            for (folder, name) in &found {
                if let Some(root) = ROOTS.iter().find(|root| *root == name) {
                    state.shown.roots.insert(folder.rep(), root);
                }
                let rules = state.shown.given.get(name).cloned().unwrap_or_default();
                state.shown.rules.insert(folder.rep(), rules);
            }
            Ok((found,))
        })?;
    }
    three::add_to_linker(linker)?;
    two::add_to_linker(linker)
}

mod three {
    use super::*;
    use wasmtime::component::Accessor;
    use wasmtime_wasi::filesystem::WasiFilesystem;
    use wasmtime_wasi::p3::bindings::filesystem::types::{DescriptorFlags, DescriptorStat, ErrorCode, HostDescriptorWithStore, MetadataHashValue, NewTimestamp, OpenFlags, PathFlags};

    /// `name(folder, ..., path, ...)`, with the folder and the path it really is about.
    macro_rules! forward {
        ($instance:ident, $name:literal, $function:ident, |$folder:ident, $($before:ident: $before_type:ty,)* [$path:ident] $(, $after:ident: $after_type:ty)*| $result:ty) => {
            $instance.func_wrap_concurrent($name, |accessor: &Accessor<State>, ($folder, $($before,)* $path, $($after,)*): (Folder, $($before_type,)* String, $($after_type,)*)| {
                Box::pin(async move {
                    let ($folder, $path, _) = accessor.with(|mut access| access.get().place($folder, $path));
                    let own = accessor.with_getter::<WasiFilesystem>(WasiFilesystemView::filesystem);
                    let result: Told<$result, _> = told(<WasiFilesystem as HostDescriptorWithStore<State>>::$function(&own, $folder, $($before,)* $path, $($after,)*).await);
                    result
                })
            })?;
        };
    }

    pub fn add_to_linker(linker: &mut Linker<State>) -> wasmtime::Result<()> {
        let mut types = linker.instance("wasi:filesystem/types@0.3.0")?;
        with_a_path!(forward, types);
        types.func_wrap_concurrent("[method]descriptor.open-at", |accessor: &Accessor<State>, (folder, follow, path, how, flags): (Folder, PathFlags, String, OpenFlags, DescriptorFlags)| {
            Box::pin(async move {
                let (folder, path, rules) = accessor.with(|mut access| access.get().place(folder, path));
                let own = accessor.with_getter::<WasiFilesystem>(WasiFilesystemView::filesystem);
                if how.contains(OpenFlags::CREATE) && rules.refuse(&path) && <WasiFilesystem as HostDescriptorWithStore<State>>::stat_at(&own, again(&folder), follow, path.clone()).await.is_err() {
                    return Ok((Err(ErrorCode::Invalid),));
                }
                let opened: Told<Folder, _> = told(<WasiFilesystem as HostDescriptorWithStore<State>>::open_at(&own, folder, follow, path, how, flags).await);
                if let Ok((Ok(new),)) = &opened {
                    accessor.with(|mut access| access.get().shown.rules.insert(new.rep(), rules));
                }
                opened
            })
        })?;
        types.func_wrap_concurrent("[method]descriptor.create-directory-at", |accessor: &Accessor<State>, (folder, path): (Folder, String)| {
            Box::pin(async move {
                let (folder, path, rules) = accessor.with(|mut access| access.get().place(folder, path));
                if rules.refuse(&path) {
                    return Ok((Err(ErrorCode::Invalid),));
                }
                let own = accessor.with_getter::<WasiFilesystem>(WasiFilesystemView::filesystem);
                told(<WasiFilesystem as HostDescriptorWithStore<State>>::create_directory_at(&own, folder, path).await)
            })
        })?;
        types.func_wrap_concurrent("[method]descriptor.rename-at", |accessor: &Accessor<State>, (from, old, to, new): (Folder, String, Folder, String)| {
            Box::pin(async move {
                let ((from, old, _), (to, new, rules)) = accessor.with(|mut access| (access.get().place(from, old), access.get().place(to, new)));
                let own = accessor.with_getter::<WasiFilesystem>(WasiFilesystemView::filesystem);
                if rules.refuse(&new) && <WasiFilesystem as HostDescriptorWithStore<State>>::stat_at(&own, again(&to), PathFlags::empty(), new.clone()).await.is_err() {
                    return Ok((Err(ErrorCode::Invalid),));
                }
                told(<WasiFilesystem as HostDescriptorWithStore<State>>::rename_at(&own, from, old, to, new).await)
            })
        })?;
        types.func_wrap_concurrent("[method]descriptor.link-at", |_: &Accessor<State>, _: (Folder, PathFlags, String, Folder, String)| {
            Box::pin(async move { Ok((Err::<(), _>(ErrorCode::NotPermitted),)) })
        })?;
        types.func_wrap_concurrent("[method]descriptor.symlink-at", |_: &Accessor<State>, _: (Folder, String, String)| {
            Box::pin(async move { Ok((Err::<(), _>(ErrorCode::NotPermitted),)) })
        })
    }
}

/// The stream of a file in WASI 0.2, which does what it is asked right then. Wasmtime's own begins to, and has nothing yet: for a
/// program that asks without waiting that is a file that is not ready. Go parks the goroutine then, and componentize-go takes a
/// function none of whose goroutines can go on as finished, which ends the program.
struct AtOnce<T>(T);

fn at_once<T>(work: impl Future<Output = StreamResult<T>>) -> StreamResult<T> {
    // (`allow_blocking_current_thread`: there is nothing it would wait for.)
    work.now_or_never().unwrap_or_else(|| Err(StreamError::trap("a file was not read or written in place")))
}

#[wasmtime_wasi::async_trait]
impl<T: Send + 'static> Pollable for AtOnce<T> {
    async fn ready(&mut self) {}
}

#[wasmtime_wasi::async_trait]
impl InputStream for AtOnce<DynInputStream> {
    fn read(&mut self, size: usize) -> StreamResult<Bytes> {
        at_once(self.0.blocking_read(size))
    }
}

#[wasmtime_wasi::async_trait]
impl OutputStream for AtOnce<DynOutputStream> {
    fn write(&mut self, bytes: Bytes) -> StreamResult<()> {
        if bytes.is_empty() { Ok(()) } else { at_once(self.0.blocking_write_and_flush(bytes)) }
    }
    fn flush(&mut self) -> StreamResult<()> {
        self.0.flush()
    }
    fn check_write(&mut self) -> StreamResult<usize> {
        self.0.check_write()
    }
}

mod two {
    use super::*;
    use wasmtime::StoreContextMut;
    use wasmtime_wasi::p2::bindings::filesystem::types::{DescriptorFlags, DescriptorStat, ErrorCode, HostDescriptor, MetadataHashValue, NewTimestamp, OpenFlags, PathFlags};

    macro_rules! forward {
        ($instance:ident, $name:literal, $function:ident, |$folder:ident, $($before:ident: $before_type:ty,)* [$path:ident] $(, $after:ident: $after_type:ty)*| $result:ty) => {
            $instance.func_wrap_async($name, |mut store: StoreContextMut<'_, State>, ($folder, $($before,)* $path, $($after,)*): (Folder, $($before_type,)* String, $($after_type,)*)| {
                Box::new(async move {
                    let ($folder, $path, _) = store.data().place($folder, $path);
                    let result: Told<$result, _> = told(HostDescriptor::$function(&mut store.data_mut().filesystem(), $folder, $($before,)* $path, $($after,)*).await);
                    result
                })
            })?;
        };
    }

    fn written_at_once(table: &mut ResourceTable, stream: Resource<DynOutputStream>) -> Result<Resource<DynOutputStream>, TrappableError<ErrorCode>> {
        let own = table.delete(stream)?;
        Ok(table.push(Box::new(AtOnce(own)) as DynOutputStream)?)
    }

    pub fn add_to_linker(linker: &mut Linker<State>) -> wasmtime::Result<()> {
        let mut types = linker.instance("wasi:filesystem/types@0.2.12")?;
        with_a_path!(forward, types);
        types.func_wrap("[method]descriptor.read-via-stream", |mut store: StoreContextMut<'_, State>, (file, offset): (Folder, u64)| {
            let mut files = store.data_mut().filesystem();
            told(HostDescriptor::read_via_stream(&mut files, file, offset).and_then(|stream| {
                let own = files.table.delete(stream)?;
                Ok(files.table.push(Box::new(AtOnce(own)) as DynInputStream)?)
            }))
        })?;
        types.func_wrap("[method]descriptor.write-via-stream", |mut store: StoreContextMut<'_, State>, (file, offset): (Folder, u64)| {
            let mut files = store.data_mut().filesystem();
            let stream = HostDescriptor::write_via_stream(&mut files, file, offset);
            told(stream.and_then(|stream| written_at_once(files.table, stream)))
        })?;
        types.func_wrap("[method]descriptor.append-via-stream", |mut store: StoreContextMut<'_, State>, (file,): (Folder,)| {
            let mut files = store.data_mut().filesystem();
            let stream = HostDescriptor::append_via_stream(&mut files, file);
            told(stream.and_then(|stream| written_at_once(files.table, stream)))
        })?;
        types.func_wrap_async("[method]descriptor.open-at", |mut store: StoreContextMut<'_, State>, (folder, follow, path, how, flags): (Folder, PathFlags, String, OpenFlags, DescriptorFlags)| {
            Box::new(async move {
                let (folder, path, rules) = store.data().place(folder, path);
                if how.contains(OpenFlags::CREATE) && rules.refuse(&path) && HostDescriptor::stat_at(&mut store.data_mut().filesystem(), again(&folder), follow, path.clone()).await.is_err() {
                    return Ok((Err(ErrorCode::Invalid),));
                }
                let opened: Told<Folder, _> = told(HostDescriptor::open_at(&mut store.data_mut().filesystem(), folder, follow, path, how, flags).await);
                if let Ok((Ok(new),)) = &opened {
                    store.data_mut().shown.rules.insert(new.rep(), rules);
                }
                opened
            })
        })?;
        types.func_wrap_async("[method]descriptor.create-directory-at", |mut store: StoreContextMut<'_, State>, (folder, path): (Folder, String)| {
            Box::new(async move {
                let (folder, path, rules) = store.data().place(folder, path);
                if rules.refuse(&path) {
                    return Ok((Err(ErrorCode::Invalid),));
                }
                told(HostDescriptor::create_directory_at(&mut store.data_mut().filesystem(), folder, path).await)
            })
        })?;
        types.func_wrap_async("[method]descriptor.rename-at", |mut store: StoreContextMut<'_, State>, (from, old, to, new): (Folder, String, Folder, String)| {
            Box::new(async move {
                let ((from, old, _), (to, new, rules)) = (store.data().place(from, old), store.data().place(to, new));
                if rules.refuse(&new) && HostDescriptor::stat_at(&mut store.data_mut().filesystem(), again(&to), PathFlags::empty(), new.clone()).await.is_err() {
                    return Ok((Err(ErrorCode::Invalid),));
                }
                told(HostDescriptor::rename_at(&mut store.data_mut().filesystem(), from, old, to, new).await)
            })
        })?;
        types.func_wrap("[method]descriptor.link-at", |_: StoreContextMut<'_, State>, _: (Folder, PathFlags, String, Folder, String)| Ok((Err::<(), _>(ErrorCode::NotPermitted),)))?;
        types.func_wrap("[method]descriptor.symlink-at", |_: StoreContextMut<'_, State>, _: (Folder, String, String)| Ok((Err::<(), _>(ErrorCode::NotPermitted),)))
    }
}
