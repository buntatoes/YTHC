# YTHC - YouTube H Client

A native desktop YouTube Music client written in H with a zero-GTK Wayland/X11 UI, mpv JSON IPC playback, and a real-time audio visualizer.

## Requirements

- H compiler (`hlc`)
- `glib2` (`gio-2.0` for D-Bus MPRIS2 and desktop theme portal integration)
- `libpulse` (PipeWire/PulseAudio monitor capture for the audio visualizer)
- `libjpeg-turbo`, `libpng`, `libwebp` (album artwork decoding)
- `freetype2` (TrueType text rendering, with built-in 8x8 bitmap fallback)
- `mpv` (audio playback over PipeWire/PulseAudio)
- `yt-dlp` (audio stream URL resolution)
- A D-Bus session bus (MPRIS2 media keys)

### Arch Linux dependencies

```sh
sudo pacman -S glib2 libpulse libjpeg-turbo libpng libwebp freetype2 mpv yt-dlp pipewire
```

## Build, Test, and Install

```sh
./bin/build
./bin/test
./bin/install-user
ythc
```

You can also pass an initial search query or display backend flag from the command line:

```sh
ythc "synthwave"
ythc --backend=wayland
ythc --headless /tmp/ythc.ppm
```

## Sign in

Sign in uses Google's OAuth2 device-code page in your browser (`www.google.com` / `accounts.google.com`). Only the token snapshot is stored locally in `$XDG_CONFIG_HOME/ythc/session.json` (mode `0600`).

To use your own OAuth client, place `client_id` and `client_secret` in `$XDG_CONFIG_HOME/ythc/oauth-client.json` (mode `0600`).

## License

Boost Software License 1.0 (BSL-1.0) — see [LICENSE](LICENSE).

## Shortcuts

| Key | Action |
| :--- | :--- |
| `Ctrl+K` or `/` | Focus search bar |
| `Escape` | Leave search bar or close dialog |
| `Space` | Play / Pause |
| `N` / `P` | Next / Previous track |
| `S` | Toggle shuffle |
| `R` | Cycle repeat mode |
| `M` | Mute / Unmute |
| `V` | Cycle audio visualizer (`Wave` / `Wave+` / `Off`) |
| `?` or `F1` | Show shortcuts |
| `Ctrl+Q` | Quit |

## Desktop & Wayland Support

- **Native Wayland & X11/XWayland:** Speaks the Wayland wire protocol directly over `AF_UNIX` (`wl_shm` double buffering, `xdg_toplevel` `app_id` `org.ythc.Player`) with automatic X11 fallback.
- **Omarchy / Hyprland:** Follows active `colors.toml` palettes live and reads Hyprland's `decoration:rounding` via `hyprctl` and `.socket2.sock` `configreloaded` events.
- **GNOME & KDE Plasma:** Follows `org.freedesktop.portal.Settings` (`color-scheme` and `accent-color`) over D-Bus, reads `kdeglobals` when present, and publishes MPRIS2 controls (`org.mpris.MediaPlayer2.ythc`).
