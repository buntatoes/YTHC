module ytdc.gtk_c;

import core.stdc.config : c_long, c_ulong;

extern (C):

alias gboolean = int;
alias gint = int;
alias guint = uint;
alias gsize = size_t;
alias gpointer = void*;
alias GCallback = void function();
alias GSourceFunc = gboolean function(gpointer user_data);
alias GtkDrawingAreaDrawFunc = void function(gpointer drawing_area, gpointer cr, int width, int height, gpointer user_data);

nothrow @nogc:

enum gint GTK_ORIENTATION_HORIZONTAL = 0;
enum gint GTK_ORIENTATION_VERTICAL = 1;

enum gint GTK_SELECTION_NONE = 0;
enum gint GTK_SELECTION_SINGLE = 1;

enum gint GTK_ALIGN_FILL = 0;
enum gint GTK_ALIGN_START = 1;
enum gint GTK_ALIGN_END = 2;
enum gint GTK_ALIGN_CENTER = 3;

enum gint GTK_CONTENT_FIT_COVER = 2;
enum gint GTK_OVERFLOW_HIDDEN = 1;

enum gint PANGO_ELLIPSIZE_END = 3;
enum guint GTK_STYLE_PROVIDER_PRIORITY_APPLICATION = 600;
enum gint G_APPLICATION_DEFAULT_FLAGS = 0;

enum gint CAIRO_LINE_CAP_ROUND = 1;
enum gint CAIRO_LINE_JOIN_ROUND = 1;

enum guint GDK_CONTROL_MASK = 1 << 2;
enum guint GDK_KEY_Escape = 0xff1b;
enum guint GDK_KEY_F1 = 0xffbe;
enum guint GDK_KEY_space = 0x020;
enum guint GDK_KEY_slash = 0x02f;
enum guint GDK_KEY_question = 0x03f;
enum guint GDK_KEY_k = 0x06b;
enum guint GDK_KEY_m = 0x06d;
enum guint GDK_KEY_n = 0x06e;
enum guint GDK_KEY_p = 0x070;
enum guint GDK_KEY_q = 0x071;
enum guint GDK_KEY_r = 0x072;
enum guint GDK_KEY_s = 0x073;
enum guint GDK_KEY_v = 0x076;

// GLib / GObject
guint g_idle_add(GSourceFunc func, gpointer data);
guint g_timeout_add(guint interval, GSourceFunc func, gpointer data);
gboolean g_source_remove(guint tag);
c_ulong g_signal_connect_data(
    gpointer instance,
    const(char)* detailed_signal,
    GCallback c_handler,
    gpointer data,
    gpointer destroy_data,
    gint connect_flags
);
gpointer g_object_ref(gpointer object);
void g_object_unref(gpointer object);
gpointer g_bytes_new(const(void)* data, gsize size);
void g_bytes_unref(gpointer bytes);
void g_error_free(gpointer error);

// GIO / GApplication
int g_application_run(gpointer application, int argc, char** argv);
void g_application_quit(gpointer application);

// GDK / GdkTexture
gpointer gdk_display_get_default();
gpointer gdk_texture_new_from_bytes(gpointer bytes, gpointer* error);

// GTK Application & Window
gpointer gtk_application_new(const(char)* application_id, gint flags);
gpointer gtk_application_window_new(gpointer application);
gpointer gtk_window_new();
void gtk_window_set_title(gpointer window, const(char)* title);
void gtk_window_set_default_size(gpointer window, gint width, gint height);
void gtk_window_set_child(gpointer window, gpointer child);
void gtk_window_set_titlebar(gpointer window, gpointer titlebar);
void gtk_window_set_transient_for(gpointer window, gpointer parent);
void gtk_window_set_modal(gpointer window, gboolean modal);
void gtk_window_set_default_icon_name(const(char)* name);
void gtk_window_present(gpointer window);
void gtk_window_close(gpointer window);
void gtk_window_destroy(gpointer window);

// Icon theme & CSS
gpointer gtk_icon_theme_get_for_display(gpointer display);
void gtk_icon_theme_add_search_path(gpointer self, const(char)* path);
gpointer gtk_css_provider_new();
void gtk_css_provider_load_from_string(gpointer css_provider, const(char)* str);
void gtk_style_context_add_provider_for_display(gpointer display, gpointer provider, guint priority);

// Layout & Containers
gpointer gtk_header_bar_new();
void gtk_header_bar_set_title_widget(gpointer bar, gpointer title_widget);
void gtk_header_bar_pack_start(gpointer bar, gpointer child);
void gtk_header_bar_pack_end(gpointer bar, gpointer child);

gpointer gtk_box_new(gint orientation, gint spacing);
void gtk_box_append(gpointer box, gpointer child);

gpointer gtk_paned_new(gint orientation);
void gtk_paned_set_start_child(gpointer paned, gpointer child);
void gtk_paned_set_end_child(gpointer paned, gpointer child);
void gtk_paned_set_resize_start_child(gpointer paned, gboolean resize);
void gtk_paned_set_resize_end_child(gpointer paned, gboolean resize);
void gtk_paned_set_shrink_start_child(gpointer paned, gboolean shrink);
void gtk_paned_set_shrink_end_child(gpointer paned, gboolean shrink);
void gtk_paned_set_position(gpointer paned, gint position);

gpointer gtk_scrolled_window_new();
void gtk_scrolled_window_set_child(gpointer scrolled_window, gpointer child);

gpointer gtk_list_box_new();
void gtk_list_box_set_selection_mode(gpointer box, gint mode);
void gtk_list_box_set_activate_on_single_click(gpointer box, gboolean single);
void gtk_list_box_append(gpointer box, gpointer child);
void gtk_list_box_remove_all(gpointer box);
void gtk_list_box_select_row(gpointer box, gpointer row);
gpointer gtk_list_box_get_row_at_index(gpointer box, gint index_);
gpointer gtk_list_box_row_new();
void gtk_list_box_row_set_child(gpointer row, gpointer child);
gint gtk_list_box_row_get_index(gpointer row);
gpointer gtk_separator_new(gint orientation);

// Widgets
gpointer gtk_label_new(const(char)* str);
void gtk_label_set_text(gpointer label, const(char)* str);
void gtk_label_set_xalign(gpointer label, float xalign);
void gtk_label_set_ellipsize(gpointer label, gint mode);
void gtk_label_set_wrap(gpointer label, gboolean wrap);
void gtk_label_set_selectable(gpointer label, gboolean setting);

gpointer gtk_button_new_with_label(const(char)* label);
gpointer gtk_button_new_from_icon_name(const(char)* icon_name);
void gtk_button_set_label(gpointer button, const(char)* label);
void gtk_button_set_icon_name(gpointer button, const(char)* icon_name);

gpointer gtk_toggle_button_new_with_label(const(char)* label);
void gtk_toggle_button_set_active(gpointer toggle_button, gboolean is_active);
gboolean gtk_toggle_button_get_active(gpointer toggle_button);

gpointer gtk_search_entry_new();
void gtk_search_entry_set_placeholder_text(gpointer entry, const(char)* text);
const(char)* gtk_editable_get_text(gpointer editable);
void gtk_editable_set_text(gpointer editable, const(char)* text);
void gtk_editable_set_width_chars(gpointer editable, gint n_chars);

gpointer gtk_adjustment_new(double value, double lower, double upper, double step_increment, double page_increment, double page_size);
void gtk_adjustment_set_upper(gpointer adjustment, double upper);
gpointer gtk_scale_new(gint orientation, gpointer adjustment);
void gtk_scale_set_draw_value(gpointer scale, gboolean draw_value);
double gtk_range_get_value(gpointer range);
void gtk_range_set_value(gpointer range, double value);

gpointer gtk_image_new_from_icon_name(const(char)* icon_name);
void gtk_image_set_pixel_size(gpointer image, gint pixel_size);

gpointer gtk_picture_new();
void gtk_picture_set_paintable(gpointer self, gpointer paintable);
void gtk_picture_set_content_fit(gpointer self, gint content_fit);
void gtk_picture_set_can_shrink(gpointer self, gboolean can_shrink);

gpointer gtk_drawing_area_new();
void gtk_drawing_area_set_content_height(gpointer self, gint height);
void gtk_drawing_area_set_draw_func(gpointer self, GtkDrawingAreaDrawFunc draw_func, gpointer user_data, gpointer destroy);

// Cairo
void cairo_save(gpointer cr);
void cairo_restore(gpointer cr);
void cairo_set_source_rgba(gpointer cr, double red, double green, double blue, double alpha);
void cairo_set_line_width(gpointer cr, double width);
void cairo_set_line_cap(gpointer cr, gint line_cap);
void cairo_set_line_join(gpointer cr, gint line_join);
void cairo_move_to(gpointer cr, double x, double y);
void cairo_line_to(gpointer cr, double x, double y);
void cairo_curve_to(gpointer cr, double x1, double y1, double x2, double y2, double x3, double y3);
void cairo_rectangle(gpointer cr, double x, double y, double width, double height);
void cairo_stroke(gpointer cr);
void cairo_fill(gpointer cr);
void cairo_paint(gpointer cr);

// Widget properties & controllers
void gtk_widget_queue_draw(gpointer widget);
void gtk_widget_add_css_class(gpointer widget, const(char)* css_class);
void gtk_widget_remove_css_class(gpointer widget, const(char)* css_class);
void gtk_widget_set_overflow(gpointer widget, gint overflow);
void gtk_widget_set_hexpand(gpointer widget, gboolean expand);
void gtk_widget_set_vexpand(gpointer widget, gboolean expand);
void gtk_widget_set_halign(gpointer widget, gint align_);
void gtk_widget_set_valign(gpointer widget, gint align_);
void gtk_widget_set_margin_start(gpointer widget, gint margin);
void gtk_widget_set_margin_end(gpointer widget, gint margin);
void gtk_widget_set_margin_top(gpointer widget, gint margin);
void gtk_widget_set_margin_bottom(gpointer widget, gint margin);
void gtk_widget_set_size_request(gpointer widget, gint width, gint height);
void gtk_widget_set_tooltip_text(gpointer widget, const(char)* text);
void gtk_widget_set_visible(gpointer widget, gboolean visible);
void gtk_widget_set_sensitive(gpointer widget, gboolean sensitive);
gpointer gtk_window_get_focus(gpointer window);
gboolean gtk_widget_grab_focus(gpointer widget);
gboolean gtk_widget_has_focus(gpointer widget);
gboolean gtk_widget_is_ancestor(gpointer widget, gpointer ancestor);

gpointer gtk_event_controller_key_new();
void gtk_widget_add_controller(gpointer widget, gpointer controller);
