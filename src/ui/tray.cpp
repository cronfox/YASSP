#include "private.hpp"
#include <wx/imagbmp.h>
#include <wx/imagpng.h>
#include <wx/mstream.h>
#include <wx/taskbar.h>
#include <wx/timer.h>
#ifdef __WXGTK3__
#include "tray_gtk.hpp"
#endif
#include <wx/notifmsg.h>
#if wxUSE_NOTIFICATION_MESSAGE
#include <wx/generic/notifmsg.h>
#endif
#include <algorithm>
#include <climits>
#include <cstring>
#include <memory>
#include <string>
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

// All Ghosts without their own artwork share one rasterization. Only the
// built-in masks are monochrome; never run a Ghost's ICO through this path.
wxBitmapBundle defaultIcon() {
#ifdef __WXGTK3__
    const int edge = 16 * yassp::trayScale();
    const bool white = wxSystemSettings::GetAppearance().IsDark();
#else
    // The notification area can move to another DPI without a new login.
    const auto taskbar = FindWindowW(L"Shell_TrayWnd", nullptr);
    const auto dpi = taskbar ? GetDpiForWindow(taskbar) : 0;
    const int edge = GetSystemMetricsForDpi(SM_CXSMICON, dpi ? dpi : GetDpiForSystem());
    const bool white = wxSystemSettings::GetAppearance().IsSystemDark();
#endif
    const auto& art = yassp::appIcons;
    static wxBitmapBundle cached;
    static int lastEdge = 0;
    static bool lastWhite = false;
    static const uint8_t* lastSource = nullptr;
    if (lastEdge == edge && lastWhite == white && lastSource == art.pixels.data) return cached;

    wxBitmap bitmap;
    if (edge == 16) {
        wxMemoryInputStream input(art.pixels.data, art.pixels.length);
        wxImage image;
        if (!wxPNGHandler().LoadFile(&image, input, false)) return {};
        if (white) std::memset(image.GetData(), 255, 16 * 16 * 3);
        bitmap = wxBitmap(image);
    } else {
        const auto vector = wxBitmapBundle::FromSVG(art.svg.data, art.svg.length, wxSize(edge, edge));
        bitmap = vector.GetBitmap(wxDefaultSize);
        if (!bitmap.IsOk()) return {};
        if (white) {
            auto image = bitmap.ConvertToImage();
            std::memset(image.GetData(), 255, edge * edge * 3);
            bitmap = wxBitmap(image);
        }
        bitmap.SetScaleFactor(edge / 16.0);
    }
    cached = wxBitmapBundle::FromBitmap(bitmap);
    lastEdge = edge;
    lastWhite = white;
    lastSource = art.pixels.data;
    return cached;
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
    // The optional last frame is not part of the normal animation.
    std::vector<wxBitmapBundle> frames;
    size_t index = 0;
    bool fallback = false, hasMinimizedIcon = false, minimized = false;
    std::shared_ptr<wxTaskBarIcon> icon;
    // A panel can export the menu for its entire lifetime. Native popups
    // use the same items, handlers and translation updates.
    std::unique_ptr<wxMenu> actions;
    std::string labels[YWX_TRAY_QUIT + 1];
#ifdef __WXGTK3__
    std::unique_ptr<yassp::TrayIndicator> indicator;
#endif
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
        if (!next->IsOk() || !next->SetIcon(minimized ? frames.back() : frames[index], tip)) return {};
        next->Bind(wxEVT_TASKBAR_LEFT_DOWN, [this](wxTaskBarIconEvent&) { command = YWX_TRAY_ACTIVATE; });
        // A foreign modal dialog can be servicing resident exits. Don't open
        // another native loop until the outer supervisor pump polls us.
        next->Bind(wxEVT_TASKBAR_CLICK, [this](wxTaskBarIconEvent&) { popup = true; });
        return next;
    }

    wxMenu& menu() {
        const bool create = !actions;
        if (create) {
            actions = std::make_unique<wxMenu>();
            actions->Append(wxID_HIGHEST + YWX_TRAY_ACTIVATE, caption(name.utf8_str(), true));
            actions->Bind(wxEVT_MENU, [this](wxCommandEvent& event) {
                command = static_cast<YasspWxTrayAction>(event.GetId() - wxID_HIGHEST);
            }, wxID_HIGHEST + YWX_TRAY_ACTIVATE, wxID_HIGHEST + YWX_TRAY_QUIT);
        }
        for (auto id : {YWX_TRAY_EXPLORER, YWX_TRAY_CALENDAR, YWX_TRAY_SETTINGS,
                        YWX_TRAY_GHOST, YWX_TRAY_CLOSE, YWX_TRAY_QUIT}) {
            const char *text = label(id);
            if (!create && labels[id] == text) continue;
            labels[id] = text;
            if (create) {
                if (id == YWX_TRAY_EXPLORER || id == YWX_TRAY_SETTINGS || id == YWX_TRAY_CLOSE)
                    actions->AppendSeparator();
                actions->Append(wxID_HIGHEST + id, caption(text, false));
            } else {
                actions->SetLabel(wxID_HIGHEST + id, caption(text, false));
            }
        }
        return *actions;
    }

    void showMenu(YasspWxPulse pulse) {
        // A notification can rotate the MSW receiver while the popup is open.
        auto owner = icon;
        auto& popupMenu = menu();
        MenuPulse timer(popupMenu, pulse);
        if (!timer.Start(40)) return;
        owner->PopupMenu(&popupMenu);
        timer.Stop();
        if (timer.cancelled) command = YWX_TRAY_IDLE;
    }

    void start(const YasspWxIcon *normal, const YasspWxIcon *away) {
        auto base = normal ? decode(*normal) : wxBitmapBundle{};
        fallback = !base.IsOk();
        if (fallback) base = defaultIcon();
        if (!base.IsOk()) return;
        frames.push_back(std::move(base));
        if (away) {
            auto image = decode(*away);
            if (image.IsOk()) {
                frames.push_back(std::move(image));
                hasMinimizedIcon = true;
            }
        }
        // wxGTK's optional AppIndicator implementation uses one application
        // ID for every icon. Publish each Ghost separately instead.
#if !defined(__WXGTK3__) || !wxUSE_APPINDICATOR
        if (wxTaskBarIcon::IsAvailable()) icon = install();
#endif
#ifdef __WXGTK3__
        if (!icon && yassp::TrayIndicator::supported()) {
            auto panel = std::make_unique<yassp::TrayIndicator>(command);
            if (panel->open(menu(), name, frames, fallback)) indicator = std::move(panel);
        }
#endif
    }

    int icons(const YasspWxIcon *files, size_t count, const char *tooltip) {
        if (!count) return YWX_ICON_INVALID;
        std::vector<wxBitmapBundle> next;
        next.reserve(count + hasMinimizedIcon);
        for (size_t i = 0; i < count; ++i) {
            auto image = decode(files[i]);
            if (!image.IsOk()) return YWX_ICON_INVALID;
            next.push_back(std::move(image));
        }
        if (hasMinimizedIcon) next.push_back(frames.back());
        const size_t visible = minimized ? count : 0;
        auto text = tooltip ? wxString::FromUTF8(tooltip) : name;
#ifdef __WXGTK3__
        if (indicator) {
            if (!indicator->replace(next, text, visible, false)) return YWX_ICON_FAILED;
        } else
#endif
        {
            if (!icon) return YWX_ICON_NO_PROVIDER;
            if (!icon->SetIcon(next[visible], text)) return YWX_ICON_FAILED;
        }
        frames.swap(next);
        fallback = false;
        tip = std::move(text);
        index = 0;
        return YWX_ICON_SET;
    }

    bool showFrame(size_t i) {
#ifdef __WXGTK3__
        if (indicator) return indicator->frame(i);
#endif
        return icon && icon->SetIcon(frames[i], tip);
    }

    int frame(size_t i) {
        if (i >= frames.size() - hasMinimizedIcon) return 0;
        if (!minimized && !showFrame(i)) return 0;
        index = i;
        return 1;
    }

    int minimize(int down) {
        if (!hasMinimizedIcon || minimized == bool(down)) return 1;
        if (!showFrame(down ? frames.size() - 1 : index)) return 0;
        minimized = down != 0;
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

    void refreshFallback() {
        auto next = defaultIcon();
        if (!next.IsOk() || next.IsSameAs(frames.front())) return;
        // Keep the installed frame and the indicator's PNGs in sync even
        // when the normal frame is hidden behind a minimized ICO.
        std::swap(next, frames.front());
#ifdef __WXGTK3__
        if (indicator) {
            if (!indicator->replace(frames, tip, minimized ? frames.size() - 1 : 0, true)) frames.front() = next;
            return;
        }
#endif
        if (!minimized && !showFrame(0)) frames.front() = next;
    }

    int available() {
        if (fallback && !frames.empty()) refreshFallback();
#ifdef __WXGTK3__
        if (indicator) {
            menu(); // Include any language changes since the last panel poll.
            return indicator->available();
        }
#endif
        return icon && icon->IsIconInstalled() && wxTaskBarIcon::IsAvailable();
    }

    YasspWxTrayAction input(YasspWxPulse pulse) {
        if (std::exchange(popup, false) && icon) showMenu(pulse);
        return std::exchange(command, YWX_TRAY_IDLE);
    }
};

struct YasspWxTray {
    std::shared_ptr<TrayView> view;
};

namespace {
YasspWxTray *openTray(const char *name, YasspWxTrayLabel label,
                      const YasspWxIcon *normal, const YasspWxIcon *minimized) noexcept {
    try {
#ifdef __WXMSW__
        yassp::DialogDpi dpi;
#endif
        auto view = std::make_shared<TrayView>();
        view->name = view->tip = wxString::FromUTF8(name);
        view->label = label;
        view->start(normal, minimized);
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
        openTray, destroyTray, invoke<&TrayView::icons>, invoke<&TrayView::frame>, invoke<&TrayView::minimize>,
        invoke<&TrayView::notify>, invoke<&TrayView::hide>, invoke<&TrayView::takeResult>, invoke<&TrayView::input>,
        invoke<&TrayView::available>,
    };
    return &api;
#else
    return nullptr;
#endif
}
