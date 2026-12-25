//! `/tasks` of a daemon: the folders of the tasks it works for come and go while it runs, and WASI knows only folders that
//! were there at the start. So what goes to `/tasks/<id>/...` is sent on to that task's folder here, before Wasmtime's own
//! functions. And what is made there is held to the folder's rules: no name that would be another one outside, and no links
//! (the program could not leave its folders through a symbolic one, but the app could).
//! For WASI 0.3, and for the 0.2 that some languages have underneath: the same functions, with types of their own.

use crate::system::State;
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::Arc;
use serde_json::Value;
use wasmtime::component::{Linker, Resource};
use wasmtime_wasi::filesystem::{Descriptor, WasiFilesystemCtxView, WasiFilesystemView};
use wasmtime_wasi::p3::bindings::filesystem::preopens;
use wasmtime_wasi::{FsPerms, TrappableError, WasiCtxBuilder};

pub const TASKS: &str = "/tasks";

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
}

impl Place {
    pub fn read(value: &Value) -> Option<Self> {
        let rules = Rules { forbidden: value["forbidden"].as_str().unwrap_or_default().into(), reserved: value["reserved"] == true };
        Some(Self { path: value["place"].as_str()?.into(), rules: Arc::new(rules) })
    }
}

#[derive(Default)]
pub struct Tasks {
    /// `/tasks` itself, as the program has it.
    roots: HashSet<u32>,
    folders: HashMap<String, Resource<Descriptor>>,
    /// For the folders the program starts with, by their names.
    given: HashMap<String, Arc<Rules>>,
    /// By folder the program has open. (A number may be used again: whatever is opened sets its own.)
    rules: HashMap<u32, Arc<Rules>>,
}

impl Tasks {
    pub fn new(places: &[(String, Place)]) -> Self {
        Self { given: places.iter().map(|(name, place)| (name.clone(), place.rules.clone())).collect(), ..Self::default() }
    }
}

impl State {
    /// - place: where the task's folder is; none: the program is done with it.
    pub fn mount(&mut self, task: &str, place: Option<Place>) -> wasmtime::Result<()> {
        if let Some(old) = self.tasks.folders.remove(task) {
            self.table.delete(old)?;
        }
        if let Some(place) = place {
            let mut one = WasiCtxBuilder::new();
            one.preopened_dir(Path::new(&place.path), task, FsPerms::ReadWrite)?;
            let mut one = one.build();
            let found = preopens::Host::get_directories(&mut WasiFilesystemCtxView { ctx: one.filesystem(), table: &mut self.table })?;
            for (folder, name) in found {
                self.tasks.rules.insert(folder.rep(), place.rules.clone());
                self.tasks.folders.insert(name, folder);
            }
        }
        Ok(())
    }

    /// The folder and the path in it that a path of the program's leads to, and the rules there.
    fn place(&self, folder: Folder, path: String) -> (Folder, String, Arc<Rules>) {
        let rules = |rep| self.tasks.rules.get(&rep).cloned().unwrap_or_default();
        if self.tasks.roots.contains(&folder.rep()) {
            let path = path.trim_start_matches("./");
            let (task, rest) = path.split_once('/').unwrap_or((path, ""));
            if let Some(found) = self.tasks.folders.get(task) {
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
                if name == TASKS {
                    state.tasks.roots.insert(folder.rep());
                }
                let rules = state.tasks.given.get(name).cloned().unwrap_or_default();
                state.tasks.rules.insert(folder.rep(), rules);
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
                    accessor.with(|mut access| access.get().tasks.rules.insert(new.rep(), rules));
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

    pub fn add_to_linker(linker: &mut Linker<State>) -> wasmtime::Result<()> {
        let mut types = linker.instance("wasi:filesystem/types@0.2.12")?;
        with_a_path!(forward, types);
        types.func_wrap_async("[method]descriptor.open-at", |mut store: StoreContextMut<'_, State>, (folder, follow, path, how, flags): (Folder, PathFlags, String, OpenFlags, DescriptorFlags)| {
            Box::new(async move {
                let (folder, path, rules) = store.data().place(folder, path);
                if how.contains(OpenFlags::CREATE) && rules.refuse(&path) && HostDescriptor::stat_at(&mut store.data_mut().filesystem(), again(&folder), follow, path.clone()).await.is_err() {
                    return Ok((Err(ErrorCode::Invalid),));
                }
                let opened: Told<Folder, _> = told(HostDescriptor::open_at(&mut store.data_mut().filesystem(), folder, follow, path, how, flags).await);
                if let Ok((Ok(new),)) = &opened {
                    store.data_mut().tasks.rules.insert(new.rep(), rules);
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
