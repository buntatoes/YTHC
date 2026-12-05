module ytdc.controller;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm : sort;
import std.ascii : isAlphaNum;
import std.math : abs;
import std.string : indexOf, strip, toLower;
import ytdc.auth : AuthException, AuthSession, DeviceFlow, PollOutcome, SessionStore;
import ytdc.innertube : InnerTubeClient;
import ytdc.models : PlaybackState, Playlist, RepeatMode, Track;
import ytdc.mpris : MprisService;
import ytdc.mpv_player : MpvPlayer;
import ytdc.queue : PlaybackQueue;
import ytdc.stream_resolver : ResolutionException, StreamResolver;

enum AccountState {
    signedOut,
    waiting,
    signedIn,
}

/// Coordinates search, stream resolution, queue navigation, mpv playback, auth, and MPRIS2 state.
final class Controller {
    private AuthSession _session;
    private DeviceFlow _deviceFlow;
    private InnerTubeClient _client;
    private StreamResolver _resolver;
    private MpvPlayer _player;
    private PlaybackQueue _queue;
    private MprisService _mpris;
    private bool _enableMpris;

    private Mutex _genMutex;
    private ulong _playGeneration = 0;
    private ulong _browseGeneration = 0;
    private bool _signingIn = false;
    private bool _authCancel = false;
    private Track _activeTrack;
    private Track _pendingOriginal;
    private Track[] _pendingFallbacks;
    private bool _hasStartedAudio = false;
    private bool _fallbackAttempted = false;
    private Track[string] _fallbackCache;

    void delegate(Track[]) onSearchResults;
    void delegate(Playlist[]) onPlaylists;
    void delegate(Playlist, Track[]) onPlaylistTracks;
    void delegate(Track[], ptrdiff_t) onQueueChanged;
    void delegate(Track) onLoading;
    void delegate(Track) onTrackStarted;
    void delegate(PlaybackState, const(Track)*) onStateChanged;
    void delegate(double, double) onTimeUpdated;
    void delegate(RepeatMode) onRepeatChanged;
    void delegate(bool) onShuffleChanged;
    void delegate(string) onError;
    void delegate(string, string) onAuthPrompt;
    void delegate(bool) onAuthChanged;
    void delegate(string) onAuthError;
    void delegate() onRaiseRequested;
    void delegate() onQuitRequested;

    this(
        InnerTubeClient client = null,
        StreamResolver resolver = null,
        MpvPlayer player = null,
        PlaybackQueue queue = null,
        MprisService mpris = null,
        bool enableMpris = true,
        AuthSession session = null,
        DeviceFlow deviceFlow = null
    ) {
        _deviceFlow = deviceFlow !is null ? deviceFlow : new DeviceFlow();
        _session = session !is null ? session : new AuthSession(new SessionStore(), _deviceFlow);
        _client = client !is null ? client : new InnerTubeClient(null, &authorizationHeader);
        _resolver = resolver !is null ? resolver : new StreamResolver();
        _player = player !is null ? player : new MpvPlayer();
        _queue = queue !is null ? queue : new PlaybackQueue();
        _enableMpris = enableMpris;
        _mpris = mpris !is null ? mpris : (enableMpris ? buildMpris() : null);
        _genMutex = new Mutex();

        wirePlayerEvents();
    }

    @property PlaybackQueue queue() {
        return _queue;
    }

    @property MpvPlayer player() {
        return _player;
    }

    @property InnerTubeClient client() {
        return _client;
    }

    @property StreamResolver resolver() {
        return _resolver;
    }

    @property MprisService mpris() {
        return _mpris;
    }

    void start() {
        if (_enableMpris && _mpris !is null)
            _mpris.start();
    }

    string authWarning() {
        return _session.warning;
    }

    AccountState accountState() {
        if (_session.signedIn())
            return AccountState.signedIn;
        synchronized (_genMutex) {
            if (_signingIn)
                return AccountState.waiting;
        }
        return AccountState.signedOut;
    }

    void startSignIn() {
        if (_session.signedIn())
            return;
        synchronized (_genMutex) {
            if (_signingIn)
                return;
            _signingIn = true;
            _authCancel = false;
        }

        spawnWorker(&runSignIn);
    }

    void cancelSignIn() {
        synchronized (_genMutex) {
            _authCancel = true;
            _signingIn = false;
        }
    }

    void openSignInPage(string url) {
        if (_deviceFlow !is null)
            _deviceFlow.openBrowser(url);
    }

    void signOut() {
        cancelSignIn();
        _session.clear();
        if (onAuthChanged !is null)
            onAuthChanged(false);
    }

    void shutdown() {
        if (_mpris !is null)
            _mpris.stop();
        _player.shutdown();
    }

    void loadPlaylistsAsync() {
        if (!_session.signedIn()) {
            if (onPlaylists !is null)
                onPlaylists([]);
            if (onError !is null)
                onError("Sign in to see your playlists.");
            return;
        }

        spawnWorker(() {
            try {
                auto list = _client.libraryPlaylists();
                if (onPlaylists !is null)
                    onPlaylists(list);
            } catch (Exception e) {
                if (onError !is null)
                    onError("Couldn't load playlists: " ~ e.msg);
            }
        });
    }

    void openPlaylistAsync(Playlist playlist) {
        ulong browseGen;
        synchronized (_genMutex) {
            _browseGeneration++;
            browseGen = _browseGeneration;
        }

        spawnWorker(() {
            try {
                bool emittedFirst = false;
                auto tracks = _client.playlistTracks(playlist.id, (Track[] batch) {
                    if (emittedFirst || batch.length == 0 || !isCurrentBrowse(browseGen))
                        return;
                    emittedFirst = true;
                    if (onPlaylistTracks !is null)
                        onPlaylistTracks(playlist, batch);
                });
                if (!isCurrentBrowse(browseGen))
                    return;
                if (onPlaylistTracks !is null)
                    onPlaylistTracks(playlist, tracks);
            } catch (Exception e) {
                if (isCurrentBrowse(browseGen) && onError !is null)
                    onError("Couldn't open that playlist: " ~ e.msg);
            }
        });
    }

    void playPlaylistAsync(Playlist playlist) {
        ulong browseGen;
        synchronized (_genMutex) {
            _browseGeneration++;
            browseGen = _browseGeneration;
        }

        spawnWorker(() {
            try {
                bool started = false;
                auto tracks = _client.playlistTracks(playlist.id, (Track[] batch) {
                    if (batch.length == 0 || !isCurrentBrowse(browseGen))
                        return;
                    if (!started) {
                        started = true;
                        _queue.replaceAll(batch, 0);
                        if (onQueueChanged !is null)
                            onQueueChanged(_queue.tracks(), _queue.currentIndex());
                        if (onPlaylistTracks !is null)
                            onPlaylistTracks(playlist, batch);
                        playCurrentAsync();
                    } else {
                        foreach (t; batch)
                            _queue.append(t);
                    }
                });
                if (!isCurrentBrowse(browseGen))
                    return;
                if (tracks.length == 0) {
                    if (onError !is null)
                        onError("That playlist has no playable songs.");
                    return;
                }

                if (!started) {
                    _queue.replaceAll(tracks, 0);
                    if (onQueueChanged !is null)
                        onQueueChanged(_queue.tracks(), _queue.currentIndex());
                    playCurrentAsync();
                } else if (onQueueChanged !is null) {
                    onQueueChanged(_queue.tracks(), _queue.currentIndex());
                }
                if (onPlaylistTracks !is null)
                    onPlaylistTracks(playlist, tracks);
            } catch (Exception e) {
                if (isCurrentBrowse(browseGen) && onError !is null)
                    onError("Couldn't play that playlist: " ~ e.msg);
            }
        });
    }

    void searchAsync(string query, bool songsOnly = false) {
        spawnWorker(() {
            try {
                auto playlistId = InnerTubeClient.extractPlaylistId(query);
                if (playlistId.length > 0) {
                    auto tracks = _client.playlistTracks(playlistId);
                    if (onPlaylistTracks !is null)
                        onPlaylistTracks(Playlist(playlistId, "Playlist"), tracks);
                    return;
                }

                auto tracks = _client.search(query, songsOnly);
                if (onSearchResults !is null)
                    onSearchResults(tracks);
            } catch (Exception e) {
                if (onError !is null)
                    onError("Search failed: " ~ e.msg);
            }
        });
    }

    void playTracks(const(Track)[] tracks, ptrdiff_t startIndex = 0) {
        if (tracks.length == 0)
            return;

        _queue.replaceAll(tracks, startIndex);
        if (onQueueChanged !is null)
            onQueueChanged(_queue.tracks(), _queue.currentIndex());
        playCurrentAsync();
    }

    void playTrack(Track track) {
        _queue.replaceAndPlay(track);
        if (onQueueChanged !is null)
            onQueueChanged(_queue.tracks(), _queue.currentIndex());
        playCurrentAsync();
    }

    void enqueueTrack(Track track) {
        bool wasEmpty = _queue.empty();
        _queue.append(track);
        if (onQueueChanged !is null)
            onQueueChanged(_queue.tracks(), _queue.currentIndex());
        if (wasEmpty)
            playCurrentAsync();
    }

    void playQueueIndex(ptrdiff_t index) {
        Track t;
        if (!_queue.playAt(index, t))
            return;
        if (onQueueChanged !is null)
            onQueueChanged(_queue.tracks(), _queue.currentIndex());
        playCurrentAsync();
    }

    void removeQueueIndex(ptrdiff_t index) {
        auto oldIndex = _queue.currentIndex();
        Track removed;
        if (!_queue.removeAt(index, removed))
            return;

        if (onQueueChanged !is null)
            onQueueChanged(_queue.tracks(), _queue.currentIndex());

        if (_queue.empty()) {
            _player.stop();
            syncMpris(PlaybackState.stopped, null);
        } else if (index == oldIndex && _player.state != PlaybackState.stopped) {
            playCurrentAsync();
        }
    }

    void nextTrack(bool manual = true) {
        Track t;
        if (_queue.nextTrack(manual, t)) {
            if (onQueueChanged !is null)
                onQueueChanged(_queue.tracks(), _queue.currentIndex());
            playCurrentAsync();
        } else {
            _player.stop();
            syncMpris(PlaybackState.stopped, null);
        }
    }

    void previousTrack() {
        Track t;
        if (!_queue.previousTrack(t))
            return;
        if (onQueueChanged !is null)
            onQueueChanged(_queue.tracks(), _queue.currentIndex());
        playCurrentAsync();
    }

    void togglePause() {
        if (_player.state == PlaybackState.stopped && _queue.hasCurrentTrack())
            playCurrentAsync();
        else
            _player.togglePause();
    }

    void pause() {
        _player.pause();
    }

    void resume() {
        _player.resume();
    }

    void stop() {
        _player.stop();
        Track cur;
        auto hasCur = _queue.currentTrack(cur);
        syncMpris(PlaybackState.stopped, hasCur ? &cur : null);
    }

    void seek(double secondsPos) {
        _player.seek(secondsPos);
    }

    void seekRelative(double offsetSeconds) {
        auto target = _player.position + offsetSeconds;
        if (target < 0.0)
            target = 0.0;
        _player.seek(target);
    }

    void setVolume(double percent) {
        _player.setVolume(percent);
        Track cur;
        auto hasCur = _queue.currentTrack(cur);
        syncMpris(_player.state, hasCur ? &cur : null);
    }

    void clearQueue() {
        _queue.clear();
        _player.stop();
        if (onQueueChanged !is null)
            onQueueChanged(_queue.tracks(), _queue.currentIndex());
        syncMpris(PlaybackState.stopped, null);
    }

    RepeatMode cycleRepeatMode() {
        auto mode = _queue.cycleRepeatMode();
        if (onRepeatChanged !is null)
            onRepeatChanged(mode);
        return mode;
    }

    bool shuffleEnabled() {
        return _queue.shuffle();
    }

    bool toggleShuffle() {
        auto enabled = _queue.toggleShuffle();
        if (onQueueChanged !is null)
            onQueueChanged(_queue.tracks(), _queue.currentIndex());
        if (onShuffleChanged !is null)
            onShuffleChanged(enabled);
        return enabled;
    }

    private MprisService buildMpris() {
        auto svc = new MprisService();
        svc.onPlayPause = () => togglePause();
        svc.onPlay = () => resume();
        svc.onPause = () => pause();
        svc.onNext = () => nextTrack(true);
        svc.onPrevious = () => previousTrack();
        svc.onStop = () => stop();
        svc.onQuit = () {
            if (onQuitRequested !is null)
                onQuitRequested();
            else
                stop();
        };
        svc.onRaise = () {
            if (onRaiseRequested !is null)
                onRaiseRequested();
        };
        svc.onVolume = (double pct) => setVolume(pct);
        svc.onSeek = (double offset) => seekRelative(offset);
        svc.onSetPosition = (double pos) => seek(pos);
        return svc;
    }

    private void wirePlayerEvents() {
        _player.onStateChange = (PlaybackState state) {
            Track cur;
            auto hasCur = _queue.currentTrack(cur);
            if (onStateChanged !is null)
                onStateChanged(state, hasCur ? &cur : null);
            syncMpris(state, hasCur ? &cur : null);
        };

        _player.onTimeUpdate = (double pos, double dur) {
            if (pos > 0.2) {
                synchronized (_genMutex) {
                    _hasStartedAudio = true;
                }
            }
            if (onTimeUpdated !is null)
                onTimeUpdated(pos, dur);
            if (_enableMpris && _mpris !is null)
                _mpris.updatePosition(pos);
        };

        _player.onTrackEnd = () {
            nextTrack(false);
        };

        _player.onError = (string msg) {
            if (tryRecoverPlaybackError())
                return;
            if (onError !is null)
                onError(msg);
        };
    }

    private bool isCurrentBrowse(ulong gen) {
        synchronized (_genMutex) {
            return gen == _browseGeneration;
        }
    }

    private bool isCurrentPlay(ulong gen) {
        synchronized (_genMutex) {
            return gen == _playGeneration;
        }
    }

    private void playCurrentAsync() {
        Track track;
        if (!_queue.currentTrack(track))
            return;

        ulong gen;
        Track effectiveTrack = track;
        bool replacedFromCache = false;
        synchronized (_genMutex) {
            _playGeneration++;
            gen = _playGeneration;
            if (auto cached = track.id in _fallbackCache) {
                effectiveTrack = *cached;
                replacedFromCache = true;
            }
            _activeTrack = effectiveTrack;
            _pendingOriginal = effectiveTrack;
            _pendingFallbacks.length = 0;
            _hasStartedAudio = false;
            _fallbackAttempted = replacedFromCache;
        }

        if (replacedFromCache) {
            _queue.replaceTrackById(track.id, effectiveTrack);
            if (onQueueChanged !is null)
                onQueueChanged(_queue.tracks(), _queue.currentIndex());
        }

        if (onLoading !is null)
            onLoading(effectiveTrack);

        spawnWorker(() {
            loadTrackForGeneration(gen, effectiveTrack, !replacedFromCache);
        });
    }

    private void loadTrackForGeneration(ulong gen, Track track, bool allowFallback) {
        try {
            auto streamUrl = _resolver.resolve(track);
            if (!isCurrentPlay(gen))
                return;

            _player.loadUrl(streamUrl);
            if (!isCurrentPlay(gen))
                return;
            if (onTrackStarted !is null)
                onTrackStarted(track);
            syncMpris(PlaybackState.playing, &track);
        } catch (ResolutionException e) {
            if (!isCurrentPlay(gen))
                return;
            if (allowFallback && tryPlayFallbackSync(gen, track))
                return;
            if (isCurrentPlay(gen) && onError !is null)
                onError("Playback failed: " ~ e.msg);
        } catch (Exception e) {
            if (isCurrentPlay(gen) && onError !is null)
                onError("Playback failed: " ~ e.msg);
        }
    }

    private bool tryRecoverPlaybackError() {
        ulong gen;
        Track origTrack;
        Track nextCandidate;
        bool useQueuedFallback = false;
        bool needSearch = false;

        synchronized (_genMutex) {
            if (_playGeneration == 0 || _hasStartedAudio)
                return false;
            gen = _playGeneration;
            if (!_fallbackAttempted && _activeTrack.id.length > 0 && _activeTrack.title.length > 0) {
                _fallbackAttempted = true;
                _pendingOriginal = _activeTrack;
                origTrack = _activeTrack;
                needSearch = true;
            } else if (_pendingFallbacks.length > 0) {
                nextCandidate = _pendingFallbacks[0];
                _pendingFallbacks = _pendingFallbacks[1 .. $];
                origTrack = _pendingOriginal;
                useQueuedFallback = true;
            } else {
                return false;
            }
        }

        if (needSearch) {
            if (onLoading !is null)
                onLoading(origTrack);
            spawnWorker(() {
                if (!tryPlayFallbackSync(gen, origTrack) && isCurrentPlay(gen) && onError !is null)
                    onError("Playback failed: " ~ origTrack.title ~ " is unavailable");
            });
            return true;
        }

        if (useQueuedFallback) {
            if (onLoading !is null)
                onLoading(nextCandidate);
            spawnWorker(() {
                applyFallbackCandidate(gen, origTrack, nextCandidate);
            });
            return true;
        }

        return false;
    }

    private bool tryPlayFallbackSync(ulong gen, Track origTrack) {
        auto candidates = findFallbackCandidates(origTrack);
        if (candidates.length == 0 || !isCurrentPlay(gen))
            return false;

        foreach (i, candidate; candidates) {
            if (!isCurrentPlay(gen))
                return false;
            try {
                auto streamUrl = _resolver.resolve(candidate);
                if (!isCurrentPlay(gen))
                    return false;

                synchronized (_genMutex) {
                    if (gen != _playGeneration)
                        return false;
                    _pendingFallbacks = candidates[i + 1 .. $].dup;
                    _activeTrack = candidate;
                    _fallbackCache[origTrack.id] = candidate;
                }

                if (_queue.replaceTrackById(origTrack.id, candidate) && onQueueChanged !is null)
                    onQueueChanged(_queue.tracks(), _queue.currentIndex());

                _player.loadUrl(streamUrl);
                if (!isCurrentPlay(gen))
                    return false;
                if (onTrackStarted !is null)
                    onTrackStarted(candidate);
                syncMpris(PlaybackState.playing, &candidate);
                return true;
            } catch (ResolutionException) {
                continue;
            }
        }
        return false;
    }

    private void applyFallbackCandidate(ulong gen, Track origTrack, Track candidate) {
        if (!isCurrentPlay(gen))
            return;
        try {
            auto streamUrl = _resolver.resolve(candidate);
            if (!isCurrentPlay(gen))
                return;

            string replaceId;
            synchronized (_genMutex) {
                if (gen != _playGeneration)
                    return;
                replaceId = _activeTrack.id;
                _activeTrack = candidate;
                _fallbackCache[origTrack.id] = candidate;
            }

            if (_queue.replaceTrackById(replaceId, candidate) && onQueueChanged !is null)
                onQueueChanged(_queue.tracks(), _queue.currentIndex());

            _player.loadUrl(streamUrl);
            if (!isCurrentPlay(gen))
                return;
            if (onTrackStarted !is null)
                onTrackStarted(candidate);
            syncMpris(PlaybackState.playing, &candidate);
        } catch (Exception e) {
            if (isCurrentPlay(gen) && onError !is null)
                onError("Playback failed: " ~ e.msg);
        }
    }

    private Track[] findFallbackCandidates(const Track orig) {
        auto query = buildFallbackQuery(orig);
        if (query.length == 0)
            return [];

        Track[] results;
        try {
            results = _client.search(query, true);
        } catch (Exception) {
            results = [];
        }

        auto ranked = rankFallbackCandidates(orig, results);
        if (ranked.length == 0) {
            try {
                results = _client.search(query, false);
            } catch (Exception) {
                results = [];
            }
            ranked = rankFallbackCandidates(orig, results);
        }

        if (ranked.length > 3)
            ranked = ranked[0 .. 3];
        return ranked;
    }

    package static string buildFallbackQuery(const Track orig) {
        auto title = orig.title.strip;
        if (title.length == 0)
            return "";
        auto artist = orig.artist.strip;
        if (artist.length > 0 && artist.toLower() != "unknown artist")
            return title ~ " " ~ artist;
        return title;
    }

    package static Track[] rankFallbackCandidates(const Track orig, const(Track)[] candidates) {
        struct Scored {
            Track track;
            int score;
            size_t order;
        }

        static string compactAlphaNum(string text) {
            char[] buf;
            foreach (char c; text.toLower()) {
                if (isAlphaNum(c))
                    buf ~= c;
            }
            return cast(string) buf;
        }

        auto origTitle = compactAlphaNum(orig.title);
        auto origArtist = compactAlphaNum(orig.artist);
        bool hasOrigArtist = origArtist.length > 0 && origArtist != "unknownartist";
        auto lowerOrig = orig.title.toLower();

        static immutable string[] altTags = [
            "live", "cover", "karaoke", "instrumental", "nightcore", "slowed", "reverb"
        ];

        Scored[] list;
        foreach (idx, cand; candidates) {
            if (cand.id.length == 0 || cand.id == orig.id)
                continue;

            int score = 0;
            auto candTitle = compactAlphaNum(cand.title);
            auto candArtist = compactAlphaNum(cand.artist);

            if (origTitle.length > 0) {
                if (candTitle == origTitle)
                    score += 100;
                else if (candTitle.indexOf(origTitle) >= 0 || origTitle.indexOf(candTitle) >= 0)
                    score += 70;
            }

            if (hasOrigArtist && candArtist.length > 0) {
                if (candArtist == origArtist)
                    score += 80;
                else if (candArtist.indexOf(origArtist) >= 0 || origArtist.indexOf(candArtist) >= 0)
                    score += 55;
            }

            if (orig.durationSeconds > 0 && cand.durationSeconds > 0) {
                auto diff = abs(orig.durationSeconds - cand.durationSeconds);
                if (diff <= 3)
                    score += 50;
                else if (diff <= 10)
                    score += 25;
                else if (diff > 60)
                    score -= 40;
            }

            auto lowerCand = cand.title.toLower();
            foreach (tag; altTags) {
                if (lowerCand.indexOf(tag) >= 0 && lowerOrig.indexOf(tag) < 0)
                    score -= 50;
            }

            list ~= Scored(cand, score, idx);
        }

        sort!((a, b) => a.score != b.score ? a.score > b.score : a.order < b.order)(list);

        Track[] outTracks;
        outTracks.reserve(list.length);
        foreach (item; list)
            outTracks ~= item.track;
        return outTracks;
    }

    private void syncMpris(PlaybackState state, const(Track)* track) {
        if (!_enableMpris || _mpris is null)
            return;
        _mpris.updatePlayback(state, track, _player.volume / 100.0, _player.position);
    }

    private string authorizationHeader() {
        try {
            return _session.authorizationHeader();
        } catch (AuthException e) {
            if (onAuthChanged !is null)
                onAuthChanged(false);
            if (onError !is null)
                onError(e.msg);
            return "";
        }
    }

    private bool authCancelled() {
        synchronized (_genMutex) {
            return _authCancel;
        }
    }

    private void runSignIn() {
        scope (exit) {
            synchronized (_genMutex) {
                _signingIn = false;
            }
        }

        try {
            auto prompt = _deviceFlow.start();
            if (authCancelled())
                return;

            if (onAuthPrompt !is null)
                onAuthPrompt(prompt.userCode, prompt.verificationUrl);

            auto deadline = MonoTime.currTime + seconds(prompt.expiresIn);
            auto interval = prompt.interval;

            while (MonoTime.currTime < deadline) {
                if (authCancelled())
                    return;

                auto res = _deviceFlow.poll(prompt);
                final switch (res.outcome) {
                    case PollOutcome.pending:
                        if (!interruptibleSleep(interval))
                            return;
                        break;
                    case PollOutcome.slowDown:
                        interval += 5;
                        if (!interruptibleSleep(interval))
                            return;
                        break;
                    case PollOutcome.success:
                        if (authCancelled())
                            return;
                        _session.storeToken(res.token);
                        if (onAuthChanged !is null)
                            onAuthChanged(true);
                        return;
                }
            }

            if (!authCancelled() && onAuthError !is null)
                onAuthError("That sign-in code expired. Try again.");
        } catch (AuthException e) {
            if (!authCancelled() && onAuthError !is null)
                onAuthError(e.msg);
        } catch (Exception) {
            if (!authCancelled() && onAuthError !is null)
                onAuthError("Could not reach Google to sign in.");
        }
    }

    private bool interruptibleSleep(long secondsCount) {
        auto finish = MonoTime.currTime + seconds(secondsCount);
        while (true) {
            if (authCancelled())
                return false;
            auto remaining = finish - MonoTime.currTime;
            if (remaining <= seconds(0))
                return true;
            auto step = remaining < msecs(200) ? remaining : msecs(200);
            Thread.sleep(step);
        }
    }

    private static void spawnWorker(void delegate() fn) {
        auto t = new Thread(fn);
        t.isDaemon = true;
        t.start();
    }
}
