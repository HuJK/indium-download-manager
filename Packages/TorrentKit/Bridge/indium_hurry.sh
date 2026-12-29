# Sourced by scripts/libtorrent-source.sh and Windows/scripts/build-torrent.sh, whose `replace` finds libtorrent's files under LT_AT: what plays
# is asked for at once and in its order (indium_hurry.hpp).
replace "${LT_AT}include/libtorrent/torrent.hpp" 1 'indium_hurried()' \
    's/(\t\tint num_time_critical_pieces\(\) const\n)/\t\tstd::vector<time_critical_piece> const& indium_hurried() const { return m_time_critical_pieces; }\n$1/'
# Who did not answer three times, or sent a wrong piece, is not asked again, until this is called (ltb_torrent_try_peers_again).
# (31 is the most: whoever has it is no candidate, banned or not, so libtorrent keeps the right number of them.)
replace "${LT_AT}include/libtorrent/torrent.hpp" 1 'indium_forgive_all()' \
    's/(\t\tvoid clear_failcount\(torrent_peer\* p\);\n)/$1\t\tvoid indium_forgive_all()\n\t\t{\n\t\t\tif (m_peer_list) for (auto p : *m_peer_list)\n\t\t\t{\n\t\t\t\tm_peer_list->set_failcount(p, 31);\n\t\t\t\tp->banned = false;\n\t\t\t\tclear_failcount(p);\n\t\t\t}\n\t\t\tfor (auto\& w : m_web_seeds) if (w.peer_info.banned) w.peer_info.banned = w.disabled = false;\n\t\t}\n/'
# Who has everything is no candidate for a torrent that needs nothing more. When it does again (a file is fetched once more, or one is wanted that was left
# out), libtorrent counts them anew only on its way to connect to one, and never sets out, for by the old count there is nobody.
replace "${LT_AT}src/peer_list.cpp" 1 'indium: or it needs' \
    's/(\t\tif \(state->max_failcount == m_max_failcount)(\) return;\n)/\t\t\/\/ indium: or it needs something again, or nothing more\n$1 && bool(m_finished) == state->is_finished$2/'
replace "${LT_AT}src/torrent.cpp" 2 'indium_peers' \
    's/(\t\tupdate_gauge\(\);\n)(\t\tupdate_want_peers\(\);\n\t\tupdate_want_tick\(\);\n\t\tupdate_state_list\(\);\n\n\t\tstate_updated\(\);\n)/$1\t\tif (m_peer_list) { torrent_state indium_peers = get_peer_list_state(); m_peer_list->set_max_failcount(&indium_peers); }\n$2/'
replace "${LT_AT}src/request_blocks.cpp" 3 'indium_' 's/(#include "libtorrent\/request_blocks.hpp"\n)/$1#include "indium_hurry.hpp"\n/;
    s/(\t\t\t- int\(c\.request_queue\(\)\.size\(\)\));\n/$1 + indium_taken_back(c);\n/;
    s/(\t\tpiece_picker& p = t\.picker\(\);\n)/$1\t\tif (time_critical_mode && !c.has_peer_choked()\n\t\t\t&& (num_requests -= indium_request_hurried(t, c, num_requests)) <= 0)\n\t\t{\n\t\t\tc.set_endgame(false);\n\t\t\treturn true;\n\t\t}\n/'
replace "${LT_AT}src/peer_connection.cpp" 6 'indium_' 's/(#include "libtorrent\/request_blocks.hpp"[^\n]*\n)/$1#include "indium_hurry.hpp"\n/;
    s/\t\tif \(int\(m_download_queue\.size\(\)\) >= m_desired_queue_size\n/\t\tint const indium_room = m_desired_queue_size + indium_taken_back(*this);\n\t\tif (int(m_download_queue.size()) >= indium_room\n/;
    s/(\t\t\t&& \(int\(m_download_queue\.size\(\)\) < )m_desired_queue_size\n/$1indium_room\n/;
    s/(\t\t\t> m_desired_queue_size \* 2)(\) return false;\n)/$1 + indium_taken_back(*this)$2/'
replace "${LT_AT}src/torrent.cpp" 1 'now, not with the next tick' 's/(\t\t\t\tif \(time_critical\.count\(k\.block\.piece_index\)\) continue;\n\t\t\t\tp->cancel_request\(k\.block, true\);\n\t\t\t\}\n\t\t\}\n)(\t\}\n)/$1\n\t\t\/\/ What is needed is asked for now, not with the next tick.\n\t\tif (upload_mode() || m_time_critical_pieces.empty()) return;\n\t\trequest_time_critical_pieces();\n\t\tfor (auto p : m_connections)\n\t\t{\n\t\t\tTORRENT_INCREMENT(m_iterating_connections);\n\t\t\tif (!p->is_interesting() || p->has_peer_choked()) continue;\n\t\t\trequest_a_block(*this, *p);\n\t\t\tp->send_block_requests();\n\t\t}\n$2/'
# Some disks say only when a file is closed that there was no room for what was written.
replace "${LT_AT}include/libtorrent/aux_/file_pointer.hpp" 1 'int close()' \
    's/(\tFILE\* file\(\) const \{ return ptr; \}\n)/$1\tint close() { FILE* const f = ptr; ptr = nullptr; return f == nullptr ? 0 : ::fclose(f); }\n/'
replace "${LT_AT}src/posix_storage.cpp" 1 'f.close()' \
    's/file_pointer const (f = open_file\(file_index, open_mode::write\n)/file_pointer $1/;
    s/(\t\t\tret \+= r;\n)(\n\t\t\t\/\/ invalidate our stat cache for this file, since\n)/$1\t\t\tif (f.close() != 0 && !ec.ec) ec.ec.assign(errno, generic_category());\n$2/'
# A piece whose write failed is not finished, and what its check says is of no interest: libtorrent looks at that only after it has given up for
# what the check could not read, so that no write was tried again.
replace "${LT_AT}src/torrent.cpp" 1 'cannot be read either' 's/\t\tif \(disk_error\) (handle_disk_error\("piece_verified", error\);\n)/\t\t\/\/ What could not be written cannot be read either: the write has told of it.\n\t\tif (disk_error && (!has_picker() || m_picker->is_piece_finished(piece))) $1/'
# uTP. What came while the computer was busy for a moment is lost when the socket has no more room: Windows gives it 64 KB, some 44 packets, Linux not
# much more. (Not for TCP, whose room the systems see to themselves as long as nobody sets it.)
replace "${LT_AT}src/session_impl.cpp" 1 'udp::socket::receive_buffer_size(1 << 20)' \
    's/(\t\tset_socket_buffer_size\(ret->udp_sock->sock, m_settings, err\);\n)/$1\t\terror_code indium_room;\n\t\tret->udp_sock->sock.set_option(udp::socket::receive_buffer_size(1 << 20), indium_room);\n/'
# Who has sent the same packet three times in vain takes the connection for dead, and did not say so. Who downloads has nothing to send and noticed it only
# with the next keep-alive, a minute later: the download stood still. Now they are told, and who hears nothing asks after 5 seconds.
replace "${LT_AT}src/utp_stream.cpp" 2 'send_reset(m_ack_nr)' \
    's/(\t+)(m_error = boost::asio::error::timed_out;\n)/$1if (state() == state_t::connected) send_reset(m_ack_nr);\n$1$2/g'
replace "${LT_AT}src/peer_connection.cpp" 1 '(m_snubbed ? 5 :' 's/(\t\tif \(total_seconds\(d\) < )(timeout\(\) \/ 2)\) return;\n/$1(m_snubbed ? 5 : $2)) return;\n/'
# Whoever could be reached over uTP is never asked over TCP again. But somebody else may be there: two programs at one address, one of which has the
# number for TCP and the other one for UDP. Who has gone before saying which torrent it is about is asked in the other way next, in turn: of some
# only the one or the other can be reached.
replace "${LT_AT}include/libtorrent/torrent_peer.hpp" 1 'tcp_instead' \
    's/(\t\tbool confirmed_supports_utp:1;\n)/$1\t\t\/\/ somebody else seemed to be there: over TCP next\n\t\tbool tcp_instead:1;\n/'
replace "${LT_AT}src/torrent_peer.cpp" 1 'tcp_instead' 's/(\t\t, confirmed_supports_utp\(false\)\n)/$1\t\t, tcp_instead(false)\n/'
replace "${LT_AT}src/peer_connection.cpp" 1 'has the number for UDP' \
    's/(\t\tif \(m_disconnecting\) return;\n)(\n\t\tset_close_reason\(m_socket, error_to_close_reason\(ec\)\);\n)/$1\n\t\t\/\/ Perhaps somebody else has the number for UDP.\n\t\tif (m_outgoing && m_peer_info && !m_fast_reconnect && in_handshake())\n\t\t{\n\t\t\tif (is_utp(m_socket)) { m_peer_info->tcp_instead = m_peer_info->confirmed_supports_utp; m_peer_info->confirmed_supports_utp = false; }\n\t\t\telse if (m_peer_info->tcp_instead) { m_peer_info->tcp_instead = false; m_peer_info->confirmed_supports_utp = true; }\n\t\t}\n$2/'
# A port that another program has for itself alone, or that the system keeps (Windows, for its virtual machines), is not "in use" but "denied": libtorrent
# did not try another one then, and nobody could reach it.
replace "${LT_AT}src/session_impl.cpp" 4 'error_code(error::access_denied)' \
    's/ec == error_code\(error::address_in_use\)/(ec == error_code(error::address_in_use) || ec == error_code(error::access_denied))/g'
