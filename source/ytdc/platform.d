module ytdc.platform;

import core.thread : Thread;
import core.time : msecs;
import std.algorithm : clamp, startsWith;
import std.ascii : isHexDigit;
import std.conv : to;
import std.file : exists, readText;
import std.format : format;
import std.json : JSONException, JSONType, parseJSON;
import std.path : buildPath;
import std.process : environment, execute;
import std.socket : AddressFamily, Socket, SocketType, UnixAddress;
import std.string : indexOf, split, splitLines, strip, toLower;

/// Wayland app_id / GTK application ID and PipeWire client name.
enum string APP_ID = "org.ytdc.Player";
enum string APP_NAME = "YTDC";
enum string BINARY_NAME = "ytdc";
enum string APP_VERSION = "0.1.1";
enum string AUDIO_CLIENT_NAME = APP_ID;

/// Ensures GTK selects the native Wayland backend when running under Wayland
/// (Hyprland, GNOME Wayland, KDE Plasma Wayland) while respecting explicit overrides.
bool preferWayland() {
    auto waylandDisplay = environment.get("WAYLAND_DISPLAY", "");
    auto gdkBackend = environment.get("GDK_BACKEND", "");
    if (waylandDisplay.length == 0 || gdkBackend.length > 0)
        return false;

    environment["GDK_BACKEND"] = "wayland";
    return true;
}

/// Returns the XDG config directory for ytdc.
string configDir() {
    auto xdg = environment.get("XDG_CONFIG_HOME", "");
    if (xdg.length > 0)
        return buildPath(xdg, BINARY_NAME);

    auto home = environment.get("HOME", "");
    if (home.length > 0)
        return buildPath(home, ".config", BINARY_NAME);

    return buildPath("/tmp", BINARY_NAME);
}

/// Returns the Omarchy state `current/` directory.
string omarchyCurrentDir() {
    auto stateHome = environment.get("XDG_STATE_HOME", "");
    if (stateHome.length == 0) {
        auto home = environment.get("HOME", "");
        if (home.length > 0)
            stateHome = buildPath(home, ".local", "state");
    }
    return stateHome.length > 0 ? buildPath(stateHome, "omarchy", "current") : "";
}

/// Returns the Omarchy active theme directory.
string omarchyThemeDir() {
    auto cur = omarchyCurrentDir();
    return cur.length > 0 ? buildPath(cur, "theme") : "";
}

/// Returns the mpv command line arguments for audio-only PipeWire playback with JSON IPC.
string[] mpvCommand(string socketPath) {
    return [
        "mpv",
        "--no-config",
        "--no-video",
        "--force-window=no",
        "--idle=yes",
        "--really-quiet",
        "--no-terminal",
        "--audio-display=no",
        "--ytdl=yes",
        "--ytdl-format=234/233/bestaudio[protocol=m3u8_native]/bestaudio/best",
        "--ytdl-raw-options=no-playlist=",
        "--script-opts=ytdl_hook-all_formats=no",
        "--ao=pipewire,pulse,alsa",
        "--audio-client-name=" ~ AUDIO_CLIENT_NAME,
        "--input-ipc-server=" ~ socketPath,
    ];
}

/// Environment overrides merged into the spawned mpv child process for PipeWire metadata.
string[string] mpvEnvironment() {
    return [
        "PULSE_PROP_application.name": AUDIO_CLIENT_NAME,
        "PULSE_PROP_application.icon_name": BINARY_NAME,
        "PULSE_PROP_media.role": "music",
    ];
}

/// Desktop theme palette resolved from Omarchy, KDE Plasma, GNOME/XDG Portal, or dark/light fallback.
struct ThemeColors {
    string background = "#121216";
    string surface = "#191920";
    string darkerBackground = "#0c0c10";
    string border = "#2a2a34";
    string foreground = "#f3f4f6";
    string muted = "#a1a1aa";
    string accent = "#f43f5e";
    string accentSecondary = "#38bdf8";
    string accentForeground = "#ffffff";
    bool light = false;
    int cornerRadius = 10;
}

/// Computes a readable foreground color ("#111111" or "#ffffff") for text/icons on an accent background.
string computeAccentForeground(string hexColor) {
    if (hexColor.length != 7 || hexColor[0] != '#')
        return "#ffffff";
    try {
        double r = to!int(hexColor[1 .. 3], 16) / 255.0;
        double g = to!int(hexColor[3 .. 5], 16) / 255.0;
        double b = to!int(hexColor[5 .. 7], 16) / 255.0;
        double luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        return luminance > 0.54 ? "#111111" : "#ffffff";
    } catch (Exception) {
        return "#ffffff";
    }
}

/// Formats normalized RGB [0..1] components as "#rrggbb".
string rgbToHex(double r, double g, double b) {
    int ri = cast(int)(clamp(r, 0.0, 1.0) * 255.0 + 0.5);
    int gi = cast(int)(clamp(g, 0.0, 1.0) * 255.0 + 0.5);
    int bi = cast(int)(clamp(b, 0.0, 1.0) * 255.0 + 0.5);
    return format("#%02x%02x%02x", ri, gi, bi);
}

/// Queries Hyprland's decoration:rounding option if running under Hyprland.
/// Returns -1 when not running under Hyprland or if hyprctl is unavailable.
int queryHyprlandRounding() {
    if (environment.get("HYPRLAND_INSTANCE_SIGNATURE", "").length == 0)
        return -1;
    try {
        auto res = execute(["hyprctl", "-j", "getoption", "decoration:rounding"]);
        if (res.status != 0)
            return -1;
        auto data = parseJSON(res.output);
        if (data.type == JSONType.object) {
            if (auto p = "int" in data) {
                if (p.type == JSONType.integer)
                    return cast(int) clamp(p.integer, 0, 16);
                if (p.type == JSONType.uinteger)
                    return cast(int) clamp(cast(long) p.uinteger, 0, 16);
            }
        }
    } catch (Exception) {
    }
    return -1;
}

/// Watches Hyprland's event socket (.socket2.sock) for `configreloaded` events without polling.
final class HyprlandEventWatcher {
    private Thread _thread;
    private bool _running = false;
    private void delegate() _onReload;

    this(void delegate() onReload) {
        _onReload = onReload;
    }

    void start() {
        if (_running || _onReload is null)
            return;
        auto sig = environment.get("HYPRLAND_INSTANCE_SIGNATURE", "");
        auto runtimeDir = environment.get("XDG_RUNTIME_DIR", "");
        if (sig.length == 0 || runtimeDir.length == 0)
            return;

        auto sockPath = buildPath(runtimeDir, "hypr", sig, ".socket2.sock");
        if (!exists(sockPath))
            return;

        _running = true;
        _thread = new Thread(() { watchLoop(sockPath); });
        _thread.isDaemon = true;
        _thread.start();
    }

    void stop() {
        _running = false;
    }

    private void watchLoop(string sockPath) {
        while (_running) {
            Socket sock;
            try {
                sock = new Socket(AddressFamily.UNIX, SocketType.STREAM);
                sock.connect(new UnixAddress(sockPath));
            } catch (Exception) {
                if (!_running)
                    return;
                Thread.sleep(msecs(1500));
                continue;
            }

            string buf;
            ubyte[1024] chunk;
            while (_running) {
                ptrdiff_t n = 0;
                try {
                    n = sock.receive(chunk);
                } catch (Exception) {
                    break;
                }
                if (n <= 0)
                    break;

                buf ~= cast(string) chunk[0 .. n];
                while (true) {
                    auto nl = buf.indexOf('\n');
                    if (nl < 0)
                        break;
                    auto line = buf[0 .. nl];
                    buf = buf[nl + 1 .. $];
                    if (line.startsWith("configreloaded>>") && _onReload !is null)
                        _onReload();
                }
            }

            try {
                sock.close();
            } catch (Exception) {
            }
            if (_running)
                Thread.sleep(msecs(1000));
        }
    }
}

/// Loads Omarchy's active theme palette if available, falling back to default dark colors.
ThemeColors loadOmarchyTheme(string customPath = "") {
    ThemeColors colors;
    string path = customPath;
    if (path.length == 0) {
        auto tdir = omarchyThemeDir();
        if (tdir.length > 0)
            path = buildPath(tdir, "colors.toml");
    }

    if (path.length == 0 || !exists(path))
        return colors;

    string lightFg;
    string darkFg;
    string mutedRaw;
    string selection;
    string darkBg;
    string darkerBg;
    string lighterBg;
    string cyanColor;
    string greenColor;
    string blueColor;

    try {
        foreach (rawLine; readText(path).splitLines()) {
            auto line = stripComment(rawLine).strip;
            if (line.length == 0 || line[0] == '[' || line[0] == '#')
                continue;

            auto eq = line.indexOf('=');
            if (eq < 0)
                continue;

            auto key = line[0 .. eq].strip.toLower;
            auto val = unquote(line[eq + 1 .. $].strip);
            if (val.length == 0)
                continue;

            switch (key) {
                case "accent":
                    colors.accent = val;
                    break;
                case "background":
                case "bg":
                    colors.background = val;
                    break;
                case "foreground":
                case "fg":
                    colors.foreground = val;
                    break;
                case "lighter_background":
                    lighterBg = val;
                    break;
                case "dark_background":
                    darkBg = val;
                    break;
                case "darker_background":
                    darkerBg = val;
                    break;
                case "selection":
                    selection = val;
                    break;
                case "light_foreground":
                    lightFg = val;
                    break;
                case "dark_foreground":
                    darkFg = val;
                    break;
                case "muted":
                case "color8":
                    if (key == "muted" || mutedRaw.length == 0)
                        mutedRaw = val;
                    break;
                case "cyan":
                case "bright_cyan":
                    if (key == "cyan" || cyanColor.length == 0)
                        cyanColor = val;
                    break;
                case "green":
                case "bright_green":
                    if (key == "green" || greenColor.length == 0)
                        greenColor = val;
                    break;
                case "blue":
                    blueColor = val;
                    break;
                case "mode":
                case "theme_type":
                    colors.light = (val.toLower == "light");
                    break;
                default:
                    break;
            }
        }
    } catch (Exception) {
        return colors;
    }

    if (lighterBg.length > 0)
        colors.surface = lighterBg;
    else
        colors.surface = colors.background;

    if (darkerBg.length > 0)
        colors.darkerBackground = darkerBg;
    else if (darkBg.length > 0)
        colors.darkerBackground = darkBg;
    else
        colors.darkerBackground = colors.light ? "#e5e7eb" : "#0c0c10";

    if (selection.length > 0)
        colors.border = selection;
    else if (darkerBg.length > 0)
        colors.border = darkerBg;

    if (colors.light) {
        if (darkFg.length > 0)
            colors.muted = darkFg;
        else if (mutedRaw.length > 0)
            colors.muted = mutedRaw;
    } else {
        if (lightFg.length > 0)
            colors.muted = lightFg;
        else if (mutedRaw.length > 0)
            colors.muted = mutedRaw;
    }

    if (cyanColor.length > 0)
        colors.accentSecondary = cyanColor;
    else if (greenColor.length > 0)
        colors.accentSecondary = greenColor;
    else if (blueColor.length > 0)
        colors.accentSecondary = blueColor;

    colors.accentForeground = computeAccentForeground(colors.accent);
    return colors;
}

/// Loads KDE Plasma's color scheme from ~/.config/kdeglobals if present.
bool loadKdeTheme(out ThemeColors colors, string customPath = "") {
    string path = customPath;
    if (path.length == 0) {
        auto xdg = environment.get("XDG_CONFIG_HOME", "");
        if (xdg.length > 0)
            path = buildPath(xdg, "kdeglobals");
        else if (auto home = environment.get("HOME", ""))
            path = buildPath(home, ".config", "kdeglobals");
    }
    if (path.length == 0 || !exists(path))
        return false;

    string section;
    string winBg, winFg, viewBg, selBg, inactiveFg;
    try {
        foreach (rawLine; readText(path).splitLines()) {
            auto line = rawLine.strip;
            if (line.length == 0 || line[0] == '#' || line[0] == ';')
                continue;
            if (line[0] == '[' && line[$ - 1] == ']') {
                section = line[1 .. $ - 1].strip;
                continue;
            }
            auto eq = line.indexOf('=');
            if (eq < 0)
                continue;
            auto key = line[0 .. eq].strip;
            auto val = line[eq + 1 .. $].strip;

            if (section == "Colors:Window") {
                if (key == "BackgroundNormal") winBg = kdeRgbToHex(val);
                else if (key == "ForegroundNormal") winFg = kdeRgbToHex(val);
                else if (key == "ForegroundInactive") inactiveFg = kdeRgbToHex(val);
            } else if (section == "Colors:View") {
                if (key == "BackgroundNormal") viewBg = kdeRgbToHex(val);
            } else if (section == "Colors:Selection") {
                if (key == "BackgroundNormal") selBg = kdeRgbToHex(val);
            }
        }
    } catch (Exception) {
        return false;
    }

    if (winBg.length == 0 || winFg.length == 0)
        return false;

    colors.background = viewBg.length > 0 ? viewBg : winBg;
    colors.surface = winBg;
    colors.foreground = winFg;
    colors.muted = inactiveFg.length > 0 ? inactiveFg : "#9ca3af";
    colors.light = isLightHex(colors.background);
    colors.darkerBackground = colors.light ? "#e2e5ea" : "#0e1015";
    colors.border = colors.light ? "#cbd5e1" : "#333945";
    if (selBg.length > 0)
        colors.accent = selBg;
    colors.accentForeground = computeAccentForeground(colors.accent);
    return true;
}

/// Resolves the best active desktop theme across Omarchy, KDE Plasma, GNOME (XDG Portal), and Hyprland.
ThemeColors resolveDesktopTheme(
    int portalColorScheme = 0,
    bool portalHasAccent = false,
    double portalR = 0.0,
    double portalG = 0.0,
    double portalB = 0.0,
    string customOmarchyPath = "",
    string customKdePath = ""
) {
    ThemeColors colors;

    string omarchyPath = customOmarchyPath;
    if (omarchyPath.length == 0) {
        auto tdir = omarchyThemeDir();
        if (tdir.length > 0)
            omarchyPath = buildPath(tdir, "colors.toml");
    }

    if (omarchyPath.length > 0 && exists(omarchyPath)) {
        colors = loadOmarchyTheme(omarchyPath);
    } else if (loadKdeTheme(colors, customKdePath)) {
        if (portalHasAccent) {
            colors.accent = rgbToHex(portalR, portalG, portalB);
            colors.accentForeground = computeAccentForeground(colors.accent);
        }
    } else {
        // GNOME / generic Wayland / X11 fallback following XDG Desktop Portal appearance.
        bool isLight = (portalColorScheme == 2);
        colors.light = isLight;
        if (isLight) {
            colors.background = "#f6f7f9";
            colors.surface = "#eceef2";
            colors.darkerBackground = "#e2e5ec";
            colors.border = "#d0d5dd";
            colors.foreground = "#18181b";
            colors.muted = "#52525b";
            colors.accent = "#e11d48";
            colors.accentSecondary = "#0284c7";
        }
        if (portalHasAccent)
            colors.accent = rgbToHex(portalR, portalG, portalB);
        colors.accentForeground = computeAccentForeground(colors.accent);
    }

    int hyprRounding = queryHyprlandRounding();
    if (hyprRounding >= 0)
        colors.cornerRadius = hyprRounding;

    return colors;
}

private string kdeRgbToHex(string rgb) {
    auto parts = rgb.split(",");
    if (parts.length != 3)
        return "";
    try {
        int r = clamp(to!int(parts[0].strip), 0, 255);
        int g = clamp(to!int(parts[1].strip), 0, 255);
        int b = clamp(to!int(parts[2].strip), 0, 255);
        return format("#%02x%02x%02x", r, g, b);
    } catch (Exception) {
        return "";
    }
}

private bool isLightHex(string hex) {
    if (hex.length != 7 || hex[0] != '#')
        return false;
    try {
        double r = to!int(hex[1 .. 3], 16) / 255.0;
        double g = to!int(hex[3 .. 5], 16) / 255.0;
        double b = to!int(hex[5 .. 7], 16) / 255.0;
        return (0.2126 * r + 0.7152 * g + 0.0722 * b) > 0.5;
    } catch (Exception) {
        return false;
    }
}

private string stripComment(string line) {
    bool inSingle = false;
    bool inDouble = false;
    foreach (i, char c; line) {
        if (c == '\'' && !inDouble) {
            inSingle = !inSingle;
        } else if (c == '"' && !inSingle) {
            inDouble = !inDouble;
        } else if (c == '#' && !inSingle && !inDouble) {
            // Preserve unquoted #rrggbb color values right after '='.
            bool afterEquals = false;
            for (ptrdiff_t j = cast(ptrdiff_t) i - 1; j >= 0; --j) {
                char prev = line[j];
                if (prev == ' ' || prev == '\t')
                    continue;
                afterEquals = (prev == '=');
                break;
            }
            bool looksHexColor = afterEquals && i + 1 < line.length && isHexDigit(line[i + 1]);
            if (!looksHexColor)
                return line[0 .. i];
        }
    }
    return line;
}

private string unquote(string val) {
    if (val.length >= 2 && ((val[0] == '"' && val[$ - 1] == '"') || (val[0] == '\'' && val[$ - 1] == '\'')))
        return val[1 .. $ - 1].strip;
    return val;
}
