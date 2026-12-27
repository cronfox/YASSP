#include "private.hpp"
#include <wx/display.h>
#include <wx/wupdlock.h>
#include <memory>
#include <string>

struct YasspMessenger {
    wxStaticText *to = nullptr, *message = nullptr, *latest = nullptr;
    wxChoice *recipients = nullptr;
    wxTextCtrl *body = nullptr, *reply = nullptr;
    wxButton *send = nullptr, *close = nullptr;
    bool closed = false, failed = false, submitted = false;
    wxString waiting;
    int pending = wxNOT_FOUND;
    std::string draft;
    wxDialog dialog;

    void enableSend() {
        send->Enable(pending == wxNOT_FOUND && recipients->GetSelection() != wxNOT_FOUND && !body->IsEmpty());
    }

    // Native callbacks may run inside a different window's pump. Freeze the
    // row and text together and leave IPC to the supervisor's next poll.
    void submit() noexcept try {
        if (closed || failed || pending != wxNOT_FOUND || !send->IsEnabled()) return;
        const int index = recipients->GetSelection();
        if (index == wxNOT_FOUND) return;
        draft = body->GetValue().ToStdString(wxConvUTF8);
        pending = index;
        reply->ChangeValue(waiting);
        send->Disable();
        recipients->Disable();
        body->Disable();
    } catch (...) { failed = true; }

    bool init(size_t maxInput) {
        if (!dialog.Create(nullptr, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize,
                           wxDEFAULT_DIALOG_STYLE | wxRESIZE_BORDER | wxMINIMIZE_BOX | wxDIALOG_NO_PARENT)) return false;
        dialog.SetEscapeId(wxID_CANCEL);
        dialog.SetAffirmativeId(wxID_NONE);
        dialog.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent& event) {
            if (event.CanVeto()) event.Veto();
            closed = true;
        });
        const int pad = dialog.FromDIP(10);
        auto *layout = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(layout);
        const auto addLabel = [&]() {
            auto *label = new wxStaticText(&dialog, wxID_ANY, wxEmptyString);
            layout->Add(label, 0, wxTOP | wxLEFT | wxRIGHT | wxEXPAND, pad);
            return label;
        };
        to = addLabel();
        recipients = new wxChoice(&dialog, wxID_ANY);
        recipients->SetMinSize({1, -1});
        recipients->Bind(wxEVT_CHOICE, [this](wxCommandEvent&) {
            reply->ChangeValue(wxEmptyString);
            recipients->SetToolTip(recipients->GetStringSelection());
            enableSend();
        });
        layout->Add(recipients, 0, wxLEFT | wxRIGHT | wxEXPAND, pad);
        message = addLabel();
        body = new wxTextCtrl(&dialog, wxID_ANY);
        // Let one excess character through: a long paste must fail validation,
        // not silently send the first maxInput bytes.
        body->SetMaxLength(maxInput + 1);
        body->Bind(wxEVT_TEXT, [this](wxCommandEvent&) { enableSend(); });
        layout->Add(body, 0, wxEXPAND | wxLEFT | wxRIGHT, pad);
        latest = addLabel();
        reply = new wxTextCtrl(&dialog, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize,
                               wxTE_MULTILINE | wxTE_READONLY | wxTE_WORDWRAP);
        layout->Add(reply, 1, wxEXPAND | wxLEFT | wxRIGHT, pad);
        auto *buttons = new wxBoxSizer(wxHORIZONTAL);
        layout->Add(buttons, 0, wxALL | wxEXPAND, pad);
        buttons->AddStretchSpacer();
        send = new wxButton(&dialog, wxID_ANY);
        send->Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { submit(); });
        send->Disable();
        buttons->Add(send, 0, wxRIGHT, pad);
        close = new wxButton(&dialog, wxID_CANCEL);
        close->Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { closed = true; });
        buttons->Add(close);
        auto size = dialog.FromDIP(wxSize(510, 340));
        size.DecTo(wxDisplay(&dialog).GetClientArea().GetSize());
        dialog.SetSize(size);
        dialog.CentreOnScreen();
        return true;
    }

    int update(YasspLabel label, const char *const *rows, size_t count, int selected) {
        const auto tr = [label](const char *key) { return wxString::FromUTF8(label(key)); };
        wxWindowUpdateLocker lock(&dialog);
        dialog.SetTitle(tr("messenger_title"));
        to->SetLabelText(tr("messenger_to"));
        message->SetLabelText(tr("messenger_body"));
        latest->SetLabelText(tr("messenger_reply"));
        waiting = tr("messenger_waiting");
        send->SetLabelText(tr("messenger_send"));
        close->SetLabelText(tr("ex_close"));
        if (selected == wxNOT_FOUND && recipients->GetSelection() != wxNOT_FOUND)
            reply->ChangeValue(tr("messenger_gone"));
        recipients->Clear();
        for (size_t i = 0; i < count; ++i) {
            const auto value = wxString::FromUTF8(rows[i]);
            if (value.empty() || recipients->Append(value) != static_cast<int>(i)) return 0;
        }
        recipients->SetSelection(selected);
        if (recipients->GetSelection() != selected) return 0;
        recipients->SetToolTip(recipients->GetStringSelection());
        enableSend();
        dialog.SetMinClientSize(dialog.GetSizer()->GetMinSize());
        return dialog.Layout();
    }

    int poll(YasspMessengerInput *out) {
        // Keep pumping Close and the other modeless windows while the
        // recipient's SHIORI is working. Hand off each click exactly once.
        if (!closed && !failed && (pending == wxNOT_FOUND || submitted) &&
            yassp::explorerApi()->poll(nullptr, nullptr) < 0) return -1;
        if (failed) return -1;
        if (closed) return 2;
        if (pending != wxNOT_FOUND && !submitted) {
            submitted = true;
            *out = {pending, draft.data(), draft.size()};
            return 1;
        }
        out->index = recipients->GetSelection();
        return 0;
    }

    int result(const char *text, size_t length, int sent) {
        std::string().swap(draft);
        if (closed) return 1;
        submitted = false;
        const auto value = wxString::FromUTF8(text, length);
        if (length && value.empty()) return 0;
        reply->ChangeValue(value);
        reply->ShowPosition(0);
        if (sent) body->ChangeValue(wxEmptyString);
        pending = wxNOT_FOUND;
        recipients->Enable();
        body->Enable();
        enableSend();
        body->SetFocus();
        return 1;
    }

    void present() {
        if (!dialog.IsShown()) {
            dialog.Show();
            recipients->SetFocus();
        } else if (dialog.IsIconized()) dialog.Iconize(false);
        dialog.Raise();
    }
};

namespace {
using View = YasspMessenger;
View *create(size_t maxInput) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    auto view = std::make_unique<View>();
    if (!view->init(maxInput)) return nullptr;
    return view.release();
} catch (...) { return nullptr; }

void destroy(View *view) noexcept {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    delete view;
}

template<auto Method, int Failure = 0, class Result, class... Args>
Result invoke(View *view, Args... args) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    return (view->*Method)(args...);
} catch (...) {
    view->failed = true;
    return Result(Failure);
}
} // namespace

const YasspMessengerApi *yassp::messengerApi() noexcept {
    static const YasspMessengerApi api = {
        create, destroy, invoke<&View::present>, invoke<&View::update>, invoke<&View::poll, -1>, invoke<&View::result>,
    };
    return &api;
}
