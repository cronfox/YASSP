#include "private.hpp"

#ifdef __WXGTK3__
#include <gtk/gtk.h>
#endif
#include <climits>
#include <memory>
#include <string>

struct YasspWxMenu {
    int selected = 0;
    wxMenu root;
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
            if (row.divider && !menu.AppendSeparator()) return false;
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

bool attach(YasspWxMenu& popup, uintptr_t parent, int x, int y, YasspWxPulse pulse) {
    auto hwnd = reinterpret_cast<HWND>(parent);
    auto handle = reinterpret_cast<HMENU>(popup.root.GetHMenu());
    POINT point{x, y};
    if (!handle || !ClientToScreen(hwnd, &point)) return false;
    SetForegroundWindow(hwnd);
    UINT flags = TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON;
    if (GetSystemMetrics(SM_MENUDROPALIGNMENT)) flags |= TPM_RIGHTALIGN;
    const UINT_PTR timer = SetTimer(nullptr, 0, 50, checkStop);
    if (!timer) return false;
    tracking = pulse;
    popup.selected = TrackPopupMenuEx(handle, flags, point.x, point.y, hwnd, nullptr);
    tracking = {};
    KillTimer(nullptr, timer);
    return true;
}
#endif
} // namespace

YasspWxMenu* menu(uintptr_t parent, int x, int y, const YasspWxMenuRow* rows,
                  size_t count, YasspWxPulse pulse) noexcept {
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
        Builder builder{rows, rows + count};
        if (!builder.append(popup->root, 0) || !attach(*popup, parent, x, y, pulse)) return nullptr;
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
    if (gtk_widget_get_visible(popup->root.m_menu)) gtk_menu_popdown(GTK_MENU(popup->root.m_menu));
#elif defined(__WXMSW__)
    DialogDpi dpi;
#endif
    delete popup;
}
} // namespace yassp
