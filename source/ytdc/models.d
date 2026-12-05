module ytdc.models;

import std.format : format;
import std.string : strip;

/// Playback transport state shared across mpv, controller, UI, and MPRIS2.
enum PlaybackState {
    stopped,
    loading,
    playing,
    paused,
}

/// Queue repeat behavior.
enum RepeatMode {
    none,
    all,
    one,
}

/// Playable YouTube Music track metadata.
struct Track {
    string id;
    string title;
    string artist = "Unknown Artist";
    string album;
    long durationSeconds = -1;
    string thumbnailUrl;

    this(
        string id,
        string title,
        string artist = "Unknown Artist",
        string album = "",
        long durationSeconds = -1,
        string thumbnailUrl = ""
    ) {
        this.id = id.strip;
        this.title = title.strip;
        this.artist = artist.strip.length > 0 ? artist.strip : "Unknown Artist";
        this.album = album.strip;
        this.durationSeconds = durationSeconds;
        this.thumbnailUrl = thumbnailUrl.strip;
    }

    @property string watchUrl() const {
        return "https://music.youtube.com/watch?v=" ~ id;
    }

    @property string formattedDuration() const {
        return formatDuration(durationSeconds);
    }
}

/// Library playlist metadata returned by YouTube Music InnerTube browse.
struct Playlist {
    string id;
    string title;
    long count = -1;
    string author;

    this(string id, string title, long count = -1, string author = "") {
        this.id = id.strip;
        this.title = title.strip;
        this.count = count;
        this.author = author.strip;
    }
}

/// Formats seconds as M:SS or H:MM:SS, or "--:--" when unknown.
string formatDuration(long totalSeconds) {
    if (totalSeconds <= 0)
        return "--:--";

    const long hours = totalSeconds / 3600;
    const long minutes = (totalSeconds % 3600) / 60;
    const long seconds = totalSeconds % 60;

    if (hours > 0)
        return format("%d:%02d:%02d", hours, minutes, seconds);
    return format("%d:%02d", minutes, seconds);
}
