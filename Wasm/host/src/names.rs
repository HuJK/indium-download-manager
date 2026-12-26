//! `wasi:sockets/ip-name-lookup`, answered by the app: it holds names to the firewall, and remembers what each led to.

use crate::app::App;
use crate::system::State;
use futures::FutureExt as _;
use futures::future::BoxFuture;
use serde_json::json;
use std::net::IpAddr;
use std::sync::Arc;
use wasmtime::StoreContextMut;
use wasmtime::component::{Accessor, HasData, Linker, Resource, ResourceType};
use wasmtime_wasi::p2::bindings::sockets::network as two;
use wasmtime_wasi::p2::{DynPollable, Network, Pollable, subscribe};
use wasmtime_wasi::p3::bindings::sockets::{ip_name_lookup as three, types::IpAddress};

pub fn add_to_linker(linker: &mut Linker<State>) -> wasmtime::Result<()> {
    three::add_to_linker::<_, Names>(linker, |state| state)?;
    // WASI 0.2: a resource that has the addresses one by one, once they are there.
    let mut instance = linker.instance("wasi:sockets/ip-name-lookup@0.2.12")?;
    instance.resource("resolve-address-stream", ResourceType::host::<Lookup>(), |mut store: StoreContextMut<'_, State>, rep| {
        store.data_mut().table.delete(Resource::<Lookup>::new_own(rep))?;
        Ok(())
    })?;
    instance.func_wrap("resolve-addresses", |mut store: StoreContextMut<'_, State>, (_, name): (Resource<Network>, String)| {
        let state = store.data_mut();
        let lookup = Lookup { coming: Some(resolve(state.app.clone(), name).boxed()), found: Ok(vec![].into_iter()) };
        Ok((Ok::<_, two::ErrorCode>(state.table.push(lookup)?),))
    })?;
    instance.func_wrap("[method]resolve-address-stream.resolve-next-address", |mut store: StoreContextMut<'_, State>, (lookup,): (Resource<Lookup>,)| {
        let lookup = store.data_mut().table.get_mut(&lookup)?;
        _ = lookup.ready().now_or_never();
        Ok((match &mut lookup.found {
            _ if lookup.coming.is_some() => Err(two::ErrorCode::WouldBlock),
            Ok(found) => Ok(found.next().map(two::IpAddress::from)),
            Err(Missing::Refused) => Err(two::ErrorCode::AccessDenied),
            Err(Missing::Unknown) => Err(two::ErrorCode::NameUnresolvable),
        },))
    })?;
    instance.func_wrap("[method]resolve-address-stream.subscribe", |mut store: StoreContextMut<'_, State>, (lookup,): (Resource<Lookup>,)| {
        Ok((subscribe(&mut store.data_mut().table, lookup)?,)) as wasmtime::Result<(Resource<DynPollable>,)>
    })
}

enum Missing {
    Refused,
    Unknown,
}

async fn resolve(app: Arc<App>, name: String) -> Result<std::vec::IntoIter<IpAddr>, Missing> {
    match app.ask("socket.resolve", json!({ "name": name })).await {
        Ok(found) => Ok(found.as_array().into_iter().flatten().filter_map(|a| a.as_str()?.parse().ok()).collect::<Vec<_>>().into_iter()),
        Err(refusal) if refusal.name == "NotAllowedError" => Err(Missing::Refused),
        Err(_) => Err(Missing::Unknown),
    }
}

struct Lookup {
    coming: Option<BoxFuture<'static, Result<std::vec::IntoIter<IpAddr>, Missing>>>,
    found: Result<std::vec::IntoIter<IpAddr>, Missing>,
}

#[wasmtime_wasi::async_trait]
impl Pollable for Lookup {
    async fn ready(&mut self) {
        if let Some(coming) = &mut self.coming {
            self.found = coming.await;
            self.coming = None;
        }
    }
}

struct Names;

impl HasData for Names {
    type Data<'a> = &'a mut State;
}

impl three::Host for &mut State {}

impl<T: 'static> three::HostWithStore<T> for Names {
    async fn resolve_addresses(accessor: &Accessor<T, Self>, name: String) -> wasmtime::Result<Result<Vec<IpAddress>, three::ErrorCode>> {
        let app = accessor.with(|mut access| access.get().app.clone());
        Ok(match resolve(app, name).await {
            Ok(found) => Ok(found.map(IpAddress::from).collect()),
            Err(Missing::Refused) => Err(three::ErrorCode::AccessDenied),
            Err(Missing::Unknown) => Err(three::ErrorCode::NameUnresolvable),
        })
    }
}
