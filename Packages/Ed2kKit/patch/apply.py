#!/usr/bin/env python3
"""Lets the app decide per file which peers njMule may reach, and has it work on Android. Every place must be found exactly once, or nothing is written."""
import sys, pathlib, shutil
src = pathlib.Path(sys.argv[1]); here = pathlib.Path(__file__).parent
D, U = "download/download_manager.rs", "upload/upload_manager.rs"
PLACES = [
 ("security/mod.rs", "pub mod secure_ident;\n", "pub mod secure_ident;\npub mod task_rules;\n"),
 # A peer becomes a source of a file: server, Kad, source exchange, by hand, or calling back.
 (D, "    fn add_source(&mut self, hash: &[u8; 16], address: SocketAddr, settings: &Settings) -> bool {\n",
     "    fn add_source(&mut self, hash: &[u8; 16], address: SocketAddr, settings: &Settings) -> bool {\n        if !crate::security::task_rules::allows(hash, address) {\n            return false;\n        }\n"),
 # A firewalled source: its own address (the two may meet through their routers), its buddy, or its own Kad port.
 (D, "        if talking\n            || !suits_obfuscation(settings.obfuscation, source.crypt_options, Some(user))\n",
     "        if talking\n            || !crate::security::task_rules::allows(file, source.address.into())\n            || source.callback.is_some_and(|route| {\n                let (ip, port) = if route.via_buddy() { (route.buddy_ip, route.buddy_port) } else { (u32::from(*source.address.ip()), route.udp_port) };\n                !crate::security::task_rules::allows_ipv4(file, ip, port)\n            })\n            || !suits_obfuscation(settings.obfuscation, source.crypt_options, Some(user))\n"),
 # Asking again over UDP: at the source's IPv6 address, or through its buddy.
 (D, "let at_ipv6 = if over_ipv6 { ipv6_ping_target(&address, client) } else { None };",
     "let at_ipv6 = if over_ipv6 { ipv6_ping_target(&address, client).filter(|at| crate::security::task_rules::allows(hash, *at)) } else { None };"),
 (D, "if settings.obfuscation == ObfuscationMode::Required || (self.hooks.blocked)(route.buddy_ip) {",
     "if settings.obfuscation == ObfuscationMode::Required || (self.hooks.blocked)(route.buddy_ip) || !crate::security::task_rules::allows_ipv4(hash, route.buddy_ip, route.buddy_port) {"),
 # The sources a link names.
 (D, "Err(_) if named.len() < MAX_LINK_HOSTS => named.push(source.clone()),",
     "Err(_) if !crate::security::task_rules::allows_name(hash, &source.host, source.port) => {}\n                Err(_) if named.len() < MAX_LINK_HOSTS => named.push(source.clone()),"),
 # A client that wants a file from us.
 (U, "        if self.is_banned(ip, now) {\n            return;\n        }\n        let holds_slot = ",
     "        if self.is_banned(ip, now) || !crate::security::task_rules::allows(&file, std::net::SocketAddr::new(ip, port)) {\n            return;\n        }\n        let holds_slot = "),
 # Android's own judge of certificates is Java's, and has to be begun from there: the roots that come with njMule are used.
 ("net/http_route.rs", "    let provider = Arc::new(rustls::crypto::ring::default_provider());\n    match rustls",
     "    let provider = Arc::new(rustls::crypto::ring::default_provider());\n    if cfg!(target_os = \"android\") {\n        return bundled_tls_client_config(provider);\n    }\n    match rustls"),
]
texts = {}
for name, old, new in PLACES:
    text = texts.setdefault(name, (src / name).read_text(encoding="utf-8"))
    if text.count(old) != 1:
        sys.exit(f"{name}: expected once, found {text.count(old)} times: {old.strip().splitlines()[0]}")
    texts[name] = text.replace(old, new)
for name, text in texts.items(): (src / name).write_text(text, encoding="utf-8")
shutil.copy(here / "task_rules.rs", src / "security/task_rules.rs")
print(f"{len(PLACES)} places in {len(texts)} files")
