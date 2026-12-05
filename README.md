# YTDC - Youtube D client

An ultra lightweight and fast Client in D, just for fun.

## Requirements

- D compiler (`ldc`) and `dub`
- `gtk4` + `glib2` + `cairo`
- `libpulse` (PipeWire/PulseAudio monitor capture for the waveform visualizer)
- `curl` (`libcurl`)
- `mpv` (audio playback over PipeWire/PulseAudio)
- `yt-dlp` (audio stream URL resolution)
- A D-Bus session bus (MPRIS2 media keys)

### Arch Linux dependencies

```sh
sudo pacman -S ldc dub gtk4 glib2 libpulse curl mpv yt-dlp pipewire
```

## Build, Test, and Install

```sh
./bin/build
./bin/test
./bin/install-user
ytdc
```

You can also pass an initial search query from the command line:

```sh
ytdc "synthwave"
```

## Sign in

Sign in uses Google's OAuth2 device-code page in your browser (`www.google.com` / `accounts.google.com`). Only the token snapshot is stored locally in `$XDG_CONFIG_HOME/ytdc/session.json` (mode `0600`).

To use your own OAuth client, place `client_id` and `client_secret` in `$XDG_CONFIG_HOME/ytdc/oauth-client.json` (mode `0600`).

## Shortcuts

| Key | Action |
| :--- | :--- |
| `Ctrl+K` or `/` | Focus search bar |
| `Escape` | Return focus from search bar |
| `Space` | Play / Pause |
| `N` / `P` | Next / Previous track |
| `S` | Toggle shuffle |
| `R` | Cycle repeat mode |
| `M` | Mute / Unmute |
| `V` | Cycle waveform visualizer (`Wave` / `Wave+` / `Off`) |
| `?` or `F1` | Show shortcuts |
| `Ctrl+Q` | Quit |

## Desktop & Wayland Support

- **Native Wayland (Hyprland, GNOME Wayland, KDE Plasma Wayland):** Automatically sets `GDK_BACKEND=wayland` when `WAYLAND_DISPLAY` is present (respecting explicit `GDK_BACKEND` overrides) and registers Wayland `app_id` `org.ytdc.Player` matching `org.ytdc.Player.desktop`.
- **Hyprland / Omarchy:** Follows `~/.local/state/omarchy/current/theme/colors.toml` live (including `accent`, `background`, `lighter_background`, `darker_background`, `selection`, `light_foreground`, `cyan`, and contrast-aware button text) and follows Hyprland's `decoration:rounding` via `hyprctl` and `.socket2.sock` `configreloaded` events.
- **GNOME & KDE Plasma:** Follows `org.freedesktop.portal.Settings` (`org.freedesktop.appearance` `color-scheme` and `accent-color`) live over D-Bus, reads KDE's `~/.config/kdeglobals` palette when present, and integrates with GNOME Shell and KDE Plasma media controls via MPRIS2 (`org.mpris.MediaPlayer2.ytdc`, `DesktopEntry = org.ytdc.Player`).
