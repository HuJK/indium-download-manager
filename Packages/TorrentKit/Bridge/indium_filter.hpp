// A torrent's own firewall (ltb_torrent_set_firewall in ltbridge.h). libtorrent gives every torrent an ip_filter
// and asks it about each peer, tracker and web seed, but only by address; scripts/build-libtorrent.sh makes those
// places ask these, which look at the port too. ltbridge.cpp defines them.
#ifndef INDIUM_FILTER_HPP
#define INDIUM_FILTER_HPP

#include "libtorrent/ip_filter.hpp"
#include "libtorrent/socket.hpp"

namespace libtorrent {

// A connection to `peer` may not be made for the torrent this filter belongs to.
bool indium_blocks(ip_filter const &filter, tcp::endpoint const &peer);
bool indium_blocks(ip_filter const &filter, udp::endpoint const &tracker);
// `peer` connected to us at `local`.
bool indium_blocks(ip_filter const &filter, tcp::endpoint const &peer, tcp::endpoint const &local);

}

#endif
