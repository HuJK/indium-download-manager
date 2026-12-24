//! Which addresses a download may reach: the app answers, one file at a time. Without an answer set, all may.

use std::net::{Ipv4Addr, SocketAddr};
use std::sync::OnceLock;

/// Where a download would connect to: an address, or a name still to be looked up.
pub enum Peer<'a> {
    Address(SocketAddr),
    Name(&'a str, u16),
}

type Rules = Box<dyn Fn(&[u8; 16], Peer<'_>) -> bool + Send + Sync>;

static RULES: OnceLock<Rules> = OnceLock::new();

/// Sets who answers, once; false when that was done already.
pub fn answer_with(rules: impl Fn(&[u8; 16], Peer<'_>) -> bool + Send + Sync + 'static) -> bool {
    RULES.set(Box::new(rules)).is_ok()
}

pub fn allows(file: &[u8; 16], address: SocketAddr) -> bool {
    RULES.get().is_none_or(|rules| rules(file, Peer::Address(address)))
}

pub fn allows_ipv4(file: &[u8; 16], ip: u32, port: u16) -> bool {
    allows(file, SocketAddr::from((Ipv4Addr::from(ip), port)))
}

pub fn allows_name(file: &[u8; 16], host: &str, port: u16) -> bool {
    RULES.get().is_none_or(|rules| rules(file, Peer::Name(host, port)))
}
