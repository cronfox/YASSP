#pragma once
#include "private.hpp"
#ifdef __WXGTK3__
#include <gtk/gtk.h>
#endif

namespace yassp {
class Thumbnail {
public:
    Thumbnail() = default;
    ~Thumbnail();
    Thumbnail(const Thumbnail&) = delete;
    Thumbnail& operator=(const Thumbnail&) = delete;

    void show(uintptr_t owner, YasspThumbnails source, size_t index) noexcept;
    void hide() noexcept;

private:
    bool present(uintptr_t owner, const YasspThumbnailImage& image) noexcept;
#ifdef __WXGTK3__
    GtkWidget* window = nullptr;
    cairo_surface_t* surface = nullptr;
#elif defined(__WXMSW__)
    HWND window = nullptr;
    HDC dc = nullptr;
    HBITMAP bitmap = nullptr;
    void* pixels = nullptr;
    SIZE size{};
#endif
};
} // namespace yassp
