#include "private.hpp"
#include "thumbnail.hpp"

#ifdef __WXGTK3__
#include <gtk/gtk.h>
#include "menu_gtk.hpp"
#elif defined(__WXMSW__)
#include "menu_msw.hpp"
#endif
#include <climits>
#include <memory>
#include <string>

struct YasspWxMenu {
    int selected = 0;
    yassp::MenuSkin skin;
    yassp::Thumbnail preview;
    YasspThumbnails thumbnails{};
    uintptr_t owner = 0;
    int highlighted = 0;
    wxMenu root;

    void highlight(int id) noexcept {
        if (id == highlighted) return;
        highlighted = id;
        if (id > wxID_HIGHEST) preview.show(owner, thumbnails, size_t(id - wxID_HIGHEST - 1));
        else preview.hide();
    }
};

namespace yassp {
namespace {
// Keep clear of wx stock commands (which can supply icons or labels of
// their own) and the signed 16-bit command ID limit on Windows.
constexpr int firstId = wxID_HIGHEST + 1;
constexpr int lastId = SHRT_MAX - 1;

wxString caption(const YasspWxMenuRow& row, std::string& text) {
    text.clear();
    for (size_t i = 0; i < row.length; ++i) {
        const unsigned char c = row.label[i];
        if (c == '&') {
            // Only command captions use '&' mnemonics. Preserve existing &&
            // escapes in those captions and display package names literally.
            const unsigned char next = i + 1 < row.length ? row.label[i + 1] : 0;
            if (!row.mnemonic || next <= ' ' || next == '_') text += '&';
            else if (next == '&') {
                text += '&';
                ++i;
            }
        }
        // Neither a package nor an external translation can inject a shortcut.
        text += c < ' ' ? ' ' : static_cast<char>(c);
    }
    wxString label = wxString::FromUTF8(text.data(), text.size());
    if (label.empty()) label = "?";
    if (row.hint_length) label << '\t' << wxString::FromUTF8(row.hint, row.hint_length);
    return label;
}

struct Builder {
    const YasspWxMenuRow* next;
    const YasspWxMenuRow* end;
    int nextId = firstId;
    std::string text{};

    bool append(wxMenu& menu, unsigned depth) {
        while (next != end && next->depth >= depth) {
            const auto& row = *next++;
            if (row.depth != depth) return false;
            if (row.divider) {
                if (!menu.AppendSeparator()) return false;
                if (row.id == 0 && row.length == 0) continue;
            }
            const wxString label = caption(row, text);
            wxMenuItem* item;
            if (row.id == 0) {
                // wx takes ownership before the native insertion can fail.
                item = menu.AppendSubMenu(new wxMenu, label);
                if (!item) return false;
                if (!append(*item->GetSubMenu(), depth + 1)) return false;
            } else {
                if (nextId > lastId || row.id != nextId - firstId + 1) return false;
                item = menu.Append(nextId++, label, wxEmptyString, row.checkable ? wxITEM_CHECK : wxITEM_NORMAL);
                if (!item) return false;
                if (row.checked) item->Check();
            }
            if (!row.enabled) item->Enable(false);
        }
        return true;
    }
};

#ifdef __WXGTK3__
void focusItem(GtkWidget* item, gpointer context) {
    auto& popup = *static_cast<YasspWxMenu*>(context);
    popup.highlight(GPOINTER_TO_INT(g_object_get_data(G_OBJECT(item), "yassp-command")));
}

void leaveItem(GtkWidget*, gpointer context) {
    static_cast<YasspWxMenu*>(context)->highlight(0);
}

void observe(wxMenu& menu, YasspWxMenu& popup, bool enable) {
    for (auto* item : menu.GetMenuItems()) {
        if (auto* sub = item->GetSubMenu()) observe(*sub, popup, enable);
        else if (!item->IsSeparator()) {
            auto* widget = item->GetMenuItem();
            if (enable) {
                g_object_set_data(G_OBJECT(widget), "yassp-command", GINT_TO_POINTER(item->GetId()));
                g_signal_connect(widget, "select", G_CALLBACK(focusItem), &popup);
                g_signal_connect(widget, "deselect", G_CALLBACK(leaveItem), &popup);
            } else g_signal_handlers_disconnect_by_data(widget, &popup);
        }
    }
}

bool attach(YasspWxMenu& popup, uintptr_t parent, int x, int y, YasspWxPulse) {
    auto* widget = reinterpret_cast<GtkWidget*>(parent);
    GdkWindow* window = gtk_widget_get_window(widget);
    if (!window) return false;
    popup.root.Bind(wxEVT_MENU, [&popup](wxCommandEvent& event) {
        popup.selected = event.GetId();
    });
    auto* menu = GTK_MENU(popup.root.m_menu);
    gtk_menu_attach_to_widget(menu, widget, nullptr);
    // A script or SHIORI round trip can open the menu outside an event. Use
    // the seat's pointer for the Wayland grab, but keep the original point.
    GdkEvent* event = gtk_get_current_event();
    if (!event) {
        auto* seat = gdk_display_get_default_seat(gdk_window_get_display(window));
        auto* pointer = seat ? gdk_seat_get_pointer(seat) : nullptr;
        if (!pointer) return false;
        event = gdk_event_new(GDK_MOTION_NOTIFY);
        gdk_event_set_device(event, pointer);
    }
    observe(popup.root, popup, true);
    const GdkRectangle rect{x, y, 1, 1};
    gtk_menu_popup_at_rect(menu, window, &rect, GDK_GRAVITY_NORTH_WEST, GDK_GRAVITY_NORTH_WEST, event);
    gdk_event_free(event);
    return true;
}
#elif defined(__WXMSW__)
// KillTimer doesn't remove queued WM_TIMERs. Never put a stack address in
// the timer ID or leave the modal caller's context installed after return.
thread_local YasspWxPulse tracking{};

void CALLBACK checkStop(HWND, UINT, UINT_PTR, DWORD) {
    if (tracking.stop && tracking.stop(tracking.context)) EndMenu();
}

LRESULT CALLBACK observe(HWND hwnd, UINT msg, WPARAM w, LPARAM l, UINT_PTR id, DWORD_PTR) noexcept {
    if (msg == WM_MENUSELECT) {
        auto& popup = *reinterpret_cast<YasspWxMenu*>(id);
        popup.highlight(HIWORD(w) & (MF_POPUP | MF_SEPARATOR) ? 0 : LOWORD(w));
    }
    return DefSubclassProc(hwnd, msg, w, l);
}

bool attach(YasspWxMenu& popup, uintptr_t parent, int x, int y, YasspWxPulse pulse) {
    auto hwnd = reinterpret_cast<HWND>(parent);
    auto handle = reinterpret_cast<HMENU>(popup.root.GetHMenu());
    POINT point{x, y};
    if (!handle || !ClientToScreen(hwnd, &point)) return false;
    SetForegroundWindow(hwnd);
    UINT flags = TPM_RETURNCMD | TPM_RIGHTBUTTON;
    if (GetSystemMetrics(SM_MENUDROPALIGNMENT)) flags |= TPM_RIGHTALIGN;
    const UINT_PTR timer = SetTimer(nullptr, 0, 50, checkStop);
    if (!timer) return false;
    tracking = pulse;
    const auto id = reinterpret_cast<UINT_PTR>(&popup);
    const bool watching = SetWindowSubclass(hwnd, observe, id, 0);
    popup.selected = popup.skin.track(hwnd, flags, point, handle);
    if (watching) RemoveWindowSubclass(hwnd, observe, id);
    tracking = {};
    KillTimer(nullptr, timer);
    return true;
}
#endif
} // namespace

YasspWxMenu* menu(uintptr_t parent, int x, int y, const YasspWxMenuRow* rows,
                  size_t count, YasspWxPulse pulse, const YasspWxMenuStyle* style,
                  YasspThumbnails thumbnails) noexcept {
    try {
        // Reject oversized catalogues before allocating thousands of widgets.
        constexpr int capacity = lastId - firstId + 1;
        if (count > capacity) {
            for (size_t i = 0; i < count; ++i)
                if (rows[i].id > capacity) return nullptr;
        }
#ifdef __WXMSW__
        DialogDpi dpi;
#endif
        auto popup = std::make_unique<YasspWxMenu>();
        popup->owner = parent;
        popup->thumbnails = thumbnails;
        Builder builder{rows, rows + count};
        if (!builder.append(popup->root, 0)) return nullptr;
        if (style) popup->skin.apply(popup->root, *style);
        if (!attach(*popup, parent, x, y, pulse)) return nullptr;
        return popup.release();
    } catch (...) {
        return nullptr;
    }
}

int menuResult(YasspWxMenu* popup) noexcept {
#ifdef __WXGTK3__
    // GTK can unmap the root before activating a child. Poll only after the
    // GLib iteration, never destroy the wx tree from a hide signal.
    // Space can also activate a check item without unmapping the root.
    if (!popup->selected && gtk_widget_get_visible(popup->root.m_menu)) return -1;
#endif
    const int id = popup->selected;
    return id >= firstId && id <= lastId ? id - firstId + 1 : 0;
}

void menuDestroy(YasspWxMenu* popup) noexcept {
#ifdef __WXGTK3__
    observe(popup->root, *popup, false);
    if (gtk_widget_get_visible(popup->root.m_menu)) gtk_menu_popdown(GTK_MENU(popup->root.m_menu));
#elif defined(__WXMSW__)
    DialogDpi dpi;
#endif
    delete popup;
}
} // namespace yassp
