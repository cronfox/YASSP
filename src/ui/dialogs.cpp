#include "private.hpp"

#include <wx/display.h>
#include <wx/msgdlg.h>
#ifdef __WXGTK3__
#include <gtk/gtk.h>
#endif

#include <algorithm>
#include <climits>
#include <iterator>
#include <memory>
#include <string_view>
#include <vector>

struct YasspWxReader {
    struct Page { wxString body, url; };
    std::vector<Page> pages;
    wxTextCtrl *text = nullptr;
    wxDialog dialog;
    size_t selected = 0;

    void show(size_t index) {
        selected = index;
        text->ChangeValue(pages.at(index).body);
        text->ShowPosition(0);
    }
};

namespace yassp {
namespace {
// No dialog uses ID_OK. Only the affirmative button (or activation of a
// prefix row) can produce wxID_YES; the window close action maps to Cancel.
struct Choice {
    wxDialog dialog;
    wxStaticText heading;
    wxButton cancel, accept;

    bool create(const char *title, const char *prompt, const char *no, const char *yes, bool separateDecline = false) {
        if (!dialog.Create(settingsParent(), wxID_ANY, wxString::FromUTF8(title),
                           wxDefaultPosition, wxDefaultSize, wxDEFAULT_DIALOG_STYLE | wxRESIZE_BORDER) ||
            !heading.Create(&dialog, wxID_ANY, wxEmptyString) ||
            !cancel.Create(&dialog, separateDecline ? wxID_NO : wxID_CANCEL) || !accept.Create(&dialog, wxID_ANY)) return false;

        const auto negative = wxString::FromUTF8(no);
        const auto positive = wxString::FromUTF8(yes);
        heading.SetLabelText(wxString::FromUTF8(prompt));
        cancel.SetLabelText(negative);
        accept.SetLabelText(positive);
        if (heading.GetLabelText().empty() || negative.empty() || positive.empty() ||
            negative == positive || cancel.GetLabelText() != negative || accept.GetLabelText() != positive)
            return false;

        if (separateDecline) {
            // A title-bar close must not synthesize a click on Decline.
            dialog.SetEscapeId(wxID_NONE);
            dialog.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent&) { dialog.EndModal(wxID_CANCEL); });
            cancel.Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { dialog.EndModal(wxID_NO); });
        } else dialog.SetEscapeId(wxID_CANCEL);
        dialog.SetAffirmativeId(wxID_NONE);
        accept.Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { dialog.EndModal(wxID_YES); });
        return true;
    }

    bool layout(wxWindow& content, wxCheckBox *scope = nullptr, bool singleLine = false) {
        const auto *owner = dialog.GetParent();
        const auto work = dialog.WindowToClientSize(wxDisplay(owner ? owner : &dialog).GetClientArea().GetSize());
        const int pad = dialog.FromDIP(12);
        const int width = std::min(work.x, dialog.FromDIP(640));
        if (heading.GetBestSize().x > width - 2 * pad) heading.Wrap(width - 2 * pad);

        // A shared prefix can reverse meaning at the last word. Stack long
        // actions and widen to fit; never ellipsize or clip either caption.
        for (auto *button : {&cancel, &accept}) {
            const auto text = button->GetTextExtent(button->GetLabelText());
            auto size = button->GetBestSize();
            size.IncTo(wxSize(text.x + 2 * pad, text.y + pad));
            button->SetMinSize(size);
        }
        const bool stack = cancel.GetMinSize().x + accept.GetMinSize().x + 3 * pad > width;
        auto *layout = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(layout);
        layout->Add(&heading, 0, wxEXPAND | wxALL, pad);
        content.SetMinSize(dialog.FromDIP(wxSize(240, singleLine ? -1 : 100)));
        layout->Add(&content, singleLine ? 0 : 1, wxEXPAND | wxLEFT | wxRIGHT, pad);
        if (scope) layout->Add(scope, 0, wxLEFT | wxRIGHT | wxTOP, pad);
        auto *actions = new wxBoxSizer(stack ? wxVERTICAL : wxHORIZONTAL);
        layout->Add(actions, 0, wxALIGN_RIGHT | wxALL, pad);
        actions->Add(&cancel, 0, wxEXPAND);
        actions->AddSpacer(pad);
        actions->Add(&accept, 0, wxEXPAND);

        const auto minimum = layout->GetMinSize();
        if (minimum.x > work.x || minimum.y > work.y) return false;
        dialog.SetMinClientSize(minimum);
        dialog.SetClientSize(std::max(width, minimum.x),
                             singleLine ? minimum.y : std::clamp(dialog.FromDIP(440), minimum.y, work.y));
        dialog.Centre();
        return dialog.Layout();
    }
};

#ifdef __WXGTK3__
// Bound Pango's signed layout dimensions even for hundreds of thousands of
// newlines. A character crossing the boundary belongs to the next layout.
template<typename Probe>
constexpr bool checkChunks(std::string_view text, size_t limit, Probe probe) {
    while (!text.empty()) {
        size_t n = std::min(limit, text.size());
        while (n < text.size() && (text[n] & 0xc0) == 0x80) --n;
        if (!probe(text.substr(0, n))) return false;
        text.remove_prefix(n);
    }
    return true;
}

static_assert(!checkChunks("abc\xc3\xa9!", 4, [](std::string_view part) { return part != "\xc3\xa9!"; }),
              "A missing glyph beyond a split UTF-8 character must block consent");

bool covers(wxWindow& control, std::string_view text) {
    auto *widget = control.GetConnectWidget(); // the text view, not its scroller
    if (GTK_IS_BUTTON(widget)) widget = gtk_bin_get_child(GTK_BIN(widget));
    auto *layout = gtk_widget_create_pango_layout(widget, nullptr);
    if (!layout) return false;
    const bool complete = checkChunks(text, 4096, [layout](std::string_view part) {
        pango_layout_set_text(layout, part.data(), static_cast<int>(part.size()));
        return pango_layout_get_unknown_glyphs_count(layout) == 0;
    });
    g_object_unref(layout);
    return complete;
}
#elif defined(__WXMSW__)
constexpr bool glyphPresent(wchar_t ch, WORD glyph) {
    return ch == L'\r' || ch == L'\n' || ch == L'\t' || (glyph != 0 && glyph != 0xffff);
}

static_assert(glyphPresent(L'\r', 0) && glyphPresent(L'\n', 0xffff) && glyphPresent(L'\t', 0));
static_assert(!glyphPresent(L'A', 0) && !glyphPresent(L'\u6761', 0xffff));

bool covers(HDC dc, const wxString& text) {
    WORD glyphs[1024];
    std::wstring_view rest(text.wc_str(), text.size());
    while (!rest.empty()) {
        const auto n = std::min(rest.size(), std::size(glyphs));
        if (GetGlyphIndicesW(dc, rest.data(), static_cast<int>(n), glyphs, GGI_MARK_NONEXISTING_GLYPHS) != n)
            return false;
        for (size_t i = 0; i < n; ++i) if (!glyphPresent(rest[i], glyphs[i])) return false;
        rest.remove_prefix(n);
    }
    return true;
}

// Windows can substitute a missing family. Test the realized font, then
// apply the same wxFont to the controls whose contents it covers.
bool selectFont(Choice& choice, wxTextCtrl& view, const wxString& body) {
    wxClientDC dc(&choice.dialog);
    const auto hdc = static_cast<HDC>(dc.GetHandle());
    const auto heading = choice.heading.GetLabelText();
    const auto decline = choice.cancel.GetLabelText();
    const auto accept = choice.accept.GetLabelText();
    for (const auto *face : {L"Segoe UI", L"Microsoft YaHei UI", L"Microsoft YaHei", L"Noto Sans CJK SC",
                             L"Noto Sans CJK JP", L"Noto Sans CJK TC", L"Yu Gothic UI", L"Meiryo",
                             L"Microsoft JhengHei", L"SimSun", L"MS Gothic", L"Malgun Gothic",
                             L"WenQuanYi Zen Hei", L"Source Han Sans SC", L"Arial Unicode MS"}) {
        wxFont font(wxFontInfo(10).FaceName(face));
        if (!font.IsOk()) continue;
        dc.SetFont(font);
        if (GetCurrentObject(hdc, OBJ_FONT) != reinterpret_cast<HGDIOBJ>(dc.GetFont().GetHFONT())) continue;
        if (!covers(hdc, heading) || !covers(hdc, decline) || !covers(hdc, accept) || !covers(hdc, body)) continue;
        wxControl *controls[] = {&choice.heading, &choice.cancel, &choice.accept, &view};
        for (auto *control : controls) {
            if (!control->SetFont(font) && control->GetFont() != font) return false;
        }
        return true;
    }
    return false;
}
#endif
} // namespace

void alert(const char *title, const char *message) noexcept try {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    wxMessageDialog dialog(settingsParent(), wxString::FromUTF8(message), wxString::FromUTF8(title),
                           wxOK | wxICON_ERROR);
    dialog.ShowModal();
} catch (...) {
    // Alerts are best-effort; the host already reports startup errors on stderr.
}

static int agreement(const YasspWxTerms *labels, const char *text, size_t length, bool ghost,
                     YasspWxPulse pulse) noexcept try {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    const std::string_view source(text, length);
    if (source.empty() || source.find('\0') != std::string_view::npos) return -1;
    const auto body = wxString::FromUTF8(text, length);
    if (body.empty()) return -1;
    Choice choice;
    wxTextCtrl view;
    if (!choice.create(labels->title, labels->heading, labels->decline, labels->accept, ghost) ||
        !view.Create(&choice.dialog, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize,
                     wxTE_MULTILINE | wxTE_READONLY | wxTE_BESTWRAP)) return -1;
#ifdef __WXGTK3__
    const bool readable = covers(choice.heading, labels->heading) && covers(choice.cancel, labels->decline) &&
                          covers(choice.accept, labels->accept) && covers(view, source);
#else
    const bool readable = selectFont(choice, view, body);
    // Native edit counts CRLF as two UTF-16 units, even though wx uses LF.
    view.SetMaxLength(static_cast<unsigned long>(body.size() * 2));
#endif
    if (!readable) {
        alert(labels->missing_title, labels->missing);
        return -2;
    }
    view.ChangeValue(body);
    if (view.IsEditable() || view.GetValue() != body || !choice.layout(view)) return -1;
    view.ShowPosition(0);
    choice.cancel.SetDefault();
    choice.cancel.SetFocus();
    choice.dialog.Bind(wxEVT_ACTIVATE, [&choice](wxActivateEvent& event) {
        if (!event.GetActive()) choice.cancel.SetFocus();
        event.Skip();
    });
    choice.dialog.Bind(wxEVT_CHAR_HOOK, [&choice, &view, ghost](wxKeyEvent& event) {
        if (ghost && event.GetKeyCode() == WXK_ESCAPE) {
            choice.dialog.EndModal(wxID_CANCEL);
            return;
        }
        // Keep reading keys from moving focus from Decline to Accept.
        if (view.HasFocus()) {
            event.Skip();
            return;
        }
        switch (event.GetKeyCode()) {
            case WXK_RETURN:
            case WXK_NUMPAD_ENTER:
                choice.dialog.EndModal(choice.accept.HasFocus() ? wxID_YES : choice.cancel.GetId());
                return;
            case WXK_HOME: view.ShowPosition(0); return;
            case WXK_END: view.ShowPosition(view.GetLastPosition()); return;
            case WXK_UP: view.ScrollLines(-1); return;
            case WXK_DOWN: view.ScrollLines(1); return;
            case WXK_PAGEUP: view.ScrollPages(-1); return;
            case WXK_PAGEDOWN: view.ScrollPages(1); return;
            default: event.Skip();
        }
    });
    switch (ghost ? runModal(choice.dialog, pulse) : choice.dialog.ShowModal()) {
        case wxID_YES: return 1;
        case wxID_NO: return 0;
        case wxID_CANCEL: return ghost ? 2 : 0;
        default: return -1;
    }
} catch (...) {
    return -1;
}

int addressBar(const YasspWxAddress *labels, YasspWxPulse pulse, void *context, YasspWxPath receive) noexcept try {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    Choice choice;
    wxTextCtrl input;
    auto& dialog = choice.dialog;
    if (!choice.create(labels->title, labels->prompt, labels->cancel, labels->ok) ||
        !input.Create(&dialog, wxID_ANY) || !choice.layout(input, nullptr, true)) return -1;

    if (labels->left || labels->top) {
        auto point = dialog.GetPosition();
        if (labels->left) point.x = *labels->left;
        if (labels->top) point.y = *labels->top;
        const int index = wxDisplay::GetFromPoint(point);
        if (index != wxNOT_FOUND) {
            const auto area = wxDisplay(index).GetClientArea();
            const auto size = dialog.GetSize();
            point.x = std::clamp(point.x, area.x, area.x + std::max(0, area.width - size.x));
            point.y = std::clamp(point.y, area.y, area.y + std::max(0, area.height - size.y));
            dialog.Move(point, wxSIZE_ALLOW_MINUS_ONE);
        }
    }
    choice.accept.SetDefault();
    input.SetFocus();
    switch (runModal(dialog, pulse)) {
        case wxID_YES: {
            const auto value = input.GetValue();
            if (value.empty()) return receive(context, "", 0) ? 1 : -1;
            const auto text = value.utf8_str();
            return text.length() && receive(context, text.data(), text.length()) ? 1 : -1;
        }
        case wxID_CANCEL: return 0;
        default: return -1;
    }
} catch (...) {
    return -1;
}

int confirm(const YasspWxTerms *labels, const char *text, size_t length) noexcept {
    return agreement(labels, text, length, false, {});
}

int ghostTerms(const YasspWxTerms *labels, const char *text, size_t length, YasspWxPulse pulse) noexcept {
    return agreement(labels, text, length, true, pulse);
}

void bell() noexcept {
    wxBell();
}

// Modeless and independent of Settings/Explorer lifetimes. Like Calendar,
// hide in callbacks and release only from the supervisor's outer pump.
YasspWxReader *reader(const char *title, const YasspWxDocument *pages, size_t count, size_t selected,
                      const char *online, const char *close) noexcept try {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    if (!count || selected >= count) return nullptr;
    auto holder = std::make_unique<YasspWxReader>();
    auto *view = holder.get();
    auto& dialog = view->dialog;
    if (!dialog.Create(nullptr, wxID_ANY, wxString::FromUTF8(title), wxDefaultPosition, wxDefaultSize,
                       wxDEFAULT_DIALOG_STYLE | wxDIALOG_NO_PARENT | wxRESIZE_BORDER | wxMINIMIZE_BOX))
        return nullptr;
    const int gap = dialog.FromDIP(10);
    auto *box = new wxBoxSizer(wxVERTICAL);
    dialog.SetSizer(box);
    auto *choice = count > 1 ? new wxChoice(&dialog, wxID_ANY) : nullptr;
    for (size_t i = 0; i < count; ++i) {
        if (choice) choice->Append(wxString::FromUTF8(pages[i].title));
        view->pages.push_back({wxString::FromUTF8(pages[i].body),
                               pages[i].url ? wxString::FromUTF8(pages[i].url) : wxString()});
    }
    if (choice) {
        box->Add(choice, 0, wxEXPAND | wxTOP | wxLEFT | wxRIGHT, gap);
        choice->SetSelection(static_cast<int>(selected));
        choice->Bind(wxEVT_CHOICE, [view](wxCommandEvent& event) {
            try { view->show(event.GetSelection()); } catch (...) { view->dialog.Hide(); }
        });
    }
    view->text = new wxTextCtrl(&dialog, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize,
                                wxTE_MULTILINE | wxTE_READONLY | wxTE_BESTWRAP);
#ifdef __WXMSW__
    view->text->SetMaxLength(16 * 1024 * 1024);
#endif
    box->Add(view->text, 1, wxEXPAND | wxALL, gap);
    auto *buttons = new wxBoxSizer(wxHORIZONTAL);
    box->Add(buttons, 0, wxALIGN_RIGHT | wxBOTTOM | wxRIGHT, gap);
    if (online) {
        auto *link = new wxButton(&dialog, wxID_ANY);
        link->SetLabelText(wxString::FromUTF8(online));
        buttons->Add(link, 0, wxRIGHT, gap);
        link->Bind(wxEVT_BUTTON, [view](wxCommandEvent&) {
            const auto& url = view->pages[view->selected].url;
            if (!url.empty() && !wxLaunchDefaultBrowser(url)) wxBell();
        });
    }
    auto *done = new wxButton(&dialog, wxID_ANY);
    done->SetLabelText(wxString::FromUTF8(close));
    buttons->Add(done);
    dialog.SetEscapeId(done->GetId());
    done->Bind(wxEVT_BUTTON, [view](wxCommandEvent&) { view->dialog.Hide(); });
    dialog.Bind(wxEVT_CLOSE_WINDOW, [view](wxCloseEvent&) { view->dialog.Hide(); });
    auto size = dialog.FromDIP(wxSize(720, 485));
    size.DecTo(wxDisplay(&dialog).GetClientArea().GetSize());
    dialog.SetSize(size);
    dialog.Centre();
    view->show(selected);
    if (!dialog.Show()) return nullptr;
    return holder.release();
} catch (...) {
    return nullptr;
}

int readerVisible(YasspWxReader *view) noexcept {
    return view->dialog.IsShown();
}

void readerDestroy(YasspWxReader *view) noexcept {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    delete view;
}

extern "C" YWX_EXPORT int yassp_wx_diagnostics_v1(const char *title, const char *heading, const char *report,
                                                  const char *close, const char *save, YasspWxPulse pulse,
                                                  void *context, YasspWxPath receive) try {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    Choice choice;
    wxTextCtrl field;
    const auto text = wxString::FromUTF8(report);
    if (!choice.create(title, heading, close, save) ||
        !field.Create(&choice.dialog, wxID_ANY, text, wxDefaultPosition, wxDefaultSize,
                      wxTE_MULTILINE | wxTE_BESTWRAP | wxTE_READONLY) ||
        field.GetValue() != text || !choice.layout(field)) return -1;
    choice.cancel.SetDefault();
    choice.cancel.SetFocus();
    if (runModal(choice.dialog, pulse) != wxID_YES) return 0;
    const auto path = saveFile(settingsParent(), wxString::FromUTF8(save), "YASSP.txt", "*.txt|*.txt", pulse);
    if (path.empty()) return 0;
    const auto bytes = path.utf8_str();
    return bytes.length() && receive(context, bytes.data(), bytes.length()) ? 1 : -1;
} catch (...) {
    return -1;
}

// A plain edit avoids the native file picker's recent-file history. Never
// accept a default path, or turn a close/timeout into permission.
int voice(const char *title, const char *heading, const char *cancel, const char *ok,
          YasspWxPulse pulse, void *context, YasspWxPath receive) noexcept try {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    Choice choice;
    wxTextCtrl field;
    if (!choice.create(title, heading, cancel, ok) ||
        !field.Create(&choice.dialog, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize,
                      wxTE_MULTILINE | wxTE_BESTWRAP | (receive ? 0 : wxTE_READONLY))) return -1;
#ifdef __WXGTK3__
    if (!covers(choice.heading, heading) || !covers(choice.cancel, cancel) || !covers(choice.accept, ok)) return -1;
#else
    if (!selectFont(choice, field, wxString::FromUTF8(heading))) return -1;
#endif
    if (receive) {
        field.SetMaxLength(4096);
        choice.accept.Disable();
        field.Bind(wxEVT_TEXT, [&choice, &field](wxCommandEvent&) {
            choice.accept.Enable(!field.IsEmpty());
        });
    } else {
        // The entire warning stays readable even on a short display.
        field.ChangeValue(choice.heading.GetLabelText());
        choice.heading.SetLabelText(wxString::FromUTF8(title));
    }
    if (!choice.layout(field)) return -1;
    choice.cancel.SetDefault();
    choice.cancel.SetFocus();
    if (runModal(choice.dialog, pulse) != wxID_YES) return 0;
    if (!receive) return 1;
    const auto value = field.GetValue();
    const auto path = value.utf8_str();
    return path.length() && receive(context, path.data(), path.length()) ? 1 : -1;
} catch (...) {
    return -1;
}

int prefix(const char *title, const char *heading, const char *cancel, const char *ok,
           const char *const *paths, size_t count, const char *global_label, int *global) noexcept try {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    Choice choice;
    wxListBox list;
    if (!count || count > INT_MAX || !choice.create(title, heading, cancel, ok) ||
        !list.Create(&choice.dialog, wxID_ANY, wxDefaultPosition, wxDefaultSize,
                     0, nullptr, wxLB_SINGLE | wxLB_HSCROLL)) return -2;
#ifdef __WXGTK3__
    if (!covers(choice.heading, heading) || !covers(choice.cancel, cancel) || !covers(choice.accept, ok)) return -2;
#endif
    for (size_t i = 0; i < count; ++i) {
        const auto path = wxString::FromUTF8(paths[i]);
        if (path.empty() || list.Append(path) != static_cast<int>(i)) return -2;
#ifdef __WXGTK3__
        if (!covers(list, paths[i])) return -2;
#endif
    }
    wxCheckBox scope;
    if (global_label && global) {
        const auto label = wxString::FromUTF8(global_label);
        if (label.empty() || !scope.Create(&choice.dialog, wxID_ANY, wxEmptyString)) return -2;
        scope.SetLabelText(label);
        if (scope.GetLabelText() != label) return -2;
#ifdef __WXGTK3__
        if (!covers(scope, global_label)) return -2;
#endif
    }
    if (!choice.layout(list, global_label && global ? &scope : nullptr)) return -2;
    list.Bind(wxEVT_LISTBOX_DCLICK, [&choice](wxCommandEvent&) { choice.dialog.EndModal(wxID_YES); });
    list.SetSelection(0);
    list.SetFocus();
    choice.accept.SetDefault();
    switch (choice.dialog.ShowModal()) {
        case wxID_YES: {
            const int selected = list.GetSelection();
            if (selected != wxNOT_FOUND && global_label && global) *global = scope.GetValue();
            return selected;
        }
        case wxID_CANCEL: return -1;
        default: return -2;
    }
} catch (...) {
    return -2;
}
} // namespace yassp
