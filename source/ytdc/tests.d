module ytdc.tests;

version (unittest):

import core.sys.posix.sys.stat : chmod;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm : canFind;
import std.conv : octal;
import std.file : exists, getAttributes, mkdirRecurse, rmdirRecurse, tempDir, write;
import std.json : JSONValue, parseJSON;
import std.path : buildPath;
import std.process : environment;
import std.socket : AddressFamily, Socket, SocketType, UnixAddress;
import std.string : indexOf, toStringz;
import ytdc.art_cache;
import ytdc.auth;
import ytdc.controller;
import ytdc.http : HttpBytesResponse, HttpResponse;
import ytdc.innertube;
import ytdc.models;
import ytdc.mpris;
import ytdc.mpv_player;
import ytdc.platform;
import ytdc.queue;
import ytdc.stream_resolver;
import ytdc.visualizer;

private string makeTempDir(string tag) {
    import core.sys.posix.unistd : getpid;
    import std.format : format;
    import std.random : uniform;

    auto path = buildPath(tempDir(), format("ytdc-test-%s-%d-%08x", tag, getpid(), uniform(0, uint.max)));
    mkdirRecurse(path);
    return path;
}

unittest {
    // Track & duration formatting
    assert(APP_VERSION == "0.1.1");
    auto t = Track("dQw4w9WgXcQ", "Never Gonna Give You Up", "", "Whenever You Need Somebody", 213);
    assert(t.artist == "Unknown Artist");
    assert(t.watchUrl == "https://music.youtube.com/watch?v=dQw4w9WgXcQ");
    assert(t.formattedDuration == "3:33");
    assert(formatDuration(3661) == "1:01:01");
    assert(formatDuration(-1) == "--:--");
}

unittest {
    // Platform mpv args, env, and Omarchy theme loading
    auto cmd = mpvCommand("/tmp/test.sock");
    assert(cmd[0] == "mpv");
    assert(cmd.canFind("--no-video"));
    assert(cmd.canFind("--ytdl=yes"));
    assert(cmd.canFind("--ytdl-format=234/233/bestaudio[protocol=m3u8_native]/bestaudio/best"));
    assert(cmd.canFind("--script-opts=ytdl_hook-all_formats=no"));
    assert(cmd.canFind("--ao=pipewire,pulse,alsa"));
    assert(cmd.canFind("--audio-client-name=org.ytdc.Player"));
    assert(cmd.canFind("--input-ipc-server=/tmp/test.sock"));

    auto env = mpvEnvironment();
    assert(env["PULSE_PROP_application.name"] == "org.ytdc.Player");
    assert(env["PULSE_PROP_application.icon_name"] == "ytdc");
    assert(env["PULSE_PROP_media.role"] == "music");

    auto dir = makeTempDir("theme");
    scope (exit) rmdirRecurse(dir);

    auto themeFile = buildPath(dir, "colors.toml");
    write(themeFile,
        "mode = \"dark\"\n" ~
        "accent = \"#81a1c1\"\n" ~
        "selection = \"#434c5e\"\n" ~
        "bg = #2e3440 # nord\n" ~
        "darker_background = \"#191c23\"\n" ~
        "lighter_background = \"#3b4252\"\n" ~
        "foreground = '#d8dee9'\n" ~
        "light_foreground = \"#adb5c4\"\n" ~
        "cyan = \"#88c0d0\"\n"
    );
    auto theme = loadOmarchyTheme(themeFile);
    assert(!theme.light);
    assert(theme.accent == "#81a1c1");
    assert(theme.background == "#2e3440");
    assert(theme.surface == "#3b4252");
    assert(theme.darkerBackground == "#191c23");
    assert(theme.border == "#434c5e");
    assert(theme.foreground == "#d8dee9");
    assert(theme.muted == "#adb5c4");
    assert(theme.accentSecondary == "#88c0d0");

    assert(computeAccentForeground("#ffd60a") == "#111111");
    assert(computeAccentForeground("#112233") == "#ffffff");

    // KDE Plasma kdeglobals parsing
    auto kdeFile = buildPath(dir, "kdeglobals");
    write(kdeFile,
        "[Colors:Window]\nBackgroundNormal=35,38,41\nForegroundNormal=239,240,241\nForegroundInactive=161,169,177\n" ~
        "[Colors:View]\nBackgroundNormal=27,30,32\n" ~
        "[Colors:Selection]\nBackgroundNormal=61,174,233\n"
    );
    ThemeColors kdeTheme;
    assert(loadKdeTheme(kdeTheme, kdeFile));
    assert(!kdeTheme.light);
    assert(kdeTheme.background == "#1b1e20");
    assert(kdeTheme.surface == "#232629");
    assert(kdeTheme.accent == "#3daee9");

    // GNOME / XDG Desktop Portal light mode + accent fallback
    auto portalTheme = resolveDesktopTheme(2, true, 0.2, 0.5, 0.9, buildPath(dir, "missing.toml"), buildPath(dir, "missing_kde"));
    assert(portalTheme.light);
    assert(portalTheme.accent == "#3380e6");

    auto fallback = loadOmarchyTheme(buildPath(dir, "missing.toml"));
    assert(!fallback.light);
    assert(fallback.accent == "#f43f5e");
}

unittest {
    // PlaybackQueue behavior
    auto t1 = Track("id111111", "One");
    auto t2 = Track("id222222", "Two");
    auto t3 = Track("id333333", "Three");

    auto q = new PlaybackQueue();
    assert(q.empty());
    assert(q.append(t1) == 0);
    assert(q.currentIndex() == 0);
    assert(q.append(t2) == 1);
    assert(q.append(t3) == 2);

    Track outTrack;
    assert(q.nextTrack(false, outTrack) && outTrack.id == "id222222");
    assert(q.nextTrack(false, outTrack) && outTrack.id == "id333333");
    assert(!q.nextTrack(false, outTrack)); // repeat none stops at end

    assert(q.cycleRepeatMode() == RepeatMode.all);
    assert(q.nextTrack(false, outTrack) && outTrack.id == "id111111");
    assert(q.previousTrack(outTrack) && outTrack.id == "id333333");

    assert(q.cycleRepeatMode() == RepeatMode.one);
    assert(q.playAt(0, outTrack) && outTrack.id == "id111111");
    assert(q.nextTrack(false, outTrack) && outTrack.id == "id111111"); // repeats current
    assert(q.nextTrack(true, outTrack) && outTrack.id == "id222222");  // manual advances
    assert(q.playAt(2, outTrack) && outTrack.id == "id333333");
    assert(!q.nextTrack(true, outTrack)); // repeat one does not wrap past end

    assert(q.removeAt(0, outTrack) && outTrack.id == "id111111");
    assert(q.size() == 2);
    q.clear();
    assert(q.empty());
}

unittest {
    // Auth: ClientConfig, SessionStore permissions, DeviceFlow, AuthSession refresh
    auto dir = makeTempDir("auth");
    scope (exit) rmdirRecurse(dir);

    auto defCfg = ClientConfig.load("", dir);
    assert(defCfg.clientId == ClientConfig.DEFAULT_CLIENT_ID);

    auto customCfgPath = buildPath(dir, "oauth-client.json");
    write(customCfgPath, `{"client_id":"abc","client_secret":"xyz"}`);
    chmod(customCfgPath.toStringz, octal!644);
    bool threwInsecure = false;
    try {
        ClientConfig.load(customCfgPath, dir);
    } catch (AuthException) {
        threwInsecure = true;
    }
    assert(threwInsecure);

    chmod(customCfgPath.toStringz, octal!600);
    auto customCfg = ClientConfig.load(customCfgPath, dir);
    assert(customCfg.clientId == "abc" && customCfg.clientSecret == "xyz");

    auto store = new SessionStore("", dir);
    store.save(TokenSnapshot("acc1", "ref1", 1000, "Bearer"));
    assert((getAttributes(store.path) & octal!77) == 0);

    long fakeNow = 980; // within 60s refresh window
    int refreshCalls = 0;
    auto flow = new DeviceFlow(
        customCfg,
        (string url, string bodyData, const(string[string]) headers) {
            if (url == DeviceFlow.DEVICE_URL) {
                return HttpResponse(200, `{"user_code":"ABCD-1234","verification_url":"https://www.google.com/device","device_code":"dev1","expires_in":600,"interval":5}`, "OK");
            }
            if (bodyData.indexOf("grant_type=refresh_token") >= 0) {
                refreshCalls++;
                return HttpResponse(200, `{"access_token":"acc2","expires_in":3600,"token_type":"Bearer"}`, "OK");
            }
            return HttpResponse(400, `{"error":"authorization_pending"}`, "Bad Request");
        },
        () => fakeNow
    );

    assert(DeviceFlow.allowedUrl("https://accounts.google.com/o/oauth2/device/usercode"));
    assert(!DeviceFlow.allowedUrl("https://evil.example.com/phish"));

    auto prompt = flow.start();
    assert(prompt.userCode == "ABCD-1234");
    assert(prompt.verificationUrl == "https://www.google.com/device?user_code=ABCD-1234");
    assert(flow.poll(prompt).outcome == PollOutcome.pending);

    auto session = new AuthSession(store, flow, () => fakeNow);
    assert(session.signedIn());
    assert(session.authorizationHeader() == "Bearer acc2");
    assert(refreshCalls == 1);

    TokenSnapshot reloaded;
    assert(store.load(reloaded) && reloaded.accessToken == "acc2" && reloaded.refreshToken == "ref1");
}

unittest {
    // InnerTube search, redaction, duration, and TV library continuation pagination
    assert(InnerTubeClient.parseDuration("3:45") == 225);
    assert(InnerTubeClient.parseDuration("1:02:03") == 3723);
    assert(InnerTubeClient.parseDuration("nope") == -1);

    auto redacted = InnerTubeClient.safeErrorDetail(`{"error":{"message":"bad token ya29.abc-123 and Bearer secret123"}}`);
    assert(!redacted.canFind("ya29.abc-123"));
    assert(!redacted.canFind("secret123"));
    assert(redacted.canFind("[redacted]"));

    string lastSearchBody;
    int browseStep = 0;
    auto client = new InnerTubeClient(
        (string url, string bodyData, const(string[string]) headers) {
            if (url.indexOf("/search") >= 0) {
                lastSearchBody = bodyData;
                assert(!("Authorization" in headers));
                return HttpResponse(200, `{
                    "contents": {
                        "tabbedSearchResultsRenderer": {
                            "tabs": [{
                                "tabRenderer": {
                                    "content": {
                                        "sectionListRenderer": {
                                            "contents": [{
                                                "musicShelfRenderer": {
                                                    "contents": [{
                                                        "musicResponsiveListItemRenderer": {
                                                            "playlistItemData": {"videoId": "vid123456"},
                                                            "flexColumns": [
                                                                {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "Midnight City"}]}}},
                                                                {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [
                                                                    {"text": "Song"},
                                                                    {"text": " • "},
                                                                    {"text": "M83", "navigationEndpoint": {"browseEndpoint": {"browseEndpointContextSupportedConfigs": {"browseEndpointContextMusicConfig": {"pageType": "MUSIC_PAGE_TYPE_ARTIST"}}}}},
                                                                    {"text": " • "},
                                                                    {"text": "Hurry Up", "navigationEndpoint": {"browseEndpoint": {"browseEndpointContextSupportedConfigs": {"browseEndpointContextMusicConfig": {"pageType": "MUSIC_PAGE_TYPE_ALBUM"}}}}},
                                                                    {"text": " • "},
                                                                    {"text": "4:03"}
                                                                ]}}}
                                                            ]
                                                        }
                                                    }]
                                                }
                                            }]
                                        }
                                    }
                                }
                            }]
                        }
                    }
                }`, "OK");
            }

            assert(headers["Authorization"] == "Bearer tv-token");
            browseStep++;
            if (browseStep == 1) {
                return HttpResponse(200, `{"continuationContents":{"gridContinuation":{"continuations":[{"reloadContinuationData":{"continuation":"reload1"}}]}}}`, "OK");
            }
            if (browseStep == 2) {
                return HttpResponse(200, `{
                    "items": [{
                        "musicTwoRowItemRenderer": {
                            "title": {"runs": [{"text": "Favorites", "navigationEndpoint": {"browseEndpoint": {"browseId": "VLPL123"}}}]},
                            "subtitle": {"runs": [{"text": "Playlist"}, {"text": " • "}, {"text": "12 songs"}]}
                        }
                    }],
                    "next": {"nextContinuationData": {"continuation": "next1"}}
                }`, "OK");
            }
            return HttpResponse(200, `{
                "items": [{
                    "musicTwoRowItemRenderer": {
                        "title": {"runs": [{"text": "Synth Mix", "navigationEndpoint": {"browseEndpoint": {"browseId": "VLPL456"}}}]},
                        "subtitle": {"runs": [{"text": "Alex"}, {"text": " • "}, {"text": "5 songs"}]}
                    }
                }]
            }`, "OK");
        },
        () => "Bearer tv-token"
    );

    auto results = client.search("M83", true);
    assert(results.length == 1);
    assert(results[0].id == "vid123456");
    assert(results[0].title == "Midnight City");
    assert(results[0].artist == "M83");
    assert(results[0].album == "Hurry Up");
    assert(results[0].durationSeconds == 243);
    assert(lastSearchBody.canFind(InnerTubeClient.SONGS_FILTER_PARAM));

    auto playlists = client.libraryPlaylists();
    assert(playlists.length == 2);
    assert(playlists[0].id == "PL123" && playlists[0].count == 12);
    assert(playlists[1].id == "PL456" && playlists[1].author == "Alex" && playlists[1].count == 5);

    // Real TVHTML5 tileRenderer playlist tracks (simpleText title + runs artist + view/age noise)
    assert(InnerTubeClient.extractPlaylistId("https://music.youtube.com/playlist?list=PLFgquLnL59alCl_2TQvOi") == "PLFgquLnL59alCl_2TQvOi");
    assert(InnerTubeClient.extractPlaylistId("VLPL1234567890") == "PL1234567890");
    assert(InnerTubeClient.extractPlaylistId("daft punk") == "");

    auto realTileTracks = client.parseTracks(parseJSON(`{
        "items": [{
            "tileRenderer": {
                "header": {"tileHeaderRenderer": {
                    "thumbnail": {"thumbnails": [{"url": "https://i.ytimg.com/vi/fOT0BUpITw8/hqdefault.jpg"}]},
                    "thumbnailOverlays": [{"thumbnailOverlayTimeStatusRenderer": {"text": {"simpleText": "3:55"}}}]
                }},
                "metadata": {"tileMetadataRenderer": {
                    "title": {"simpleText": "BELLAKEO"},
                    "lines": [
                        {"lineRenderer": {"items": [{"lineItemRenderer": {"text": {"runs": [{"text": "Peso Pluma"}]}}}]}},
                        {"lineRenderer": {"items": [
                            {"lineItemRenderer": {"text": {"simpleText": "785M"}}},
                            {"lineItemRenderer": {"text": {"simpleText": "2y ago"}}}
                        ]}}
                    ]
                }},
                "onSelectCommand": {"watchEndpoint": {"videoId": "fOT0BUpITw8"}}
            }
        }]
    }`));
    assert(realTileTracks.length == 1);
    assert(realTileTracks[0].id == "fOT0BUpITw8");
    assert(realTileTracks[0].title == "BELLAKEO");
    assert(realTileTracks[0].artist == "Peso Pluma");
    assert(realTileTracks[0].durationSeconds == 235);

    // WEB_REMIX playlist item with duration in fixedColumns
    auto webRemixTracks = client.parseTracks(parseJSON(`{
        "musicResponsiveListItemRenderer": {
            "playlistItemData": {"videoId": "abc12345"},
            "flexColumns": [
                {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "Veridis Quo"}]}}},
                {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "Daft Punk", "navigationEndpoint": {"browseEndpoint": {"browseEndpointContextSupportedConfigs": {"browseEndpointContextMusicConfig": {"pageType": "MUSIC_PAGE_TYPE_ARTIST"}}}}}]}}}
            ],
            "fixedColumns": [
                {"musicResponsiveListItemFixedColumnRenderer": {"text": {"runs": [{"text": "5:45"}]}}}
            ]
        }
    }`));
    assert(webRemixTracks.length == 1);
    assert(webRemixTracks[0].durationSeconds == 345);
}

unittest {
    // StreamResolver caching, TTL expiry, and error handling
    MonoTime fakeClock = MonoTime.currTime;
    int calls = 0;
    auto resolver = new StreamResolver(
        (string[] args) {
            calls++;
            assert(args[0] == "yt-dlp");
            return CommandResult(0, "https://cdn.example/audio.webm\n");
        },
        1800,
        () => fakeClock
    );

    auto track = Track("dQw4w9WgXcQ", "Song");
    assert(resolver.resolve(track) == "https://cdn.example/audio.webm");
    assert(resolver.resolve(track) == "https://cdn.example/audio.webm");
    assert(calls == 1);

    fakeClock += seconds(1801);
    assert(resolver.resolve(track) == "https://cdn.example/audio.webm");
    assert(calls == 2);

    // Default StreamResolver returns validated watch URL for mpv's ytdl_hook
    auto defaultResolver = new StreamResolver();
    assert(defaultResolver.resolve(track) == "https://music.youtube.com/watch?v=dQw4w9WgXcQ");

    bool threwBadId = false;
    try {
        resolver.resolve(Track("bad id!", "Invalid"));
    } catch (ResolutionException) {
        threwBadId = true;
    }
    assert(threwBadId);
}

unittest {
    // MpvPlayer IPC message handling and UNIX socket command round-trip
    auto dir = makeTempDir("mpv");
    scope (exit) rmdirRecurse(dir);
    auto sockPath = buildPath(dir, "mpv.sock");

    auto server = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (exit) server.close();
    server.bind(new UnixAddress(sockPath));
    server.listen(1);

    auto player = new MpvPlayer(sockPath, false);
    scope (exit) player.shutdown();

    PlaybackState lastState = PlaybackState.stopped;
    double lastPos = -1.0;
    double lastDur = -1.0;
    int ends = 0;
    player.onStateChange = (PlaybackState st) { lastState = st; };
    player.onTimeUpdate = (double p, double d) { lastPos = p; lastDur = d; };
    player.onTrackEnd = () { ends++; };

    player.start();
    auto conn = server.accept();
    scope (exit) conn.close();

    player.loadUrl("https://cdn.example/first.webm");
    assert(lastState == PlaybackState.playing);
    player.loadUrl("https://cdn.example/second.webm");

    // Replacing an active track emits reason="stop", which must not trigger onTrackEnd.
    player.handleIpcMessage(`{"event":"end-file","reason":"stop"}`);
    assert(ends == 0);
    player.handleIpcMessage(`{"event":"property-change","name":"duration","data":180.5}`);
    player.handleIpcMessage(`{"event":"property-change","name":"time-pos","data":42.25}`);
    assert(lastDur == 180.5 && lastPos == 42.25);
    player.handleIpcMessage(`{"event":"property-change","name":"pause","data":true}`);
    assert(lastState == PlaybackState.paused);
    // Natural track completion emits reason="eof" and advances the queue even after replacement.
    player.handleIpcMessage(`{"event":"end-file","reason":"eof"}`);
    assert(ends == 1);

    assert(MprisService.sanitizeObjectId("abc-123?x") == "abc_123_x");
}

unittest {
    // Controller rapid track override ignores stale stream resolution
    auto dir = makeTempDir("ctrl");
    scope (exit) rmdirRecurse(dir);
    auto sockPath = buildPath(dir, "mpv.sock");

    auto server = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (exit) server.close();
    server.bind(new UnixAddress(sockPath));
    server.listen(1);

    auto player = new MpvPlayer(sockPath, false);
    player.start();
    auto conn = server.accept();
    scope (exit) conn.close();

    auto resolver = new StreamResolver((string[] args) {
        if (args[$ - 1].canFind("first11")) {
            Thread.sleep(msecs(120));
            return CommandResult(0, "https://cdn.example/first.webm\n");
        }
        return CommandResult(0, "https://cdn.example/second.webm\n");
    });

    auto ctrl = new Controller(null, resolver, player, new PlaybackQueue(), null, false);
    scope (exit) ctrl.shutdown();

    string startedId;
    ctrl.onTrackStarted = (Track t) { startedId = t.id; };

    ctrl.playTrack(Track("first111", "First"));
    ctrl.playTrack(Track("second22", "Second"));

    Thread.sleep(msecs(250));
    assert(startedId == "second22");
}

unittest {
    // ArtCache allowlist, deduplication, and caching
    assert(ArtCache.isAllowedThumbUrl("https://i.ytimg.com/vi/fOT0BUpITw8/hqdefault.jpg"));
    assert(ArtCache.isAllowedThumbUrl("https://lh3.googleusercontent.com/abc=w120-h120"));
    assert(!ArtCache.isAllowedThumbUrl("http://i.ytimg.com/insecure.jpg"));
    assert(!ArtCache.isAllowedThumbUrl("https://evil.example.com/art.jpg"));

    int downloads = 0;
    auto cache = new ArtCache((string url) {
        downloads++;
        Thread.sleep(msecs(40));
        return HttpBytesResponse(200, cast(immutable(ubyte)[]) [1, 2, 3, 4]);
    });

    int callbacks = 0;
    cache.fetchAsync("https://i.ytimg.com/vi/test/hqdefault.jpg", (string u, immutable(ubyte)[] b) {
        assert(b == [1, 2, 3, 4]);
        callbacks++;
    });
    cache.fetchAsync("https://i.ytimg.com/vi/test/hqdefault.jpg", (string u, immutable(ubyte)[] b) {
        assert(b == [1, 2, 3, 4]);
        callbacks++;
    });

    foreach (_; 0 .. 20) {
        if (callbacks == 2)
            break;
        Thread.sleep(msecs(20));
    }
    assert(callbacks == 2);
    assert(downloads == 1);

    immutable(ubyte)[] cachedBytes;
    assert(cache.getCached("https://i.ytimg.com/vi/test/hqdefault.jpg", cachedBytes));
    assert(cachedBytes == [1, 2, 3, 4]);
}

unittest {
    // AudioVisualizer frame processing, edge tapering, and decay
    import std.math : abs, PI, sin;

    auto viz = new AudioVisualizer();
    float[AudioVisualizer.CAPTURE_SAMPLES] pcm;
    foreach (i; 0 .. pcm.length)
        pcm[i] = 0.25f + cast(float)(0.4 * sin(2.0 * PI * 4.0 * i / pcm.length)); // includes DC offset 0.25

    viz.processFrame(pcm[]);

    float[AudioVisualizer.WAVE_POINTS] pts;
    double rms = 0.0;
    double phase = 0.0;
    viz.snapshot(pts, rms, phase);

    assert(rms > 0.05);
    assert(phase > 0.0);
    // Edge points taper cleanly toward zero.
    assert(abs(pts[0]) < 0.01f);
    assert(abs(pts[$ - 1]) < 0.01f);

    double prevRms = rms;
    viz.decayFrame();
    viz.snapshot(pts, rms, phase);
    assert(rms < prevRms);
}

unittest {
    // PlaybackQueue shuffle mode preserves current track and restores original order when disabled
    auto sq = new PlaybackQueue([
        Track("t1111111", "Track 1"),
        Track("t2222222", "Track 2"),
        Track("t3333333", "Track 3"),
        Track("t4444444", "Track 4"),
        Track("t5555555", "Track 5"),
    ], 42);

    Track cur;
    assert(sq.playAt(2, cur) && cur.id == "t3333333");
    assert(sq.toggleShuffle());
    assert(sq.shuffle());
    assert(sq.currentIndex() == 0);
    assert(sq.currentTrack(cur) && cur.id == "t3333333");
    assert(sq.size() == 5);

    auto shuffled = sq.tracks();
    assert(shuffled[0].id == "t3333333");

    // Disable shuffle restores original playlist order while staying on the active track
    assert(!sq.toggleShuffle());
    assert(!sq.shuffle());
    auto restored = sq.tracks();
    assert(restored.length == 5);
    assert(restored[0].id == "t1111111");
    assert(restored[2].id == "t3333333");
    assert(sq.currentIndex() == 2);

    // Enabling shuffle before replaceAll keeps clicked startIndex at slot 0
    assert(sq.toggleShuffle());
    sq.replaceAll([
        Track("a1111111", "A1"),
        Track("a2222222", "A2"),
        Track("a3333333", "A3"),
        Track("a4444444", "A4"),
    ], 2);
    assert(sq.currentIndex() == 0);
    assert(sq.currentTrack(cur) && cur.id == "a3333333");
    assert(sq.replaceTrackById("a3333333", Track("a9999999", "A3 Replacement")));
    assert(sq.currentTrack(cur) && cur.id == "a9999999");
    assert(!sq.toggleShuffle());
    assert(sq.tracks()[2].id == "a9999999");
}

unittest {
    // Controller fallback ranking and recovery when an unavailable video ID fails to resolve or play
    auto orig = Track("o0DtUfdhmM8", "Shapeless (Judgement)", "inheartswake", "", 201);
    auto candidates = [
        Track("cover111", "Shapeless (Judgement) Live Cover", "Random Guy", "", 195),
        Track("qoYPYUwPNVg", "Shapeless (Judgement) (feat. Adrian Fitipaldes)", "In Hearts Wake", "Divination", 201),
    ];
    auto ranked = Controller.rankFallbackCandidates(orig, candidates);
    assert(ranked.length == 2);
    assert(ranked[0].id == "qoYPYUwPNVg");

    auto dir = makeTempDir("fallback");
    scope (exit) rmdirRecurse(dir);
    auto sockPath = buildPath(dir, "mpv.sock");

    auto server = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (exit) server.close();
    server.bind(new UnixAddress(sockPath));
    server.listen(1);

    auto player = new MpvPlayer(sockPath, false);
    player.start();
    auto conn = server.accept();
    scope (exit) conn.close();

    auto client = new InnerTubeClient((string url, string bodyData, const(string[string]) headers) {
        immutable searchJson = `{
            "contents": {
                "tabbedSearchResultsRenderer": {
                    "tabs": [{
                        "tabRenderer": {
                            "content": {
                                "sectionListRenderer": {
                                    "contents": [{
                                        "musicShelfRenderer": {
                                            "contents": [{
                                                "musicResponsiveListItemRenderer": {
                                                    "playlistItemData": {"videoId": "qoYPYUwPNVg"},
                                                    "flexColumns": [
                                                        {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "Shapeless (Judgement) (feat. Adrian Fitipaldes)"}]}}},
                                                        {"musicResponsiveListItemFlexColumnRenderer": {"text": {"runs": [{"text": "In Hearts Wake"}, {"text": " • "}, {"text": "Divination"}, {"text": " • "}, {"text": "3:21"}]}}}
                                                    ]
                                                }
                                            }]
                                        }
                                    }]
                                }
                            }
                        }
                    }]
                }
            }
        }`;
        return HttpResponse(200, searchJson, "OK");
    });

    int resolveCalls = 0;
    auto resolver = new StreamResolver((string[] args) {
        resolveCalls++;
        auto target = args[$ - 1];
        if (target.canFind("o0DtUfdhmM8"))
            throw new ResolutionException("Video unavailable");
        return CommandResult(0, "https://cdn.example/shapeless.webm\n");
    });

    auto ctrl = new Controller(client, resolver, player, new PlaybackQueue(), null, false);
    scope (exit) ctrl.shutdown();

    bool shuffleState = false;
    int shuffleEvents = 0;
    ctrl.onShuffleChanged = (bool enabled) {
        shuffleState = enabled;
        shuffleEvents++;
    };
    assert(ctrl.toggleShuffle());
    assert(shuffleState && shuffleEvents == 1);

    string startedId;
    ctrl.onTrackStarted = (Track t) { startedId = t.id; };
    ctrl.playTrack(orig);

    foreach (_; 0 .. 40) {
        if (startedId == "qoYPYUwPNVg")
            break;
        Thread.sleep(msecs(25));
    }
    assert(startedId == "qoYPYUwPNVg");
    Track qCur;
    assert(ctrl.queue.currentTrack(qCur) && qCur.id == "qoYPYUwPNVg");

    // Also test runtime mpv end-file error fallback when watchUrl passthrough fails
    auto runtimePlayer = new MpvPlayer(buildPath(dir, "mpv2.sock"), false);
    scope (exit) runtimePlayer.shutdown();
    auto s2 = new Socket(AddressFamily.UNIX, SocketType.STREAM);
    scope (exit) s2.close();
    s2.bind(new UnixAddress(buildPath(dir, "mpv2.sock")));
    s2.listen(1);
    runtimePlayer.start();
    auto c2 = s2.accept();
    scope (exit) c2.close();

    auto ctrl2 = new Controller(client, new StreamResolver(), runtimePlayer, new PlaybackQueue(), null, false);
    scope (exit) ctrl2.shutdown();

    string[] startedIds;
    ctrl2.onTrackStarted = (Track t) { startedIds ~= t.id; };
    ctrl2.playTrack(Track("dead1234", "Shapeless (Judgement)", "inheartswake", "", 201));

    foreach (_; 0 .. 40) {
        if (startedIds.length >= 1)
            break;
        Thread.sleep(msecs(25));
    }
    assert(startedIds.length == 1 && startedIds[0] == "dead1234");
    runtimePlayer.handleIpcMessage(`{"event":"end-file","reason":"error"}`);

    foreach (_; 0 .. 40) {
        if (startedIds.length >= 2)
            break;
        Thread.sleep(msecs(25));
    }
    assert(startedIds.length == 2 && startedIds[1] == "qoYPYUwPNVg");
}
