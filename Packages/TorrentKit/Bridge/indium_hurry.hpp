// A film is read while it comes, and the user jumps. libtorrent then takes back what it asked its peers for, but asks for the pieces with a
// deadline only once a second, and fills its peers' queues with others meanwhile, up to three seconds of them: what plays now came after all that.
// Here those pieces are asked for at once, in the order of their deadlines, by each peer that has room.
// (scripts/libtorrent-source.sh and Windows/scripts/build-torrent.sh put the calls into libtorrent.)
#pragma once

#include "libtorrent/aux_/has_block.hpp"
#include "libtorrent/peer_connection.hpp"
#include "libtorrent/piece_picker.hpp"
#include "libtorrent/torrent.hpp"

#include <algorithm>
#include <vector>

/// What was taken back, but the peer has not answered that yet: it needs no room among what the peer is asked for. (Not more than once as
/// much as that, or a user who jumps often would ask a peer for more than it takes.)
inline int indium_taken_back(lt::peer_connection const &peer) {
    auto const &queue = peer.download_queue();
    auto const count = std::count_if(queue.begin(), queue.end(), [](lt::pending_block const &one) { return one.not_wanted; });
    return std::min(int(count), peer.desired_queue_size());
}

/// Asks a peer for so many blocks of the pieces with a deadline, those needed first before the others. Returns how many it found.
inline int indium_request_hurried(lt::torrent &torrent, lt::peer_connection &peer, int const wanted) {
    lt::piece_picker const &picker = torrent.picker();
    std::vector<lt::piece_block> blocks, slow, busy;
    std::vector<lt::piece_index_t> ignored;
    int found = 0;
    for (auto const &one : torrent.indium_hurried()) {
        if (found >= wanted) break;
        if (!peer.has_piece(one.piece) || picker.have_piece(one.piece)) continue;
        blocks.clear(), slow.clear(), busy.clear();
        picker.add_blocks(one.piece, peer.get_bitfield(), blocks, slow, busy, picker.blocks_in_piece(one.piece), 0, peer.peer_info_struct(), ignored, {});
        blocks.insert(blocks.end(), slow.begin(), slow.end());
        blocks.insert(blocks.end(), busy.begin(), busy.end());
        std::sort(blocks.begin(), blocks.end());
        for (lt::piece_block const &block : blocks) {
            if (found >= wanted) break;
            auto const is_it = lt::aux::has_block(block);
            if (picker.num_peers(block) > 0 || std::any_of(peer.download_queue().begin(), peer.download_queue().end(), is_it)
                || std::any_of(peer.request_queue().begin(), peer.request_queue().end(), is_it))
                continue;
            if (peer.add_request(block, {})) ++found;
        }
    }
    return found;
}
