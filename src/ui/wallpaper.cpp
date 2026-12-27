#include "private.hpp"
#include <wx/imagjpeg.h>
#include <wx/mstream.h>
#include <cstring>
#include <string_view>
#ifdef __WXMSW__
#include <shobjidl.h>
#else
#include <gio/gio.h>
#include <memory>
#endif

namespace {
// The Zig reader has already bounded the frame dimensions. Never let an
// image handler reopen a file, inspect a URL or choose another decoder.
int jpeg(const uint8_t *data, size_t length, uint32_t w, uint32_t h, uint8_t *out) noexcept try {
#if wxUSE_LIBJPEG
    wxLogNull quiet;
    wxMemoryInputStream stream(data, length);
    wxImage image;
    wxJPEGHandler handler;
    if (!handler.LoadFile(&image, stream, false) || !image.IsOk() ||
        image.GetWidth() != static_cast<int>(w) || image.GetHeight() != static_cast<int>(h)) return 0;
    const auto *p = image.GetData();
    for (size_t n = static_cast<size_t>(w) * h; n; --n, p += 3, out += 4) {
        std::memcpy(out, p, 3);
        out[3] = 255;
    }
    return 1;
#else
    return 0;
#endif
} catch (...) { return 0; }

// SSP's two aspect-preserving modes pin one axis. Whether that is fit or
// fill depends on both the source and the primary desktop's aspect ratio.
bool fit(std::string_view mode, uint32_t w, uint32_t h) {
    const auto screen = wxGetDisplaySize();
    const bool wide = uint64_t(w) * screen.y >= uint64_t(h) * screen.x;
    return (mode == "stretch-x") == wide;
}

#ifdef __WXMSW__
class Desktop {
    HRESULT initialized = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
public:
    IDesktopWallpaper *api = nullptr;
    Desktop() {
        if (SUCCEEDED(initialized))
            CoCreateInstance(CLSID_DesktopWallpaper, nullptr, CLSCTX_ALL, IID_PPV_ARGS(&api));
    }
    ~Desktop() {
        if (api) api->Release();
        if (SUCCEEDED(initialized)) CoUninitialize();
    }
};

int available() noexcept try {
    return Desktop().api != nullptr;
} catch (...) { return 0; }

int apply(const char *path, const char *option, uint32_t w, uint32_t h) noexcept try {
    yassp::DialogDpi dpi;
    Desktop desktop;
    if (!desktop.api) return 0;
    std::wstring source;
    DESKTOP_WALLPAPER_POSITION position = DWPOS_FILL;
    if (path) {
        source = wxString::FromUTF8(path).ToStdWstring();
        if (source.empty()) return 0;
        const std::string_view mode(option);
        if (mode == "center") position = DWPOS_CENTER;
        else if (mode == "tile") position = DWPOS_TILE;
        else if (mode == "stretch") position = DWPOS_STRETCH;
        else if (mode == "span") position = DWPOS_SPAN;
        else if (mode == "stretch-x" || mode == "stretch-y") position = fit(mode, w, h) ? DWPOS_FIT : DWPOS_FILL;
        else return 0;
    } else {
        // Windows ships its default background here. Do not guess a path
        // from an environment variable or disable the desktop on failure.
        wchar_t root[MAX_PATH];
        const UINT n = GetWindowsDirectoryW(root, MAX_PATH);
        if (!n || n >= MAX_PATH) return 0;
        source.assign(root, n);
        source += L"\\Web\\Wallpaper\\Windows\\img0.jpg";
        const auto attrs = GetFileAttributesW(source.c_str());
        if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) return 0;
    }
    DESKTOP_WALLPAPER_POSITION previous;
    if (desktop.api->GetPosition(&previous) != S_OK) return 0;
    if (position != previous && desktop.api->SetPosition(position) != S_OK) return 0;
    if (desktop.api->SetWallpaper(nullptr, source.c_str()) == S_OK) return 1;
    if (position != previous) desktop.api->SetPosition(previous);
    return 0;
} catch (...) { return 0; }
#else
using Settings = std::unique_ptr<GSettings, decltype(&g_object_unref)>;
using Variant = std::unique_ptr<GVariant, decltype(&g_variant_unref)>;

// A schema installed alongside another desktop isn't a wallpaper provider.
// Never auto-start a session bus or a shell to answer a guest request.
bool running() {
    if (!g_getenv("DBUS_SESSION_BUS_ADDRESS") || g_getenv("GSETTINGS_BACKEND")) return false;
    auto *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
    if (!bus) return false;
    Variant reply(g_dbus_connection_call_sync(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "NameHasOwner", g_variant_new("(s)", "org.gnome.Shell"),
        G_VARIANT_TYPE("(b)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 1000, nullptr, nullptr), g_variant_unref);
    g_object_unref(bus);
    gboolean active = FALSE;
    if (reply) g_variant_get(reply.get(), "(b)", &active);
    return active;
}

struct Desktop {
    const char *keys[3] = {"picture-options", "picture-uri", "picture-uri-dark"};
    unsigned count = 2;
    Settings settings{nullptr, g_object_unref};
    Desktop() {
        auto *source = g_settings_schema_source_get_default();
        if (!source || !running()) return;
        auto *schema = g_settings_schema_source_lookup(source, "org.gnome.desktop.background", TRUE);
        if (!schema) return;
        if (g_settings_schema_has_key(schema, keys[2])) count++;
        if (g_settings_schema_has_key(schema, keys[0]) && g_settings_schema_has_key(schema, keys[1]))
            settings.reset(g_settings_new_full(schema, nullptr, nullptr));
        g_settings_schema_unref(schema);
        if (!settings) return;
        // A memory fallback acknowledges writes but cannot affect the shell.
        GObject *backend = nullptr;
        g_object_get(settings.get(), "backend", &backend, nullptr);
        if (!backend || G_OBJECT_TYPE_NAME(backend) == std::string_view("GMemorySettingsBackend"))
            settings.reset();
        if (backend) g_object_unref(backend);
        for (unsigned i = 0; settings && i < count; ++i)
            if (!g_settings_is_writable(settings.get(), keys[i])) settings.reset();
    }
};

int available() noexcept try {
    return Desktop().settings != nullptr;
} catch (...) { return 0; }

int apply(const char *path, const char *option, uint32_t w, uint32_t h) noexcept try {
    Desktop desktop;
    auto *settings = desktop.settings.get();
    if (!settings) return 0;
    std::unique_ptr<gchar, decltype(&g_free)> uri(path ? g_filename_to_uri(path, nullptr, nullptr) : nullptr, g_free);
    const char *position = nullptr;
    if (path) {
        if (!uri) return 0;
        const std::string_view mode(option);
        if (mode == "center") position = "centered";
        else if (mode == "tile") position = "wallpaper";
        else if (mode == "stretch") position = "stretched";
        else if (mode == "span") position = "spanned";
        else if (mode == "stretch-x" || mode == "stretch-y") position = fit(mode, w, h) ? "scaled" : "zoom";
        else return 0;
    }
    // Commit light/dark URIs together with placement, or discard all staged
    // values if the backend does not accept a key or its range.
    g_settings_delay(settings);
    for (unsigned i = 0; i < desktop.count; ++i) {
        if (!path) g_settings_reset(settings, desktop.keys[i]);
        else if (!g_settings_set_string(settings, desktop.keys[i], i ? uri.get() : position)) return 0;
    }
    g_settings_apply(settings);
    g_settings_sync();
    for (unsigned i = 0; i < desktop.count; ++i) {
        Variant value(g_settings_get_user_value(settings, desktop.keys[i]), g_variant_unref);
        if (!path) {
            if (value) return 0;
        } else if (!value || !g_variant_is_of_type(value.get(), G_VARIANT_TYPE_STRING) ||
                   std::strcmp(g_variant_get_string(value.get(), nullptr), i ? uri.get() : position)) return 0;
    }
    return 1;
} catch (...) { return 0; }
#endif
} // namespace

// Optional, independently versioned extension. All calls are synchronous on
// the supervisor UI thread, and no pointer is retained by the bridge.
struct WallpaperApi {
    int (*available)();
    int (*jpeg)(const uint8_t *, size_t, uint32_t, uint32_t, uint8_t *);
    int (*apply)(const char *, const char *, uint32_t, uint32_t);
};
extern "C" YWX_EXPORT const WallpaperApi yassp_wx_wallpaper_v1 = {available, jpeg, apply};
