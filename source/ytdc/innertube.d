module ytdc.innertube;

import std.algorithm : any, canFind, startsWith;
import std.conv : to;
import std.datetime : Clock;
import std.functional : toDelegate;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.regex : ctRegex, matchFirst, replaceAll;
import std.string : indexOf, replace, split, strip, toLower;
import std.uri : encodeComponent;
import ytdc.http : defaultHttpPost, HttpPostFn, HttpResponse;
import ytdc.models;

/// Raised when InnerTube search or library browse requests fail.
class InnerTubeException : Exception {
    this(string msg, string file = __FILE__, size_t line = __LINE__) {
        super(msg, file, line);
    }
}

/// Queries YouTube Music's InnerTube endpoints (WEB_REMIX search + TVHTML5 library browse).
final class InnerTubeClient {
    enum string SEARCH_URL = "https://music.youtube.com/youtubei/v1/search?prettyPrint=false";
    enum string BROWSE_URL = "https://music.youtube.com/youtubei/v1/browse?prettyPrint=false";
    enum string USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";
    enum string TV_USER_AGENT = "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version";
    enum string SONGS_FILTER_PARAM = "EgWKAQIIAWoKEAMQBBAJEAoQBQ==";

    private static immutable string[] playlistTypeLabels = [
        "Auto playlist", "Playlist", "Album", "Artist", "Podcast", "Episode", "Song", "Video"
    ];

    private static immutable ya29Pattern = ctRegex!`ya29\.[A-Za-z0-9_-]+`;
    private static immutable bearerPattern = ctRegex!`Bearer\s+\S+`;
    private static immutable wsPattern = ctRegex!`\s+`;
    private static immutable digitsPattern = ctRegex!`^\d+$`;
    private static immutable countLinePattern = ctRegex!`^(\d[\d,]*)\s+(?:songs?|tracks?|episodes?)$`;
    private static immutable songsCountPattern = ctRegex!`(\d[\d,]*)\s+songs?`;
    private static immutable viewsPattern = ctRegex!`^[\d.,]+[KMB]?\s*(?:views|plays)?$`;
    private static immutable agePattern = ctRegex!`^\d+\s*(?:[smhdwy]|sec|min|hour|day|week|month|year)s?\s+ago$`;
    private static immutable listParamPattern = ctRegex!`[?&]list=([A-Za-z0-9_-]+)`;

    private HttpPostFn _httpPost;
    private string delegate() _authorization;

    this(HttpPostFn httpPost = null, string delegate() authorization = null) {
        _httpPost = httpPost !is null ? httpPost : toDelegate(&defaultHttpPost);
        _authorization = authorization;
    }

    string[string] buildHeaders(bool tv = false) {
        string[string] headers = [
            "Content-Type": "application/json",
            "User-Agent": tv ? TV_USER_AGENT : USER_AGENT,
            "Origin": "https://music.youtube.com",
            "Referer": "https://music.youtube.com/",
        ];
        if (!tv || _authorization is null)
            return headers;

        auto token = _authorization();
        if (token.length > 0) {
            headers["Authorization"] = token;
            headers["X-Goog-Request-Time"] = to!string(Clock.currTime.toUnixTime());
        }
        return headers;
    }

    static string safeErrorDetail(string bodyText) {
        JSONValue data;
        try {
            data = parseJSON(bodyText);
        } catch (JSONException) {
            return "";
        }

        if (data.type != JSONType.object)
            return "";

        auto err = jGet(data, "error");
        auto msg = jStr(err, "message");
        if (msg.length == 0)
            return "";

        msg = replaceAll(msg, ya29Pattern, "[redacted]");
        msg = replaceAll(msg, bearerPattern, "Bearer [redacted]");
        msg = replaceAll(msg, wsPattern, " ").strip;
        if (msg.length > 160)
            msg = msg[0 .. 160];
        return msg;
    }

    Track[] search(string query, bool songsOnly = false) {
        auto cleaned = query.strip;
        if (cleaned.length == 0)
            return [];

        auto payload = JSONValue([
            "context": webRemixContext(),
            "query": JSONValue(cleaned),
        ]);
        if (songsOnly)
            payload.object["params"] = JSONValue(SONGS_FILTER_PARAM);

        auto respBody = postJsonRaw(SEARCH_URL, payload.toString(), false);
        JSONValue data;
        try {
            data = parseJSON(respBody);
        } catch (JSONException e) {
            throw new InnerTubeException("Invalid InnerTube JSON response: " ~ e.msg);
        }

        return parseSearchResponse(data);
    }

    Track[] parseSearchResponse(const JSONValue data) {
        auto contents = jGet(data, "contents");
        auto tabbed = jGet(contents, "tabbedSearchResultsRenderer");
        auto tabs = jGet(tabbed, "tabs");
        if (tabs.type != JSONType.array || tabs.array.length == 0)
            return [];

        auto tab0 = jGet(tabs.array[0], "tabRenderer");
        auto content = jGet(tab0, "content");
        auto sectionList = jGet(content, "sectionListRenderer");
        auto sections = jGet(sectionList, "contents");
        if (sections.type != JSONType.array)
            return [];

        bool[string] seenIds;
        Track[] tracks;

        foreach (section; sections.array) {
            auto shelf = jGet(section, "musicShelfRenderer");
            if (shelf.type != JSONType.object)
                continue;
            auto items = jGet(shelf, "contents");
            if (items.type != JSONType.array)
                continue;

            foreach (item; items.array) {
                auto renderer = jGet(item, "musicResponsiveListItemRenderer");
                if (renderer.type != JSONType.object)
                    continue;

                Track track;
                if (!parseListItem(renderer, track))
                    continue;
                if (track.id in seenIds)
                    continue;
                seenIds[track.id] = true;
                tracks ~= track;
            }
        }
        return tracks;
    }

    Playlist[] libraryPlaylists() {
        ensureSignedIn();

        Playlist[] collected;
        collectBrowse("FEmusic_liked_playlists", true, (const JSONValue data) {
            auto batch = parsePlaylists(data);
            collected ~= batch;
            return batch.length;
        });

        return dedupePlaylists(collected);
    }

    static string extractPlaylistId(string input) {
        auto trimmed = input.strip;
        if (trimmed.length == 0)
            return "";
        auto m = matchFirst(trimmed, listParamPattern);
        if (!m.empty)
            return m[1];
        if (trimmed.startsWith("VL") && trimmed.length > 2 && trimmed.indexOf(' ') < 0)
            return trimmed[2 .. $];
        if ((trimmed.startsWith("PL") || trimmed.startsWith("RDCLAK") || trimmed.startsWith("OLAK"))
            && trimmed.length >= 10 && trimmed.indexOf(' ') < 0)
            return trimmed;
        return "";
    }

    Track[] playlistTracks(string playlistId, void delegate(Track[]) onBatch = null) {
        auto browseId = playlistId.startsWith("VL") ? playlistId : ("VL" ~ playlistId);
        Track[] collected;
        bool[string] seenIds;

        bool signedIn = (_authorization !is null && _authorization().length > 0);
        if (signedIn) {
            collectBrowse(browseId, true, (const JSONValue data) {
                Track[] batch;
                foreach (track; parseTracks(data)) {
                    if (track.id in seenIds)
                        continue;
                    seenIds[track.id] = true;
                    collected ~= track;
                    batch ~= track;
                }
                if (batch.length > 0 && onBatch !is null)
                    onBatch(batch);
                return batch.length;
            });
        }

        // Fallback to WEB_REMIX for public playlists or when signed out / TVHTML5 returned empty.
        if (collected.length == 0) {
            collectBrowse(browseId, false, (const JSONValue data) {
                Track[] batch;
                foreach (track; parseTracks(data)) {
                    if (track.id in seenIds)
                        continue;
                    seenIds[track.id] = true;
                    collected ~= track;
                    batch ~= track;
                }
                if (batch.length > 0 && onBatch !is null)
                    onBatch(batch);
                return batch.length;
            });
        }

        return collected;
    }

    Playlist[] parsePlaylists(const JSONValue data) {
        Playlist[] found;
        walk(data, (const JSONValue node) {
            auto twoRow = jGet(node, "musicTwoRowItemRenderer");
            if (twoRow.type == JSONType.object) {
                Playlist pl;
                if (playlistFromItem(twoRow, pl))
                    found ~= pl;
            }
            auto tile = jGet(node, "tileRenderer");
            if (tile.type == JSONType.object) {
                Playlist pl;
                if (playlistFromTile(tile, pl))
                    found ~= pl;
            }
        });
        return found;
    }

    Track[] parseTracks(const JSONValue data) {
        Track[] found;
        walk(data, (const JSONValue node) {
            auto listItem = jGet(node, "musicResponsiveListItemRenderer");
            if (listItem.type == JSONType.object) {
                Track t;
                if (parseListItem(listItem, t))
                    found ~= t;
            }
            auto tile = jGet(node, "tileRenderer");
            if (tile.type == JSONType.object) {
                Track t;
                if (trackFromTile(tile, t))
                    found ~= t;
            }
        });
        return found;
    }

    static long parseDuration(string text) {
        auto cleaned = text.strip;
        if (cleaned.length == 0)
            return -1;

        auto parts = cleaned.split(":");
        if (parts.length < 2 || parts.length > 3)
            return -1;

        long total = 0;
        foreach (part; parts) {
            if (matchFirst(part, digitsPattern).empty)
                return -1;
            try {
                total = (total * 60) + to!long(part);
            } catch (Exception) {
                return -1;
            }
        }
        return total;
    }

    private void ensureSignedIn() {
        auto token = _authorization !is null ? _authorization() : "";
        if (token.length == 0)
            throw new InnerTubeException("Sign in to see your playlists.");
    }

    private string postJsonRaw(string url, string jsonBody, bool tv) {
        HttpResponse resp;
        try {
            resp = _httpPost(url, jsonBody, buildHeaders(tv));
        } catch (Exception e) {
            throw new InnerTubeException("InnerTube network error: " ~ e.msg);
        }

        if (resp.statusCode < 200 || resp.statusCode > 299) {
            auto detail = safeErrorDetail(resp.body);
            auto msg = detail.length > 0
                ? (resp.statusMessage ~ ": " ~ detail)
                : resp.statusMessage;
            throw new InnerTubeException("InnerTube HTTP " ~ to!string(resp.statusCode) ~ ": " ~ msg);
        }
        return resp.body;
    }

    private JSONValue postJson(string url, const JSONValue payload, bool tv) {
        auto raw = postJsonRaw(url, payload.toString(), tv);
        try {
            return parseJSON(raw);
        } catch (JSONException e) {
            throw new InnerTubeException("Invalid InnerTube JSON response: " ~ e.msg);
        }
    }

    private void collectBrowse(string browseId, bool tv, size_t delegate(const JSONValue) onPage) {
        auto ctx = tv ? tvContext() : webRemixContext();
        auto initialPayload = JSONValue([
            "context": ctx,
            "browseId": JSONValue(browseId),
        ]);
        auto data = postJson(BROWSE_URL, initialPayload, tv);

        bool[string] seenTokens;
        size_t contentPages = 0;
        size_t reloads = 0;

        while (true) {
            auto batchCount = onPage(data);
            auto reloadToken = continuationValue(data, "reloadContinuationData");
            if (batchCount == 0 && reloads < 2 && reloadToken.length > 0 && !(reloadToken in seenTokens)) {
                seenTokens[reloadToken] = true;
                reloads++;
                auto contPayload = JSONValue(["context": ctx]);
                data = postJson(browseUri(reloadToken), contPayload, tv);
                continue;
            }

            if (contentPages >= 40)
                break;

            auto nextToken = continuationValue(data, "nextContinuationData");
            if (nextToken.length == 0 || (nextToken in seenTokens))
                break;

            seenTokens[nextToken] = true;
            contentPages++;
            auto contPayload = JSONValue(["context": ctx]);
            data = postJson(browseUri(nextToken), contPayload, tv);
        }
    }

    private static string browseUri(string continuation) {
        auto encoded = encodeComponent(continuation);
        return BROWSE_URL ~ "&ctoken=" ~ encoded ~ "&continuation=" ~ encoded ~ "&type=next";
    }

    private static string continuationValue(const JSONValue data, string key) {
        string token;
        walk(data, (const JSONValue node) {
            if (token.length > 0)
                return;
            auto found = jStr(jGet(node, key), "continuation");
            if (found.length > 0)
                token = found;
        });
        return token;
    }

    private static void walk(const JSONValue node, void delegate(const JSONValue) visitor) {
        if (node.type == JSONType.object) {
            visitor(node);
            foreach (_, val; node.object)
                walk(val, visitor);
        } else if (node.type == JSONType.array) {
            foreach (val; node.array)
                walk(val, visitor);
        }
    }

    private static string readTextNode(const JSONValue node) {
        auto simple = jStr(node, "simpleText").strip;
        if (simple.length > 0)
            return simple;
        auto runs = jGet(node, "runs");
        return joinRunsText(runs).strip;
    }

    private static bool playlistFromTile(const JSONValue tile, out Playlist playlist) {
        auto browseId = jStr(jPath(tile, ["onSelectCommand", "browseEndpoint"]), "browseId");
        if (browseId.length == 0) {
            auto runs = jPath(tile, ["metadata", "tileMetadataRenderer", "title", "runs"]);
            if (runs.type == JSONType.array && runs.array.length > 0)
                browseId = jStr(jPath(runs.array[0], ["navigationEndpoint", "browseEndpoint"]), "browseId");
        }
        if (browseId.length == 0)
            browseId = jStr(tile, "contentId");
        if (!browseId.startsWith("VL") && !browseId.startsWith("PL") && !browseId.startsWith("LM"))
            return false;

        auto title = readTextNode(jPath(tile, ["metadata", "tileMetadataRenderer", "title"]));
        if (title.length == 0)
            return false;

        string[] parts;
        foreach (line; tileLines(tile))
            parts ~= splitSubtitle(line);

        auto cleanId = browseId.startsWith("VL") ? browseId[2 .. $] : browseId;
        playlist = Playlist(
            cleanId,
            title,
            countFromParts(parts),
            authorFromParts(parts)
        );
        return true;
    }

    private static bool trackFromTile(const JSONValue tile, out Track track) {
        auto videoId = jStr(jPath(tile, ["onSelectCommand", "watchEndpoint"]), "videoId");
        if (videoId.length == 0)
            videoId = jStr(tile, "contentId");
        if (videoId.length == 0)
            return false;

        auto title = readTextNode(jPath(tile, ["metadata", "tileMetadataRenderer", "title"]));
        if (title.length == 0)
            return false;

        string durationText;
        walk(tile, (const JSONValue node) {
            if (durationText.length > 0)
                return;
            auto t = readTextNode(jPath(node, ["thumbnailOverlayTimeStatusRenderer", "text"]));
            if (t.length > 0)
                durationText = t;
        });

        string[] artistParts;
        foreach (line; tileLines(tile)) {
            if (parseDuration(line) >= 0)
                continue;
            if (!matchFirst(line, viewsPattern).empty || !matchFirst(line.toLower, agePattern).empty)
                continue;
            artistParts ~= line;
        }
        if (artistParts.length == 0) {
            auto sub = readTextNode(jPath(tile, ["onLongPressCommand", "showMenuCommand", "subtitle"]));
            foreach (part; splitSubtitle(sub)) {
                if (part.length > 0 && !part.startsWith("@"))
                    artistParts ~= part;
            }
        }
        auto artist = joinStrings(artistParts, ", ");

        auto thumbs = jPath(tile, ["header", "tileHeaderRenderer", "thumbnail", "thumbnails"]);
        auto thumbUrl = lastThumbUrl(thumbs);

        track = Track(videoId, title, artist, "", parseDuration(durationText), thumbUrl);
        return true;
    }

    private static string[] tileLines(const JSONValue tile) {
        string[] lines;
        bool[string] seen;
        auto linesNode = jPath(tile, ["metadata", "tileMetadataRenderer", "lines"]);
        walk(linesNode, (const JSONValue node) {
            auto textObj = jGet(node, "text");
            if (textObj.type != JSONType.object)
                return;
            auto t = readTextNode(textObj);
            if (t.length > 0 && !(t in seen)) {
                seen[t] = true;
                lines ~= t;
            }
        });
        return lines;
    }

    private static string[] splitSubtitle(string text) {
        string[] parts;
        foreach (piece; text.replace(" • ", "•").split("•")) {
            auto p = piece.strip;
            if (p.length > 0)
                parts ~= p;
        }
        return parts;
    }

    private static long countFromParts(const(string)[] parts) {
        foreach (part; parts) {
            auto m = matchFirst(part.toLower, countLinePattern);
            if (!m.empty) {
                try {
                    return to!long(m[1].replace(",", ""));
                } catch (Exception) {
                    return -1;
                }
            }
        }
        return -1;
    }

    private static string authorFromParts(const(string)[] parts) {
        foreach (part; parts) {
            if (part.length == 0)
                continue;
            if (part[0] >= '0' && part[0] <= '9')
                continue;
            bool isTypeLabel = false;
            foreach (lbl; playlistTypeLabels) {
                if (part.toLower == lbl.toLower) {
                    isTypeLabel = true;
                    break;
                }
            }
            if (isTypeLabel)
                continue;
            if (!matchFirst(part.toLower, viewsPattern).empty)
                continue;
            return part;
        }
        return "";
    }

    private static bool playlistFromItem(const JSONValue item, out Playlist playlist) {
        auto titleRuns = jPath(item, ["title", "runs"]);
        if (titleRuns.type != JSONType.array || titleRuns.array.length == 0)
            return false;

        auto title = jStr(titleRuns.array[0], "text").strip;
        auto browseId = jStr(jPath(titleRuns.array[0], ["navigationEndpoint", "browseEndpoint"]), "browseId");
        if (title.length == 0 || !browseId.startsWith("VL"))
            return false;

        auto subRuns = jPath(item, ["subtitle", "runs"]);
        string subtitle;
        string author;
        if (subRuns.type == JSONType.array) {
            foreach (run; subRuns.array) {
                auto t = jStr(run, "text");
                subtitle ~= t;
                auto ts = t.strip;
                if (author.length == 0 && ts.length > 0 && ts != "•"
                    && !(ts[0] >= '0' && ts[0] <= '9')) {
                    auto lower = ts.toLower;
                    if (!lower.endsWith("song") && !lower.endsWith("songs"))
                        author = ts;
                }
            }
        }

        long count = -1;
        auto m = matchFirst(subtitle.toLower, songsCountPattern);
        if (!m.empty) {
            try {
                count = to!long(m[1].replace(",", ""));
            } catch (Exception) {
                count = -1;
            }
        }

        playlist = Playlist(browseId[2 .. $], title, count, author);
        return true;
    }

    private static Playlist[] dedupePlaylists(const(Playlist)[] playlists) {
        bool[string] seen;
        Playlist[] unique;
        foreach (pl; playlists) {
            if (pl.id in seen)
                continue;
            seen[pl.id] = true;
            unique ~= pl;
        }
        return unique;
    }

    private static bool parseListItem(const JSONValue renderer, out Track track) {
        auto videoId = extractVideoId(renderer);
        if (videoId.length == 0)
            return false;

        auto columns = jGet(renderer, "flexColumns");
        if (columns.type != JSONType.array || columns.array.length == 0)
            return false;

        auto titleRuns = jPath(columns.array[0], ["musicResponsiveListItemFlexColumnRenderer", "text", "runs"]);
        string title = joinRunsText(titleRuns).strip;
        if (title.length == 0)
            return false;

        string artist;
        string album;
        long durationSeconds = -1;
        if (columns.array.length > 1) {
            auto metaRuns = jPath(columns.array[1], ["musicResponsiveListItemFlexColumnRenderer", "text", "runs"]);
            extractMetadata(metaRuns, artist, album, durationSeconds);
        }

        if (durationSeconds < 0) {
            auto fixedCols = jGet(renderer, "fixedColumns");
            if (fixedCols.type == JSONType.array) {
                foreach (col; fixedCols.array) {
                    auto fixedText = readTextNode(jPath(col, ["musicResponsiveListItemFixedColumnRenderer", "text"]));
                    auto parsed = parseDuration(fixedText);
                    if (parsed >= 0) {
                        durationSeconds = parsed;
                        break;
                    }
                }
            }
        }

        auto thumbs = jPath(renderer, ["thumbnail", "musicThumbnailRenderer", "thumbnail", "thumbnails"]);
        auto thumbUrl = lastThumbUrl(thumbs);

        track = Track(videoId, title, artist, album, durationSeconds, thumbUrl);
        return true;
    }

    private static string extractVideoId(const JSONValue renderer) {
        auto id = jStr(jGet(renderer, "playlistItemData"), "videoId");
        if (id.length > 0)
            return id;

        id = jStr(jPath(renderer, [
            "overlay", "musicItemThumbnailOverlayRenderer", "content",
            "musicPlayButtonRenderer", "playNavigationEndpoint", "watchEndpoint"
        ]), "videoId");
        if (id.length > 0)
            return id;

        auto cols = jGet(renderer, "flexColumns");
        if (cols.type == JSONType.array && cols.array.length > 0) {
            auto runs = jPath(cols.array[0], ["musicResponsiveListItemFlexColumnRenderer", "text", "runs"]);
            if (runs.type == JSONType.array && runs.array.length > 0)
                return jStr(jPath(runs.array[0], ["navigationEndpoint", "watchEndpoint"]), "videoId");
        }
        return "";
    }

    private static void extractMetadata(
        const JSONValue runs,
        out string artistOut,
        out string albumOut,
        out long durationOut
    ) {
        durationOut = -1;
        if (runs.type != JSONType.array)
            return;

        JSONValue[][] segments = splitRuns(runs.array);
        string[] artists;
        bool[string] seenArtists;

        void addArtist(string name) {
            if (name.length > 0 && !(name in seenArtists)) {
                seenArtists[name] = true;
                artists ~= name;
            }
        }

        foreach (seg; segments) {
            string text = joinRunsText(JSONValue(seg)).strip;
            if (text.length == 0)
                continue;

            auto parsedDur = parseDuration(text);
            if (parsedDur >= 0) {
                durationOut = parsedDur;
                continue;
            }

            string pageType;
            foreach (run; seg) {
                auto pt = jStr(jPath(run, [
                    "navigationEndpoint", "browseEndpoint",
                    "browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig"
                ]), "pageType");
                if (pt.length > 0) {
                    pageType = pt;
                    break;
                }
            }

            if (pageType == "MUSIC_PAGE_TYPE_ARTIST") {
                addArtist(text);
            } else if (pageType == "MUSIC_PAGE_TYPE_ALBUM") {
                if (albumOut.length == 0)
                    albumOut = text;
            } else {
                if (isTypeNoise(text) || !matchFirst(text, viewsPattern).empty)
                    continue;
                if (artists.length == 0 && seg.any!(r => r.type == JSONType.object && ("navigationEndpoint" in r) !is null))
                    addArtist(text);
            }
        }

        if (artists.length == 0) {
            foreach (seg; segments) {
                auto t = joinRunsText(JSONValue(seg)).strip;
                if (t.length > 0 && !isTypeNoise(t) && parseDuration(t) < 0) {
                    addArtist(t);
                    break;
                }
            }
        }

        artistOut = joinStrings(artists, ", ");
    }

    private static bool isTypeNoise(string text) {
        return text == "Song" || text == "Video" || text == "Episode" || text == "Podcast";
    }

    private static JSONValue[][] splitRuns(const(JSONValue)[] runs) {
        JSONValue[][] segments = [[]];
        foreach (run; runs) {
            if (jStr(run, "text").strip == "•")
                segments ~= [[]];
            else
                segments[$ - 1] ~= run;
        }
        JSONValue[][] nonEmpty;
        foreach (seg; segments) {
            if (seg.length > 0)
                nonEmpty ~= seg;
        }
        return nonEmpty;
    }

    private static string joinRunsText(const JSONValue runs) {
        if (runs.type != JSONType.array)
            return "";
        string result;
        foreach (run; runs.array)
            result ~= jStr(run, "text");
        return result;
    }

    private static string lastThumbUrl(const JSONValue thumbs) {
        if (thumbs.type != JSONType.array || thumbs.array.length == 0)
            return "";
        return jStr(thumbs.array[$ - 1], "url");
    }

    private static JSONValue webRemixContext() {
        return JSONValue([
            "client": JSONValue([
                "clientName": JSONValue("WEB_REMIX"),
                "clientVersion": JSONValue("1.20250115.01.00"),
                "hl": JSONValue("en"),
                "gl": JSONValue("US"),
            ]),
        ]);
    }

    private static JSONValue tvContext() {
        JSONValue emptyObj;
        emptyObj = parseJSON("{}");
        return JSONValue([
            "client": JSONValue([
                "clientName": JSONValue("TVHTML5"),
                "clientVersion": JSONValue("7.20241113.14.00"),
                "hl": JSONValue("en"),
                "gl": JSONValue("US"),
            ]),
            "user": emptyObj,
        ]);
    }
}

private bool endsWith(string s, string suffix) {
    return s.length >= suffix.length && s[$ - suffix.length .. $] == suffix;
}

private string joinStrings(const(string)[] items, string sep) {
    if (items.length == 0)
        return "";
    string outStr = items[0];
    foreach (item; items[1 .. $])
        outStr ~= sep ~ item;
    return outStr;
}

private JSONValue jGet(const JSONValue obj, string key) {
    if (obj.type != JSONType.object)
        return JSONValue(null);
    auto ptr = key in obj;
    return ptr !is null ? *ptr : JSONValue(null);
}

private JSONValue jPath(const JSONValue start, const(string)[] keys) {
    JSONValue cur = start;
    foreach (k; keys) {
        cur = jGet(cur, k);
        if (cur.type == JSONType.null_)
            return cur;
    }
    return cur;
}

private string jStr(const JSONValue obj, string key) {
    auto v = jGet(obj, key);
    return v.type == JSONType.string ? v.str : "";
}
