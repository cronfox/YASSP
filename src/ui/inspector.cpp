#include "private.hpp"
#include <wx/notebook.h>
#include <algorithm>
#include <memory>
#include <string>
#include <utility>

namespace {
// One toolkit pump may deliver several changes before the supervisor polls.
// Keep the last intent per checkbox, independent of pending button actions.
struct PendingModes {
    struct Change {
        int action = YINS_IDLE;
        bool enabled = false;
    } first, second;

    constexpr bool empty() const { return first.action == YINS_IDLE; }
    constexpr bool has(int action) const { return first.action == action || second.action == action; }

    constexpr void push(int action, bool enabled) {
        auto& slot = empty() || first.action == action ? first : second;
        slot = {action, enabled};
    }

    constexpr int take(YasspInspectorInput& input) {
        const auto change = first;
        first = second;
        second = {};
        input.enabled = change.enabled;
        return change.action;
    }
};

static_assert([] {
    PendingModes modes;
    modes.push(YINS_DEBUG, true);
    modes.push(YINS_LOG, false);
    YasspInspectorInput input{};
    if (modes.take(input) != YINS_DEBUG || !input.enabled) return false;
    if (!modes.has(YINS_LOG) || modes.take(input) != YINS_LOG || input.enabled) return false;
    modes.push(YINS_LOG, true);
    modes.push(YINS_LOG, false);
    return modes.take(input) == YINS_LOG && !input.enabled && modes.take(input) == YINS_IDLE;
}(), "A single toolkit pump must preserve both checkboxes and each final selection");
} // namespace

struct YasspInspector {
    wxNotebook *tabs = nullptr;
    wxTextCtrl *info = nullptr, *logText = nullptr, *surfaces = nullptr, *surface = nullptr,
               *details = nullptr, *id = nullptr, *refs = nullptr, *response = nullptr, *scripts = nullptr;
    wxCheckBox *logging = nullptr, *debug = nullptr;
    wxStaticBitmap *picture = nullptr;
    std::string requestId, requestRefs;
    int pending = YINS_IDLE;
    PendingModes changes;
    wxDialog dialog;

    int dip(int value) const { return dialog.FromDIP(value); }

    void queue(int action) {
        if (pending == YINS_IDLE || action == YINS_CLOSE) pending = action;
    }

    void init(YasspLabel label, const char *title) {
        auto tr = [label](const char *key) { return wxString::FromUTF8(label(key)); };
        dialog.Create(nullptr, wxID_ANY, wxString::FromUTF8(title), wxDefaultPosition, wxDefaultSize,
                      wxDEFAULT_DIALOG_STYLE | wxRESIZE_BORDER);
        const int pad = dip(8);
        auto *layout = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(layout);
        tabs = new wxNotebook(&dialog, wxID_ANY);
        layout->Add(tabs, 1, wxEXPAND | wxALL, pad);
        auto page = [&](const wxString& name) {
            auto *panel = new wxPanel(tabs);
            panel->SetSizer(new wxBoxSizer(wxVERTICAL));
            tabs->AddPage(panel, name);
            return panel;
        };
        auto button = [&](wxWindow *owner, wxSizer *row, const wxString& text, int action) {
            auto *control = new wxButton(owner, wxID_ANY);
            control->SetLabelText(text);
            control->Bind(wxEVT_BUTTON, [this, action](wxCommandEvent&) { queue(action); });
            row->Add(control, 0, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
        };
        auto line = [&](wxPanel *panel) {
            auto *row = new wxBoxSizer(wxHORIZONTAL);
            panel->GetSizer()->Add(row, 0, wxEXPAND | wxALL, pad);
            return row;
        };
        auto readout = [&](wxPanel *panel, int weight) {
            auto *control = new wxTextCtrl(panel, wxID_ANY, {}, wxDefaultPosition, wxDefaultSize,
                                           wxTE_MULTILINE | wxTE_READONLY);
            panel->GetSizer()->Add(control, weight, wxEXPAND | wxALL, pad);
            return control;
        };
        auto *engine = page(tr("inspector_engine"));
        info = readout(engine, 1);
        auto *modes = line(engine);
        auto toggle = [&](const char *key, int action) {
            auto *check = new wxCheckBox(engine, wxID_ANY, tr(key));
            check->Bind(wxEVT_CHECKBOX, [this, action](wxCommandEvent& event) {
                changes.push(action, event.IsChecked());
            });
            modes->Add(check, 0, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
            return check;
        };
        logging = toggle("inspector_log", YINS_LOG);
        debug = toggle("inspector_debug", YINS_DEBUG);
        button(engine, modes, tr("inspector_open_log"), YINS_READ_LOG);
        auto *warning = new wxStaticText(engine, wxID_ANY, tr("inspector_log_help"));
        warning->Wrap(dip(550));
        engine->GetSizer()->Add(warning, 0, wxLEFT | wxRIGHT, pad);
        logText = readout(engine, 2);

        auto *test = page(tr("inspector_surface"));
        surfaces = readout(test, 1);
        auto *selection = line(test);
        selection->Add(new wxStaticText(test, wxID_ANY, tr("inspector_surface_id")), 0, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
        surface = new wxTextCtrl(test, wxID_ANY);
        surface->SetMaxLength(10);
        selection->Add(surface, 0, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
        button(test, selection, tr("inspector_preview"), YINS_PREVIEW);
        auto *preview = new wxBoxSizer(wxHORIZONTAL);
        test->GetSizer()->Add(preview, 3, wxEXPAND | wxALL, pad);
        picture = new wxStaticBitmap(test, wxID_ANY, wxNullBitmap);
        preview->Add(picture, 0, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
        details = new wxTextCtrl(test, wxID_ANY, {}, wxDefaultPosition, wxDefaultSize, wxTE_MULTILINE | wxTE_READONLY);
        preview->Add(details, 1, wxEXPAND);

        auto *send = page(tr("inspector_request"));
        auto *request = line(send);
        request->Add(new wxStaticText(send, wxID_ANY, tr("inspector_event_id")), 0, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
        id = new wxTextCtrl(send, wxID_ANY);
        id->SetMaxLength(256);
        request->Add(id, 1, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
        button(send, request, tr("inspector_get"), YINS_GET);
        button(send, request, tr("inspector_notify"), YINS_NOTIFY);
        auto *hint = new wxStaticText(send, wxID_ANY, tr("inspector_request_help"));
        hint->Wrap(dip(550));
        send->GetSizer()->Add(hint, 0, wxLEFT | wxRIGHT, pad);
        refs = new wxTextCtrl(send, wxID_ANY, {}, wxDefaultPosition, wxDefaultSize, wxTE_MULTILINE);
        refs->SetMaxLength(65536);
        send->GetSizer()->Add(refs, 1, wxEXPAND | wxALL, pad);
        response = readout(send, 2);

        auto *history = page(tr("inspector_scripts"));
        auto *notice = new wxStaticText(history, wxID_ANY, tr("inspector_scripts_hint"));
        notice->Wrap(dip(550));
        history->GetSizer()->Add(notice, 0, wxEXPAND | wxALL, pad);
        scripts = readout(history, 1);
#ifdef __WXMSW__
        scripts->SetMaxLength(1024 * 1024);
#endif
        button(history, line(history), tr("inspector_scripts_clear"), YINS_CLEAR_SCRIPTS);

        auto *footer = new wxBoxSizer(wxHORIZONTAL);
        layout->Add(footer, 0, wxEXPAND | wxLEFT | wxBOTTOM, pad);
        auto *refresh = new wxButton(&dialog, wxID_ANY, tr("ex_refresh"));
        refresh->Bind(wxEVT_BUTTON, [this](wxCommandEvent&) {
            queue(tabs->GetSelection() == 3 ? YINS_SCRIPT_LOG : YINS_REFRESH);
        });
        footer->Add(refresh);
        footer->AddStretchSpacer();
        footer->Add(new wxButton(&dialog, wxID_CANCEL, tr("ex_close")), 0, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
        dialog.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent&) { queue(YINS_CLOSE); });
        dialog.Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { queue(YINS_CLOSE); }, wxID_CANCEL);
        dialog.SetMinClientSize({dip(490), dip(360)});
        dialog.SetClientSize({dip(650), dip(530)});
        dialog.CentreOnScreen();
        dialog.Layout();
    }

    void clearRequest() {
        requestId.clear();
        requestRefs.clear();
        id->ChangeValue({});
        refs->ChangeValue({});
    }

    void show(int page, const YasspInspectorState& state) {
        if (!changes.has(YINS_LOG)) logging->SetValue(state.log != 0);
        if (!changes.has(YINS_DEBUG)) debug->SetValue(state.debug != 0);
        info->ChangeValue(wxString::FromUTF8(state.info));
        surfaces->ChangeValue(wxString::FromUTF8(state.surfaces));
        if (page < 0) return;
        // Raising a minimized panel from script must never reveal a previous
        // request, log, or draft. Never prime the send buttons from script.
        clearRequest();
        response->ChangeValue({});
        logText->ChangeValue({});
        scripts->ChangeValue({});
        details->ChangeValue({});
        picture->SetBitmap(wxNullBitmap);
        surface->ChangeValue(state.current < 0 ? wxString() : wxString::Format("%d", state.current));
        tabs->SetSelection(page);
        if (!dialog.IsShown()) dialog.Show();
        if (dialog.IsIconized()) dialog.Iconize(false);
        dialog.Raise();
        tabs->SetFocus();
    }

    void preview(const YasspThumbnailImage *image) {
        wxBitmap bitmap;
        if (image) {
            // Sample the borrowed RGBA canvas directly. A large Shell must
            // not require a second full-size allocation just for this view.
            const double scale = std::min(1.0, double(dip(240)) / std::max(image->width, image->height));
            const int w = std::max(1, int(image->width * scale));
            const int h = std::max(1, int(image->height * scale));
            wxImage src(w, h);
            src.InitAlpha();
            auto *rgb = src.GetData();
            auto *alpha = src.GetAlpha();
            for (int y = 0; y < h; ++y) {
                const auto *row = image->rgba + 4 * size_t(y * image->height / h) * image->width;
                for (int x = 0; x < w; ++x) {
                    const auto *rgba = row + 4 * (x * image->width / w);
                    *rgb++ = rgba[0]; *rgb++ = rgba[1]; *rgb++ = rgba[2]; *alpha++ = rgba[3];
                }
            }
            bitmap = wxBitmap(src);
        }
        picture->SetBitmap(bitmap);
        picture->GetParent()->Layout();
    }
};

namespace {
using View = YasspInspector;
View *create(YasspLabel label, const char *title) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    auto view = std::make_unique<View>();
    view->init(label, title);
    return view.release();
} catch (...) { return nullptr; }

void destroy(View *view) noexcept {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    delete view;
}

void present(View *view, int page, const YasspInspectorState *state) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    view->show(page, *state);
} catch (...) { view->pending = -1; }

int poll(View *view, YasspInspectorInput *input) noexcept try {
    if (view->pending >= 0 && view->pending != YINS_CLOSE && !view->changes.empty())
        return view->changes.take(*input);
    const int action = std::exchange(view->pending, YINS_IDLE);
    if (action == YINS_GET || action == YINS_NOTIFY || action == YINS_PREVIEW) {
        const bool preview = action == YINS_PREVIEW;
        view->requestId = (preview ? view->surface : view->id)->GetValue().ToStdString(wxConvUTF8);
        input->id = view->requestId.c_str();
        if (!preview) {
            view->requestRefs = view->refs->GetValue().ToStdString(wxConvUTF8);
            input->refs = view->requestRefs.c_str();
        }
    }
    return action;
} catch (...) { return -1; }

void output(View *view, int action, const char *text, const YasspThumbnailImage *image) noexcept try {
    auto *dest = view->logText;
    if (action == YINS_SCRIPT_LOG || action == YINS_CLEAR_SCRIPTS) {
        dest = view->scripts;
    } else if (action == YINS_GET || action == YINS_NOTIFY) {
        view->clearRequest();
        dest = view->response;
    } else if (action == YINS_PREVIEW) {
        view->preview(image);
        dest = view->details;
    }
    dest->ChangeValue(wxString::FromUTF8(text));
} catch (...) { view->pending = -1; }
} // namespace

const YasspInspectorApi *yassp::inspector() noexcept {
    static const YasspInspectorApi api = {create, destroy, present, poll, output};
    return &api;
}

extern "C" YWX_EXPORT const YasspInspectorApi *yassp_wx_inspector_v2() {
    return yassp::inspector();
}
