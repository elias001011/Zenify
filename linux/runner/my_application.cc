#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <string.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  FlView* view;
  GtkCssProvider* frame_css;
  gboolean rgba_supported;
  // Null when the window manager draws the title bar instead of GTK.
  GtkWidget* header_bar;
  GtkCssProvider* title_bar_css;
  // GTK's dark preference before the app changes it, to restore it later.
  gboolean default_prefer_dark_theme;
  FlMethodChannel* window_channel;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Compact header bar, with or without the app colours.
static const char kHeaderBarSizeCss[] =
    "#musify-header-bar {"
    "  min-height: 38px; padding: 0 6px;"
    "}";

// Paints the header bar with the app theme sent by desktop_window_service.dart.
static void apply_title_bar_theme(MyApplication* self, gboolean dark,
                                  int64_t background, int64_t foreground) {
  g_object_set(gtk_settings_get_default(), "gtk-application-prefer-dark-theme",
               dark, nullptr);

  if (self->header_bar == nullptr) {
    return;
  }

  const guint bg = static_cast<guint>(background) & 0xFFFFFF;
  const guint fg = static_cast<guint>(foreground) & 0xFFFFFF;
  g_autofree gchar* css = g_strdup_printf(
      "%s"
      "#musify-header-bar {"
      "  background: #%06x; color: #%06x;"
      "  border: none; box-shadow: none;"
      "}"
      "#musify-header-bar .title { color: #%06x; font-weight: bold; }"
      "#musify-header-bar button {"
      "  color: #%06x; background: none; border: none; box-shadow: none;"
      "}"
      "#musify-header-bar button:hover { background: alpha(#%06x, 0.12); }"
      "#musify-header-bar button:active { background: alpha(#%06x, 0.2); }",
      kHeaderBarSizeCss, bg, fg, fg, fg, fg, fg);
  gtk_css_provider_load_from_data(self->title_bar_css, css, -1, nullptr);
}

// Back to the system colours. GTK 3 does not follow the desktop's dark mode on
// its own, so the app passes it in [dark] when it knows it.
static void reset_title_bar_theme(MyApplication* self, FlValue* dark) {
  const gboolean prefer_dark =
      dark != nullptr && fl_value_get_type(dark) == FL_VALUE_TYPE_BOOL
          ? fl_value_get_bool(dark)
          : self->default_prefer_dark_theme;
  g_object_set(gtk_settings_get_default(), "gtk-application-prefer-dark-theme",
               prefer_dark, nullptr);

  if (self->title_bar_css != nullptr) {
    gtk_css_provider_load_from_data(self->title_bar_css, kHeaderBarSizeCss, -1,
                                    nullptr);
  }
}

static void window_method_call_cb(FlMethodChannel* channel,
                                  FlMethodCall* method_call,
                                  gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (strcmp(method, "setMinimumSize") == 0) {
    // GTK recalculates GDK-only hints during layout and when mapping the window.
    const bool has_size = args != nullptr &&
        fl_value_get_type(args) == FL_VALUE_TYPE_MAP;
    FlValue* width = has_size ? fl_value_lookup_string(args, "width") : nullptr;
    FlValue* height = has_size ? fl_value_lookup_string(args, "height") : nullptr;
    if (width == nullptr || height == nullptr ||
        fl_value_get_type(width) != FL_VALUE_TYPE_INT ||
        fl_value_get_type(height) != FL_VALUE_TYPE_INT) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "bad_args", "Expected integer width and height", nullptr));
    } else {
      gtk_widget_set_size_request(
          gtk_bin_get_child(GTK_BIN(self->window)),
          static_cast<gint>(fl_value_get_int(width)),
          static_cast<gint>(fl_value_get_int(height)));
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
  } else if (strcmp(method, "maximize") == 0) {
    gtk_window_maximize(self->window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "raise") == 0) {
    gtk_window_present(self->window);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(method, "setClientFrame") == 0) {
    FlValue* value = fl_value_get_type(args) == FL_VALUE_TYPE_MAP
        ? fl_value_lookup_string(args, "enabled") : nullptr;
    if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_BOOL) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "bad_args", "Expected enabled", nullptr));
    } else {
      const gboolean transparent = fl_value_get_bool(value) && self->rgba_supported;
      gtk_widget_set_app_paintable(GTK_WIDGET(self->window), transparent);
      if (self->frame_css == nullptr) {
        self->frame_css = gtk_css_provider_new();
        gtk_style_context_add_provider(
            gtk_widget_get_style_context(GTK_WIDGET(self->window)),
            GTK_STYLE_PROVIDER(self->frame_css),
            GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
      }
      // With the window's own frame hidden, GTK still draws its decoration: a
      // 1px outline on an 8px corner, which sticks out around the 12px corner
      // the app clips itself to. Keep the soft shadow and drop the outline, on
      // the same 12px corner (maximized and tiled windows keep the theme's
      // own). The unfocused shadow differs only in colour: another size would
      // change the frame GTK reserves for it and the window would jump when
      // it loses or gains focus.
      gtk_css_provider_load_from_data(self->frame_css,
          transparent
              ? "window#zenify-window { background-color: transparent; }"
                "window#zenify-window:not(.maximized):not(.fullscreen):not(.tiled)"
                " decoration {"
                "  border-radius: 12px;"
                "  box-shadow: 0 3px 9px 1px alpha(black, 0.5);"
                "}"
                "window#zenify-window:not(.maximized):not(.fullscreen):not(.tiled)"
                " decoration:backdrop {"
                "  box-shadow: 0 3px 9px 1px alpha(black, 0.2);"
                "}"
              : "",
          -1, nullptr);
      GdkRGBA background;
      gdk_rgba_parse(&background, transparent ? "#00000000" : "#000000");
      fl_view_set_background_color(self->view, &background);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(
          fl_value_new_bool(transparent)));
    }
  } else if (strcmp(method, "setTitleBarTheme") == 0) {
    FlValue* dark = nullptr;
    FlValue* background = nullptr;
    FlValue* foreground = nullptr;
    if (fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      dark = fl_value_lookup_string(args, "dark");
      background = fl_value_lookup_string(args, "background");
      foreground = fl_value_lookup_string(args, "foreground");
    }
    if (dark == nullptr || fl_value_get_type(dark) != FL_VALUE_TYPE_BOOL ||
        background == nullptr ||
        fl_value_get_type(background) != FL_VALUE_TYPE_INT ||
        foreground == nullptr ||
        fl_value_get_type(foreground) != FL_VALUE_TYPE_INT) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "bad_args", "Expected dark, background and foreground", nullptr));
    } else {
      apply_title_bar_theme(self, fl_value_get_bool(dark),
                            fl_value_get_int(background),
                            fl_value_get_int(foreground));
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
  } else if (strcmp(method, "resetTitleBarTheme") == 0) {
    reset_title_bar_theme(
        self, fl_value_get_type(args) == FL_VALUE_TYPE_MAP
                  ? fl_value_lookup_string(args, "dark")
                  : nullptr);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  fl_method_call_respond(method_call, response, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  // Opened again while it runs: the second launch only reaches here from the
  // first one's side, and brings its window forward instead of a second one.
  if (self->window != nullptr) {
    gtk_window_present(self->window);
    return;
  }
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;
  gtk_widget_set_name(GTK_WIDGET(window), "zenify-window");
  // Select an alpha-capable visual before GTK realizes the native window.
  GdkScreen* window_screen = gtk_window_get_screen(window);
  GdkVisual* rgba_visual = gdk_screen_get_rgba_visual(window_screen);
  if (rgba_visual != nullptr) {
    gtk_widget_set_visual(GTK_WIDGET(window), rgba_visual);
    self->rgba_supported = gdk_screen_is_composited(window_screen);
  }

  g_autoptr(GError) executable_path_error = nullptr;
  g_autofree gchar* executable_path =
      g_file_read_link("/proc/self/exe", &executable_path_error);
  if (executable_path == nullptr) {
    g_warning("Failed to determine executable path: %s",
              executable_path_error->message);
  } else {
    g_autofree gchar* executable_dir = g_path_get_dirname(executable_path);
    g_autofree gchar* icon_path =
        g_build_filename(executable_dir, "data", "flutter_assets", "assets",
                        "icons", "ic_launcher.png", nullptr);
    g_autoptr(GError) icon_error = nullptr;
    g_autoptr(GdkPixbuf) icon = gdk_pixbuf_new_from_file(icon_path, &icon_error);
    if (icon == nullptr) {
      g_warning("Failed to load application icon from %s: %s", icon_path,
                icon_error->message);
    } else {
      gtk_window_set_icon(window, icon);
    }
  }

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    g_object_get(gtk_settings_get_default(),
                 "gtk-application-prefer-dark-theme",
                 &self->default_prefer_dark_theme, nullptr);

    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_set_name(GTK_WIDGET(header_bar), "musify-header-bar");
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "Zenify");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
    self->header_bar = GTK_WIDGET(header_bar);

    self->title_bar_css = gtk_css_provider_new();
    gtk_style_context_add_provider_for_screen(
        gtk_window_get_screen(window),
        GTK_STYLE_PROVIDER(self->title_bar_css),
        GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    gtk_css_provider_load_from_data(self->title_bar_css, kHeaderBarSizeCss, -1,
                                    nullptr);
  } else {
    gtk_window_set_title(window, "Zenify");
  }

  gtk_window_set_default_size(window, 1280, 720);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  self->view = view;
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->window_channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "musify/window", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      self->window_channel, window_method_call_cb, self, nullptr);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  g_clear_object(&self->window_channel);
  g_clear_object(&self->title_bar_css);
  g_clear_object(&self->frame_css);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  // One instance per user: a second launch asks the first to show its window
  // and exits, instead of racing it for the data files.
#if GLIB_CHECK_VERSION(2, 74, 0)
  const GApplicationFlags flags = G_APPLICATION_DEFAULT_FLAGS;
#else
  const GApplicationFlags flags = G_APPLICATION_FLAGS_NONE;
#endif
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     flags, nullptr));
}
