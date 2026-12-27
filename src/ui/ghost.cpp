#include "ghost.h"
#include "private.hpp"

#include <wx/dirdlg.h>
#include <wx/display.h>
#include <wx/scrolwin.h>
#include <wx/spinctrl.h>
#ifdef __WXGTK3__
#include <glib.h>
#endif

#include <algorithm>
#include <climits>
#include <memory>
#include <string>
#include <utility>

namespace {
enum Action { Failed = -1, Idle, Apply, Ok, Cancel, Browse };

// Supplied rows are already escaped by the controller. Only the directory
// picker provides a new path here; keep its bytes separate from its caption.
wxString folderLabel(const wxString& path) {
#ifdef __WXGTK3__
    wxString text;
    for (wxUniChar ch : path) {
        const auto cp = ch.GetValue();
        if (cp == '\\' || !g_unichar_isprint(cp) || cp == 0x2028 || cp == 0x2029) {
            char bytes[6];
            const int count = g_unichar_to_utf8(cp, bytes);
            for (int i = 0; i < count; ++i)
                text += wxString::Format("\\x%02x", static_cast<unsigned char>(bytes[i]));
        } else text += ch;
    }
    return text;
#else
    return path;
#endif
}
} // namespace

struct YasspGhostOptions {
    wxCheckBox *pinTop = nullptr, *pinShell = nullptr, *pinBalloon = nullptr;
    wxChoice *top = nullptr, *prefix = nullptr;
    wxTextCtrl *readout = nullptr;
    wxCheckBox *share = nullptr;
    wxTextCtrl *nickname = nullptr, *fullName = nullptr, *birthday = nullptr;
    wxChoice *gender = nullptr;
    std::string savedNickname, savedFullName, savedBirthday;
    wxStaticText *missing = nullptr;
    bool resetPending = false;
    wxSpinCtrl *shell = nullptr, *balloon = nullptr;
    int defaultTop = 0, defaultShell = 0, defaultBalloon = 0;
    wxString pickerTitle;
    std::string custom;
    int customRow = wxNOT_FOUND;
    Action pending = Idle;
    YasspGhostValues values{};
    wxDialog dialog;

    int dip(int n) const { return dialog.FromDIP(n); }

    void syncDisplay() {
        top->Enable(pinTop->IsChecked());
        shell->Enable(pinShell->IsChecked());
        balloon->Enable(pinBalloon->IsChecked());
        if (!pinTop->IsChecked()) top->SetSelection(defaultTop);
        if (!pinShell->IsChecked()) shell->SetValue(defaultShell);
        if (!pinBalloon->IsChecked()) balloon->SetValue(defaultBalloon);
    }

    void syncProfile() {
        const bool enabled = share->IsChecked();
        for (auto *text : {nickname, fullName, birthday}) text->Enable(enabled);
        gender->Enable(enabled);
    }

    void clearProfile() {
        share->SetValue(false);
        for (auto *text : {nickname, fullName, birthday}) text->ChangeValue(wxEmptyString);
        gender->SetSelection(0);
        syncProfile();
    }

    void reset() {
        resetPending = true;
        if (pinTop) {
            for (auto *pin : {pinTop, pinShell, pinBalloon}) pin->SetValue(false);
            syncDisplay();
        }
        if (prefix) selectPrefix(0);
        if (share) clearProfile();
    }

    void selectPrefix(int row) {
        prefix->SetSelection(row);
        prefix->SetToolTip(prefix->GetStringSelection());
    }

    // Settings and Explorer can dispatch our events, too. Capture the draft
    // at the click, but defer Browse until our poll supplies a live pulse.
    void request(Action action) noexcept try {
        if (pending != Idle) return;
        pending = action;
        if (action != Apply && action != Ok) return;
        values = {};
        values.topmost = values.selected = -1;
        values.reset = resetPending;
        if (share && share->IsChecked()) {
            values.share = 1;
            values.gender = gender->GetSelection();
            const auto capture = [this](wxTextCtrl *field, std::string& bytes) {
                const auto text = field->GetValue();
                bytes = text.ToStdString(wxConvUTF8);
                if ((!text.empty() && bytes.empty()) || bytes.find('\0') != std::string::npos) pending = Failed;
                return bytes.c_str();
            };
            values.nickname = capture(nickname, savedNickname);
            values.full_name = capture(fullName, savedFullName);
            values.birthday = capture(birthday, savedBirthday);
        }
        if (pinTop && pinTop->IsChecked()) values.topmost = top->GetSelection();
        if (pinShell && pinShell->IsChecked()) values.shell_scale = shell->GetValue();
        if (pinBalloon && pinBalloon->IsChecked()) values.balloon_scale = balloon->GetValue();
        if (prefix) {
            const int row = prefix->GetSelection();
            if (row == wxNOT_FOUND) pending = Failed;
            else if (row == customRow) {
                values.selected = -2;
                values.custom = custom.c_str();
            } else values.selected = row - 1;
        }
    } catch (...) { pending = Failed; }

    int browse(YasspWxPulse pulse) {
        wxDirDialog picker(&dialog, pickerTitle, wxString::FromUTF8(custom),
                           wxDD_DEFAULT_STYLE | wxDD_DIR_MUST_EXIST | wxDD_SHOW_HIDDEN);
        const int result = yassp::runModal(picker, pulse);
        if (result == wxID_CANCEL) return Idle;
        if (result != wxID_OK) return Failed;
        const auto path = picker.GetPath();
        if (path.empty() || !wxDirExists(path)) return Failed;
        custom = path.ToStdString(wxConvUTF8);
        const auto caption = folderLabel(path);
        if (customRow == wxNOT_FOUND) {
            customRow = prefix->Append(caption);
            if (customRow == wxNOT_FOUND) return Failed;
        } else prefix->SetString(customRow, caption);
        selectPrefix(customRow);
        return Idle;
    }

    bool init(const YasspGhostForm& form) {
        const auto tr = [&form](const char *key) { return wxString::FromUTF8(form.label(key)); };
        if (!dialog.Create(nullptr, wxID_ANY, wxString::FromUTF8(form.title), wxDefaultPosition, wxDefaultSize,
                           wxDEFAULT_DIALOG_STYLE | wxRESIZE_BORDER | wxMINIMIZE_BOX | wxDIALOG_NO_PARENT)) return false;
        dialog.SetEscapeId(wxID_CANCEL);
        dialog.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent& event) {
            if (event.CanVeto()) event.Veto();
            request(Cancel);
        });
        const int pad = dip(10);
        const auto work = dialog.WindowToClientSize(wxDisplay(&dialog).GetClientArea().GetSize());
        const int width = std::min(work.x, std::max(dip(510), 29 * dialog.GetCharHeight()));
        auto *layout = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(layout);
        auto *panel = new wxScrolledWindow(&dialog, wxID_ANY, wxDefaultPosition, wxDefaultSize,
                                           wxTAB_TRAVERSAL | wxBORDER_NONE);
        panel->SetScrollRate(pad, pad);
        auto *body = new wxBoxSizer(wxVERTICAL);
        panel->SetSizer(body);
        layout->Add(panel, 1, wxEXPAND | wxLEFT | wxRIGHT | wxTOP, pad);
        const auto note = [&](wxStaticBoxSizer *group, const char *key) {
            auto *text = new wxStaticText(group->GetStaticBox(), wxID_ANY, wxEmptyString);
            text->SetLabelText(tr(key));
            text->Wrap(width - 7 * pad);
            group->Add(text, 0, wxEXPAND | wxALL, pad / 2);
            return text;
        };
        if (!form.global) {
            auto *group = new wxStaticBoxSizer(wxVERTICAL, panel, tr("ghost_display_group"));
            body->Add(group, 0, wxEXPAND);
            note(group, "ghost_override_help");
            auto *box = group->GetStaticBox();
            auto *grid = new wxFlexGridSizer(2, pad / 2, pad);
            grid->AddGrowableCol(0);
            group->Add(grid, 0, wxEXPAND | wxALL, pad / 2);
            const auto pin = [&](const char *key, bool checked) {
                auto *control = new wxCheckBox(box, wxID_ANY, wxEmptyString);
                control->SetLabelText(tr(key));
                control->SetValue(checked);
                control->Bind(wxEVT_CHECKBOX, [this](wxCommandEvent&) { syncDisplay(); });
                grid->Add(control, 0, wxALIGN_CENTER_VERTICAL);
                return control;
            };
            const auto scale = [&](int value) {
                auto *control = new wxSpinCtrl(box, wxID_ANY, wxEmptyString, wxDefaultPosition,
                                               wxDefaultSize, wxSP_ARROW_KEYS, 25, 300, value);
                grid->Add(control, 0, wxEXPAND);
                return control;
            };
            defaultTop = form.default_topmost;
            defaultShell = form.default_shell;
            defaultBalloon = form.default_balloon;
            pinTop = pin("topmost", form.topmost >= 0);
            top = new wxChoice(box, wxID_ANY);
            top->Append(tr("ex_disabled"));
            top->Append(tr("ex_enabled"));
            top->SetSelection(pinTop->IsChecked() ? form.topmost : defaultTop);
            grid->Add(top, 0, wxEXPAND);
            pinShell = pin("shell_scale", form.shell_scale != 0);
            shell = scale(form.shell_scale ? form.shell_scale : defaultShell);
            pinBalloon = pin("balloon_scale", form.balloon_scale != 0);
            balloon = scale(form.balloon_scale ? form.balloon_scale : defaultBalloon);
            syncDisplay();
        }
        if (form.recipient) {
            auto *group = new wxStaticBoxSizer(wxVERTICAL, panel, tr("user_info_group"));
            body->Add(group, 0, wxEXPAND | wxTOP, pad);
            auto *box = group->GetStaticBox();
            auto *recipient = new wxTextCtrl(box, wxID_ANY, folderLabel(wxString::FromUTF8(form.recipient)),
                                               wxDefaultPosition, wxDefaultSize, wxTE_READONLY);
            recipient->SetMinSize({1, -1});
            group->Add(recipient, 0, wxEXPAND | wxALL, pad / 2);
            note(group, "user_info_help");
            share = new wxCheckBox(box, wxID_ANY, wxEmptyString);
            share->SetLabelText(tr("user_info_share"));
            share->SetValue(form.share != 0);
            group->Add(share, 0, wxALL, pad / 2);
            auto *grid = new wxFlexGridSizer(2, pad / 2, pad);
            grid->AddGrowableCol(1);
            group->Add(grid, 0, wxEXPAND | wxALL, pad / 2);
            const auto label = [&](const char *key) {
                auto *caption = new wxStaticText(box, wxID_ANY, wxEmptyString);
                caption->SetLabelText(tr(key));
                grid->Add(caption, 0, wxALIGN_CENTER_VERTICAL);
            };
            const auto field = [&](const char *key, const char *value) {
                label(key);
                auto *text = new wxTextCtrl(box, wxID_ANY, wxString::FromUTF8(value));
                text->SetMaxLength(257);
                grid->Add(text, 0, wxEXPAND);
                return text;
            };
            nickname = field("user_info_nickname", form.nickname);
            fullName = field("user_info_full_name", form.full_name);
            birthday = field("user_info_birthday", form.birthday);
            label("user_info_gender");
            gender = new wxChoice(box, wxID_ANY);
            for (auto key : {"user_info_undef", "user_info_male", "user_info_female"}) gender->Append(tr(key));
            gender->SetSelection(form.gender);
            grid->Add(gender, 0, wxEXPAND);
            share->Bind(wxEVT_CHECKBOX, [this](wxCommandEvent&) { syncProfile(); });
            syncProfile();
        }
        if (form.wine) {
            if (form.count > INT_MAX - 2 || form.selected < -1 || form.selected >= static_cast<int>(form.count))
                return false;
            pickerTitle = tr("wine_heading");
            auto *group = new wxStaticBoxSizer(wxVERTICAL, panel, pickerTitle);
            body->Add(group, 0, wxEXPAND | wxTOP, form.global ? 0 : pad);
            auto *box = group->GetStaticBox();
            auto *line = new wxBoxSizer(wxHORIZONTAL);
            group->Add(line, 0, wxEXPAND | wxALL, pad / 2);
            prefix = new wxChoice(box, wxID_ANY);
            prefix->SetMinSize({1, -1});
            if (prefix->Append(tr(form.global ? "wine_automatic" : "wine_inherit")) != 0) return false;
            for (size_t i = 0; i < form.count; ++i) {
                const auto caption = wxString::FromUTF8(form.paths[i]);
                if (caption.empty() || prefix->Append(caption) != static_cast<int>(i + 1)) return false;
            }
            selectPrefix(form.selected + 1);
            prefix->Bind(wxEVT_CHOICE, [this](wxCommandEvent&) { prefix->SetToolTip(prefix->GetStringSelection()); });
            line->Add(prefix, 1, wxALIGN_CENTER_VERTICAL);
            auto *browse = new wxButton(box, wxID_ANY);
            browse->SetLabelText(tr("wine_browse"));
            browse->Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { request(Browse); });
            line->Add(browse, 0, wxALIGN_CENTER_VERTICAL | wxLEFT, pad);
            auto *current = new wxBoxSizer(wxHORIZONTAL);
            group->Add(current, 0, wxEXPAND | wxALL, pad / 2);
            current->Add(new wxStaticText(box, wxID_ANY, tr("wine_current")), 0, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
            const auto path = form.current && *form.current ? wxString::FromUTF8(form.current) : tr("ex_unavailable");
            readout = new wxTextCtrl(box, wxID_ANY, path, wxDefaultPosition, wxDefaultSize, wxTE_READONLY);
            readout->SetMinSize({1, -1});
            current->Add(readout, 1, wxALIGN_CENTER_VERTICAL);
            missing = note(group, "wine_missing");
            missing->Show(form.missing != 0);
            if (form.environment) note(group, "wine_env_override");
            note(group, "wine_restart");
        }
        auto *actions = new wxBoxSizer(wxHORIZONTAL);
        layout->Add(actions, 0, wxEXPAND | wxALL, pad);
        auto *restore = new wxButton(&dialog, wxID_ANY);
        restore->SetLabelText(tr("ghost_restore"));
        restore->Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { reset(); });
        actions->Add(restore);
        actions->AddStretchSpacer();
        const auto button = [&](int id, const char *key, Action action) {
            auto *control = new wxButton(&dialog, id);
            control->SetLabelText(tr(key));
            control->Bind(wxEVT_BUTTON, [this, action](wxCommandEvent&) { request(action); });
            actions->Add(control, 0, wxLEFT, pad / 2);
            return control;
        };
        button(wxID_OK, "ok", Ok)->SetDefault();
        button(wxID_CANCEL, "cancel", Cancel);
        button(wxID_APPLY, "apply", Apply);
        const wxAcceleratorEntry apply(wxACCEL_CTRL, WXK_RETURN, wxID_APPLY);
        dialog.SetAcceleratorTable(wxAcceleratorTable(1, &apply));
        dialog.Bind(wxEVT_MENU, [this](wxCommandEvent&) { request(Apply); }, wxID_APPLY);
        const auto footer = actions->GetMinSize();
        const int height = footer.y + 3 * pad;
        dialog.SetMinClientSize({footer.x + 2 * pad, std::min(work.y, height + dip(100))});
        dialog.SetClientSize(std::max(width, footer.x + 2 * pad), std::min(work.y, body->GetMinSize().y + height));
        dialog.CentreOnScreen();
        return dialog.Layout();
    }
};

namespace {
using View = YasspGhostOptions;
View *create(const YasspGhostForm *form) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    auto view = std::make_unique<View>();
    if (!view->init(*form)) return nullptr;
    return view.release();
} catch (...) { return nullptr; }

void destroy(View *view) noexcept {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    delete view;
}

void present(View *view) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    auto& dialog = view->dialog;
    if (!dialog.IsShown()) {
        dialog.Show();
        if (view->pinTop) view->pinTop->SetFocus();
        else if (view->prefix) view->prefix->SetFocus();
    } else if (dialog.IsIconized()) dialog.Iconize(false);
    dialog.Raise();
} catch (...) { view->pending = Failed; }

int poll(View *view, YasspGhostValues *out, YasspWxPulse pulse) noexcept try {
    // Reuse the shared, bounded pump. A null Explorer leaves its own events
    // queued and lets Settings process its native keyboard shortcuts.
    if (view->pending == Idle && yassp::explorerApi()->poll(nullptr, nullptr) < 0) return Failed;
    const Action action = std::exchange(view->pending, Idle);
    if (action == Browse) return view->browse(pulse);
    if (action == Apply || action == Ok) *out = view->values;
    return action;
} catch (...) { return Failed; }

void defaults(View *view, int topmost, int shell, int balloon) noexcept try {
    if (!view->pinTop) return;
    view->defaultTop = topmost;
    view->defaultShell = shell;
    view->defaultBalloon = balloon;
    view->syncDisplay();
} catch (...) { view->pending = Failed; }

void saved(View *view, const char *effective, int missing) noexcept try {
    view->resetPending = false;
    if (view->share && !view->values.share && !view->share->IsChecked()) view->clearProfile();
    if (view->readout && effective) {
        view->readout->ChangeValue(wxString::FromUTF8(effective));
        if (view->missing->Show(missing != 0)) view->dialog.Layout();
    }
} catch (...) { view->pending = Failed; }
} // namespace

const YasspGhostOptionsApi *yassp::ghostOptions() noexcept {
    static const YasspGhostOptionsApi api = {create, destroy, present, poll, defaults, saved};
    return &api;
}
