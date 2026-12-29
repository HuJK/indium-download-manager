# Sourced by scripts/libtorrent-source.sh and Windows/scripts/build-torrent.sh, whose `replace` finds libtorrent's files under LT_AT: what plays
# is asked for at once and in its order (indium_hurry.hpp).
replace "${LT_AT}include/libtorrent/torrent.hpp" 1 'indium_hurried()' \
    's/(\t\tint num_time_critical_pieces\(\) const\n)/\t\tstd::vector<time_critical_piece> const& indium_hurried() const { return m_time_critical_pieces; }\n$1/'
# Who did not answer three times is not asked again, until this is called (ltb_torrent_try_peers_again).
replace "${LT_AT}include/libtorrent/torrent.hpp" 1 'indium_try_peers_again()' \
    's/(\t\tvoid clear_failcount\(torrent_peer\* p\);\n)/$1\t\tvoid indium_try_peers_again() { if (m_peer_list) for (auto p : *m_peer_list) clear_failcount(p); }\n/'
replace "${LT_AT}src/request_blocks.cpp" 3 'indium_' 's/(#include "libtorrent\/request_blocks.hpp"\n)/$1#include "indium_hurry.hpp"\n/;
    s/(\t\t\t- int\(c\.request_queue\(\)\.size\(\)\));\n/$1 + indium_taken_back(c);\n/;
    s/(\t\tpiece_picker& p = t\.picker\(\);\n)/$1\t\tif (time_critical_mode && !c.has_peer_choked()\n\t\t\t&& (num_requests -= indium_request_hurried(t, c, num_requests)) <= 0)\n\t\t{\n\t\t\tc.set_endgame(false);\n\t\t\treturn true;\n\t\t}\n/'
replace "${LT_AT}src/peer_connection.cpp" 6 'indium_' 's/(#include "libtorrent\/request_blocks.hpp"[^\n]*\n)/$1#include "indium_hurry.hpp"\n/;
    s/\t\tif \(int\(m_download_queue\.size\(\)\) >= m_desired_queue_size\n/\t\tint const indium_room = m_desired_queue_size + indium_taken_back(*this);\n\t\tif (int(m_download_queue.size()) >= indium_room\n/;
    s/(\t\t\t&& \(int\(m_download_queue\.size\(\)\) < )m_desired_queue_size\n/$1indium_room\n/;
    s/(\t\t\t> m_desired_queue_size \* 2)(\) return false;\n)/$1 + indium_taken_back(*this)$2/'
replace "${LT_AT}src/torrent.cpp" 1 'now, not with the next tick' 's/(\t\t\t\tif \(time_critical\.count\(k\.block\.piece_index\)\) continue;\n\t\t\t\tp->cancel_request\(k\.block, true\);\n\t\t\t\}\n\t\t\}\n)(\t\}\n)/$1\n\t\t\/\/ What is needed is asked for now, not with the next tick.\n\t\tif (upload_mode() || m_time_critical_pieces.empty()) return;\n\t\trequest_time_critical_pieces();\n\t\tfor (auto p : m_connections)\n\t\t{\n\t\t\tTORRENT_INCREMENT(m_iterating_connections);\n\t\t\tif (!p->is_interesting() || p->has_peer_choked()) continue;\n\t\t\trequest_a_block(*this, *p);\n\t\t\tp->send_block_requests();\n\t\t}\n$2/'
