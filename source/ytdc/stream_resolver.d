module ytdc.stream_resolver;

import core.sync.mutex : Mutex;
import core.time : MonoTime, Duration, seconds;
import std.functional : toDelegate;
import std.process : execute;
import std.regex : ctRegex, matchFirst;
import std.string : splitLines, strip;
import ytdc.models;

/// Raised when yt-dlp fails or a track ID is invalid.
class ResolutionException : Exception {
    this(string msg, string file = __FILE__, size_t line = __LINE__) {
        super(msg, file, line);
    }
}

/// Command runner result for injectable testing.
struct CommandResult {
    int status;
    string output;
}

alias CommandRunner = CommandResult delegate(string[] args);

/// Resolves a Track to a direct playable audio stream URL via yt-dlp with TTL caching.
final class StreamResolver {
    enum long DEFAULT_TTL_SECONDS = 1800;
    private static immutable videoIdPattern = ctRegex!`^[A-Za-z0-9_-]{6,32}$`;

    private struct CacheEntry {
        string url;
        MonoTime fetchedAt;
    }

    private CommandRunner _runner;
    private Duration _ttl;
    private MonoTime delegate() _clock;
    private CacheEntry[string] _cache;
    private Mutex _mutex;

    this(
        CommandRunner runner = null,
        long ttlSeconds = DEFAULT_TTL_SECONDS,
        MonoTime delegate() clock = null
    ) {
        _runner = runner;
        _ttl = seconds(ttlSeconds);
        _clock = clock !is null ? clock : () => MonoTime.currTime;
        _mutex = new Mutex();
    }

    string resolve(const Track track) {
        if (track.id.length == 0 || matchFirst(track.id, videoIdPattern).empty)
            throw new ResolutionException("Invalid video ID: " ~ track.id);

        // Let mpv's ytdl_hook resolve the watch URL directly with full YouTube headers/DASH support.
        if (_runner is null)
            return track.watchUrl;

        if (auto cached = cachedUrl(track.id))
            return cached;

        auto args = [
            "yt-dlp",
            "--no-playlist",
            "--no-warnings",
            "-f",
            "bestaudio/best",
            "-g",
            track.watchUrl,
        ];

        CommandResult result;
        try {
            result = _runner(args);
        } catch (Exception e) {
            throw new ResolutionException("yt-dlp execution failed: " ~ e.msg);
        }

        if (result.status != 0) {
            auto detail = result.output.strip;
            if (detail.length > 0)
                throw new ResolutionException("yt-dlp failed: " ~ detail);
            throw new ResolutionException("yt-dlp failed");
        }

        string resolvedUrl;
        foreach (line; result.output.splitLines()) {
            auto trimmed = line.strip;
            if (trimmed.length > 0) {
                resolvedUrl = trimmed;
                break;
            }
        }

        if (resolvedUrl.length == 0)
            throw new ResolutionException("yt-dlp returned an empty stream URL");

        storeCache(track.id, resolvedUrl);
        return resolvedUrl;
    }

    void clearCache() {
        synchronized (_mutex) {
            _cache.clear();
        }
    }

    private string cachedUrl(string videoId) {
        synchronized (_mutex) {
            auto entry = videoId in _cache;
            if (entry is null)
                return null;

            if ((_clock() - entry.fetchedAt) < _ttl)
                return entry.url;

            _cache.remove(videoId);
            return null;
        }
    }

    private void storeCache(string videoId, string url) {
        synchronized (_mutex) {
            _cache[videoId] = CacheEntry(url, _clock());
        }
    }

    private static CommandResult defaultRunner(string[] args) {
        auto res = execute(args);
        return CommandResult(res.status, res.output);
    }
}
