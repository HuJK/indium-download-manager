//! One peer, two files: the rules let it serve one of them only.
#![allow(clippy::unwrap_used, clippy::expect_used, clippy::indexing_slicing, clippy::panic)]

use crate::download_lab::{Downloads, Engine};
use crate::scripted_source::ScriptedSource;
use njmule_engine::download::download_manager::{KadCallback, KadSource};
use njmule_engine::protocol::ed2k::client_messages;
use njmule_engine::protocol::packet::opcodes::client;
use njmule_engine::security::task_rules::{self, Peer};
use std::net::{Ipv4Addr, SocketAddrV4};
use std::time::Duration;

const OUR_ID: u32 = u32::from_le_bytes([198, 51, 100, 7]);
const REFUSED: [u8; 16] = [0xe1; 16];
const OPEN: [u8; 16] = [0xe2; 16];
const BUDDY_ONLY: [u8; 16] = [0xe3; 16];
const BUDDY: Ipv4Addr = Ipv4Addr::new(192, 0, 2, 40);
const SIZE: u64 = 5000;
const QUIET: Duration = Duration::from_secs(1);

fn rules() {
    task_rules::answer_with(|file, peer| match peer {
        // The third file may reach the buddy, not the source behind it.
        Peer::Address(address) => *file != REFUSED && (*file != BUDDY_ONLY || address.ip() == BUDDY),
        Peer::Name(host, _) => *file != REFUSED || host == "allowed.example",
    });
}

#[tokio::test(flavor = "multi_thread")]
async fn a_peer_refused_for_one_file_still_serves_another() {
    rules();
    let peer = ScriptedSource::new([0x5d; 16], 0, 0).await;
    let downloads = Downloads::start([0x71; 16], OUR_ID, Downloads::settings());
    downloads.add(peer.link("refused.bin", SIZE, REFUSED)).await;
    assert!(!peer.called_within(QUIET).await, "called for the file it may not serve");
    assert!(downloads.sources().await.is_empty());

    downloads.add(peer.link("open.bin", SIZE, OPEN)).await;
    let mut link = peer.accept().await;
    let asked = link.until(njmule_engine::protocol::packet::protocol::EDONKEY, client::REQUESTFILENAME).await.pop().unwrap();
    assert_eq!(client_messages::file_of(&asked).unwrap(), OPEN);
    let sources = downloads.sources().await;
    assert_eq!(sources.iter().map(|s| s.file).collect::<Vec<_>>(), [OPEN]);

    // Nor does the open connection carry the other file.
    let (by_hand, swapped) = downloads
        .run({
            let address = peer.address();
            move |lab| {
                let (ours, settings) = (lab.ours.clone(), lab.settings.clone());
                (lab.manager.add_source_by_hand(&REFUSED, address, &settings), lab.manager.swap_sources_here(&REFUSED, &ours))
            }
        })
        .await;
    assert_eq!((by_hand, swapped), (false, 0));
}

#[tokio::test(flavor = "multi_thread")]
async fn a_firewalled_source_is_not_asked_through_its_buddy_for_a_refused_file() {
    rules();
    let peer = ScriptedSource::new([0x5d; 16], 0, 0).await;
    let source = |id: u8| KadSource {
        address: SocketAddrV4::new(Ipv4Addr::new(192, 0, 2, 20), 4662),
        user_hash: Some([id; 16]),
        crypt_options: 0,
        callback: Some(KadCallback { buddy_ip: u32::from(BUDDY), buddy_port: 4672, buddy_id: Some([7; 16]), udp_port: 0 }),
        ipv6: None,
    };
    let mut settings = Downloads::settings();
    settings.filter_lan = false;
    let engine = Engine { kad_running: true, kad_public_ip: OUR_ID, ..Engine::default() };
    let downloads = Downloads::start_with([0x72; 16], OUR_ID, settings, engine);
    for (name, file) in [("refused.bin", REFUSED), ("buddy.bin", BUDDY_ONLY), ("open.bin", OPEN)] {
        let mut link = peer.link(name, SIZE, file);
        link.sources.clear();
        downloads.add(link).await;
    }
    downloads.run(move |lab| { lab.kad_found(&REFUSED, &[source(0x31)]); lab.kad_found(&BUDDY_ONLY, &[source(0x33)]); lab.kad_found(&OPEN, &[source(0x32)]); }).await;
    downloads.wait_for("the allowed file's request to the buddy", |lab| !lab.kad_callbacks().is_empty()).await;
    tokio::time::sleep(QUIET).await;
    let asked: Vec<[u8; 16]> = downloads.run(|lab| lab.kad_callbacks().into_iter().map(|(_, file)| file).collect()).await;
    assert!(asked.iter().all(|file| *file == OPEN), "{asked:?}");
}
