#include "private.hpp"
#include <wx/artprov.h>
#include <wx/imagbmp.h>
#include <wx/imagpng.h>
#include <wx/mstream.h>
#include <wx/taskbar.h>
#include <wx/timer.h>
#ifdef __WXGTK3__
#include <gtk/gtk.h>
#endif
#include <wx/notifmsg.h>
#if wxUSE_NOTIFICATION_MESSAGE
#include <wx/generic/notifmsg.h>
#endif
#include <algorithm>
#include <climits>
#include <memory>
#include <utility>
#include <vector>

#if wxUSE_TASKBARICON
namespace {
// Inspect only the selected resource. Never let a large DIB or PNG hidden in
// a nominally small ICO directory entry dictate the allocation size.
unsigned word(const uint8_t *p) { return p[0] | (unsigned(p[1]) << 8); }
uint32_t dword(const uint8_t *p) { return word(p) | (uint32_t(word(p + 2)) << 16); }

wxBitmapBundle decode(const YasspWxIcon& file) {
#if wxUSE_ICO_CUR && wxUSE_STREAMS
    const auto *p = file.data;
    if (file.length < 22 || dword(p) != 0x10000) return {};
    const unsigned count = word(p + 4);
    if (count == 0 || count > 128 || 6 + 16 * count > file.length) return {};
    int best = 0, penalty = INT_MAX;
    for (unsigned i = 0; i < count; ++i) {
        const auto *entry = p + 6 + 16 * i;
        const int w = entry[0] ? entry[0] : 256, h = entry[1] ? entry[1] : 256;
        const int score = (std::abs(w - 32) + std::abs(h - 32)) * 64 - int(std::min(32u, word(entry + 6)));
        if (score < penalty) { best = i; penalty = score; }
    }
    const auto *entry = p + 6 + 16 * best;
    const size_t n = dword(entry + 8), offset = dword(entry + 12);
    if (offset < 6 + 16 * count || offset > file.length || n > file.length - offset || n < 40) return {};
    const auto *data = p + offset;
    wxImage image;
    if (dword(data) == 0x474e5089) {
#if wxUSE_LIBPNG
        const auto dimension = [](const uint8_t *v) {
            return !v[0] && !v[1] && ((!v[2] && v[3]) || (v[2] == 1 && !v[3]));
        };
        if (!dimension(data + 16) || !dimension(data + 20)) return {};
        wxMemoryInputStream in(data, n);
        if (!wxPNGHandler().LoadFile(&image, in, false)) return {};
#else
        return {};
#endif
    } else {
        // ICO stores the colour and mask heights together. Reject compressed
        // data, unbounded palettes and non-bitmap headers before decoding.
        const auto header = dword(data), w = dword(data + 4), h = dword(data + 8);
        switch (word(data + 14)) {
            case 1: case 4: case 8: case 16: case 24: case 32: break;
            default: return {};
        }
        if (header < 40 || header > 124 || header > n || !w || w > 256 || !h || h > 512 ||
            (dword(data + 16) != 0 && dword(data + 16) != 3) || dword(data + 32) > 256) return {};
        wxMemoryInputStream in(p, file.length);
        if (!wxICOHandler().LoadFile(&image, in, false, best)) return {};
    }
    if (!image.IsOk()) return {};
    image.Rescale(16, 16, wxIMAGE_QUALITY_HIGH);
    return wxBitmapBundle::FromBitmap(wxBitmap(image));
#else
    return {};
#endif
}

wxString caption(const char *utf8, bool literal) {
    wxString text = wxString::FromUTF8(utf8);
    text.Replace("\t", " ");
    text.Replace("\r", " ");
    text.Replace("\n", " ");
    if (literal) text.Replace("&", "&&");
    return text;
}
// A popup owns a nested loop. Keep its pulse scoped to the synchronous
// call, including when servicing a request opens another native dialog.
class MenuPulse final : public wxTimer {
public:
    MenuPulse(wxMenu& menu, YasspWxPulse pulse) : menu(menu), pulse(pulse) {}
    bool cancelled = false;
private:
    void Notify() override {
        if (busy) return;
        busy = true;
        if (!cancelled) cancelled = pulse.stop(pulse.context) != 0;
        if (cancelled) {
#ifdef __WXMSW__
            EndMenu();
#else
            gtk_menu_popdown(GTK_MENU(menu.m_menu));
#endif
        }
        busy = false;
    }
    wxMenu& menu;
    YasspWxPulse pulse;
    bool busy = false;
};
} // namespace

struct TrayView {
    wxString name, tip;
    YasspWxTrayLabel label;
    std::vector<wxBitmapBundle> frames;
    size_t index = 0;
    std::shared_ptr<wxTaskBarIcon> icon;
    bool popup = false;
    YasspWxTrayAction command = YWX_TRAY_IDLE, result = YWX_TRAY_IDLE;
    uint64_t active = 0;
#if wxUSE_NOTIFICATION_MESSAGE && !(defined(__WXMSW__) && wxUSE_TASKBARICON_BALLOONS)
    // wxGTK's libnotify implementation doesn't report clicks on the body.
    // Use wx's plain-text notification with its own click and close events.
    std::unique_ptr<wxGenericNotificationMessage> notification;
#endif

    std::shared_ptr<wxTaskBarIcon> install() {
        auto next = std::make_shared<wxTaskBarIcon>();
        if (!next->IsOk() || !next->SetIcon(frames[index], tip)) return {};
        next->Bind(wxEVT_TASKBAR_LEFT_DOWN, [this](wxTaskBarIconEvent&) { command = YWX_TRAY_ACTIVATE; });
        // A foreign modal dialog can be servicing resident exits. Don't open
        // another native loop until the outer supervisor pump polls us.
        next->Bind(wxEVT_TASKBAR_CLICK, [this](wxTaskBarIconEvent&) { popup = true; });
        return next;
    }

    void menu(YasspWxPulse pulse) {
        // A notification can rotate the MSW receiver while the popup is open.
        auto owner = icon;
        wxMenu menu;
        const auto append = [&](YasspWxTrayAction action, const wxString& text) {
            auto *item = menu.Append(wxID_ANY, text);
            menu.Bind(wxEVT_MENU, [this, action](wxCommandEvent&) { command = action; }, item->GetId());
        };
        append(YWX_TRAY_ACTIVATE, caption(name.utf8_str(), true));
        for (auto id : {YWX_TRAY_EXPLORER, YWX_TRAY_CALENDAR, YWX_TRAY_SETTINGS,
                        YWX_TRAY_GHOST, YWX_TRAY_CLOSE, YWX_TRAY_QUIT}) {
            if (id == YWX_TRAY_EXPLORER || id == YWX_TRAY_SETTINGS || id == YWX_TRAY_CLOSE)
                menu.AppendSeparator();
            append(id, caption(label(id), false));
        }
        MenuPulse timer(menu, pulse);
        if (!timer.Start(40)) return;
        owner->PopupMenu(&menu);
        timer.Stop();
        if (timer.cancelled) command = YWX_TRAY_IDLE;
    }

    int icons(const YasspWxIcon *files, size_t count, const char *tooltip) {
        if (!icon || !count) return 0;
        std::vector<wxBitmapBundle> next;
        next.reserve(count);
        for (size_t i = 0; i < count; ++i) {
            auto image = decode(files[i]);
            if (!image.IsOk()) return 0;
            next.push_back(std::move(image));
        }
        auto text = tooltip ? wxString::FromUTF8(tooltip) : name;
        if (!icon->SetIcon(next[0], text)) return 0;
        frames.swap(next);
        tip = std::move(text);
        index = 0;
        return 1;
    }

    int frame(size_t i) {
        if (!icon || i >= frames.size() || !icon->SetIcon(frames[i], tip)) return 0;
        index = i;
        return 1;
    }

    void completed(uint64_t token, YasspWxTrayAction action) {
        if (token == active && result == YWX_TRAY_IDLE) result = action;
    }

    int notify(uint64_t token, const char *title, const char *body, YasspWxTraySymbol symbol, unsigned seconds) {
        const auto heading = wxString::FromUTF8(title), message = wxString::FromUTF8(body);
        const int flags = symbol == YWX_TRAY_INFO ? wxICON_INFORMATION : symbol == YWX_TRAY_ERROR ? wxICON_ERROR :
                          symbol == YWX_TRAY_WARNING ? wxICON_WARNING : 0;
#if defined(__WXMSW__) && wxUSE_TASKBARICON_BALLOONS
        // Shell balloon messages identify only the recipient HWND. A fresh
        // wxTaskBarIcon isolates late messages from the previous balloon.
        if (!icon) return 0;
        auto next = install();
        if (!next) return 0;
        next->Bind(wxEVT_TASKBAR_BALLOON_CLICK, [this, token](wxTaskBarIconEvent&) { completed(token, YWX_TRAY_CLICK); });
        next->Bind(wxEVT_TASKBAR_BALLOON_TIMEOUT, [this, token](wxTaskBarIconEvent&) { completed(token, YWX_TRAY_DISMISS); });
        if (!next->ShowBalloon(heading, message, seconds * 1000, flags)) return 0;
        icon = std::move(next);
#elif wxUSE_NOTIFICATION_MESSAGE
        auto next = std::make_unique<wxGenericNotificationMessage>();
        next->SetTitle(heading);
        next->SetMessage(message);
        if (flags) next->SetFlags(flags);
        next->Bind(wxEVT_NOTIFICATION_MESSAGE_CLICK, [this, token](wxCommandEvent&) { completed(token, YWX_TRAY_CLICK); });
        next->Bind(wxEVT_NOTIFICATION_MESSAGE_DISMISSED, [this, token](wxCommandEvent&) { completed(token, YWX_TRAY_DISMISS); });
        if (!next->Show(seconds)) return 0;
        if (notification) notification->Close();
        notification = std::move(next);
#else
        return 0;
#endif
        result = YWX_TRAY_IDLE;
        active = token;
        return 1;
    }

    void hide() {
        active = 0;
        result = YWX_TRAY_IDLE;
#if wxUSE_NOTIFICATION_MESSAGE && !(defined(__WXMSW__) && wxUSE_TASKBARICON_BALLOONS)
        if (notification) notification->Close();
        notification.reset();
#endif
    }

    YasspWxTrayAction takeResult(uint64_t *token) {
        *token = active;
        return std::exchange(result, YWX_TRAY_IDLE);
    }

    int available() const {
        return icon && icon->IsIconInstalled() && wxTaskBarIcon::IsAvailable();
    }

    YasspWxTrayAction input(YasspWxPulse pulse) {
        if (std::exchange(popup, false) && icon) menu(pulse);
        return std::exchange(command, YWX_TRAY_IDLE);
    }
};

struct YasspWxTray {
    std::shared_ptr<TrayView> view;
};

namespace {
YasspWxTray *openTray(const char *name, YasspWxTrayLabel label) noexcept {
    try {
#ifdef __WXMSW__
        yassp::DialogDpi dpi;
#endif
        auto view = std::make_shared<TrayView>();
        view->name = view->tip = wxString::FromUTF8(name);
        view->label = label;
        if (wxTaskBarIcon::IsAvailable()) {
            auto stock = wxArtProvider::GetBitmapBundle(wxART_INFORMATION, wxART_OTHER, wxSize(16, 16));
            if (stock.IsOk()) {
                view->frames.push_back(stock);
                view->icon = view->install();
            }
        }
        return new YasspWxTray{std::move(view)};
    } catch (...) { return nullptr; }
}

void destroyTray(YasspWxTray *view) noexcept {
    try { view->view->hide(); } catch (...) {}
    delete view;
}

template<auto Method, class Result, class... Args>
Result invoke(YasspWxTray *view, Args... args) noexcept {
    try {
#ifdef __WXMSW__
        yassp::DialogDpi dpi;
#endif
        // The modal pulse can destroy the public handle and its resident.
        // Keep only the native view until its current dispatch unwinds.
        auto keep = view->view;
        return (keep.get()->*Method)(args...);
    } catch (...) { return Result(); }
}
} // namespace
#endif

const YasspWxTrayApi *yassp::trayApi() noexcept {
#if wxUSE_TASKBARICON
    static const YasspWxTrayApi api{
        openTray, destroyTray, invoke<&TrayView::icons>, invoke<&TrayView::frame>,
        invoke<&TrayView::notify>, invoke<&TrayView::hide>, invoke<&TrayView::takeResult>, invoke<&TrayView::input>,
        invoke<&TrayView::available>,
    };
    return &api;
#else
    return nullptr;
#endif
}
