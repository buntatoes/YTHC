module ytdc.mpris;

import std.algorithm : clamp;
import std.ascii : isAlphaNum;
import std.conv : to;
import std.string : toStringz;
import ytdc.models : PlaybackState, Track;

private extern (C) {
    struct YtdcMpris;

    struct YtdcMprisCallbacks {
        void function(void* userdata) on_play_pause;
        void function(void* userdata) on_play;
        void function(void* userdata) on_pause;
        void function(void* userdata) on_next;
        void function(void* userdata) on_previous;
        void function(void* userdata) on_stop;
        void function(void* userdata) on_quit;
        void function(void* userdata) on_raise;
        void function(double volume, void* userdata) on_set_volume;
        void function(long offset_us, void* userdata) on_seek;
        void function(long pos_us, void* userdata) on_set_position;
        void* userdata;
    }

    YtdcMpris* ytdc_mpris_new(const(YtdcMprisCallbacks)* callbacks);
    int ytdc_mpris_start(YtdcMpris* m);
    void ytdc_mpris_update(
        YtdcMpris* m,
        const(char)* status,
        double volume,
        long position_us,
        const(char)* track_id,
        const(char)* title,
        const(char)* artist,
        const(char)* album,
        const(char)* url,
        const(char)* art_url,
        long length_us
    );
    void ytdc_mpris_update_position(YtdcMpris* m, long position_us);
    void ytdc_mpris_stop(YtdcMpris* m);
    void ytdc_mpris_free(YtdcMpris* m);
}

/// Publishes MPRIS2 MediaPlayer2 interfaces on the session D-Bus for Wayland bars and playerctl.
final class MprisService {
    void delegate() onPlayPause;
    void delegate() onPlay;
    void delegate() onPause;
    void delegate() onNext;
    void delegate() onPrevious;
    void delegate() onStop;
    void delegate() onQuit;
    void delegate() onRaise;
    void delegate(double percent) onVolume;
    void delegate(double offsetSeconds) onSeek;
    void delegate(double positionSeconds) onSetPosition;

    private YtdcMpris* _handle;
    private bool _started = false;

    this() {
        YtdcMprisCallbacks cbs;
        cbs.on_play_pause = &cbPlayPause;
        cbs.on_play = &cbPlay;
        cbs.on_pause = &cbPause;
        cbs.on_next = &cbNext;
        cbs.on_previous = &cbPrevious;
        cbs.on_stop = &cbStop;
        cbs.on_quit = &cbQuit;
        cbs.on_raise = &cbRaise;
        cbs.on_set_volume = &cbSetVolume;
        cbs.on_seek = &cbSeek;
        cbs.on_set_position = &cbSetPosition;
        cbs.userdata = cast(void*) this;
        _handle = ytdc_mpris_new(&cbs);
    }

    ~this() {
        if (_handle !is null) {
            ytdc_mpris_free(_handle);
            _handle = null;
        }
    }

    bool start() {
        if (_started || _handle is null)
            return _started;
        _started = ytdc_mpris_start(_handle) != 0;
        return _started;
    }

    void updatePlayback(PlaybackState state, const(Track)* track, double volume, double positionSeconds = 0.0) {
        if (!_started || _handle is null)
            return;

        string status;
        final switch (state) {
            case PlaybackState.playing:
                status = "Playing";
                break;
            case PlaybackState.paused:
                status = "Paused";
                break;
            case PlaybackState.loading:
            case PlaybackState.stopped:
                status = "Stopped";
                break;
        }

        double clampedVol = clamp(volume, 0.0, 1.0);
        long posUs = positionSeconds > 0.0 ? cast(long)(positionSeconds * 1_000_000.0) : 0;

        if (track is null || track.id.length == 0) {
            ytdc_mpris_update(
                _handle,
                status.toStringz,
                clampedVol,
                posUs,
                "".toStringz,
                "".toStringz,
                "".toStringz,
                "".toStringz,
                "".toStringz,
                "".toStringz,
                0
            );
            return;
        }

        auto objectPath = "/org/ytdc/Track/" ~ sanitizeObjectId(track.id);
        long lengthUs = track.durationSeconds > 0 ? track.durationSeconds * 1_000_000L : 0;

        ytdc_mpris_update(
            _handle,
            status.toStringz,
            clampedVol,
            posUs,
            objectPath.toStringz,
            track.title.toStringz,
            track.artist.toStringz,
            track.album.toStringz,
            track.watchUrl.toStringz,
            track.thumbnailUrl.toStringz,
            lengthUs
        );
    }

    void updatePosition(double positionSeconds) {
        if (!_started || _handle is null)
            return;
        long posUs = positionSeconds > 0.0 ? cast(long)(positionSeconds * 1_000_000.0) : 0;
        ytdc_mpris_update_position(_handle, posUs);
    }

    void stop() {
        if (_handle !is null)
            ytdc_mpris_stop(_handle);
        _started = false;
    }

    static string sanitizeObjectId(string id) {
        char[] outChars;
        outChars.reserve(id.length);
        foreach (char c; id)
            outChars ~= (isAlphaNum(c) || c == '_') ? c : '_';
        return outChars.length > 0 ? cast(string) outChars.idup : "track";
    }

    private extern (C) static void cbPlayPause(void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onPlayPause !is null)
            self.onPlayPause();
    }

    private extern (C) static void cbPlay(void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onPlay !is null)
            self.onPlay();
    }

    private extern (C) static void cbPause(void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onPause !is null)
            self.onPause();
    }

    private extern (C) static void cbNext(void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onNext !is null)
            self.onNext();
    }

    private extern (C) static void cbPrevious(void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onPrevious !is null)
            self.onPrevious();
    }

    private extern (C) static void cbStop(void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onStop !is null)
            self.onStop();
    }

    private extern (C) static void cbQuit(void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onQuit !is null)
            self.onQuit();
    }

    private extern (C) static void cbRaise(void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onRaise !is null)
            self.onRaise();
    }

    private extern (C) static void cbSetVolume(double vol, void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onVolume !is null)
            self.onVolume(vol * 100.0);
    }

    private extern (C) static void cbSeek(long offsetUs, void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onSeek !is null)
            self.onSeek(cast(double) offsetUs / 1_000_000.0);
    }

    private extern (C) static void cbSetPosition(long posUs, void* ud) {
        auto self = cast(MprisService) ud;
        if (self !is null && self.onSetPosition !is null)
            self.onSetPosition(cast(double) posUs / 1_000_000.0);
    }
}
