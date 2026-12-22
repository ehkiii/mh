#import "SPTorrent.h"
#if __has_include(<libtorrent/session.hpp>)
#include <libtorrent/session.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/alert_types.hpp>
#include <map>
#include <mutex>
#include <sstream>
namespace lt = libtorrent;

static std::recursive_mutex gLock;
static std::map<std::string, lt::torrent_handle> gHandles;
static lt::session &Session() {
    static lt::session *s = [] {
        lt::settings_pack p;
        p.set_int(lt::settings_pack::alert_mask, lt::alert_category::status | lt::alert_category::error);
        // Multicast needs an Apple entitlement that sideloaded apps don't have.
        p.set_bool(lt::settings_pack::enable_lsd, false);
        p.set_bool(lt::settings_pack::enable_upnp, false);
        p.set_bool(lt::settings_pack::enable_natpmp, false);
        p.set_int(lt::settings_pack::connections_limit, 100);
        return new lt::session(p);
    }();
    return *s;
}
static NSError *Fail(const std::string &m) {
    return [NSError errorWithDomain:@"SPTorrent" code:1
        userInfo:@{NSLocalizedDescriptionKey: @(m.c_str())}];
}

@implementation SPTorrent
+ (BOOL)available { return YES; }

+ (NSString *)add:(NSString *)source directory:(NSString *)dir error:(NSError **)error {
    std::lock_guard<std::recursive_mutex> lock(gLock);
    try {
        lt::add_torrent_params p = [source hasPrefix:@"magnet:"]
            ? lt::parse_magnet_uri(source.UTF8String)
            : lt::load_torrent_file(source.UTF8String);
        std::stringstream hex;
        hex << (p.ti ? p.ti->info_hashes() : p.info_hashes).get_best();
        std::string key = hex.str();
        p.save_path = std::string(dir.UTF8String) + "/" + key;
        gHandles[key] = Session().add_torrent(std::move(p));
        return @(key.c_str());
    } catch (const std::exception &e) {
        if (error) *error = Fail(e.what());
        return nil;
    }
}

+ (NSDictionary *)status:(NSString *)key {
    std::lock_guard<std::recursive_mutex> lock(gLock);
    auto it = gHandles.find(key.UTF8String);
    if (it == gHandles.end() || !it->second.is_valid()) return nil;
    lt::torrent_status s = it->second.status();
    std::string err = s.errc ? s.errc.message() : "";
    return @{
        @"name": [NSString stringWithUTF8String:s.name.c_str()] ?: @"Torrent",
        @"done": @((long long)s.total_wanted_done),
        @"total": @((long long)s.total_wanted),
        @"speed": @(s.download_payload_rate),
        @"peers": @(s.num_peers),
        @"metadata": @((bool)s.has_metadata),
        @"checking": @(s.state == lt::torrent_status::checking_files),
        @"finished": @((bool)(s.has_metadata && s.is_finished)),
        @"error": [NSString stringWithUTF8String:err.c_str()] ?: @"Torrent error",
    };
}

+ (NSArray<NSString *> *)remove:(NSString *)key {
    std::lock_guard<std::recursive_mutex> lock(gLock);
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    auto it = gHandles.find(key.UTF8String);
    if (it == gHandles.end()) return paths;
    lt::torrent_handle h = it->second;
    gHandles.erase(it);
    if (!h.is_valid()) return paths;
    if (auto ti = h.torrent_file()) {
        std::string root = h.status(lt::torrent_handle::query_save_path).save_path;
        lt::file_storage const &fs = ti->files();
        for (auto i : fs.file_range()) {
            if (fs.pad_file_at(i)) continue;
            NSString *p = [NSString stringWithUTF8String:fs.file_path(i, root).c_str()];
            if (p) [paths addObject:p];
        }
    }
    Session().remove_torrent(h);
    // wait (up to 10 s) until libtorrent has let go of the files
    for (int n = 0; n < 100; ++n) {
        Session().wait_for_alert(lt::milliseconds(100));
        std::vector<lt::alert *> alerts;
        Session().pop_alerts(&alerts);
        for (lt::alert *a : alerts)
            if (lt::alert_cast<lt::torrent_removed_alert>(a)) return paths;
    }
    return paths;
}
@end
#else
@implementation SPTorrent
+ (BOOL)available { return NO; }
+ (NSString *)add:(NSString *)source directory:(NSString *)dir error:(NSError **)error { return nil; }
+ (NSDictionary *)status:(NSString *)key { return nil; }
+ (NSArray<NSString *> *)remove:(NSString *)key { return @[]; }
@end
#endif
