module ytdc.ui;

import core.memory : GC;
import core.stdc.string : strlen;
import std.algorithm : clamp, min;
import std.conv : to;
import std.file : exists, thisExePath;
import std.format : format;
import std.math : sin;
import std.path : buildPath, dirName;
import std.string : strip, toStringz;
import ytdc.art_cache : ArtCache;
import ytdc.controller : AccountState, Controller;
import ytdc.gtk_c;
import ytdc.models : formatDuration, PlaybackState, Playlist, RepeatMode, Track;
import ytdc.platform : APP_ID, APP_NAME, BINARY_NAME, HyprlandEventWatcher, omarchyCurrentDir, omarchyThemeDir, resolveDesktopTheme, ThemeColors;
import ytdc.visualizer : AudioVisualizer;

private extern (C) {
    struct YtdcDesktopWatch;
    alias YtdcThemeChangedCb = void function(void* userdata);
    alias YtdcPortalAppearanceCb = void function(int color_scheme, int has_accent, double r, double g, double b, void* userdata);

    YtdcDesktopWatch* ytdc_desktop_watch_new(
        const(char)* omarchy_current_dir,
        const(char)* omarchy_theme_dir,
        YtdcThemeChangedCb on_theme_changed,
        YtdcPortalAppearanceCb on_portal_changed,
        void* userdata
    );
    void ytdc_desktop_watch_free(YtdcDesktopWatch* w);
}

private final class IdleTask {
    void delegate() fn;
    this(void delegate() fn) {
        this.fn = fn;
    }
}

private extern (C) gboolean runIdleTask(gpointer data) {
    auto task = cast(IdleTask) data;
    if (task !is null) {
        scope (exit)
            GC.removeRoot(data);
        if (task.fn !is null)
            task.fn();
    }
    return 0;
}

private void runOnUiThread(void delegate() fn) {
    auto task = new IdleTask(fn);
    GC.addRoot(cast(void*) task);
    g_idle_add(&runIdleTask, cast(void*) task);
}

private final class RowAction {
    MainWindow win;
    size_t index;

    this(MainWindow win, size_t index) {
        this.win = win;
        this.index = index;
    }
}

private final class ArtSlot {
    gpointer container;
    gpointer picture;
    gpointer fallbackIcon;
    string expectedUrl;
    int size;
    bool alive = true;
}

/// Native Wayland GTK4 application shell for YTDC.
final class YtdcApp {
    private string _initialQuery;
    private Controller _controller;
    private gpointer _gtkApp;
    private MainWindow _window;

    this(string initialQuery = "") {
        _initialQuery = initialQuery;
        _controller = new Controller();
        _gtkApp = gtk_application_new(APP_ID.toStringz, G_APPLICATION_DEFAULT_FLAGS);
        GC.addRoot(cast(void*) this);

        g_signal_connect_data(_gtkApp, "activate", cast(GCallback) &onActivate, cast(void*) this, null, 0);
        g_signal_connect_data(_gtkApp, "shutdown", cast(GCallback) &onShutdown, cast(void*) this, null, 0);
    }

    int run() {
        int code = g_application_run(_gtkApp, 0, null);
        g_object_unref(_gtkApp);
        GC.removeRoot(cast(void*) this);
        return code;
    }

    private extern (C) static void onActivate(gpointer app, gpointer ud) {
        auto self = cast(YtdcApp) ud;
        if (self is null)
            return;

        self._controller.start();
        if (self._window is null)
            self._window = new MainWindow(app, self._controller, self._initialQuery);
        self._window.present();
    }

    private extern (C) static void onShutdown(gpointer app, gpointer ud) {
        auto self = cast(YtdcApp) ud;
        if (self !is null)
            self._controller.shutdown();
    }
}

/// Primary GTK4 window hosting playlists, search results, queue management, and playback controls.
final class MainWindow {
    private gpointer _app;
    private Controller _controller;
    private string _initialQuery;

    private gpointer _window;
    private gpointer _searchEntry;
    private gpointer _songsOnlyToggle;
    private gpointer _accountBtn;
    private gpointer _statusLabel;

    private gpointer _playlistHint;
    private gpointer _playlistList;
    private gpointer _resultsHeading;
    private gpointer _resultsSubheading;
    private gpointer _playAllBtn;
    private gpointer _resultsList;
    private gpointer _queueList;

    private gpointer _nowTitle;
    private gpointer _nowArtist;
    private ArtSlot _nowArtSlot;
    private gpointer _playPauseBtn;
    private gpointer _repeatBtn;
    private gpointer _shuffleBtn;
    private gpointer _elapsedLabel;
    private gpointer _durationLabel;
    private gpointer _seekAdjustment;
    private gpointer _seekScale;
    private gpointer _muteBtn;
    private gpointer _volumeScale;
    private gpointer _vizBox;
    private gpointer _vizArea;
    private gpointer _vizBtn;

    private AudioVisualizer _visualizer;
    private uint _vizTimerId = 0;
    private int _vizMode = 0; // 0 = compact strip, 1 = expanded, 2 = off
    private gpointer _cssProvider;
    private YtdcDesktopWatch* _desktopWatch;
    private HyprlandEventWatcher _hyprWatcher;
    private int _portalColorScheme = 0;
    private bool _portalHasAccent = false;
    private double _portalR = 0.0;
    private double _portalG = 0.0;
    private double _portalB = 0.0;
    private double[3] _accentRgb = [0.957, 0.247, 0.369];
    private double[3] _accent2Rgb = [0.220, 0.741, 0.973];
    private double[3] _vizBgRgb = [0.047, 0.047, 0.063];
    private bool _darkTheme = true;

    private gpointer _signInWindow;
    private gpointer _signInUrlLabel;
    private gpointer _signInCodeLabel;
    private gpointer _helpWindow;
    private string _activeSignInUrl;

    private Playlist[] _playlists;
    private Track[] _results;
    private string _activePlaylistId;
    private RowAction[] _playlistActions;
    private RowAction[] _resultActions;
    private RowAction[] _queueActions;
    private ArtCache _artCache;
    private ArtSlot[] _resultArtSlots;
    private ArtSlot[] _queueArtSlots;
    private gpointer[string] _textureCache;
    private string[] _textureOrder;

    private bool _programmaticSeekUpdate = false;
    private bool _programmaticVolumeUpdate = false;
    private double _lastDuration = 0.0;
    private double _unmutedVolume = 80.0;
    private bool _muted = false;

    this(gpointer application, Controller controller, string initialQuery = "") {
        _app = application;
        _controller = controller;
        _initialQuery = initialQuery;
        _artCache = new ArtCache();
        _visualizer = new AudioVisualizer();

        registerLocalIconSearchPath();
        gtk_window_set_default_icon_name(BINARY_NAME.toStringz);
        installCss();
        buildWindow();
        bindControllerEvents();
        startDesktopWatchers();
        updateAccountButton();
        renderEmptyStates();

        auto warning = _controller.authWarning();
        if (warning.length > 0)
            gtk_label_set_text(_statusLabel, warning.toStringz);
    }

    void present() {
        gtk_window_present(_window);
        if (_controller.accountState() == AccountState.signedIn) {
            gtk_label_set_text(_playlistHint, "Loading playlists...".toStringz);
            _controller.loadPlaylistsAsync();
        }
        if (_initialQuery.strip.length > 0) {
            gtk_editable_set_text(_searchEntry, _initialQuery.toStringz);
            triggerSearch();
        }
    }

    private void renderEmptyStates() {
        renderSearchResults([], "Search or open a playlist");
        renderQueue([], -1);
    }

    private static void registerLocalIconSearchPath() {
        auto display = gdk_display_get_default();
        if (display is null)
            return;

        auto iconTheme = gtk_icon_theme_get_for_display(display);
        if (iconTheme is null)
            return;

        try {
            auto exeDir = dirName(thisExePath());
            auto devShare = buildPath(dirName(exeDir), "share");
            if (exists(devShare))
                gtk_icon_theme_add_search_path(iconTheme, devShare.toStringz);
        } catch (Exception) {
        }
    }

    private void startDesktopWatchers() {
        auto curDir = omarchyCurrentDir();
        auto themeDir = omarchyThemeDir();
        _desktopWatch = ytdc_desktop_watch_new(
            curDir.length > 0 ? curDir.toStringz : null,
            themeDir.length > 0 ? themeDir.toStringz : null,
            &onDesktopThemeChanged,
            &onPortalAppearanceChanged,
            cast(void*) this
        );

        _hyprWatcher = new HyprlandEventWatcher(() {
            runOnUiThread(() { applyTheme(); });
        });
        _hyprWatcher.start();
    }

    private void stopDesktopWatchers() {
        if (_hyprWatcher !is null) {
            _hyprWatcher.stop();
            _hyprWatcher = null;
        }
        if (_desktopWatch !is null) {
            ytdc_desktop_watch_free(_desktopWatch);
            _desktopWatch = null;
        }
        if (_cssProvider !is null) {
            g_object_unref(_cssProvider);
            _cssProvider = null;
        }
    }

    private void installCss() {
        _cssProvider = gtk_css_provider_new();
        auto display = gdk_display_get_default();
        if (display !is null) {
            gtk_style_context_add_provider_for_display(
                display,
                _cssProvider,
                GTK_STYLE_PROVIDER_PRIORITY_APPLICATION
            );
        }
        applyTheme();
    }

    private void applyTheme() {
        if (_cssProvider is null)
            return;

        ThemeColors t = resolveDesktopTheme(
            _portalColorScheme,
            _portalHasAccent,
            _portalR,
            _portalG,
            _portalB
        );
        _accentRgb = parseHexRgb(t.accent, [0.957, 0.247, 0.369]);
        _accent2Rgb = parseHexRgb(t.accentSecondary, [0.220, 0.741, 0.973]);
        _vizBgRgb = parseHexRgb(t.darkerBackground, [0.047, 0.047, 0.063]);
        _darkTheme = !t.light;

        int rowRadius = clamp(t.cornerRadius, 0, 14);
        int artRadius = min(rowRadius, 8);
        string rowHoverBg = t.light ? "rgba(0, 0, 0, 0.05)" : "rgba(255, 255, 255, 0.05)";
        string pillBg = t.light ? "rgba(0, 0, 0, 0.06)" : "rgba(255, 255, 255, 0.07)";
        string troughBg = t.light ? "rgba(0, 0, 0, 0.14)" : "rgba(255, 255, 255, 0.14)";
        string activeBg = "alpha(" ~ t.accent ~ ", 0.16)";
        string activeBorder = "alpha(" ~ t.accent ~ ", 0.45)";

        string css = format(q"CSS
window.ytdc-window {
  background-color: %s;
  color: %s;
}
headerbar.ytdc-header {
  background-color: %s;
  border-bottom: 1px solid %s;
  padding: 6px 10px;
}
.ytdc-sidebar {
  background-color: %s;
}
.ytdc-panel {
  background-color: %s;
}
.ytdc-section-title {
  font-weight: 700;
  font-size: 11px;
  letter-spacing: 1px;
  color: %s;
}
.ytdc-results-heading {
  font-weight: 700;
  font-size: 18px;
}
.ytdc-results-sub {
  font-size: 12px;
  color: %s;
}
.ytdc-player-bar {
  background-color: %s;
  border-top: 1px solid %s;
  padding: 12px 18px;
}
.ytdc-track-title {
  font-weight: 600;
  font-size: 13.5px;
}
.ytdc-track-meta {
  font-size: 12px;
  color: %s;
}
.ytdc-track-index {
  font-size: 12px;
  font-weight: 600;
  color: %s;
  min-width: 24px;
}
.ytdc-duration {
  font-size: 12px;
  color: %s;
  min-width: 44px;
}
.ytdc-art-box {
  background-color: %s;
  border-radius: %dpx;
  border: 1px solid %s;
}
.ytdc-status-pill {
  font-size: 11.5px;
  font-weight: 600;
  color: %s;
  background-color: %s;
  border-radius: 999px;
  padding: 4px 10px;
}
.ytdc-user-code {
  font-size: 28px;
  font-weight: 700;
  letter-spacing: 3px;
  color: %s;
}
button.ytdc-accent-btn {
  background-image: none;
  background-color: %s;
  color: %s;
  border: none;
  border-radius: 999px;
  font-weight: 600;
  padding: 6px 14px;
}
button.ytdc-accent-btn:hover {
  opacity: 0.9;
}
button.ytdc-play-btn {
  background-image: none;
  background-color: %s;
  color: %s;
  border: none;
  border-radius: 999px;
  min-width: 38px;
  min-height: 38px;
  padding: 0;
}
button.ytdc-play-btn:hover {
  opacity: 0.9;
}
button.ytdc-icon-btn {
  background-image: none;
  background-color: transparent;
  border: none;
  border-radius: 999px;
  min-width: 30px;
  min-height: 30px;
  padding: 4px;
}
button.ytdc-icon-btn:hover {
  background-color: %s;
}
button.ytdc-pill-btn {
  background-image: none;
  background-color: %s;
  border: 1px solid %s;
  border-radius: 999px;
  padding: 4px 12px;
  font-size: 12px;
  font-weight: 600;
}
button.ytdc-pill-btn:checked,
button.ytdc-pill-btn.ytdc-pill-active {
  background-color: %s;
  border-color: %s;
  color: %s;
}
entry.ytdc-search,
searchbar entry {
  border-radius: 999px;
}
list.ytdc-list {
  background-color: transparent;
}
list.ytdc-list row {
  border-radius: %dpx;
  margin: 2px 4px;
  padding: 2px 4px;
  border: 1px solid transparent;
}
list.ytdc-list row:hover {
  background-color: %s;
}
list.ytdc-list row:selected {
  background-color: %s;
  border-color: %s;
}
.ytdc-active-row {
  background-color: %s;
  border-color: %s;
}
scale.ytdc-scale trough {
  min-height: 5px;
  border-radius: 999px;
  background-color: %s;
}
scale.ytdc-scale highlight {
  min-height: 5px;
  border-radius: 999px;
  background-color: %s;
}
scale.ytdc-scale slider {
  min-width: 12px;
  min-height: 12px;
  border-radius: 999px;
  background-color: %s;
  border: none;
  margin: -4px 0;
}
CSS",
            t.background, t.foreground,
            t.surface, t.border,
            t.surface,
            t.background,
            t.muted,
            t.muted,
            t.surface, t.border,
            t.muted,
            t.muted,
            t.muted,
            pillBg, artRadius, t.border,
            t.foreground, pillBg,
            t.accent,
            t.accent, t.accentForeground,
            t.accent, t.accentForeground,
            pillBg,
            pillBg, t.border,
            activeBg, activeBorder, t.foreground,
            rowRadius,
            rowHoverBg,
            activeBg, activeBorder,
            activeBg, activeBorder,
            troughBg,
            t.accent,
            t.foreground
        );

        gtk_css_provider_load_from_string(_cssProvider, css.toStringz);
        if (_vizArea !is null)
            gtk_widget_queue_draw(_vizArea);
    }

    private void buildWindow() {
        _window = gtk_application_window_new(_app);
        gtk_window_set_title(_window, APP_NAME.toStringz);
        gtk_window_set_default_size(_window, 1120, 700);
        gtk_widget_add_css_class(_window, "ytdc-window");

        g_signal_connect_data(_window, "close-request", cast(GCallback) &onCloseRequest, cast(void*) this, null, 0);

        auto keyCtrl = gtk_event_controller_key_new();
        g_signal_connect_data(keyCtrl, "key-pressed", cast(GCallback) &onKeyPressed, cast(void*) this, null, 0);
        gtk_widget_add_controller(_window, keyCtrl);

        auto rootBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
        gtk_window_set_child(_window, rootBox);
        gtk_window_set_titlebar(_window, buildHeaderBar());
        gtk_box_append(rootBox, buildMainPaned());
        gtk_box_append(rootBox, buildVisualizerStrip());
        gtk_box_append(rootBox, buildPlayerBar());
    }

    private gpointer buildVisualizerStrip() {
        _vizBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
        _vizArea = gtk_drawing_area_new();
        gtk_widget_set_hexpand(_vizArea, 1);
        gtk_drawing_area_set_content_height(_vizArea, 68);
        gtk_drawing_area_set_draw_func(_vizArea, &onDrawWaveform, cast(void*) this, null);
        gtk_box_append(_vizBox, _vizArea);
        gtk_widget_set_visible(_vizBox, 0);
        return _vizBox;
    }

    private gpointer buildHeaderBar() {
        auto header = gtk_header_bar_new();
        gtk_widget_add_css_class(header, "ytdc-header");

        _accountBtn = gtk_button_new_with_label("Sign in");
        gtk_widget_add_css_class(_accountBtn, "ytdc-pill-btn");
        gtk_widget_set_tooltip_text(_accountBtn, "Sign in on Google's site. Your password is not saved here.".toStringz);
        g_signal_connect_data(_accountBtn, "clicked", cast(GCallback) &onAccountClicked, cast(void*) this, null, 0);
        gtk_header_bar_pack_start(header, _accountBtn);

        auto searchBox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        _searchEntry = gtk_search_entry_new();
        gtk_search_entry_set_placeholder_text(_searchEntry, "Search songs or paste playlist URL...".toStringz);
        gtk_editable_set_width_chars(_searchEntry, 36);
        gtk_widget_add_css_class(_searchEntry, "ytdc-search");
        g_signal_connect_data(_searchEntry, "activate", cast(GCallback) &onSearchActivate, cast(void*) this, null, 0);

        _songsOnlyToggle = gtk_toggle_button_new_with_label("Songs");
        gtk_toggle_button_set_active(_songsOnlyToggle, 1);
        gtk_widget_add_css_class(_songsOnlyToggle, "ytdc-pill-btn");
        gtk_widget_set_tooltip_text(_songsOnlyToggle, "Filter search results to songs".toStringz);

        auto searchBtn = gtk_button_new_with_label("Search");
        gtk_widget_add_css_class(searchBtn, "ytdc-accent-btn");
        g_signal_connect_data(searchBtn, "clicked", cast(GCallback) &onSearchActivate, cast(void*) this, null, 0);

        gtk_box_append(searchBox, _searchEntry);
        gtk_box_append(searchBox, _songsOnlyToggle);
        gtk_box_append(searchBox, searchBtn);
        gtk_header_bar_set_title_widget(header, searchBox);

        auto rightHeader = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        _statusLabel = gtk_label_new("Ready");
        gtk_widget_add_css_class(_statusLabel, "ytdc-status-pill");

        auto helpBtn = gtk_button_new_from_icon_name("help-about-symbolic");
        gtk_widget_add_css_class(helpBtn, "ytdc-icon-btn");
        gtk_widget_set_tooltip_text(helpBtn, "Keyboard shortcuts (?)".toStringz);
        g_signal_connect_data(helpBtn, "clicked", cast(GCallback) &onHelpClicked, cast(void*) this, null, 0);

        gtk_box_append(rightHeader, _statusLabel);
        gtk_box_append(rightHeader, helpBtn);
        gtk_header_bar_pack_end(header, rightHeader);

        return header;
    }

    private gpointer buildMainPaned() {
        auto outer = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL);
        gtk_widget_set_vexpand(outer, 1);
        gtk_widget_set_hexpand(outer, 1);
        gtk_paned_set_position(outer, 260);
        gtk_paned_set_start_child(outer, buildPlaylistsPanel());
        gtk_paned_set_resize_start_child(outer, 0);
        gtk_paned_set_shrink_start_child(outer, 0);

        auto inner = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL);
        gtk_widget_set_vexpand(inner, 1);
        gtk_widget_set_hexpand(inner, 1);
        gtk_paned_set_position(inner, 540);
        gtk_paned_set_start_child(inner, buildResultsPanel());
        gtk_paned_set_resize_start_child(inner, 1);
        gtk_paned_set_shrink_start_child(inner, 0);

        gtk_paned_set_end_child(inner, buildQueuePanel());
        gtk_paned_set_resize_end_child(inner, 0);
        gtk_paned_set_shrink_end_child(inner, 0);

        gtk_paned_set_end_child(outer, inner);
        gtk_paned_set_resize_end_child(outer, 1);
        gtk_paned_set_shrink_end_child(outer, 0);
        return outer;
    }

    private gpointer buildPlaylistsPanel() {
        auto box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
        gtk_widget_add_css_class(box, "ytdc-sidebar");
        gtk_widget_set_margin_top(box, 14);
        gtk_widget_set_margin_bottom(box, 12);
        gtk_widget_set_margin_start(box, 12);
        gtk_widget_set_margin_end(box, 10);
        gtk_widget_set_size_request(box, 240, -1);

        auto headerRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        auto heading = gtk_label_new("PLAYLISTS");
        gtk_label_set_xalign(heading, 0.0f);
        gtk_widget_set_hexpand(heading, 1);
        gtk_widget_add_css_class(heading, "ytdc-section-title");

        auto refreshBtn = gtk_button_new_from_icon_name("view-refresh-symbolic");
        gtk_widget_add_css_class(refreshBtn, "ytdc-icon-btn");
        gtk_widget_set_tooltip_text(refreshBtn, "Reload playlists".toStringz);
        g_signal_connect_data(refreshBtn, "clicked", cast(GCallback) &onReloadPlaylists, cast(void*) this, null, 0);

        gtk_box_append(headerRow, heading);
        gtk_box_append(headerRow, refreshBtn);
        gtk_box_append(box, headerRow);

        _playlistHint = gtk_label_new("Sign in to browse your playlists, or paste any playlist URL in Search.");
        gtk_label_set_wrap(_playlistHint, 1);
        gtk_label_set_xalign(_playlistHint, 0.0f);
        gtk_widget_add_css_class(_playlistHint, "ytdc-track-meta");
        gtk_box_append(box, _playlistHint);

        auto scrolled = gtk_scrolled_window_new();
        gtk_widget_set_vexpand(scrolled, 1);
        gtk_widget_set_hexpand(scrolled, 1);

        _playlistList = gtk_list_box_new();
        gtk_widget_add_css_class(_playlistList, "ytdc-list");
        gtk_list_box_set_selection_mode(_playlistList, GTK_SELECTION_SINGLE);
        gtk_list_box_set_activate_on_single_click(_playlistList, 1);
        g_signal_connect_data(_playlistList, "row-activated", cast(GCallback) &onPlaylistActivated, cast(void*) this, null, 0);
        g_signal_connect_data(_playlistList, "row-selected", cast(GCallback) &onPlaylistSelected, cast(void*) this, null, 0);

        gtk_scrolled_window_set_child(scrolled, _playlistList);
        gtk_box_append(box, scrolled);
        return box;
    }

    private gpointer buildResultsPanel() {
        auto box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
        gtk_widget_add_css_class(box, "ytdc-panel");
        gtk_widget_set_margin_top(box, 14);
        gtk_widget_set_margin_bottom(box, 12);
        gtk_widget_set_margin_start(box, 14);
        gtk_widget_set_margin_end(box, 10);

        auto headerRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        auto titleCol = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
        gtk_widget_set_hexpand(titleCol, 1);

        _resultsHeading = gtk_label_new("Discover");
        gtk_label_set_xalign(_resultsHeading, 0.0f);
        gtk_label_set_ellipsize(_resultsHeading, PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(_resultsHeading, "ytdc-results-heading");

        _resultsSubheading = gtk_label_new("Search YouTube Music or select a playlist");
        gtk_label_set_xalign(_resultsSubheading, 0.0f);
        gtk_label_set_ellipsize(_resultsSubheading, PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(_resultsSubheading, "ytdc-results-sub");

        gtk_box_append(titleCol, _resultsHeading);
        gtk_box_append(titleCol, _resultsSubheading);

        _playAllBtn = gtk_button_new_with_label("Play All");
        gtk_widget_add_css_class(_playAllBtn, "ytdc-accent-btn");
        gtk_widget_set_valign(_playAllBtn, GTK_ALIGN_CENTER);
        gtk_widget_set_visible(_playAllBtn, 0);
        g_signal_connect_data(_playAllBtn, "clicked", cast(GCallback) &onPlayAllClicked, cast(void*) this, null, 0);

        gtk_box_append(headerRow, titleCol);
        gtk_box_append(headerRow, _playAllBtn);
        gtk_box_append(box, headerRow);

        auto sep = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL);
        gtk_box_append(box, sep);

        auto scrolled = gtk_scrolled_window_new();
        gtk_widget_set_vexpand(scrolled, 1);
        gtk_widget_set_hexpand(scrolled, 1);

        _resultsList = gtk_list_box_new();
        gtk_widget_add_css_class(_resultsList, "ytdc-list");
        gtk_list_box_set_selection_mode(_resultsList, GTK_SELECTION_NONE);
        gtk_list_box_set_activate_on_single_click(_resultsList, 1);
        g_signal_connect_data(_resultsList, "row-activated", cast(GCallback) &onResultActivated, cast(void*) this, null, 0);

        gtk_scrolled_window_set_child(scrolled, _resultsList);
        gtk_box_append(box, scrolled);
        return box;
    }

    private gpointer buildQueuePanel() {
        auto box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
        gtk_widget_add_css_class(box, "ytdc-sidebar");
        gtk_widget_set_margin_top(box, 14);
        gtk_widget_set_margin_bottom(box, 12);
        gtk_widget_set_margin_start(box, 10);
        gtk_widget_set_margin_end(box, 12);
        gtk_widget_set_size_request(box, 270, -1);

        auto headerRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        auto heading = gtk_label_new("UP NEXT");
        gtk_label_set_xalign(heading, 0.0f);
        gtk_widget_set_hexpand(heading, 1);
        gtk_widget_add_css_class(heading, "ytdc-section-title");

        auto clearBtn = gtk_button_new_with_label("Clear");
        gtk_widget_add_css_class(clearBtn, "ytdc-pill-btn");
        g_signal_connect_data(clearBtn, "clicked", cast(GCallback) &onClearQueue, cast(void*) this, null, 0);

        gtk_box_append(headerRow, heading);
        gtk_box_append(headerRow, clearBtn);
        gtk_box_append(box, headerRow);

        auto scrolled = gtk_scrolled_window_new();
        gtk_widget_set_vexpand(scrolled, 1);
        gtk_widget_set_hexpand(scrolled, 1);

        _queueList = gtk_list_box_new();
        gtk_widget_add_css_class(_queueList, "ytdc-list");
        gtk_list_box_set_selection_mode(_queueList, GTK_SELECTION_SINGLE);
        gtk_list_box_set_activate_on_single_click(_queueList, 1);
        g_signal_connect_data(_queueList, "row-activated", cast(GCallback) &onQueueActivated, cast(void*) this, null, 0);

        gtk_scrolled_window_set_child(scrolled, _queueList);
        gtk_box_append(box, scrolled);
        return box;
    }

    private gpointer buildPlayerBar() {
        auto bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 18);
        gtk_widget_add_css_class(bar, "ytdc-player-bar");

        auto infoRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
        gtk_widget_set_size_request(infoRow, 260, -1);
        gtk_widget_set_valign(infoRow, GTK_ALIGN_CENTER);

        _nowArtSlot = createArtSlot(48);
        auto infoBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
        gtk_widget_set_hexpand(infoBox, 1);

        _nowTitle = gtk_label_new("Nothing playing");
        gtk_label_set_xalign(_nowTitle, 0.0f);
        gtk_label_set_ellipsize(_nowTitle, PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(_nowTitle, "ytdc-track-title");

        _nowArtist = gtk_label_new("Search or pick a playlist");
        gtk_label_set_xalign(_nowArtist, 0.0f);
        gtk_label_set_ellipsize(_nowArtist, PANGO_ELLIPSIZE_END);
        gtk_widget_add_css_class(_nowArtist, "ytdc-track-meta");

        gtk_box_append(infoBox, _nowTitle);
        gtk_box_append(infoBox, _nowArtist);
        gtk_box_append(infoRow, _nowArtSlot.container);
        gtk_box_append(infoRow, infoBox);
        gtk_box_append(bar, infoRow);

        auto centerBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
        gtk_widget_set_hexpand(centerBox, 1);

        auto controls = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        gtk_widget_set_halign(controls, GTK_ALIGN_CENTER);

        auto prevBtn = gtk_button_new_from_icon_name("media-skip-backward-symbolic");
        gtk_widget_add_css_class(prevBtn, "ytdc-icon-btn");
        gtk_widget_set_tooltip_text(prevBtn, "Previous (P)".toStringz);
        g_signal_connect_data(prevBtn, "clicked", cast(GCallback) &onPreviousClicked, cast(void*) this, null, 0);

        _playPauseBtn = gtk_button_new_from_icon_name("media-playback-start-symbolic");
        gtk_widget_add_css_class(_playPauseBtn, "ytdc-play-btn");
        gtk_widget_set_tooltip_text(_playPauseBtn, "Play / Pause (Space)".toStringz);
        g_signal_connect_data(_playPauseBtn, "clicked", cast(GCallback) &onPlayPauseClicked, cast(void*) this, null, 0);

        auto nextBtn = gtk_button_new_from_icon_name("media-skip-forward-symbolic");
        gtk_widget_add_css_class(nextBtn, "ytdc-icon-btn");
        gtk_widget_set_tooltip_text(nextBtn, "Next (N)".toStringz);
        g_signal_connect_data(nextBtn, "clicked", cast(GCallback) &onNextClicked, cast(void*) this, null, 0);

        _shuffleBtn = gtk_button_new_with_label("Shuffle: Off");
        gtk_widget_add_css_class(_shuffleBtn, "ytdc-pill-btn");
        gtk_widget_set_tooltip_text(_shuffleBtn, "Toggle shuffle (S)".toStringz);
        g_signal_connect_data(_shuffleBtn, "clicked", cast(GCallback) &onShuffleClicked, cast(void*) this, null, 0);

        _repeatBtn = gtk_button_new_with_label("Repeat: Off");
        gtk_widget_add_css_class(_repeatBtn, "ytdc-pill-btn");
        gtk_widget_set_tooltip_text(_repeatBtn, "Cycle repeat mode (R)".toStringz);
        g_signal_connect_data(_repeatBtn, "clicked", cast(GCallback) &onRepeatClicked, cast(void*) this, null, 0);

        gtk_box_append(controls, prevBtn);
        gtk_box_append(controls, _playPauseBtn);
        gtk_box_append(controls, nextBtn);
        gtk_box_append(controls, _shuffleBtn);
        gtk_box_append(controls, _repeatBtn);
        gtk_box_append(centerBox, controls);

        auto seekRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        _elapsedLabel = gtk_label_new("0:00");
        gtk_widget_add_css_class(_elapsedLabel, "ytdc-track-meta");

        _seekAdjustment = gtk_adjustment_new(0.0, 0.0, 100.0, 1.0, 10.0, 0.0);
        _seekScale = gtk_scale_new(GTK_ORIENTATION_HORIZONTAL, _seekAdjustment);
        gtk_widget_add_css_class(_seekScale, "ytdc-scale");
        gtk_widget_set_hexpand(_seekScale, 1);
        gtk_scale_set_draw_value(_seekScale, 0);
        g_signal_connect_data(_seekScale, "value-changed", cast(GCallback) &onSeekChanged, cast(void*) this, null, 0);

        _durationLabel = gtk_label_new("0:00");
        gtk_widget_add_css_class(_durationLabel, "ytdc-track-meta");

        gtk_box_append(seekRow, _elapsedLabel);
        gtk_box_append(seekRow, _seekScale);
        gtk_box_append(seekRow, _durationLabel);
        gtk_box_append(centerBox, seekRow);
        gtk_box_append(bar, centerBox);

        auto volBox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        gtk_widget_set_valign(volBox, GTK_ALIGN_CENTER);

        _muteBtn = gtk_button_new_from_icon_name("audio-volume-medium-symbolic");
        gtk_widget_add_css_class(_muteBtn, "ytdc-icon-btn");
        gtk_widget_set_tooltip_text(_muteBtn, "Mute / Unmute (M)".toStringz);
        g_signal_connect_data(_muteBtn, "clicked", cast(GCallback) &onMuteClicked, cast(void*) this, null, 0);

        auto volAdj = gtk_adjustment_new(_controller.player.volume, 0.0, 100.0, 2.0, 10.0, 0.0);
        _volumeScale = gtk_scale_new(GTK_ORIENTATION_HORIZONTAL, volAdj);
        gtk_widget_add_css_class(_volumeScale, "ytdc-scale");
        gtk_widget_set_size_request(_volumeScale, 115, -1);
        gtk_scale_set_draw_value(_volumeScale, 0);
        g_signal_connect_data(_volumeScale, "value-changed", cast(GCallback) &onVolumeChanged, cast(void*) this, null, 0);

        _vizBtn = gtk_button_new_with_label("Wave");
        gtk_widget_add_css_class(_vizBtn, "ytdc-pill-btn");
        gtk_widget_set_tooltip_text(_vizBtn, "Toggle waveform visualizer (V)".toStringz);
        g_signal_connect_data(_vizBtn, "clicked", cast(GCallback) &onVizToggleClicked, cast(void*) this, null, 0);

        gtk_box_append(volBox, _muteBtn);
        gtk_box_append(volBox, _volumeScale);
        gtk_box_append(volBox, _vizBtn);
        gtk_box_append(bar, volBox);

        return bar;
    }

    private void bindControllerEvents() {
        _controller.onSearchResults = (Track[] tracks) {
            runOnUiThread(() {
                _activePlaylistId = "";
                gtk_label_set_text(_resultsHeading, "Search Results".toStringz);
                gtk_label_set_text(_resultsSubheading, format("%d tracks", tracks.length).toStringz);
                renderSearchResults(tracks, tracks.length > 0 ? format("Found %d tracks", tracks.length) : "No results found");
            });
        };

        _controller.onPlaylists = (Playlist[] playlists) {
            runOnUiThread(() { renderPlaylists(playlists); });
        };

        _controller.onPlaylistTracks = (Playlist playlist, Track[] tracks) {
            runOnUiThread(() {
                _activePlaylistId = playlist.id;
                gtk_label_set_text(_resultsHeading, playlist.title.toStringz);
                string sub = playlist.author.length > 0
                    ? format("%d songs • %s", tracks.length, playlist.author)
                    : format("%d songs", tracks.length);
                gtk_label_set_text(_resultsSubheading, sub.toStringz);
                string statusMsg = tracks.length > 0 ? "" : "Playlist has no readable tracks";
                renderSearchResults(tracks, statusMsg);
                if (tracks.length > 0 && _controller.player.state == PlaybackState.stopped)
                    gtk_label_set_text(_statusLabel, format("Loaded %d songs", tracks.length).toStringz);
            });
        };

        _controller.onQueueChanged = (Track[] tracks, ptrdiff_t currentIndex) {
            runOnUiThread(() { renderQueue(tracks, currentIndex); });
        };

        _controller.onLoading = (Track track) {
            runOnUiThread(() {
                gtk_label_set_text(_statusLabel, "Loading stream...".toStringz);
                gtk_label_set_text(_nowTitle, track.title.toStringz);
                gtk_label_set_text(_nowArtist, track.artist.toStringz);
                bindArtwork(_nowArtSlot, track.thumbnailUrl);
            });
        };

        _controller.onTrackStarted = (Track track) {
            runOnUiThread(() {
                gtk_label_set_text(_statusLabel, "Buffering stream...".toStringz);
                gtk_label_set_text(_nowTitle, track.title.toStringz);
                gtk_label_set_text(_nowArtist, track.artist.toStringz);
                bindArtwork(_nowArtSlot, track.thumbnailUrl);
            });
        };

        _controller.onStateChanged = (PlaybackState state, const(Track)* track) {
            Track copy;
            bool hasTrack = track !is null;
            if (hasTrack)
                copy = *track;
            runOnUiThread(() {
                updateTransportState(state, hasTrack ? &copy : null);
            });
        };

        _controller.onTimeUpdated = (double pos, double dur) {
            runOnUiThread(() { updateProgress(pos, dur); });
        };

        _controller.onRepeatChanged = (RepeatMode mode) {
            runOnUiThread(() {
                string lbl;
                final switch (mode) {
                    case RepeatMode.none:
                        lbl = "Repeat: Off";
                        break;
                    case RepeatMode.all:
                        lbl = "Repeat: All";
                        break;
                    case RepeatMode.one:
                        lbl = "Repeat: One";
                        break;
                }
                gtk_button_set_label(_repeatBtn, lbl.toStringz);
            });
        };

        _controller.onShuffleChanged = (bool enabled) {
            runOnUiThread(() {
                gtk_button_set_label(_shuffleBtn, (enabled ? "Shuffle: On" : "Shuffle: Off").toStringz);
                if (enabled)
                    gtk_widget_add_css_class(_shuffleBtn, "ytdc-pill-active");
                else
                    gtk_widget_remove_css_class(_shuffleBtn, "ytdc-pill-active");
            });
        };

        _controller.onError = (string message) {
            runOnUiThread(() {
                gtk_label_set_text(_statusLabel, message.toStringz);
            });
        };

        _controller.onAuthPrompt = (string userCode, string verificationUrl) {
            runOnUiThread(() {
                showSignInDialog(userCode, verificationUrl);
            });
        };

        _controller.onAuthChanged = (bool signedIn) {
            runOnUiThread(() {
                closeSignInDialog();
                updateAccountButton();
                if (signedIn) {
                    gtk_label_set_text(_statusLabel, "Signed in".toStringz);
                    gtk_label_set_text(_playlistHint, "Loading playlists...".toStringz);
                    _controller.loadPlaylistsAsync();
                } else {
                    gtk_label_set_text(_statusLabel, "Signed out".toStringz);
                    renderPlaylists([]);
                }
            });
        };

        _controller.onAuthError = (string message) {
            runOnUiThread(() {
                closeSignInDialog();
                updateAccountButton();
                gtk_label_set_text(_statusLabel, message.toStringz);
            });
        };

        _controller.onRaiseRequested = () {
            runOnUiThread(() {
                gtk_window_present(_window);
            });
        };

        _controller.onQuitRequested = () {
            runOnUiThread(() {
                _controller.shutdown();
                g_application_quit(_app);
            });
        };
    }

    private void triggerSearch() {
        auto raw = gtk_editable_get_text(_searchEntry);
        if (raw is null)
            return;
        auto query = to!string(raw[0 .. strlen(raw)]).strip;
        if (query.length == 0)
            return;

        _activePlaylistId = "";
        gtk_label_set_text(_resultsHeading, "Searching...".toStringz);
        gtk_label_set_text(_resultsSubheading, query.toStringz);
        gtk_label_set_text(_statusLabel, "Searching...".toStringz);
        bool songsOnly = gtk_toggle_button_get_active(_songsOnlyToggle) != 0;
        _controller.searchAsync(query, songsOnly);
    }

    private void openPlaylistAtIndex(int idx) {
        if (idx < 0 || idx >= cast(int) _playlists.length)
            return;

        auto pl = _playlists[idx];
        if (pl.id == _activePlaylistId)
            return;

        _activePlaylistId = pl.id;
        gtk_label_set_text(_resultsHeading, pl.title.toStringz);
        gtk_label_set_text(_resultsSubheading, "Loading songs...".toStringz);
        gtk_label_set_text(_statusLabel, "Loading playlist...".toStringz);
        _controller.openPlaylistAsync(pl);
    }

    private void renderPlaylists(Playlist[] playlists) {
        _playlists = playlists;
        _playlistActions.length = 0;
        _activePlaylistId = "";
        gtk_list_box_remove_all(_playlistList);

        if (_controller.accountState() != AccountState.signedIn) {
            gtk_label_set_text(_playlistHint, "Sign in to browse your playlists, or paste any playlist URL in Search.".toStringz);
            gtk_widget_set_visible(_playlistHint, 1);
            return;
        }

        if (playlists.length == 0) {
            gtk_label_set_text(_playlistHint, "No playlists found on this account.".toStringz);
            gtk_widget_set_visible(_playlistHint, 1);
            return;
        }

        gtk_widget_set_visible(_playlistHint, 0);
        foreach (idx, pl; playlists) {
            auto act = new RowAction(this, idx);
            _playlistActions ~= act;

            auto row = gtk_list_box_row_new();
            auto hbox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
            gtk_widget_set_margin_top(hbox, 6);
            gtk_widget_set_margin_bottom(hbox, 6);
            gtk_widget_set_margin_start(hbox, 8);
            gtk_widget_set_margin_end(hbox, 6);

            auto icon = gtk_image_new_from_icon_name("folder-music-symbolic");
            gtk_widget_set_valign(icon, GTK_ALIGN_CENTER);

            auto textBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
            gtk_widget_set_hexpand(textBox, 1);

            auto titleLabel = gtk_label_new(pl.title.toStringz);
            gtk_label_set_xalign(titleLabel, 0.0f);
            gtk_label_set_ellipsize(titleLabel, PANGO_ELLIPSIZE_END);
            gtk_widget_add_css_class(titleLabel, "ytdc-track-title");

            string metaText;
            if (pl.count >= 0 && pl.author.length > 0)
                metaText = format("%d songs • %s", pl.count, pl.author);
            else if (pl.count >= 0)
                metaText = format("%d songs", pl.count);
            else if (pl.author.length > 0)
                metaText = pl.author;
            else
                metaText = "Click to view songs";

            auto metaLabel = gtk_label_new(metaText.toStringz);
            gtk_label_set_xalign(metaLabel, 0.0f);
            gtk_label_set_ellipsize(metaLabel, PANGO_ELLIPSIZE_END);
            gtk_widget_add_css_class(metaLabel, "ytdc-track-meta");

            gtk_box_append(textBox, titleLabel);
            gtk_box_append(textBox, metaLabel);

            auto playBtn = gtk_button_new_from_icon_name("media-playback-start-symbolic");
            gtk_widget_add_css_class(playBtn, "ytdc-icon-btn");
            gtk_widget_set_valign(playBtn, GTK_ALIGN_CENTER);
            gtk_widget_set_tooltip_text(playBtn, "Play playlist".toStringz);
            g_signal_connect_data(playBtn, "clicked", cast(GCallback) &onPlayPlaylistClicked, cast(void*) act, null, 0);

            gtk_box_append(hbox, icon);
            gtk_box_append(hbox, textBox);
            gtk_box_append(hbox, playBtn);
            gtk_list_box_row_set_child(row, hbox);
            gtk_list_box_append(_playlistList, row);
        }
    }

    private void renderSearchResults(Track[] tracks, string status = "") {
        foreach (slot; _resultArtSlots)
            slot.alive = false;
        _resultArtSlots.length = 0;

        _results = tracks;
        _resultActions.length = 0;
        gtk_list_box_remove_all(_resultsList);
        gtk_widget_set_visible(_playAllBtn, tracks.length > 0 ? 1 : 0);

        if (tracks.length == 0) {
            if (status.length > 0)
                gtk_label_set_text(_statusLabel, status.toStringz);
            auto emptyRow = gtk_list_box_row_new();
            auto emptyBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
            gtk_widget_set_margin_top(emptyBox, 48);
            gtk_widget_set_margin_bottom(emptyBox, 48);
            gtk_widget_set_halign(emptyBox, GTK_ALIGN_CENTER);

            auto msg = gtk_label_new(status.length > 0 ? status.toStringz : "No tracks to show.");
            gtk_widget_add_css_class(msg, "ytdc-track-meta");
            gtk_box_append(emptyBox, msg);
            gtk_list_box_row_set_child(emptyRow, emptyBox);
            gtk_list_box_append(_resultsList, emptyRow);
            return;
        }

        if (status.length > 0)
            gtk_label_set_text(_statusLabel, status.toStringz);

        foreach (idx, track; tracks) {
            auto act = new RowAction(this, idx);
            _resultActions ~= act;

            auto row = gtk_list_box_row_new();
            auto hbox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
            gtk_widget_set_margin_top(hbox, 6);
            gtk_widget_set_margin_bottom(hbox, 6);
            gtk_widget_set_margin_start(hbox, 10);
            gtk_widget_set_margin_end(hbox, 10);

            auto numLabel = gtk_label_new(format("%02d", idx + 1).toStringz);
            gtk_label_set_xalign(numLabel, 1.0f);
            gtk_widget_set_valign(numLabel, GTK_ALIGN_CENTER);
            gtk_widget_add_css_class(numLabel, "ytdc-track-index");

            auto artSlot = createArtSlot(40);
            _resultArtSlots ~= artSlot;
            bindArtwork(artSlot, track.thumbnailUrl);

            auto textBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
            gtk_widget_set_hexpand(textBox, 1);

            auto titleLabel = gtk_label_new(track.title.toStringz);
            gtk_label_set_xalign(titleLabel, 0.0f);
            gtk_label_set_ellipsize(titleLabel, PANGO_ELLIPSIZE_END);
            gtk_widget_add_css_class(titleLabel, "ytdc-track-title");

            string meta = track.artist;
            if (track.album.length > 0)
                meta ~= " • " ~ track.album;

            auto metaLabel = gtk_label_new(meta.toStringz);
            gtk_label_set_xalign(metaLabel, 0.0f);
            gtk_label_set_ellipsize(metaLabel, PANGO_ELLIPSIZE_END);
            gtk_widget_add_css_class(metaLabel, "ytdc-track-meta");

            gtk_box_append(textBox, titleLabel);
            gtk_box_append(textBox, metaLabel);

            auto durLabel = gtk_label_new(track.formattedDuration.toStringz);
            gtk_label_set_xalign(durLabel, 1.0f);
            gtk_widget_set_valign(durLabel, GTK_ALIGN_CENTER);
            gtk_widget_add_css_class(durLabel, "ytdc-duration");

            auto playBtn = gtk_button_new_from_icon_name("media-playback-start-symbolic");
            gtk_widget_add_css_class(playBtn, "ytdc-icon-btn");
            gtk_widget_set_valign(playBtn, GTK_ALIGN_CENTER);
            gtk_widget_set_tooltip_text(playBtn, "Play now".toStringz);
            g_signal_connect_data(playBtn, "clicked", cast(GCallback) &onPlayResultClicked, cast(void*) act, null, 0);

            auto queueBtn = gtk_button_new_from_icon_name("list-add-symbolic");
            gtk_widget_add_css_class(queueBtn, "ytdc-icon-btn");
            gtk_widget_set_valign(queueBtn, GTK_ALIGN_CENTER);
            gtk_widget_set_tooltip_text(queueBtn, "Add to queue".toStringz);
            g_signal_connect_data(queueBtn, "clicked", cast(GCallback) &onEnqueueResultClicked, cast(void*) act, null, 0);

            gtk_box_append(hbox, numLabel);
            gtk_box_append(hbox, artSlot.container);
            gtk_box_append(hbox, textBox);
            gtk_box_append(hbox, durLabel);
            gtk_box_append(hbox, playBtn);
            gtk_box_append(hbox, queueBtn);
            gtk_list_box_row_set_child(row, hbox);
            gtk_list_box_append(_resultsList, row);
        }
    }

    private void renderQueue(Track[] tracks, ptrdiff_t currentIndex) {
        foreach (slot; _queueArtSlots)
            slot.alive = false;
        _queueArtSlots.length = 0;

        _queueActions.length = 0;
        gtk_list_box_remove_all(_queueList);

        if (tracks.length == 0) {
            auto emptyRow = gtk_list_box_row_new();
            auto msg = gtk_label_new("Queue is empty");
            gtk_widget_set_margin_top(msg, 36);
            gtk_widget_set_margin_bottom(msg, 36);
            gtk_widget_add_css_class(msg, "ytdc-track-meta");
            gtk_list_box_row_set_child(emptyRow, msg);
            gtk_list_box_append(_queueList, emptyRow);
            return;
        }

        foreach (idx, track; tracks) {
            auto act = new RowAction(this, idx);
            _queueActions ~= act;

            auto row = gtk_list_box_row_new();
            if (cast(ptrdiff_t) idx == currentIndex)
                gtk_widget_add_css_class(row, "ytdc-active-row");

            auto hbox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
            gtk_widget_set_margin_top(hbox, 6);
            gtk_widget_set_margin_bottom(hbox, 6);
            gtk_widget_set_margin_start(hbox, 8);
            gtk_widget_set_margin_end(hbox, 6);

            auto artSlot = createArtSlot(36);
            _queueArtSlots ~= artSlot;
            bindArtwork(artSlot, track.thumbnailUrl);

            auto textBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
            gtk_widget_set_hexpand(textBox, 1);

            auto prefix = (cast(ptrdiff_t) idx == currentIndex) ? "▶ " : format("%d. ", idx + 1);
            auto titleLabel = gtk_label_new((prefix ~ track.title).toStringz);
            gtk_label_set_xalign(titleLabel, 0.0f);
            gtk_label_set_ellipsize(titleLabel, PANGO_ELLIPSIZE_END);
            gtk_widget_add_css_class(titleLabel, "ytdc-track-title");

            auto metaLabel = gtk_label_new((track.artist ~ " • " ~ track.formattedDuration).toStringz);
            gtk_label_set_xalign(metaLabel, 0.0f);
            gtk_label_set_ellipsize(metaLabel, PANGO_ELLIPSIZE_END);
            gtk_widget_add_css_class(metaLabel, "ytdc-track-meta");

            gtk_box_append(textBox, titleLabel);
            gtk_box_append(textBox, metaLabel);

            auto rmBtn = gtk_button_new_from_icon_name("list-remove-symbolic");
            gtk_widget_add_css_class(rmBtn, "ytdc-icon-btn");
            gtk_widget_set_valign(rmBtn, GTK_ALIGN_CENTER);
            gtk_widget_set_tooltip_text(rmBtn, "Remove from queue".toStringz);
            g_signal_connect_data(rmBtn, "clicked", cast(GCallback) &onRemoveQueueClicked, cast(void*) act, null, 0);

            gtk_box_append(hbox, artSlot.container);
            gtk_box_append(hbox, textBox);
            gtk_box_append(hbox, rmBtn);
            gtk_list_box_row_set_child(row, hbox);
            gtk_list_box_append(_queueList, row);
        }

        if (currentIndex >= 0) {
            auto activeRow = gtk_list_box_get_row_at_index(_queueList, cast(int) currentIndex);
            if (activeRow !is null)
                gtk_list_box_select_row(_queueList, activeRow);
        }
    }

    private void updateTransportState(PlaybackState state, const(Track)* track) {
        if (state == PlaybackState.playing) {
            gtk_button_set_icon_name(_playPauseBtn, "media-playback-pause-symbolic");
            bool started = _lastDuration > 0.0;
            gtk_label_set_text(_statusLabel, (started ? "Playing" : "Buffering stream...").toStringz);
        } else if (state == PlaybackState.paused) {
            gtk_button_set_icon_name(_playPauseBtn, "media-playback-start-symbolic");
            gtk_label_set_text(_statusLabel, "Paused".toStringz);
        } else {
            gtk_button_set_icon_name(_playPauseBtn, "media-playback-start-symbolic");
            gtk_label_set_text(_statusLabel, "Stopped".toStringz);
            updateProgress(0.0, 0.0);
        }

        syncVisualizerState(state);

        if (track !is null) {
            gtk_label_set_text(_nowTitle, track.title.toStringz);
            gtk_label_set_text(_nowArtist, track.artist.toStringz);
            bindArtwork(_nowArtSlot, track.thumbnailUrl);
        } else if (state == PlaybackState.stopped) {
            gtk_label_set_text(_nowTitle, "Nothing playing".toStringz);
            gtk_label_set_text(_nowArtist, "Search or pick a playlist".toStringz);
            bindArtwork(_nowArtSlot, "");
        }
    }

    private ArtSlot createArtSlot(int size) {
        auto slot = new ArtSlot();
        slot.size = size;
        slot.container = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0);
        gtk_widget_set_size_request(slot.container, size, size);
        gtk_widget_set_valign(slot.container, GTK_ALIGN_CENTER);
        gtk_widget_set_halign(slot.container, GTK_ALIGN_CENTER);
        gtk_widget_add_css_class(slot.container, "ytdc-art-box");
        gtk_widget_set_overflow(slot.container, GTK_OVERFLOW_HIDDEN);

        slot.fallbackIcon = gtk_image_new_from_icon_name("audio-x-generic-symbolic");
        gtk_image_set_pixel_size(slot.fallbackIcon, size / 2);
        gtk_widget_set_hexpand(slot.fallbackIcon, 1);
        gtk_widget_set_vexpand(slot.fallbackIcon, 1);

        slot.picture = gtk_picture_new();
        gtk_picture_set_content_fit(slot.picture, GTK_CONTENT_FIT_COVER);
        gtk_picture_set_can_shrink(slot.picture, 1);
        gtk_widget_set_size_request(slot.picture, size, size);
        gtk_widget_set_visible(slot.picture, 0);

        gtk_box_append(slot.container, slot.fallbackIcon);
        gtk_box_append(slot.container, slot.picture);
        return slot;
    }

    private void bindArtwork(ArtSlot slot, string url) {
        if (slot is null)
            return;
        slot.expectedUrl = url;
        if (url.length == 0 || !ArtCache.isAllowedThumbUrl(url)) {
            gtk_picture_set_paintable(slot.picture, null);
            gtk_widget_set_visible(slot.picture, 0);
            gtk_widget_set_visible(slot.fallbackIcon, 1);
            return;
        }

        if (auto cachedTex = url in _textureCache) {
            gtk_picture_set_paintable(slot.picture, *cachedTex);
            gtk_widget_set_visible(slot.fallbackIcon, 0);
            gtk_widget_set_visible(slot.picture, 1);
            return;
        }

        gtk_picture_set_paintable(slot.picture, null);
        gtk_widget_set_visible(slot.picture, 0);
        gtk_widget_set_visible(slot.fallbackIcon, 1);

        _artCache.fetchAsync(url, (string loadedUrl, immutable(ubyte)[] bytes) {
            runOnUiThread(() {
                applyArtworkBytes(slot, loadedUrl, bytes);
            });
        });
    }

    private void applyArtworkBytes(ArtSlot slot, string url, immutable(ubyte)[] bytes) {
        gpointer tex = null;
        if (auto existing = url in _textureCache) {
            tex = *existing;
        } else if (bytes.length > 0) {
            auto gbytes = g_bytes_new(bytes.ptr, bytes.length);
            gpointer err = null;
            tex = gdk_texture_new_from_bytes(gbytes, &err);
            g_bytes_unref(gbytes);
            if (err !is null)
                g_error_free(err);

            if (tex !is null) {
                if (_textureOrder.length >= ArtCache.MAX_ENTRIES) {
                    auto oldest = _textureOrder[0];
                    _textureOrder = _textureOrder[1 .. $];
                    if (auto oldPtr = oldest in _textureCache) {
                        g_object_unref(*oldPtr);
                        _textureCache.remove(oldest);
                    }
                }
                _textureOrder ~= url;
                _textureCache[url] = tex;
            }
        }

        if (tex is null || slot is null || !slot.alive || slot.expectedUrl != url)
            return;

        gtk_picture_set_paintable(slot.picture, tex);
        gtk_widget_set_visible(slot.fallbackIcon, 0);
        gtk_widget_set_visible(slot.picture, 1);
    }

    private void clearTextureCache() {
        foreach (_, tex; _textureCache) {
            if (tex !is null)
                g_object_unref(tex);
        }
        _textureCache.clear();
        _textureOrder.length = 0;
    }

    private void updateProgress(double pos, double dur) {
        _programmaticSeekUpdate = true;
        scope (exit)
            _programmaticSeekUpdate = false;

        if (dur > 0.0) {
            if (dur != _lastDuration) {
                gtk_adjustment_set_upper(_seekAdjustment, dur);
                _lastDuration = dur;
                if (_controller.player.state == PlaybackState.playing)
                    gtk_label_set_text(_statusLabel, "Playing".toStringz);
            }
            gtk_range_set_value(_seekScale, pos);
            gtk_label_set_text(_elapsedLabel, formatDuration(cast(long) pos).toStringz);
            gtk_label_set_text(_durationLabel, formatDuration(cast(long) dur).toStringz);
        } else {
            gtk_adjustment_set_upper(_seekAdjustment, 100.0);
            gtk_range_set_value(_seekScale, 0.0);
            _lastDuration = 0.0;
            gtk_label_set_text(_elapsedLabel, "0:00".toStringz);
            gtk_label_set_text(_durationLabel, "0:00".toStringz);
        }
    }

    private void toggleMute() {
        _programmaticVolumeUpdate = true;
        scope (exit)
            _programmaticVolumeUpdate = false;

        if (_muted) {
            _muted = false;
            double restore = _unmutedVolume > 0.0 ? _unmutedVolume : 80.0;
            gtk_range_set_value(_volumeScale, restore);
            gtk_button_set_icon_name(_muteBtn, "audio-volume-medium-symbolic");
            _controller.setVolume(restore);
        } else {
            double cur = gtk_range_get_value(_volumeScale);
            if (cur > 0.0)
                _unmutedVolume = cur;
            _muted = true;
            gtk_range_set_value(_volumeScale, 0.0);
            gtk_button_set_icon_name(_muteBtn, "audio-volume-muted-symbolic");
            _controller.setVolume(0.0);
        }
    }

    private void updateAccountButton() {
        final switch (_controller.accountState()) {
            case AccountState.signedIn:
                gtk_button_set_label(_accountBtn, "Sign out");
                gtk_widget_set_tooltip_text(_accountBtn, "Remove the saved sign-in from this machine".toStringz);
                break;
            case AccountState.waiting:
                gtk_button_set_label(_accountBtn, "Signing in...");
                gtk_widget_set_tooltip_text(_accountBtn, "Waiting for Google sign-in in your browser".toStringz);
                break;
            case AccountState.signedOut:
                gtk_button_set_label(_accountBtn, "Sign in");
                gtk_widget_set_tooltip_text(_accountBtn, "Sign in on Google's site. Your password is not saved here.".toStringz);
                break;
        }
    }

    private void showHelpDialog() {
        if (_helpWindow !is null) {
            gtk_window_present(_helpWindow);
            return;
        }

        _helpWindow = gtk_window_new();
        gtk_window_set_title(_helpWindow, "YTDC Shortcuts".toStringz);
        gtk_window_set_default_size(_helpWindow, 360, 290);
        gtk_window_set_transient_for(_helpWindow, _window);
        gtk_window_set_modal(_helpWindow, 1);
        gtk_widget_add_css_class(_helpWindow, "ytdc-window");
        g_signal_connect_data(_helpWindow, "close-request", cast(GCallback) &onHelpCloseRequest, cast(void*) this, null, 0);

        auto box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
        gtk_widget_set_margin_top(box, 18);
        gtk_widget_set_margin_bottom(box, 18);
        gtk_widget_set_margin_start(box, 20);
        gtk_widget_set_margin_end(box, 20);

        immutable string[2][] shortcuts = [
            ["Ctrl+K  or  /", "Focus search bar"],
            ["Escape", "Leave search bar"],
            ["Space", "Play / Pause"],
            ["N  /  P", "Next / Previous track"],
            ["S", "Toggle shuffle"],
            ["R", "Cycle repeat mode"],
            ["M", "Mute / Unmute"],
            ["V", "Cycle waveform visualizer"],
            ["Ctrl+Q", "Quit YTDC"],
        ];

        foreach (pair; shortcuts) {
            auto row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 16);
            auto k = gtk_label_new(pair[0].toStringz);
            gtk_label_set_xalign(k, 0.0f);
            gtk_widget_set_size_request(k, 130, -1);
            gtk_widget_add_css_class(k, "ytdc-track-title");

            auto desc = gtk_label_new(pair[1].toStringz);
            gtk_label_set_xalign(desc, 0.0f);
            gtk_widget_add_css_class(desc, "ytdc-track-meta");

            gtk_box_append(row, k);
            gtk_box_append(row, desc);
            gtk_box_append(box, row);
        }

        gtk_window_set_child(_helpWindow, box);
        gtk_window_present(_helpWindow);
    }

    private void showSignInDialog(string userCode, string verificationUrl) {
        _activeSignInUrl = verificationUrl;
        if (_signInWindow is null) {
            _signInWindow = gtk_window_new();
            gtk_window_set_title(_signInWindow, "Sign in to YouTube Music".toStringz);
            gtk_window_set_default_size(_signInWindow, 440, 250);
            gtk_window_set_transient_for(_signInWindow, _window);
            gtk_window_set_modal(_signInWindow, 1);
            gtk_widget_add_css_class(_signInWindow, "ytdc-window");

            g_signal_connect_data(_signInWindow, "close-request", cast(GCallback) &onSignInCloseRequest, cast(void*) this, null, 0);

            auto box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 12);
            gtk_widget_set_margin_top(box, 18);
            gtk_widget_set_margin_bottom(box, 18);
            gtk_widget_set_margin_start(box, 20);
            gtk_widget_set_margin_end(box, 20);

            auto info = gtk_label_new("Sign in on Google's page in your browser using the code below:");
            gtk_label_set_wrap(info, 1);
            gtk_label_set_xalign(info, 0.0f);

            _signInCodeLabel = gtk_label_new(userCode.toStringz);
            gtk_label_set_selectable(_signInCodeLabel, 1);
            gtk_widget_add_css_class(_signInCodeLabel, "ytdc-user-code");

            _signInUrlLabel = gtk_label_new(verificationUrl.toStringz);
            gtk_label_set_wrap(_signInUrlLabel, 1);
            gtk_label_set_selectable(_signInUrlLabel, 1);
            gtk_label_set_xalign(_signInUrlLabel, 0.0f);
            gtk_widget_add_css_class(_signInUrlLabel, "ytdc-track-meta");

            auto btnRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
            gtk_widget_set_halign(btnRow, GTK_ALIGN_END);

            auto openBtn = gtk_button_new_with_label("Open browser");
            gtk_widget_add_css_class(openBtn, "ytdc-accent-btn");
            g_signal_connect_data(openBtn, "clicked", cast(GCallback) &onOpenSignInClicked, cast(void*) this, null, 0);

            auto cancelBtn = gtk_button_new_with_label("Cancel");
            gtk_widget_add_css_class(cancelBtn, "ytdc-pill-btn");
            g_signal_connect_data(cancelBtn, "clicked", cast(GCallback) &onCancelSignInClicked, cast(void*) this, null, 0);

            gtk_box_append(btnRow, cancelBtn);
            gtk_box_append(btnRow, openBtn);

            gtk_box_append(box, info);
            gtk_box_append(box, _signInCodeLabel);
            gtk_box_append(box, _signInUrlLabel);
            gtk_box_append(box, btnRow);

            gtk_window_set_child(_signInWindow, box);
        } else {
            gtk_label_set_text(_signInCodeLabel, userCode.toStringz);
            gtk_label_set_text(_signInUrlLabel, verificationUrl.toStringz);
        }

        gtk_window_present(_signInWindow);
    }

    private void closeSignInDialog() {
        if (_signInWindow !is null) {
            gtk_window_destroy(_signInWindow);
            _signInWindow = null;
            _signInCodeLabel = null;
            _signInUrlLabel = null;
        }
    }

    private void handleAccountClicked() {
        final switch (_controller.accountState()) {
            case AccountState.signedIn:
                _controller.signOut();
                break;
            case AccountState.waiting:
                _controller.cancelSignIn();
                closeSignInDialog();
                updateAccountButton();
                gtk_label_set_text(_statusLabel, "Sign in cancelled".toStringz);
                break;
            case AccountState.signedOut:
                gtk_label_set_text(_statusLabel, "Starting sign in...".toStringz);
                _controller.startSignIn();
                updateAccountButton();
                break;
        }
    }

    private void stopVisualizer() {
        if (_vizTimerId != 0) {
            g_source_remove(_vizTimerId);
            _vizTimerId = 0;
        }
        if (_visualizer !is null)
            _visualizer.stop();
    }

    private void syncVisualizerState(PlaybackState state) {
        if (_vizMode == 2) {
            stopVisualizer();
            if (_vizBox !is null)
                gtk_widget_set_visible(_vizBox, 0);
            return;
        }

        bool active = (state == PlaybackState.playing);
        if (_vizMode == 1) {
            gtk_drawing_area_set_content_height(_vizArea, 168);
            gtk_widget_set_visible(_vizBox, 1);
        } else {
            gtk_drawing_area_set_content_height(_vizArea, 68);
            gtk_widget_set_visible(_vizBox, active ? 1 : 0);
        }

        if (active) {
            _visualizer.start();
            if (_vizTimerId == 0)
                _vizTimerId = g_timeout_add(16, &onVizTick, cast(void*) this);
        } else {
            _visualizer.stop();
            if (_vizMode == 0 && _vizTimerId != 0) {
                g_source_remove(_vizTimerId);
                _vizTimerId = 0;
            }
        }
    }

    private void cycleVisualizerMode() {
        _vizMode = (_vizMode + 1) % 3;
        final switch (_vizMode) {
            case 0:
                gtk_button_set_label(_vizBtn, "Wave");
                break;
            case 1:
                gtk_button_set_label(_vizBtn, "Wave+");
                break;
            case 2:
                gtk_button_set_label(_vizBtn, "Wave: Off");
                break;
        }
        syncVisualizerState(_controller.player.state);
        if (_vizArea !is null)
            gtk_widget_queue_draw(_vizArea);
    }

    private void drawWaveform(gpointer cr, int width, int height) {
        if (width <= 8 || height <= 8)
            return;

        float[AudioVisualizer.WAVE_POINTS] pts;
        double rms = 0.0;
        double phase = 0.0;
        _visualizer.snapshot(pts, rms, phase);

        double w = cast(double) width;
        double h = cast(double) height;
        double midY = h * 0.5;
        double amp = h * 0.42;

        // Theme-matched dark oscilloscope stage (uses darker_background from active theme).
        cairo_set_source_rgba(cr, _vizBgRgb[0], _vizBgRgb[1], _vizBgRgb[2], 1.0);
        cairo_rectangle(cr, 0.0, 0.0, w, h);
        cairo_fill(cr);

        double r = _accentRgb[0];
        double g = _accentRgb[1];
        double b = _accentRgb[2];

        // Subtle ambient center band pulsing with RMS energy.
        cairo_set_source_rgba(cr, r, g, b, 0.03 + rms * 0.10);
        cairo_rectangle(cr, 0.0, midY - h * 0.24, w, h * 0.48);
        cairo_fill(cr);

        // Faint horizon guide line.
        cairo_set_source_rgba(cr, r, g, b, 0.12);
        cairo_set_line_width(cr, 1.0);
        cairo_move_to(cr, 0.0, midY);
        cairo_line_to(cr, w, midY);
        cairo_stroke(cr);

        cairo_set_line_cap(cr, CAIRO_LINE_CAP_ROUND);
        cairo_set_line_join(cr, CAIRO_LINE_JOIN_ROUND);

        enum size_t N = AudioVisualizer.WAVE_POINTS;
        double[N] ysPrimary;
        double[N] ysHarmonic;

        foreach (i; 0 .. N) {
            double t = cast(double) i / cast(double)(N - 1);
            double edge = sin(3.141592653589793 * t);
            double idleBreath = sin(phase + t * 8.0) * 0.045 * edge;
            double ripple = sin(phase * 1.45 - t * 11.0) * (0.04 + rms * 0.07) * edge;

            ysPrimary[i] = midY - (pts[i] + idleBreath) * amp;
            ysHarmonic[i] = midY + (pts[i] * 0.58 + ripple) * amp;
        }

        // Secondary Xbox-style harmonic plasma ribbon using theme secondary accent (cyan/green).
        double r2 = _accent2Rgb[0];
        double g2 = _accent2Rgb[1];
        double b2 = _accent2Rgb[2];

        traceSmoothWave(cr, ysHarmonic, w);
        cairo_set_source_rgba(cr, r2, g2, b2, 0.14 + rms * 0.10);
        cairo_set_line_width(cr, 6.0);
        cairo_stroke(cr);

        traceSmoothWave(cr, ysHarmonic, w);
        cairo_set_source_rgba(cr, r2, g2, b2, 0.42 + rms * 0.20);
        cairo_set_line_width(cr, 1.8);
        cairo_stroke(cr);

        // Primary Xbox oscilloscope ribbon: outer aura, mid glow, bright incandescent core.
        traceSmoothWave(cr, ysPrimary, w);
        cairo_set_source_rgba(cr, r, g, b, 0.12 + rms * 0.12);
        cairo_set_line_width(cr, 10.0);
        cairo_stroke(cr);

        traceSmoothWave(cr, ysPrimary, w);
        cairo_set_source_rgba(cr, r, g, b, 0.36 + rms * 0.22);
        cairo_set_line_width(cr, 4.2);
        cairo_stroke(cr);

        double rc = r * 0.35 + 0.65;
        double gc = g * 0.35 + 0.65;
        double bc = b * 0.35 + 0.65;
        traceSmoothWave(cr, ysPrimary, w);
        cairo_set_source_rgba(cr, rc, gc, bc, 0.92);
        cairo_set_line_width(cr, 1.7);
        cairo_stroke(cr);
    }

    private static void traceSmoothWave(gpointer cr, const(double)[] ys, double width) {
        if (ys.length < 2)
            return;
        double step = width / cast(double)(ys.length - 1);
        cairo_move_to(cr, 0.0, ys[0]);
        for (size_t i = 0; i + 1 < ys.length; ++i) {
            double x0 = cast(double) i * step;
            double x1 = cast(double)(i + 1) * step;
            double mx = (x0 + x1) * 0.5;
            double my = (ys[i] + ys[i + 1]) * 0.5;
            cairo_curve_to(cr, x0, ys[i], x0, ys[i], mx, my);
        }
        cairo_line_to(cr, width, ys[$ - 1]);
    }

    private static double[3] parseHexRgb(string hex, double[3] fallback) {
        if (hex.length != 7 || hex[0] != '#')
            return fallback;
        try {
            double r = to!int(hex[1 .. 3], 16) / 255.0;
            double g = to!int(hex[3 .. 5], 16) / 255.0;
            double b = to!int(hex[5 .. 7], 16) / 255.0;
            return [r, g, b];
        } catch (Exception) {
            return fallback;
        }
    }

    // GTK C Signal Callbacks
    private extern (C) static void onDesktopThemeChanged(void* ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self.applyTheme();
    }

    private extern (C) static void onPortalAppearanceChanged(int colorScheme, int hasAccent, double r, double g, double b, void* ud) {
        auto self = cast(MainWindow) ud;
        if (self is null)
            return;
        self._portalColorScheme = colorScheme;
        self._portalHasAccent = (hasAccent != 0);
        self._portalR = r;
        self._portalG = g;
        self._portalB = b;
        self.applyTheme();
    }

    private extern (C) static void onDrawWaveform(gpointer, gpointer cr, int width, int height, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self.drawWaveform(cr, width, height);
    }

    private extern (C) static int onVizTick(gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self is null)
            return 0;
        if (self._controller.player.state != PlaybackState.playing)
            self._visualizer.decayFrame();
        if (self._vizArea !is null)
            gtk_widget_queue_draw(self._vizArea);
        return 1;
    }

    private extern (C) static void onVizToggleClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self.cycleVisualizerMode();
    }

    private extern (C) static int onCloseRequest(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null) {
            self.stopDesktopWatchers();
            self.stopVisualizer();
            self.clearTextureCache();
            self._controller.shutdown();
        }
        return 0;
    }

    private extern (C) static int onHelpCloseRequest(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self._helpWindow = null;
        return 0;
    }

    private extern (C) static int onSignInCloseRequest(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null) {
            self._controller.cancelSignIn();
            self._signInWindow = null;
            self._signInCodeLabel = null;
            self._signInUrlLabel = null;
            self.updateAccountButton();
            gtk_label_set_text(self._statusLabel, "Sign in cancelled".toStringz);
        }
        return 0;
    }

    private extern (C) static void onOpenSignInClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null && self._activeSignInUrl.length > 0)
            self._controller.openSignInPage(self._activeSignInUrl);
    }

    private extern (C) static void onCancelSignInClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null) {
            self._controller.cancelSignIn();
            self.closeSignInDialog();
            self.updateAccountButton();
            gtk_label_set_text(self._statusLabel, "Sign in cancelled".toStringz);
        }
    }

    private extern (C) static void onHelpClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self.showHelpDialog();
    }

    private extern (C) static void onSearchActivate(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self.triggerSearch();
    }

    private extern (C) static void onAccountClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self.handleAccountClicked();
    }

    private extern (C) static void onReloadPlaylists(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self._controller.loadPlaylistsAsync();
    }

    private extern (C) static void onPlaylistActivated(gpointer, gpointer row, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self is null || row is null)
            return;
        self.openPlaylistAtIndex(gtk_list_box_row_get_index(row));
    }

    private extern (C) static void onPlaylistSelected(gpointer, gpointer row, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self is null || row is null)
            return;
        self.openPlaylistAtIndex(gtk_list_box_row_get_index(row));
    }

    private extern (C) static void onPlayPlaylistClicked(gpointer, gpointer ud) {
        auto act = cast(RowAction) ud;
        if (act !is null && act.index < act.win._playlists.length)
            act.win._controller.playPlaylistAsync(act.win._playlists[act.index]);
    }

    private extern (C) static void onPlayAllClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null && self._results.length > 0)
            self._controller.playTracks(self._results);
    }

    private void playResultAtIndex(size_t idx) {
        if (idx >= _results.length)
            return;
        if (_activePlaylistId.length > 0)
            _controller.playTracks(_results, cast(ptrdiff_t) idx);
        else
            _controller.playTrack(_results[idx]);
    }

    private extern (C) static void onResultActivated(gpointer, gpointer row, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self is null || row is null)
            return;
        int idx = gtk_list_box_row_get_index(row);
        if (idx >= 0)
            self.playResultAtIndex(cast(size_t) idx);
    }

    private extern (C) static void onPlayResultClicked(gpointer, gpointer ud) {
        auto act = cast(RowAction) ud;
        if (act !is null)
            act.win.playResultAtIndex(act.index);
    }

    private extern (C) static void onEnqueueResultClicked(gpointer, gpointer ud) {
        auto act = cast(RowAction) ud;
        if (act !is null && act.index < act.win._results.length)
            act.win._controller.enqueueTrack(act.win._results[act.index]);
    }

    private extern (C) static void onQueueActivated(gpointer, gpointer row, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self is null || row is null)
            return;
        int idx = gtk_list_box_row_get_index(row);
        if (idx >= 0)
            self._controller.playQueueIndex(idx);
    }

    private extern (C) static void onRemoveQueueClicked(gpointer, gpointer ud) {
        auto act = cast(RowAction) ud;
        if (act !is null)
            act.win._controller.removeQueueIndex(cast(ptrdiff_t) act.index);
    }

    private extern (C) static void onClearQueue(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self._controller.clearQueue();
    }

    private extern (C) static void onPreviousClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self._controller.previousTrack();
    }

    private extern (C) static void onPlayPauseClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self._controller.togglePause();
    }

    private extern (C) static void onNextClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self._controller.nextTrack(true);
    }

    private extern (C) static void onRepeatClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self._controller.cycleRepeatMode();
    }

    private extern (C) static void onShuffleClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self._controller.toggleShuffle();
    }

    private extern (C) static void onMuteClicked(gpointer, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self !is null)
            self.toggleMute();
    }

    private extern (C) static void onSeekChanged(gpointer scale, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self is null || self._programmaticSeekUpdate)
            return;
        self._controller.seek(gtk_range_get_value(scale));
    }

    private extern (C) static void onVolumeChanged(gpointer scale, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self is null || self._programmaticVolumeUpdate)
            return;
        double val = gtk_range_get_value(scale);
        self._muted = (val <= 0.0);
        if (val > 0.0) {
            self._unmutedVolume = val;
            gtk_button_set_icon_name(self._muteBtn, "audio-volume-medium-symbolic");
        } else {
            gtk_button_set_icon_name(self._muteBtn, "audio-volume-muted-symbolic");
        }
        self._controller.setVolume(val);
    }

    private extern (C) static int onKeyPressed(gpointer, uint keyval, uint, uint state, gpointer ud) {
        auto self = cast(MainWindow) ud;
        if (self is null)
            return 0;

        bool ctrl = (state & GDK_CONTROL_MASK) != 0;
        if (ctrl && keyval == GDK_KEY_q) {
            self.stopDesktopWatchers();
            self.stopVisualizer();
            self.clearTextureCache();
            self._controller.shutdown();
            g_application_quit(self._app);
            return 1;
        }
        if (ctrl && keyval == GDK_KEY_k) {
            gtk_widget_grab_focus(self._searchEntry);
            return 1;
        }
        if (keyval == GDK_KEY_F1) {
            self.showHelpDialog();
            return 1;
        }

        // Let the search entry (including its internal GtkText child) consume typing keys unless Escape is pressed.
        auto focusWidget = gtk_window_get_focus(self._window);
        bool typingInSearch = focusWidget == self._searchEntry
            || (focusWidget !is null && gtk_widget_is_ancestor(focusWidget, self._searchEntry) != 0);
        if (typingInSearch) {
            if (keyval == GDK_KEY_Escape) {
                gtk_widget_grab_focus(self._resultsList);
                return 1;
            }
            return 0;
        }

        switch (keyval) {
            case GDK_KEY_slash:
                gtk_widget_grab_focus(self._searchEntry);
                return 1;
            case GDK_KEY_question:
                self.showHelpDialog();
                return 1;
            case GDK_KEY_space:
                self._controller.togglePause();
                return 1;
            case GDK_KEY_n:
                self._controller.nextTrack(true);
                return 1;
            case GDK_KEY_p:
                self._controller.previousTrack();
                return 1;
            case GDK_KEY_r:
                self._controller.cycleRepeatMode();
                return 1;
            case GDK_KEY_s:
                self._controller.toggleShuffle();
                return 1;
            case GDK_KEY_m:
                self.toggleMute();
                return 1;
            case GDK_KEY_v:
                self.cycleVisualizerMode();
                return 1;
            default:
                return 0;
        }
    }
}
