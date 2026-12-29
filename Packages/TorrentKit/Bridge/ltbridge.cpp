// C bridge over libtorrent-rasterbar 2.0. See ltbridge.h for the contract.
// Every entry point catches exceptions: nothing may unwind into C or Swift.

#include "ltbridge.h"
#include "indium_filter.hpp"
#include "gate.h"

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/announce_entry.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/bencode.hpp>
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/ip_filter.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/mmap_disk_io.hpp>
#include <libtorrent/posix_disk_io.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/torrent.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

#include <openssl/crypto.h>

#ifndef _WIN32
#include <netinet/in.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <vector>

namespace lt = libtorrent;


struct ltb_session {
    std::unique_ptr<lt::session> ses;
    std::mutex mu;
    std::map<ltb_torrent_id, lt::torrent_handle> handles;
    // torrent_handle's ordering is owner-based, so lookups keep working after the torrent is gone.
    std::map<lt::torrent_handle, ltb_torrent_id> ids;
    std::set<ltb_torrent_id> deleting;   // removed with delete_files: forget after DELETED
    std::map<ltb_torrent_id, std::set<lt::piece_index_t>> hurried;   // the pieces with a deadline
    ltb_torrent_id next_id = 1;
    std::vector<lt::alert *> alerts;
};

namespace {

// The app has "/" between the names of a path on every system; libtorrent has the system's own sign.
#ifdef _WIN32
std::string ours(std::string path) { std::replace(path.begin(), path.end(), '\\', '/'); return path; }
std::string theirs(std::string path) { std::replace(path.begin(), path.end(), '/', '\\'); return path; }
#else
std::string ours(std::string path) { return path; }
std::string theirs(std::string path) { return path; }
#endif

void set_error(char *err, size_t len, std::string const &msg) {
    if (!err || len == 0) return;
    std::snprintf(err, len, "%s", msg.c_str());
}

char *dup_string(std::string const &s) {
    char *out = static_cast<char *>(std::malloc(s.size() + 1));
    if (!out) return nullptr;
    std::memcpy(out, s.data(), s.size());
    out[s.size()] = '\0';
    return out;
}

template <typename Hash>
std::string to_hex(Hash const &h) {
    static char const digits[] = "0123456789abcdef";
    std::string out;
    out.reserve(std::size_t(h.size()) * 2);
    for (auto c : h) {
        auto b = static_cast<unsigned char>(c);
        out.push_back(digits[b >> 4]);
        out.push_back(digits[b & 0xf]);
    }
    return out;
}

std::string hash_hex(lt::info_hash_t const &ih) {
    if (ih.has_v1()) return to_hex(ih.v1);
    if (ih.has_v2()) return to_hex(ih.v2);
    return {};
}

bool find(ltb_session *s, ltb_torrent_id id, lt::torrent_handle &out) {
    std::lock_guard<std::mutex> lock(s->mu);
    auto it = s->handles.find(id);
    if (it == s->handles.end()) return false;
    out = it->second;
    return true;
}

ltb_torrent_id id_for(ltb_session *s, lt::torrent_handle const &h) {
    std::lock_guard<std::mutex> lock(s->mu);
    auto it = s->ids.find(h);
    return it == s->ids.end() ? 0 : it->second;
}

void forget(ltb_session *s, ltb_torrent_id id) {
    std::lock_guard<std::mutex> lock(s->mu);
    auto it = s->handles.find(id);
    if (it == s->handles.end()) return;
    s->ids.erase(it->second);
    s->handles.erase(it);
    s->deleting.erase(id);
    s->hurried.erase(id);
}

ltb_state map_state(lt::torrent_status::state_t st) {
    switch (st) {
    case lt::torrent_status::checking_files: return LTB_STATE_CHECKING_FILES;
    case lt::torrent_status::downloading_metadata: return LTB_STATE_DOWNLOADING_METADATA;
    case lt::torrent_status::downloading: return LTB_STATE_DOWNLOADING;
    case lt::torrent_status::finished: return LTB_STATE_FINISHED;
    case lt::torrent_status::seeding: return LTB_STATE_SEEDING;
    case lt::torrent_status::checking_resume_data: return LTB_STATE_CHECKING_RESUME_DATA;
    default: return LTB_STATE_DOWNLOADING;
    }
}

void fill_status(ltb_status *out, lt::torrent_status const &st, ltb_torrent_id id) {
    std::memset(out, 0, sizeof(*out));
    out->torrent = id;
    out->state = map_state(st.state);
    out->has_metadata = st.has_metadata;
    out->paused = bool(st.flags & lt::torrent_flags::paused);
    out->auto_managed = bool(st.flags & lt::torrent_flags::auto_managed);
    out->finished = st.is_finished;
    out->seeding = st.is_seeding;
    out->need_save_resume = st.need_save_resume;
    out->moving_storage = st.moving_storage;
    out->has_error = bool(st.errc);
    out->stopped_writing = bool(st.flags & lt::torrent_flags::upload_mode);
    out->progress = st.progress;
    out->total_wanted = st.total_wanted;
    out->total_wanted_done = st.total_wanted_done;
    out->num_pieces = st.num_pieces;
    out->all_time_download = st.all_time_download;
    out->all_time_upload = st.all_time_upload;
    out->download_rate = st.download_payload_rate;
    out->upload_rate = st.upload_payload_rate;
    out->num_peers = st.num_peers;
    out->num_seeds = st.num_seeds;
    out->connect_candidates = st.connect_candidates;
    if (st.errc) std::snprintf(out->error, sizeof(out->error), "%s", st.errc.message().c_str());
}

// Generic status flags: the bits ltb_status needs, nothing expensive.
constexpr lt::status_flags_t status_query = {};

// The settings that may change while the session runs (ltb_session_apply_config).
void set_changeable(lt::settings_pack &sp, ltb_session_config const &cfg) {
    static lt::settings_pack const defaults = lt::default_settings();
    sp.set_str(lt::settings_pack::listen_interfaces,
               cfg.listen_interfaces && *cfg.listen_interfaces ? cfg.listen_interfaces : "0.0.0.0:0,[::]:0");
    sp.set_bool(lt::settings_pack::enable_dht, cfg.enable_dht);
    sp.set_bool(lt::settings_pack::enable_lsd, cfg.enable_lsd);
    sp.set_bool(lt::settings_pack::enable_upnp, cfg.enable_upnp);
    sp.set_bool(lt::settings_pack::enable_natpmp, cfg.enable_natpmp);
    sp.set_bool(lt::settings_pack::enable_ip_notifier, cfg.enable_ip_notifier);
    sp.set_int(lt::settings_pack::download_rate_limit, cfg.download_rate_limit);
    sp.set_int(lt::settings_pack::upload_rate_limit, cfg.upload_rate_limit);
    sp.set_int(lt::settings_pack::connections_limit, cfg.connections_limit > 0
               ? cfg.connections_limit : defaults.get_int(lt::settings_pack::connections_limit));
    sp.set_int(lt::settings_pack::active_downloads, cfg.active_downloads > 0 ? cfg.active_downloads : -1);
    // (Both together; without this no more than 500.)
    sp.set_int(lt::settings_pack::active_limit, -1);
    sp.set_int(lt::settings_pack::active_seeds, cfg.active_seeds != 0
               ? cfg.active_seeds : defaults.get_int(lt::settings_pack::active_seeds));
}

lt::settings_pack make_settings(ltb_session_config const &cfg) {
    lt::settings_pack sp;
    set_changeable(sp, cfg);
    if (cfg.user_agent && *cfg.user_agent) sp.set_str(lt::settings_pack::user_agent, cfg.user_agent);
    if (cfg.peer_fingerprint && *cfg.peer_fingerprint)
        sp.set_str(lt::settings_pack::peer_fingerprint, cfg.peer_fingerprint);
    // Shutting down (or going to the background) should not wait long for trackers.
    sp.set_int(lt::settings_pack::stop_tracker_timeout, 1);
    // iOS pauses the session every time the app leaves the foreground. With the default 60 s, peers
    // dropped by that pause would not be retried for a minute after coming back.
    sp.set_int(lt::settings_pack::min_reconnect_time, 3);
    sp.set_int(lt::settings_pack::alert_queue_size, 10000);
    sp.set_int(lt::settings_pack::alert_mask,
               lt::alert_category::error | lt::alert_category::status | lt::alert_category::storage
                   | lt::alert_category::file_progress);
    return sp;
}

void rate_limit_everyone(lt::session &ses) {
    // Every address maps to the global peer class only, so the session limits apply to
    // peers on the local network too (by default they get the unlimited "local" class).
    lt::ip_filter f;
    std::uint32_t const global = std::uint32_t(1) << static_cast<std::uint32_t>(lt::session::global_peer_class_id);
    f.add_rule(lt::make_address("0.0.0.0"), lt::make_address("255.255.255.255"), global);
    f.add_rule(lt::make_address("::"), lt::make_address("ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"), global);
    ses.set_peer_class_filter(f);
}

std::atomic<int (*)(int, int, int, int, uint8_t const *, uint16_t)> scope_firewall{nullptr};

// Whose rules a torrent's filter stands for. The filter itself allows every address.
std::mutex filters_mutex;
std::map<lt::ip_filter const *, std::vector<int32_t>> filters;

std::shared_ptr<lt::ip_filter const> make_filter(int32_t const *scopes, int count) {
    std::shared_ptr<lt::ip_filter const> filter(new lt::ip_filter, [](lt::ip_filter const *f) {
        {
            std::lock_guard<std::mutex> lock(filters_mutex);
            filters.erase(f);
        }
        delete f;
    });
    std::lock_guard<std::mutex> lock(filters_mutex);
    filters[filter.get()] = std::vector<int32_t>(scopes, scopes + count);
    return filter;
}

bool scopes_allow(lt::ip_filter const &filter, lt::address const &address, std::uint16_t port, bool outbound, int protocol) {
    auto const check = scope_firewall.load(std::memory_order_acquire);
    if (!check) return true;
    std::lock_guard<std::mutex> lock(filters_mutex);
    auto const found = filters.find(&filter);
    if (found == filters.end()) return true;
    for (auto const scope : found->second) {
        bool allowed;
        if (address.is_v4()) {
            auto const bytes = address.to_v4().to_bytes();
            allowed = check(scope, outbound, protocol, 4, bytes.data(), port);
        } else {
            auto const bytes = address.to_v6().to_bytes();
            allowed = check(scope, outbound, protocol, 6, bytes.data(), port);
        }
        if (!allowed) return false;
    }
    return true;
}

// On libtorrent's own thread, which is where a torrent may be touched.
void set_filter(ltb_session *s, lt::torrent_handle const &h, int32_t const *scopes, int count) {
    auto filter = make_filter(scopes, count);
    boost::asio::post(s->ses->get_context(), [h, filter] {
        if (auto torrent = h.native_handle()) torrent->set_ip_filter(filter);
    });
}

} // namespace

namespace libtorrent {

// A peer may be tried over TCP and over uTP: both have to be allowed.
bool indium_blocks(ip_filter const &filter, tcp::endpoint const &peer) {
    return filter.access(peer.address()) & ip_filter::blocked
        || !scopes_allow(filter, peer.address(), peer.port(), true, IPPROTO_TCP)
        || !scopes_allow(filter, peer.address(), peer.port(), true, IPPROTO_UDP);
}

bool indium_blocks(ip_filter const &filter, udp::endpoint const &tracker) {
    return filter.access(tracker.address()) & ip_filter::blocked || !scopes_allow(filter, tracker.address(), tracker.port(), true, IPPROTO_UDP);
}

bool indium_blocks(ip_filter const &filter, tcp::endpoint const &peer, tcp::endpoint const &local) {
    return filter.access(peer.address()) & ip_filter::blocked || !scopes_allow(filter, peer.address(), local.port(), false, IPPROTO_TCP);
}

}

extern "C" {

void ltb_set_firewall(ltb_firewall hooks) {
    indium_gate_set({hooks.check, hooks.allows_name, hooks.found});
    scope_firewall.store(hooks.check_scope, std::memory_order_release);
}

void ltb_allow_folder(const char *path) { indium_gate_allow_folder(path); }
void ltb_gate_resume(void) { indium_gate_resume(); }
void ltb_gate_resumed(int *replaced, int *failed) { indium_gate_resumed(replaced, failed); }

} // extern "C"

extern "C" {

void ltb_session_config_init(ltb_session_config *cfg) {
    if (!cfg) return;
    std::memset(cfg, 0, sizeof(*cfg));
    cfg->listen_interfaces = "0.0.0.0:0,[::]:0";
    cfg->enable_dht = true;
    cfg->enable_lsd = true;
    cfg->enable_upnp = true;
    cfg->enable_natpmp = true;
    cfg->enable_ip_notifier = true;
    cfg->disk_io = LTB_DISK_IO_POSIX;
}

namespace {
// Serializes SSL_CERT_FILE changes with the session start that reads them.
std::mutex g_ca_mutex;
}

ltb_session *ltb_session_create(const ltb_session_config *cfg_in, char *err, size_t err_len) {
    try {
        ltb_session_config cfg;
        if (cfg_in) cfg = *cfg_in; else ltb_session_config_init(&cfg);
        lt::session_params params(make_settings(cfg));
        params.disk_io_constructor = cfg.disk_io == LTB_DISK_IO_MMAP ? lt::mmap_disk_io_constructor
                                                                     : lt::posix_disk_io_constructor;
        auto s = std::make_unique<ltb_session>();
        {
            // lt::session's constructor runs session_impl::start_session() on this thread, which
            // loads the trusted CAs (set_default_verify_paths: SSL_CERT_FILE / SSL_CERT_DIR).
            std::lock_guard<std::mutex> lock(g_ca_mutex);
#ifdef _WIN32
            if (cfg.ca_file && *cfg.ca_file) _putenv_s("SSL_CERT_FILE", cfg.ca_file);
#else
            if (cfg.ca_file && *cfg.ca_file) setenv("SSL_CERT_FILE", cfg.ca_file, 1);
#endif
            s->ses = std::make_unique<lt::session>(std::move(params));
        }
        if (cfg.rate_limit_local_peers) rate_limit_everyone(*s->ses);
        return s.release();
    } catch (std::exception const &e) {
        set_error(err, err_len, e.what());
    } catch (...) {
        set_error(err, err_len, "unknown error");
    }
    return nullptr;
}

void ltb_session_destroy(ltb_session *s) {
    if (!s) return;
    try {
        s->ses->set_alert_notify([] {});
        s->ses.reset();
    } catch (...) {
    }
    delete s;
}

int ltb_session_listen_port(ltb_session *s) {
    try { return s->ses->listen_port(); } catch (...) { return 0; }
}

void ltb_session_pause(ltb_session *s) {
    try { s->ses->pause(); } catch (...) {}
}

void ltb_session_resume(ltb_session *s) {
    try {
        s->ses->resume();
        // Peers went away while paused (often for minutes): ask trackers, DHT and LSD again now
        // instead of waiting for the next announce interval.
        for (lt::torrent_handle const &h : s->ses->get_torrents()) {
            if (!h.is_valid()) continue;
            h.force_reannounce(0, -1, lt::torrent_handle::ignore_min_interval);
            h.force_dht_announce();
            h.force_lsd_announce();
        }
    } catch (...) {}
}

bool ltb_session_is_paused(ltb_session *s) {
    try { return s->ses->is_paused(); } catch (...) { return false; }
}

void ltb_session_set_rate_limits(ltb_session *s, int download_limit, int upload_limit) {
    try {
        lt::settings_pack sp;
        sp.set_int(lt::settings_pack::download_rate_limit, download_limit);
        sp.set_int(lt::settings_pack::upload_rate_limit, upload_limit);
        s->ses->apply_settings(std::move(sp));
    } catch (...) {
    }
}

void ltb_session_apply_config(ltb_session *s, const ltb_session_config *cfg) {
    if (!s || !cfg) return;
    try {
        lt::settings_pack sp;
        set_changeable(sp, *cfg);
        s->ses->apply_settings(std::move(sp));
    } catch (...) {
    }
}

void ltb_session_set_alert_notify(ltb_session *s, ltb_notify_fn fn, void *ctx) {
    try {
        if (fn) s->ses->set_alert_notify([fn, ctx] { fn(ctx); });
        else s->ses->set_alert_notify([] {});
    } catch (...) {
    }
}

bool ltb_session_wait_for_alert(ltb_session *s, int timeout_ms) {
    try {
        return s->ses->wait_for_alert(std::chrono::milliseconds(timeout_ms)) != nullptr;
    } catch (...) {
        return false;
    }
}

void ltb_session_pop_alerts(ltb_session *s, ltb_alert_fn fn, void *ctx) {
    try {
        s->ses->pop_alerts(&s->alerts);
    } catch (...) {
        return;
    }
    for (lt::alert *a : s->alerts) {
        try {
            ltb_alert out;
            std::memset(&out, 0, sizeof(out));
            out.type = LTB_ALERT_OTHER;
            out.file_index = -1;
            std::string error, path, message = a->message();
            std::vector<char> data;
            ltb_torrent_id forget_after = 0;

            if (auto const *ta = dynamic_cast<lt::torrent_alert const *>(a)) out.torrent = id_for(s, ta->handle);

            if (lt::alert_cast<lt::add_torrent_alert>(a)) {
                out.type = LTB_ALERT_ADDED;
            } else if (lt::alert_cast<lt::metadata_received_alert>(a)) {
                out.type = LTB_ALERT_METADATA_RECEIVED;
            } else if (auto const *x = lt::alert_cast<lt::metadata_failed_alert>(a)) {
                out.type = LTB_ALERT_METADATA_FAILED;
                out.error_code = x->error.value();
                error = x->error.message();
            } else if (lt::alert_cast<lt::torrent_finished_alert>(a)) {
                out.type = LTB_ALERT_FINISHED;
            } else if (auto const *x = lt::alert_cast<lt::file_completed_alert>(a)) {
                out.type = LTB_ALERT_FILE_COMPLETED;
                out.file_index = static_cast<int>(x->index);
            } else if (lt::alert_cast<lt::state_changed_alert>(a)) {
                out.type = LTB_ALERT_STATE_CHANGED;
            } else if (lt::alert_cast<lt::torrent_checked_alert>(a)) {
                out.type = LTB_ALERT_CHECKED;
            } else if (lt::alert_cast<lt::torrent_paused_alert>(a)) {
                out.type = LTB_ALERT_PAUSED;
            } else if (lt::alert_cast<lt::torrent_resumed_alert>(a)) {
                out.type = LTB_ALERT_RESUMED;
            } else if (auto const *x = lt::alert_cast<lt::save_resume_data_alert>(a)) {
                out.type = LTB_ALERT_RESUME_DATA;
                data = lt::write_resume_data_buf(x->params);
            } else if (auto const *x = lt::alert_cast<lt::save_resume_data_failed_alert>(a)) {
                out.type = LTB_ALERT_RESUME_DATA_FAILED;
                out.error_code = x->error.value();
                error = x->error.message();
            } else if (auto const *x = lt::alert_cast<lt::storage_moved_alert>(a)) {
                out.type = LTB_ALERT_STORAGE_MOVED;
                path = ours(x->storage_path());
            } else if (auto const *x = lt::alert_cast<lt::storage_moved_failed_alert>(a)) {
                out.type = LTB_ALERT_STORAGE_MOVE_FAILED;
                out.error_code = x->error.value();
                error = x->error.message();
                path = ours(x->file_path());
            } else if (auto const *x = lt::alert_cast<lt::file_renamed_alert>(a)) {
                out.type = LTB_ALERT_FILE_RENAMED;
                out.file_index = static_cast<int>(x->index);
                path = ours(x->new_name());
            } else if (auto const *x = lt::alert_cast<lt::file_rename_failed_alert>(a)) {
                out.type = LTB_ALERT_FILE_RENAME_FAILED;
                out.file_index = static_cast<int>(x->index);
                out.error_code = x->error.value();
                error = x->error.message();
            } else if (lt::alert_cast<lt::file_prio_alert>(a)) {
                out.type = LTB_ALERT_FILES_PRIORITIZED;
            } else if (auto const *x = lt::alert_cast<lt::torrent_error_alert>(a)) {
                out.type = LTB_ALERT_TORRENT_ERROR;
                out.error_code = x->error.value();
                error = x->error.message();
                path = ours(x->filename());
            } else if (auto const *x = lt::alert_cast<lt::file_error_alert>(a)) {
                out.type = LTB_ALERT_FILE_ERROR;
                out.error_code = x->error.value();
                error = x->error.message();
                path = ours(x->filename());
            } else if (lt::alert_cast<lt::hash_failed_alert>(a)) {
                out.type = LTB_ALERT_PIECE_FAILED;
            } else if (auto const *x = lt::alert_cast<lt::torrent_removed_alert>(a)) {
                out.type = LTB_ALERT_REMOVED;
                if (out.torrent != 0) {
                    std::lock_guard<std::mutex> lock(s->mu);
                    if (!s->deleting.count(out.torrent)) forget_after = out.torrent;
                }
                (void)x;
            } else if (lt::alert_cast<lt::torrent_deleted_alert>(a)) {
                out.type = LTB_ALERT_DELETED;
                forget_after = out.torrent;
            } else if (auto const *x = lt::alert_cast<lt::torrent_delete_failed_alert>(a)) {
                out.type = LTB_ALERT_DELETE_FAILED;
                out.error_code = x->error.value();
                error = x->error.message();
                forget_after = out.torrent;
            } else if (auto const *x = lt::alert_cast<lt::listen_succeeded_alert>(a)) {
                out.type = LTB_ALERT_LISTEN_SUCCEEDED;
                out.port = x->port;
                path = x->address.to_string();
            } else if (auto const *x = lt::alert_cast<lt::listen_failed_alert>(a)) {
                out.type = LTB_ALERT_LISTEN_FAILED;
                out.port = x->port;
                out.error_code = x->error.value();
                error = x->error.message();
                path = x->address.to_string();
            } else if (auto const *x = lt::alert_cast<lt::tracker_error_alert>(a)) {
                out.type = LTB_ALERT_TRACKER_ERROR;
                out.error_code = x->error.value();
                error = x->error.message();
                if (*x->failure_reason()) error += std::string(": ") + x->failure_reason();
                path = x->tracker_url();
            }

            out.error = error.c_str();
            out.path = path.c_str();
            out.message = message.c_str();
            out.data = reinterpret_cast<const uint8_t *>(data.data());
            out.data_len = data.size();
            if (fn) fn(&out, ctx);
            if (forget_after != 0) forget(s, forget_after);
        } catch (...) {
        }
    }
    s->alerts.clear();
}

ltb_torrent_id ltb_add_torrent(ltb_session *s, const ltb_add_params *p, ltb_torrent_id *existing,
                               char *err, size_t err_len) {
    if (existing) *existing = 0;
    if (!s || !p) return 0;
    try {
        lt::add_torrent_params atp;
        lt::error_code ec;
        bool have_source = false;
        if (p->resume_data && p->resume_len > 0) {
            lt::span<char const> buf(reinterpret_cast<char const *>(p->resume_data),
                                     static_cast<std::ptrdiff_t>(p->resume_len));
            atp = lt::read_resume_data(buf, ec);
            if (ec) {
                set_error(err, err_len, "resume data: " + ec.message());
                return 0;
            }
            have_source = true;
        }
        if (!atp.ti && p->torrent_data && p->torrent_len > 0) {
            auto ti = std::make_shared<lt::torrent_info>(
                lt::span<char const>(reinterpret_cast<char const *>(p->torrent_data),
                                     static_cast<std::ptrdiff_t>(p->torrent_len)),
                ec, lt::from_span);
            if (ec) {
                set_error(err, err_len, "torrent file: " + ec.message());
                return 0;
            }
            if (have_source && atp.info_hashes.has_v1() && ti->info_hashes().has_v1()
                && atp.info_hashes.v1 != ti->info_hashes().v1) {
                set_error(err, err_len, "resume data does not match the torrent file");
                return 0;
            }
            atp.ti = std::move(ti);
            have_source = true;
        }
        if (!have_source && p->magnet_uri && *p->magnet_uri) {
            lt::parse_magnet_uri(p->magnet_uri, atp, ec);
            if (ec) {
                set_error(err, err_len, "magnet: " + ec.message());
                return 0;
            }
            have_source = true;
        } else if (have_source && !atp.ti && p->magnet_uri && *p->magnet_uri) {
            // Resume data without metadata: pick up the magnet's peers and trackers again.
            lt::add_torrent_params m = lt::parse_magnet_uri(p->magnet_uri, ec);
            if (!ec) {
                for (auto const &t : m.trackers)
                    if (std::find(atp.trackers.begin(), atp.trackers.end(), t) == atp.trackers.end())
                        atp.trackers.push_back(t);
                atp.peers.insert(atp.peers.end(), m.peers.begin(), m.peers.end());
                if (atp.name.empty()) atp.name = m.name;
            }
        }
        if (!have_source) {
            set_error(err, err_len, "no torrent source");
            return 0;
        }
        if (p->save_path && *p->save_path) atp.save_path = theirs(p->save_path);
        if (atp.save_path.empty()) {
            set_error(err, err_len, "no save path");
            return 0;
        }
        if (p->paused) {
            atp.flags |= lt::torrent_flags::paused;
            atp.flags &= ~lt::torrent_flags::auto_managed;
        } else {
            atp.flags &= ~lt::torrent_flags::paused;
            atp.flags |= lt::torrent_flags::auto_managed;
        }
        // (Kept in the resume data of one whose disk was full.)
        atp.flags &= ~lt::torrent_flags::upload_mode;
        if (p->seed_mode) atp.flags |= lt::torrent_flags::seed_mode;
        atp.flags &= ~lt::torrent_flags::duplicate_is_error;
        for (int i = 0; i < p->num_renames; ++i) {
            if (!p->rename_indices || !p->rename_paths || !p->rename_paths[i]) break;
            atp.renamed_files[lt::file_index_t(p->rename_indices[i])] = theirs(p->rename_paths[i]);
        }
        if (p->file_priorities && p->num_file_priorities > 0) {
            atp.file_priorities.clear();
            for (int i = 0; i < p->num_file_priorities; ++i)
                atp.file_priorities.push_back(lt::download_priority_t(p->file_priorities[i]));
        }
        if (p->download_limit > 0) atp.download_limit = p->download_limit;
        if (p->upload_limit > 0) atp.upload_limit = p->upload_limit;

        // Reject duplicates up front: libtorrent would hand back the existing torrent.
        lt::info_hash_t const ih = atp.ti ? atp.ti->info_hashes() : atp.info_hashes;
        lt::torrent_handle dup;
        if (ih.has_v1()) dup = s->ses->find_torrent(ih.v1);
        if (!dup.is_valid() && ih.has_v2()) dup = s->ses->find_torrent(ih.v2);
        if (dup.is_valid()) {
            if (existing) *existing = id_for(s, dup);
            set_error(err, err_len, "torrent already added");
            return 0;
        }

        indium_gate_allow_folder(atp.save_path.c_str());
        // Nothing is connected for a torrent with rules of its own before they are there.
        bool const held = p->scopes && p->num_scopes > 0;
        if (held) {
            atp.flags |= lt::torrent_flags::paused;
            atp.flags &= ~lt::torrent_flags::auto_managed;
        }
        lt::torrent_handle h = s->ses->add_torrent(std::move(atp), ec);
        if (ec || !h.is_valid()) {
            set_error(err, err_len, ec ? ec.message() : "add failed");
            return 0;
        }
        if (p->allows_url) {
            std::vector<lt::announce_entry> trackers;
            auto const all = h.trackers();
            for (auto const &tracker : all)
                if (p->allows_url(p->url_context, tracker.url.c_str())) trackers.push_back(tracker);
            if (trackers.size() != all.size()) h.replace_trackers(trackers);
            for (auto const &url : h.url_seeds())
                if (!p->allows_url(p->url_context, url.c_str())) h.remove_url_seed(url);
        }
        if (held) {
            set_filter(s, h, p->scopes, p->num_scopes);
            if (!p->paused) {
                h.set_flags(lt::torrent_flags::auto_managed);
                h.resume();
            }
        }
        std::lock_guard<std::mutex> lock(s->mu);
        auto it = s->ids.find(h);
        if (it != s->ids.end()) {
            if (existing) *existing = it->second;
            set_error(err, err_len, "torrent already added");
            return 0;
        }
        ltb_torrent_id id = s->next_id++;
        s->handles[id] = h;
        s->ids[h] = id;
        return id;
    } catch (std::exception const &e) {
        set_error(err, err_len, e.what());
    } catch (...) {
        set_error(err, err_len, "unknown error");
    }
    return 0;
}

bool ltb_torrent_remove(ltb_session *s, ltb_torrent_id t, bool delete_files) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return false;
    try {
        if (delete_files) {
            std::lock_guard<std::mutex> lock(s->mu);
            s->deleting.insert(t);
        }
        s->ses->remove_torrent(h, delete_files ? lt::session::delete_files : lt::remove_flags_t{});
        return true;
    } catch (...) {
        return false;
    }
}

void ltb_torrent_pause(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return;
    try {
        h.unset_flags(lt::torrent_flags::auto_managed);
        h.pause();
    } catch (...) {
    }
}

void ltb_torrent_resume(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return;
    try {
        h.clear_error();
        h.unset_flags(lt::torrent_flags::upload_mode);
        h.set_flags(lt::torrent_flags::auto_managed);
        h.resume();
    } catch (...) {
    }
}

void ltb_torrent_write_again(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return;
    try {
        h.unset_flags(lt::torrent_flags::upload_mode);
    } catch (...) {
    }
}

bool ltb_torrent_save_resume_data(ltb_session *s, ltb_torrent_id t, bool only_if_modified) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return false;
    try {
        lt::resume_data_flags_t flags = lt::torrent_handle::save_info_dict | lt::torrent_handle::flush_disk_cache;
        if (only_if_modified) flags |= lt::torrent_handle::only_if_modified;
        h.save_resume_data(flags);
        return true;
    } catch (...) {
        return false;
    }
}

bool ltb_torrent_connect_peer(ltb_session *s, ltb_torrent_id t, const char *ip, int port) {
    lt::torrent_handle h;
    if (!ip || !find(s, t, h)) return false;
    try {
        lt::error_code ec;
        lt::address addr = lt::make_address(ip, ec);
        if (ec) return false;
        h.connect_peer(lt::tcp::endpoint(addr, static_cast<std::uint16_t>(port)));
        return true;
    } catch (...) {
        return false;
    }
}

void ltb_torrent_try_peers_again(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return;
    try {
        boost::asio::post(s->ses->get_context(), [torrent = h.native_handle()] {
            try {
                torrent->indium_forgive_all();
            } catch (...) {}
        });
    } catch (...) {
    }
}

void ltb_torrent_set_limits(ltb_session *s, ltb_torrent_id t, int download_limit, int upload_limit) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return;
    try {
        h.set_download_limit(download_limit > 0 ? download_limit : -1);
        h.set_upload_limit(upload_limit > 0 ? upload_limit : -1);
    } catch (...) {
    }
}

void ltb_torrent_set_sequential(ltb_session *s, ltb_torrent_id t, bool sequential) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return;
    try {
        if (sequential) h.set_flags(lt::torrent_flags::sequential_download);
        else h.unset_flags(lt::torrent_flags::sequential_download);
    } catch (...) {
    }
}

void ltb_torrent_set_firewall(ltb_session *s, ltb_torrent_id t, const int32_t *scopes, int count) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return;
    try { set_filter(s, h, scopes, scopes ? count : 0); } catch (...) {}
}

int ltb_torrent_add_trackers(ltb_session *s, ltb_torrent_id t, const char *const *urls, int count, int tier) {
    lt::torrent_handle h;
    if (!urls || count <= 0 || !find(s, t, h)) return 0;
    try {
        std::set<std::string> known;
        for (auto const &ae : h.trackers()) known.insert(ae.url);
        int added = 0;
        for (int i = 0; i < count; ++i) {
            if (!urls[i] || !*urls[i] || known.count(urls[i])) continue;
            lt::announce_entry ae(urls[i]);
            ae.tier = static_cast<std::uint8_t>(tier < 0 ? 0 : (tier > 255 ? 255 : tier));
            h.add_tracker(ae);
            known.insert(urls[i]);
            ++added;
        }
        return added;
    } catch (...) {
        return 0;
    }
}

bool ltb_torrent_rename_file(ltb_session *s, ltb_torrent_id t, int index, const char *new_path) {
    lt::torrent_handle h;
    if (!new_path || !find(s, t, h)) return false;
    try {
        h.rename_file(lt::file_index_t(index), theirs(new_path));
        return true;
    } catch (...) {
        return false;
    }
}

bool ltb_torrent_move_storage(ltb_session *s, ltb_torrent_id t, const char *save_path) {
    lt::torrent_handle h;
    if (!save_path || !find(s, t, h)) return false;
    try {
        indium_gate_allow_folder(save_path);
        h.move_storage(theirs(save_path), lt::move_flags_t::fail_if_exist);
        return true;
    } catch (...) {
        return false;
    }
}

bool ltb_torrent_prioritize_files(ltb_session *s, ltb_torrent_id t, const uint8_t *priorities, int count) {
    lt::torrent_handle h;
    if (!priorities || count < 0 || !find(s, t, h)) return false;
    try {
        if (!h.torrent_file()) return false;
        std::vector<lt::download_priority_t> prios;
        prios.reserve(std::size_t(count));
        for (int i = 0; i < count; ++i) prios.push_back(lt::download_priority_t(priorities[i]));
        h.prioritize_files(prios);
        return true;
    } catch (...) {
        return false;
    }
}

int ltb_torrent_file_priorities(ltb_session *s, ltb_torrent_id t, uint8_t *out, int capacity) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return -1;
    try {
        if (!h.torrent_file()) return -1;
        std::vector<lt::download_priority_t> const prios = h.get_file_priorities();
        int const total = static_cast<int>(prios.size());
        int const n = total < capacity ? total : capacity;
        for (int i = 0; out && i < n; ++i) out[i] = static_cast<uint8_t>(static_cast<std::uint8_t>(prios[std::size_t(i)]));
        return total;
    } catch (...) {
        return -1;
    }
}

int64_t ltb_torrent_file_ready(ltb_session *s, ltb_torrent_id t, int index, int64_t offset) {
    lt::torrent_handle h;
    if (index < 0 || offset < 0 || !find(s, t, h)) return -1;
    try {
        std::shared_ptr<const lt::torrent_info> const ti = h.torrent_file();
        if (!ti || index >= ti->num_files()) return -1;
        lt::file_index_t const file(index);
        std::int64_t const size = ti->files().file_size(file);
        if (offset >= size) return 0;
        lt::typed_bitfield<lt::piece_index_t> const have = h.status(lt::torrent_handle::query_pieces).pieces;
        lt::peer_request const first = ti->map_file(file, offset, 0);
        std::int64_t ready = -std::int64_t(first.start);
        for (lt::piece_index_t p = first.piece; p < have.end_index() && have.get_bit(p); ++p) {
            ready += ti->piece_size(p);
            if (offset + ready >= size) break;
        }
        return std::max<std::int64_t>(0, std::min(ready, size - offset));
    } catch (...) {
        return -1;
    }
}

bool ltb_torrent_hurry(ltb_session *s, ltb_torrent_id t, const ltb_part *parts, int count) {
    lt::torrent_handle h;
    if (count < 0 || (count > 0 && !parts) || !find(s, t, h)) return false;
    try {
        std::shared_ptr<const lt::torrent_info> const ti = h.torrent_file();
        if (!ti) return false;
        lt::typed_bitfield<lt::piece_index_t> const have = h.status(lt::torrent_handle::query_pieces).pieces;
        auto const is_here = [&](lt::piece_index_t p) { return p < have.end_index() && have.get_bit(p); };
        std::vector<lt::piece_index_t> now;
        std::set<lt::piece_index_t> listed;
        for (int i = 0; i < count; ++i) {
            if (parts[i].file < 0 || parts[i].file >= ti->num_files()) continue;
            lt::file_index_t const file(parts[i].file);
            std::int64_t const from = std::max<std::int64_t>(0, parts[i].from), to = std::min(parts[i].to, ti->files().file_size(file));
            if (from >= to) continue;
            lt::piece_index_t const last = ti->map_file(file, to - 1, 0).piece;
            for (lt::piece_index_t p = ti->map_file(file, from, 0).piece; p <= last; ++p) {
                if (!is_here(p) && listed.insert(p).second) now.push_back(p);
            }
        }
        std::set<lt::piece_index_t> before;
        {
            std::lock_guard<std::mutex> lock(s->mu);
            before.swap(s->hurried[t]);
            if (listed.empty()) s->hurried.erase(t); else s->hurried[t] = listed;
        }
        // Somewhere else: starting anew makes libtorrent take back what it has asked its peers for.
        bool jumps = now.empty() || before.count(now.front()) == 0;
        for (lt::piece_index_t const p : before) jumps = jumps || (listed.count(p) == 0 && !is_here(p));
        std::vector<std::pair<lt::piece_index_t, lt::download_priority_t>> left;
        std::vector<lt::download_priority_t> files;
        for (lt::piece_index_t const p : before) {
            if (listed.count(p) != 0 || is_here(p)) continue;
            // libtorrent leaves it behind all others.
            if (files.empty()) files = h.get_file_priorities();
            lt::download_priority_t priority = lt::dont_download;
            for (lt::file_slice const &part : ti->map_block(p, 0, ti->piece_size(p))) {
                std::size_t const file(static_cast<int>(part.file_index));
                priority = std::max(priority, file < files.size() ? files[file] : lt::default_priority);
            }
            left.emplace_back(p, priority);
        }
        // Only the order counts. Those far behind are asked for as any other.
        std::vector<std::pair<lt::piece_index_t, int>> next;
        std::int64_t ahead = 0;
        for (lt::piece_index_t const p : now) {
            next.emplace_back(p, static_cast<int>(ahead * 250 / (1 << 20)));
            ahead += ti->piece_size(p);
        }
        // All in one step of its own thread: with the first piece it asks its peers anew, and has to know the others then.
        bool const clears = jumps && !before.empty();
        boost::asio::post(s->ses->get_context(), [torrent = h.native_handle(), clears, left = std::move(left), next = std::move(next)] {
            try {
                if (clears) torrent->clear_time_critical();
                for (auto const &[piece, priority] : left) torrent->set_piece_priority(piece, priority);
                for (auto const &[piece, deadline] : next) torrent->set_piece_deadline(piece, deadline, {});
            } catch (...) {}
        });
        return true;
    } catch (...) {
        return false;
    }
}

void ltb_torrent_force_recheck(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return;
    try { h.force_recheck(); } catch (...) {}
}

bool ltb_torrent_status(ltb_session *s, ltb_torrent_id t, ltb_status *out) {
    lt::torrent_handle h;
    if (!out || !find(s, t, h)) return false;
    try {
        lt::torrent_status st = h.status(status_query);
        fill_status(out, st, t);
        return true;
    } catch (...) {
        return false;
    }
}

void ltb_session_statuses(ltb_session *s, ltb_status_fn fn, void *ctx) {
    if (!s || !fn) return;
    try {
        std::vector<lt::torrent_status> all =
            s->ses->get_torrent_status([](lt::torrent_status const &) { return true; }, status_query);
        for (auto const &st : all) {
            ltb_torrent_id id = id_for(s, st.handle);
            if (id == 0) continue;
            ltb_status out;
            fill_status(&out, st, id);
            fn(&out, ctx);
        }
    } catch (...) {
    }
}

bool ltb_torrent_files(ltb_session *s, ltb_torrent_id t, ltb_file_fn fn, void *ctx) {
    lt::torrent_handle h;
    if (!fn || !find(s, t, h)) return false;
    try {
        std::shared_ptr<const lt::torrent_info> ti = h.torrent_file();
        if (!ti || !ti->is_valid()) return false;
        lt::file_storage const &fs = ti->files();
        for (lt::file_index_t i : fs.file_range()) {
            std::string path = ours(fs.file_path(i));
            fn(static_cast<int>(i), path.c_str(), fs.file_size(i), fs.pad_file_at(i), ctx);
        }
        return true;
    } catch (...) {
        return false;
    }
}

int ltb_torrent_file_progress(ltb_session *s, ltb_torrent_id t, int64_t *out, int capacity) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return -1;
    try {
        if (!h.torrent_file()) return -1;
        std::vector<std::int64_t> progress;
        h.file_progress(progress);
        int const total = static_cast<int>(progress.size());
        int const n = total < capacity ? total : capacity;
        for (int i = 0; out && i < n; ++i) out[i] = progress[std::size_t(i)];
        return total;
    } catch (...) {
        return -1;
    }
}

char *ltb_torrent_name(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return nullptr;
    try {
        std::string name = h.status(lt::torrent_handle::query_name).name;
        return name.empty() ? nullptr : dup_string(name);
    } catch (...) {
        return nullptr;
    }
}

char *ltb_torrent_magnet(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return nullptr;
    try {
        std::string uri = lt::make_magnet_uri(h);
        return uri.empty() ? nullptr : dup_string(uri);
    } catch (...) {
        return nullptr;
    }
}

char *ltb_torrent_info_hash(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return nullptr;
    try {
        std::string hex = hash_hex(h.info_hashes());
        return hex.empty() ? nullptr : dup_string(hex);
    } catch (...) {
        return nullptr;
    }
}

char *ltb_torrent_save_path(ltb_session *s, ltb_torrent_id t) {
    lt::torrent_handle h;
    if (!find(s, t, h)) return nullptr;
    try {
        return dup_string(ours(h.status(lt::torrent_handle::query_save_path).save_path));
    } catch (...) {
        return nullptr;
    }
}

bool ltb_parse_magnet(const char *uri, char *info_hash, char **name, char *err, size_t err_len) {
    if (name) *name = nullptr;
    if (info_hash) info_hash[0] = '\0';
    if (!uri) return false;
    try {
        lt::error_code ec;
        lt::add_torrent_params atp = lt::parse_magnet_uri(uri, ec);
        if (ec) {
            set_error(err, err_len, ec.message());
            return false;
        }
        if (info_hash) std::snprintf(info_hash, 65, "%s", hash_hex(atp.info_hashes).c_str());
        if (name && !atp.name.empty()) *name = dup_string(atp.name);
        return true;
    } catch (std::exception const &e) {
        set_error(err, err_len, e.what());
    } catch (...) {
        set_error(err, err_len, "unknown error");
    }
    return false;
}

uint8_t *ltb_create_torrent(const char *path_in, int piece_size, bool v1_only, const char *const *trackers,
                            int num_trackers, const char *const *web_seeds, int num_web_seeds,
                            const char *creator, size_t *out_len, char *err, size_t err_len) {
    if (out_len) *out_len = 0;
    if (!path_in || !*path_in) {
        set_error(err, err_len, "no path");
        return nullptr;
    }
    try {
        std::string path = path_in;
        while (path.size() > 1 && path.back() == '/') path.pop_back();
        std::string parent = ".";
        auto slash = path.rfind('/');
        if (slash != std::string::npos) parent = slash == 0 ? "/" : path.substr(0, slash);

        // What the caller asks to share, it gives.
        if (parent != ".") indium_gate_allow_folder(parent.c_str());
        lt::file_storage fs;
        lt::add_files(fs, path, [](std::string const &whole) {
            std::string const p = ours(whole);
            auto s = p.rfind('/');
            std::string leaf = s == std::string::npos ? p : p.substr(s + 1);
            return leaf.empty() || leaf[0] != '.';
        });
        if (fs.num_files() == 0) {
            set_error(err, err_len, "no files to add");
            return nullptr;
        }
        lt::create_flags_t flags = v1_only ? lt::create_torrent::v1_only : lt::create_flags_t{};
        lt::create_torrent ct(fs, piece_size, flags);
        for (int i = 0; i < num_trackers; ++i)
            if (trackers[i] && *trackers[i]) ct.add_tracker(trackers[i], i);
        for (int i = 0; i < num_web_seeds; ++i)
            if (web_seeds[i] && *web_seeds[i]) ct.add_url_seed(web_seeds[i]);
        if (creator && *creator) ct.set_creator(creator);
        lt::error_code ec;
        lt::set_piece_hashes(ct, parent, ec);
        if (ec) {
            set_error(err, err_len, "hashing: " + ec.message());
            return nullptr;
        }
        std::vector<char> buf;
        lt::bencode(std::back_inserter(buf), ct.generate());
        auto *out = static_cast<uint8_t *>(std::malloc(buf.size()));
        if (!out) return nullptr;
        std::memcpy(out, buf.data(), buf.size());
        if (out_len) *out_len = buf.size();
        return out;
    } catch (std::exception const &e) {
        set_error(err, err_len, e.what());
    } catch (...) {
        set_error(err, err_len, "unknown error");
    }
    return nullptr;
}

void ltb_free(void *p) { std::free(p); }

const char *ltb_version(void) { return lt::version(); }

const char *ltb_tls_version(void) { return OpenSSL_version(OPENSSL_VERSION); }

} // extern "C"
