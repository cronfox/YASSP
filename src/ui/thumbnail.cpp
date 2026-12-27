#include "thumbnail.hpp"
#include <algorithm>
#ifdef __WXGTK3__
#include <dlfcn.h>
#include <type_traits>
#endif

namespace yassp {
namespace {
struct Size { int width, height; };

Size fit(const YasspThumbnailImage& image, int width, int height) {
    // Keep small art at its natural size. Even a full-size illustration
    // should occupy at most a third of either work-area dimension.
    const double scale = std::min({1., width / 3. / image.width, height / 3. / image.height});
    return {std::max(1, static_cast<int>(image.width * scale + .5)),
            std::max(1, static_cast<int>(image.height * scale + .5))};
}

// Cairo ARGB32 and a top-down Win32 DIB both take premultiplied 0xAARRGGBB.
// Reduce straight RGBA directly into the native buffer, averaging coverage
// and colour together so transparent pixels cannot tint the outline.
void render(const YasspThumbnailImage& image, Size size, uint32_t* out) {
    if (image.width == static_cast<unsigned>(size.width) && image.height == static_cast<unsigned>(size.height)) {
        const uint8_t* p = image.rgba;
        for (size_t n = static_cast<size_t>(size.width) * size.height; n; --n, p += 4) {
            const uint32_t a = p[3];
            const auto channel = [a](unsigned c) { return (c * a + 127) / 255; };
            *out++ = a << 24 | channel(p[0]) << 16 | channel(p[1]) << 8 | channel(p[2]);
        }
        return;
    }
    size_t top = 0;
    for (int y = 1; y <= size.height; ++y) {
        const size_t bottom = static_cast<uint64_t>(y) * image.height / size.height;
        size_t left = 0;
        for (int x = 1; x <= size.width; ++x) {
            const size_t right = static_cast<uint64_t>(x) * image.width / size.width;
            uint64_t a = 0, r = 0, g = 0, b = 0;
            for (size_t row = top; row < bottom; ++row) {
                const uint8_t* p = image.rgba + (row * image.width + left) * 4;
                for (size_t col = left; col < right; ++col, p += 4) {
                    a += p[3];
                    r += p[0] * p[3];
                    g += p[1] * p[3];
                    b += p[2] * p[3];
                }
            }
            const uint64_t divisor = (bottom - top) * (right - left) * 255ULL;
            const auto channel = [divisor](uint64_t c) { return static_cast<uint32_t>((c + divisor / 2) / divisor); };
            *out++ = channel(a * 255) << 24 | channel(r) << 16 | channel(g) << 8 | channel(b);
            left = right;
        }
        top = bottom;
    }
}

#ifdef __WXGTK3__
struct Layer {
    void (*init)(GtkWindow*);
    void (*setNamespace)(GtkWindow*, const char*);
    void (*setMonitor)(GtkWindow*, GdkMonitor*);
    void (*setAnchor)(GtkWindow*, int, gboolean);

    static const Layer* get() {
        static const Layer api = [] {
            // Keep the library loaded: it registers types and callbacks in GTK.
            void* lib = dlopen("libgtk-layer-shell.so.0", RTLD_LAZY | RTLD_LOCAL);
            if (!lib) return Layer{};
            const auto load = [lib](auto& fn, const char* name) {
                fn = reinterpret_cast<std::decay_t<decltype(fn)>>(dlsym(lib, name));
                return fn != nullptr;
            };
            Layer layer{};
            gboolean (*supported)();
            if (!load(supported, "gtk_layer_is_supported") || !supported() ||
                !load(layer.init, "gtk_layer_init_for_window") ||
                !load(layer.setNamespace, "gtk_layer_set_namespace") ||
                !load(layer.setMonitor, "gtk_layer_set_monitor") ||
                !load(layer.setAnchor, "gtk_layer_set_anchor")) return Layer{};
            return layer;
        }();
        return api.init ? &api : nullptr;
    }

    void configure(GtkWindow* window) const {
        init(window);
        setNamespace(window, "yassp-thumbnail");
        // Defaults: TOP, no keyboard interaction, exclusive zone zero (honour panels).
        setAnchor(window, 1, TRUE); // RIGHT
        setAnchor(window, 3, TRUE); // BOTTOM
    }
};
#endif
} // namespace

void Thumbnail::show(uintptr_t owner, YasspThumbnails source, size_t index) noexcept {
    YasspThumbnailImage image{};
    if (!owner || !source.load || !source.load(source.context, index, &image) ||
        !image.rgba || !image.width || !image.height || !present(owner, image)) hide();
}

#ifdef __WXGTK3__
Thumbnail::~Thumbnail() {
    if (window) gtk_widget_destroy(window);
    if (surface) cairo_surface_destroy(surface);
}

void Thumbnail::hide() noexcept {
    if (window) gtk_widget_hide(window);
}

bool Thumbnail::present(uintptr_t owner, const YasspThumbnailImage& image) noexcept {
    auto* parent = gtk_widget_get_toplevel(reinterpret_cast<GtkWidget*>(owner));
    if (!GTK_IS_WINDOW(parent) || !gtk_widget_get_mapped(parent)) return false;
    auto* display = gtk_widget_get_display(parent);
    auto* monitor = gdk_display_get_monitor_at_window(display, gtk_widget_get_window(parent));
    if (!monitor) return false;
    GdkRectangle area;
    gdk_monitor_get_workarea(monitor, &area);
    const bool wayland = g_str_equal(G_OBJECT_TYPE_NAME(display), "GdkWaylandDisplay");
    const Layer* layer = wayland ? Layer::get() : nullptr;
    auto* screen = gtk_widget_get_screen(parent);
    if (!wayland) {
        // RandR can advertise a larger mode than the current X root.
        auto* root = gdk_screen_get_root_window(screen);
        const GdkRectangle bounds{0, 0, gdk_window_get_width(root), gdk_window_get_height(root)};
        if (!gdk_rectangle_intersect(&area, &bounds, &area)) return false;
    }
    const Size size = fit(image, area.width, area.height);
    if (!surface || cairo_image_surface_get_width(surface) != size.width ||
                    cairo_image_surface_get_height(surface) != size.height) {
        if (surface) cairo_surface_destroy(surface);
        surface = cairo_image_surface_create(CAIRO_FORMAT_ARGB32, size.width, size.height);
        if (cairo_surface_status(surface) != CAIRO_STATUS_SUCCESS) return false;
    }
    cairo_surface_flush(surface);
    render(image, size, reinterpret_cast<uint32_t*>(cairo_image_surface_get_data(surface)));
    cairo_surface_mark_dirty(surface);

    if (!window) {
        window = gtk_window_new(layer ? GTK_WINDOW_TOPLEVEL : GTK_WINDOW_POPUP);
        g_signal_connect(window, "destroy", G_CALLBACK(gtk_widget_destroyed), &window);
        auto* popup = GTK_WINDOW(window);
        gtk_window_set_screen(popup, screen);
        if (auto* visual = gdk_screen_get_rgba_visual(screen)) gtk_widget_set_visual(window, visual);
        gtk_widget_set_app_paintable(window, TRUE);
        gtk_window_set_decorated(popup, FALSE);
        gtk_window_set_resizable(popup, FALSE);
        gtk_window_set_accept_focus(popup, FALSE);
        gtk_window_set_focus_on_map(popup, FALSE);
        gtk_window_set_skip_taskbar_hint(popup, TRUE);
        gtk_window_set_skip_pager_hint(popup, TRUE);
        if (layer) {
            layer->configure(popup);
            g_signal_connect_object(parent, "destroy", G_CALLBACK(gtk_widget_destroy), window, G_CONNECT_SWAPPED);
        } else {
            gtk_window_set_transient_for(popup, GTK_WINDOW(parent));
            gtk_window_set_destroy_with_parent(popup, TRUE);
            if (!wayland) gtk_window_set_type_hint(popup, GDK_WINDOW_TYPE_HINT_TOOLTIP);
        }
        auto* empty = cairo_region_create();
        gtk_widget_input_shape_combine_region(window, empty);
        cairo_region_destroy(empty);
        gtk_container_add(GTK_CONTAINER(window), gtk_image_new());
    }
    gtk_image_set_from_surface(GTK_IMAGE(gtk_bin_get_child(GTK_BIN(window))), surface);
    if (!wayland) {
        auto* shape = gdk_screen_is_composited(screen) ? nullptr : gdk_cairo_region_create_from_surface(surface);
        gtk_widget_shape_combine_region(window, shape);
        if (shape) cairo_region_destroy(shape);
    }
    auto* popup = GTK_WINDOW(window);
    gtk_window_resize(popup, size.width, size.height);
    if (layer) layer->setMonitor(popup, monitor);
    else if (!wayland) gtk_window_move(popup, area.x + area.width - size.width, area.y + area.height - size.height);
    else if (!gtk_widget_get_mapped(window)) gtk_window_move(popup, 0, 0);
    gtk_widget_show_all(window);
    // Also bypass GDK's own hit testing during a native menu grab.
    gdk_window_set_pass_through(gtk_widget_get_window(window), TRUE);
    if (wayland && !layer) {
        // A transient TEMP window is a non-grabbing GDK subsurface. There
        // are no desktop coordinates here; align to the owner's lower right.
        gtk_window_move(popup, gtk_widget_get_allocated_width(parent) - size.width,
                               gtk_widget_get_allocated_height(parent) - size.height);
    }
    return true;
}
#elif defined(__WXMSW__)
Thumbnail::~Thumbnail() {
    if (window) DestroyWindow(window);
    if (dc) DeleteDC(dc);
    if (bitmap) DeleteObject(bitmap);
}

void Thumbnail::hide() noexcept {
    if (window) ShowWindow(window, SW_HIDE);
}

bool Thumbnail::present(uintptr_t owner, const YasspThumbnailImage& image) noexcept {
    DialogDpi dpi;
    auto parent = reinterpret_cast<HWND>(owner);
    MONITORINFO info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(MonitorFromWindow(parent, MONITOR_DEFAULTTONEAREST), &info)) return false;
    const auto& area = info.rcWork;
    const Size target = fit(image, area.right - area.left, area.bottom - area.top);
    if (!window) {
        constexpr DWORD flags = WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW;
        window = CreateWindowExW(flags, L"STATIC", nullptr, WS_POPUP | SS_BITMAP, 0, 0, 0, 0,
                                 parent, nullptr, GetModuleHandleW(nullptr), nullptr);
        if (!window) return false;
    }
    if (!dc) dc = CreateCompatibleDC(nullptr);
    if (!dc) return false;
    if (size.cx != target.width || size.cy != target.height) {
        BITMAPINFO dib{};
        dib.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        dib.bmiHeader.biWidth = target.width;
        dib.bmiHeader.biHeight = -target.height;
        dib.bmiHeader.biPlanes = 1;
        dib.bmiHeader.biBitCount = 32;
        void* nextPixels;
        HBITMAP next = CreateDIBSection(dc, &dib, DIB_RGB_COLORS, &nextPixels, nullptr, 0);
        if (!next) return false;
        if (!SelectObject(dc, next)) {
            DeleteObject(next);
            return false;
        }
        if (bitmap) DeleteObject(bitmap);
        bitmap = next;
        pixels = nextPixels;
        size = {target.width, target.height};
    }
    render(image, target, static_cast<uint32_t*>(pixels));
    POINT origin{}, at{area.right - size.cx, area.bottom - size.cy};
    BLENDFUNCTION blend{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
    if (!UpdateLayeredWindow(window, nullptr, &at, &size, dc, &origin, 0, &blend, ULW_ALPHA)) return false;
    return SetWindowPos(window, HWND_TOPMOST, 0, 0, 0, 0,
                        SWP_SHOWWINDOW | SWP_NOACTIVATE | SWP_NOOWNERZORDER | SWP_NOMOVE | SWP_NOSIZE) != FALSE;
}
#endif
} // namespace yassp
