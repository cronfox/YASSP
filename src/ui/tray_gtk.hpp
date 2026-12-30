#pragma once
#include "private.hpp"
#include <gtk/gtk.h>
#include <glib/gstdio.h>
#include <dlfcn.h>
#include <unistd.h>
#include <memory>
#include <string>
#include <vector>

struct _AppIndicator;

namespace yassp {
inline int trayScale() {
    // StatusNotifierItem doesn't tell us which output owns the panel.
    auto* display = gdk_display_get_default();
    auto* monitor = gdk_display_get_primary_monitor(display);
    if (!monitor && gdk_display_get_n_monitors(display)) monitor = gdk_display_get_monitor(display, 0);
    return monitor ? gdk_monitor_get_scale_factor(monitor) : 1;
}

// Let Ayatana export the existing wxGTK menu on builds without a native tray.
class TrayIndicator {
    struct Api {
        GType (*type)();
        void (*menu)(_AppIndicator*, GtkMenu*);
        void (*icon)(_AppIndicator*, const char*, const char*);
        void (*secondary)(_AppIndicator*, GtkWidget*);
    };

    static const Api& api() {
        static const Api functions = [] {
            // Registered GTypes keep pointers into the library for the process lifetime.
            void* lib = dlopen("libayatana-appindicator3.so.1", RTLD_LAZY | RTLD_LOCAL);
            if (!lib) return Api{};
            return Api{
                reinterpret_cast<decltype(Api::type)>(dlsym(lib, "app_indicator_get_type")),
                reinterpret_cast<decltype(Api::menu)>(dlsym(lib, "app_indicator_set_menu")),
                reinterpret_cast<decltype(Api::icon)>(dlsym(lib, "app_indicator_set_icon_full")),
                reinterpret_cast<decltype(Api::secondary)>(dlsym(lib, "app_indicator_set_secondary_activate_target")),
            };
        }();
        return functions;
    }

    // Acceptance of an item by the watcher does not imply that any panel
    // is displaying it. GIO tracks the host property across owner changes.
    struct Panel {
        GDBusProxy* watcher = nullptr;

        Panel() {
            g_dbus_proxy_new_for_bus(G_BUS_TYPE_SESSION, G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START, nullptr,
                                     "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher",
                                     "org.kde.StatusNotifierWatcher", nullptr,
                                     [](GObject*, GAsyncResult* result, gpointer data) {
                                         static_cast<Panel*>(data)->watcher = g_dbus_proxy_new_for_bus_finish(result, nullptr);
                                     }, this);
        }
        ~Panel() { g_clear_object(&watcher); }

        bool present() const {
            if (!watcher) return false;
            g_autoptr(GVariant) host = g_dbus_proxy_get_cached_property(watcher, "IsStatusNotifierHostRegistered");
            return host && g_variant_is_of_type(host, G_VARIANT_TYPE_BOOLEAN) && g_variant_get_boolean(host);
        }
    };

    // Panels look up IconName in IconThemePath. Give replacements distinct
    // names, even for hosts that cache by name without the search path.
    struct Frames {
        struct Image { std::string name, path; };
        // A hyphen after "yassp" makes icon theme fallback find the installed
        // application before it checks our private directory for Ghost frames.
        char* directory = g_dir_make_tmp("yassptray_XXXXXX", nullptr);
        std::vector<Image> images;
        std::string tip, symbolic;

        ~Frames() {
            if (!symbolic.empty()) g_remove(symbolic.c_str());
            for (const auto& image : images) g_remove(image.path.c_str());
            if (directory) g_rmdir(directory);
            g_free(directory);
        }
    };

    _AppIndicator* item = nullptr;
    wxMenu* menu = nullptr;
    std::string title;
    std::unique_ptr<Frames> frames;
    YasspWxTrayAction& command;
    size_t current = 0;
    bool connected = false;

    static void connectionChanged(_AppIndicator*, gboolean accepted, TrayIndicator* self) noexcept {
        self->connected = accepted;
    }

    static void activate(_AppIndicator*, gint, gint, TrayIndicator* self) noexcept {
        self->command = YWX_TRAY_ACTIVATE;
    }

    void publish() {
        g_object_set(item, "icon-theme-path", frames->directory, nullptr);
        frame(current);
        if (g_object_class_find_property(G_OBJECT_GET_CLASS(item), "tooltip-title"))
            g_object_set(item, "tooltip-title", frames->tip.c_str(), nullptr);
    }

    static Panel& panel() {
        static Panel host;
        return host;
    }

    // React before Ayatana's XEmbed fallback timer. A GtkStatusIcon has no
    // backing widget on Wayland, even if an Xwayland server is running.
    static void ownerChanged(GObject*, GParamSpec*, TrayIndicator* self) {
        self->retire(false);
    }

    static void hostsChanged(GDBusProxy*, GVariant*, const gchar* const*, TrayIndicator* self) {
        if (!panel().present()) self->retire(false);
    }

    void show() {
        g_signal_connect(panel().watcher, "notify::g-name-owner", G_CALLBACK(ownerChanged), this);
        g_signal_connect(panel().watcher, "g-properties-changed", G_CALLBACK(hostsChanged), this);
        static unsigned serial = 0;
        g_autofree char* id = g_strdup_printf("yassp_%d_%u", int(getpid()), ++serial);
        item = static_cast<_AppIndicator*>(g_object_new(api().type(), "id", id, "category", "ApplicationStatus",
                                                       "title", title.c_str(), nullptr));
        g_signal_connect(item, "connection-changed", G_CALLBACK(connectionChanged), this);
        if (g_signal_lookup("activate", G_OBJECT_TYPE(item)))
            g_signal_connect(item, "activate", G_CALLBACK(activate), this);
        publish();
        api().menu(item, GTK_MENU(menu->m_menu));
        api().secondary(item, GTK_WIDGET(menu->FindItemByPosition(0)->GetMenuItem()));
        g_object_set(item, "status", "Active", nullptr);
    }

    // A retired export still belongs to Ayatana. Stop its grace period as
    // soon as the panel goes away, just as for a live item.
    struct Passive {
        _AppIndicator* item;
        guint timer;

        static void release(gpointer data) {
            auto* self = static_cast<Passive*>(data);
            g_signal_handlers_disconnect_by_data(panel().watcher, self);
            g_object_unref(self->item);
            g_free(self);
        }

        static void changed(GDBusProxy*, GVariant*, const gchar* const*, Passive* self) {
            if (!panel().present()) g_source_remove(self->timer);
        }

        static void replaced(GObject*, GParamSpec*, Passive* self) {
            g_source_remove(self->timer);
        }

        static void defer(_AppIndicator* item) {
            auto* self = g_new(Passive, 1);
            self->item = item;
            self->timer = g_timeout_add_full(G_PRIORITY_DEFAULT, 500,
                [](gpointer) -> gboolean { return G_SOURCE_REMOVE; }, self, release);
            g_signal_connect(panel().watcher, "notify::g-name-owner", G_CALLBACK(replaced), self);
            g_signal_connect(panel().watcher, "g-properties-changed", G_CALLBACK(changed), self);
        }
    };

    void retire(bool closing) {
        if (!item) return;
        g_signal_handlers_disconnect_by_data(panel().watcher, this);
        g_signal_handlers_disconnect_by_data(item, this);
        api().secondary(item, nullptr);
        g_object_set(item, "status", "Passive", nullptr);
        // Several Ghosts share a bus name. Panels such as Waybar coalesce
        // NewStatus and read it later; leave the inert export for one poll.
        if (closing && connected) Passive::defer(item);
        else g_object_unref(item);
        item = nullptr;
        connected = false;
    }

public:
    explicit TrayIndicator(YasspWxTrayAction& command) : command(command) {}
    ~TrayIndicator() { retire(true); }

    static bool supported() {
        if (!g_getenv("DBUS_SESSION_BUS_ADDRESS")) {
            // GIO also discovers the user bus via its runtime socket. Don't
            // autolaunch a private bus on an otherwise bus-less X11 seat.
            const auto* runtime = g_getenv("XDG_RUNTIME_DIR");
            if (!runtime) return false;
            g_autofree char* socket = g_build_filename(runtime, "bus", nullptr);
            if (!g_file_test(socket, G_FILE_TEST_EXISTS)) return false;
        }
        const auto& lib = api();
        return lib.type && lib.menu && lib.icon && lib.secondary;
    }

    bool open(wxMenu& actions, const wxString& caption, const std::vector<wxBitmapBundle>& icons, bool fallback) {
        if (!replace(icons, caption, 0, fallback)) return false;
        menu = &actions;
        title = frames->tip;
        available();
        return true;
    }

    bool replace(const std::vector<wxBitmapBundle>& icons, const wxString& tip, size_t selected, bool fallback) {
        if (selected >= icons.size()) return false;
        auto next = std::make_unique<Frames>();
        if (!next->directory) return false;
        next->tip = tip.ToStdString(wxConvUTF8);
        next->images.reserve(icons.size());
        g_autofree char* prefix = g_path_get_basename(next->directory);
        const auto scale = fallback ? trayScale() : 1;
        for (const auto& icon : icons) {
            const bool stock = fallback && next->images.empty();
            const auto bitmap = icon.GetBitmap(stock ? icon.GetPreferredBitmapSizeAtScale(scale) : wxDefaultSize);
            if (!bitmap.IsOk()) return false;
            auto name = std::string(prefix) + "-" + std::to_string(next->images.size());
            auto path = std::string(next->directory) + "/" + name + ".png";
            next->images.push_back({std::move(name), std::move(path)});
            if (!gdk_pixbuf_save(bitmap.GetPixbuf(), next->images.back().path.c_str(), "png", nullptr, nullptr)) return false;
            if (stock) {
                // Plasma prefers the named symbolic variant and applies the
                // panel palette itself, even when the GTK theme is different.
                const auto& mask = scale == 1 ? appIcons.symbolic_pixels : appIcons.symbolic_svg;
                next->symbolic = std::string(next->directory) + "/" + next->images.back().name + "-symbolic.svg";
                // Themes without FollowsColorScheme render the stylesheet as is.
                const char* svg = reinterpret_cast<const char*>(mask.data);
                std::string light;
                if (wxSystemSettings::GetAppearance().IsDark()) {
                    light.assign(svg, mask.length);
                    light.replace(light.find("#000000"), 7, "#ffffff");
                    svg = light.data();
                }
                if (!g_file_set_contents(next->symbolic.c_str(), svg, mask.length, nullptr)) return false;
            }
        }

        frames.swap(next);
        current = selected;
        if (item) publish();
        return true;
    }

    bool frame(size_t index) {
        if (index >= frames->images.size()) return false;
        current = index;
        // Unlike the icon-name property, this doesn't re-register with the watcher.
        if (item) api().icon(item, frames->images[index].name.c_str(), frames->tip.c_str());
        return true;
    }

    bool available() {
        if (!item && panel().present()) show();
        return connected;
    }
};
} // namespace yassp
