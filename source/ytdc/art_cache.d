module ytdc.art_cache;

import core.sync.mutex : Mutex;
import core.sync.semaphore : Semaphore;
import core.thread : Thread;
import std.algorithm : endsWith, startsWith;
import std.functional : toDelegate;
import std.string : indexOf, toLower;
import ytdc.http : defaultHttpGet, HttpGetFn;

/// Thread-safe bounded thumbnail downloader and in-memory byte cache.
final class ArtCache {
    enum size_t MAX_ENTRIES = 256;
    enum uint MAX_CONCURRENT = 4;

    private HttpGetFn _httpGet;
    private Mutex _mutex;
    private Semaphore _slots;
    private immutable(ubyte)[][string] _cache;
    private string[] _order;
    private void delegate(string, immutable(ubyte)[])[][string] _inFlight;

    this(HttpGetFn httpGet = null) {
        _httpGet = httpGet !is null ? httpGet : toDelegate(&defaultHttpGet);
        _mutex = new Mutex();
        _slots = new Semaphore(MAX_CONCURRENT);
    }

    static bool isAllowedThumbUrl(string url) {
        if (!url.startsWith("https://"))
            return false;
        auto rest = url[8 .. $];
        auto slash = rest.indexOf('/');
        auto host = (slash >= 0 ? rest[0 .. slash] : rest).toLower;
        return host == "i.ytimg.com"
            || host == "music.youtube.com"
            || host.endsWith(".ytimg.com")
            || host.endsWith(".googleusercontent.com")
            || host.endsWith(".ggpht.com");
    }

    bool getCached(string url, out immutable(ubyte)[] bytes) {
        synchronized (_mutex) {
            if (auto ptr = url in _cache) {
                bytes = *ptr;
                return true;
            }
        }
        return false;
    }

    void fetchAsync(string url, void delegate(string, immutable(ubyte)[]) onReady) {
        if (!isAllowedThumbUrl(url) || onReady is null)
            return;

        immutable(ubyte)[] cached;
        if (getCached(url, cached)) {
            onReady(url, cached);
            return;
        }

        bool shouldStart = false;
        synchronized (_mutex) {
            if (auto ptr = url in _cache) {
                cached = *ptr;
                shouldStart = false;
            } else if (auto waiters = url in _inFlight) {
                *waiters ~= onReady;
                return;
            } else {
                _inFlight[url] = [onReady];
                shouldStart = true;
            }
        }

        if (!shouldStart) {
            if (cached.length > 0)
                onReady(url, cached);
            return;
        }

        auto t = new Thread(() {
            _slots.wait();
            scope (exit)
                _slots.notify();

            immutable(ubyte)[] data;
            try {
                auto resp = _httpGet(url);
                if (resp.statusCode >= 200 && resp.statusCode <= 299 && resp.bytes.length > 0)
                    data = resp.bytes;
            } catch (Exception) {
                data = null;
            }

            void delegate(string, immutable(ubyte)[])[] callbacks;
            synchronized (_mutex) {
                if (auto waiters = url in _inFlight) {
                    callbacks = *waiters;
                    _inFlight.remove(url);
                }
                if (data.length > 0)
                    insertLocked(url, data);
            }

            if (data.length > 0) {
                foreach (cb; callbacks)
                    cb(url, data);
            }
        });
        t.isDaemon = true;
        t.start();
    }

    private void insertLocked(string url, immutable(ubyte)[] data) {
        if (!(url in _cache)) {
            if (_order.length >= MAX_ENTRIES) {
                auto oldest = _order[0];
                _order = _order[1 .. $];
                _cache.remove(oldest);
            }
            _order ~= url;
        }
        _cache[url] = data;
    }
}
