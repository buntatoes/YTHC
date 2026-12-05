module ytdc.controller;

import core.sync.mutex : Mutex;
import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import ytdc.auth : AuthException, AuthSession, DeviceFlow, PollOutcome, SessionStore;
import ytdc.innertube : InnerTubeClient;
import ytdc.models : PlaybackState, Playlist, RepeatMode, Track;
import ytdc.mpris : MprisService;
import ytdc.mpv_player : MpvPlayer;
import ytdc.queue : PlaybackQueue;
import ytdc.stream_resolver : StreamResolver;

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

    void delegate(Track[]) onSearchResults;
    void delegate(Playlist[]) onPlaylists;
    void delegate(Playlist, Track[]) onPlaylistTracks;
    void delegate(Track[], ptrdiff_t) onQueueChanged;
    void delegate(Track) onLoading;
    void delegate(Track) onTrackStarted;
    void delegate(PlaybackState, const(Track)*) onStateChanged;
    void delegate(double, double) onTimeUpdated;
    void delegate(RepeatMode) onRepeatChanged;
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

    void playTracks(const(Track)[] tracks) {
        if (tracks.length == 0)
            return;

        _queue.replaceAll(tracks, 0);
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
            if (onTimeUpdated !is null)
                onTimeUpdated(pos, dur);
            if (_enableMpris && _mpris !is null)
                _mpris.updatePosition(pos);
        };

        _player.onTrackEnd = () {
            nextTrack(false);
        };

        _player.onError = (string msg) {
            if (onError !is null)
                onError(msg);
        };
    }

    private bool isCurrentBrowse(ulong gen) {
        synchronized (_genMutex) {
            return gen == _browseGeneration;
        }
    }

    private void playCurrentAsync() {
        Track track;
        if (!_queue.currentTrack(track))
            return;

        ulong gen;
        synchronized (_genMutex) {
            _playGeneration++;
            gen = _playGeneration;
        }

        if (onLoading !is null)
            onLoading(track);

        spawnWorker(() {
            try {
                auto streamUrl = _resolver.resolve(track);
                bool isLatest;
                synchronized (_genMutex) {
                    isLatest = (gen == _playGeneration);
                }
                if (!isLatest)
                    return;

                _player.loadUrl(streamUrl);
                if (onTrackStarted !is null)
                    onTrackStarted(track);
                syncMpris(PlaybackState.playing, &track);
            } catch (Exception e) {
                bool isLatest;
                synchronized (_genMutex) {
                    isLatest = (gen == _playGeneration);
                }
                if (isLatest && onError !is null)
                    onError("Playback failed: " ~ e.msg);
            }
        });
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
