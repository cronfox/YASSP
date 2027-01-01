#include "explorer.h"
#include "private.hpp"

#include <wx/calctrl.h>
#include <wx/generic/calctrlg.h>
#include <algorithm>
#include <array>
#ifndef __WXMSW__
#include <ctime>
#include <cwchar>
#include <locale.h>
#endif
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace yassp {
namespace {
uint32_t monthKey(const wxDateTime& date) {
    return date.GetYear() * 10000 + (date.GetMonth() + 1) * 100;
}

// The provider groups events by YYYYMMDD, in date order. Nothing from its
// arena (including translated text) may be borrowed by a modeless window.
class Schedule {
    struct Day {
        uint32_t key;
        wxString text;
    };
    std::vector<Day> days;
    wxString empty;

    auto from(uint32_t key) const {
        return std::lower_bound(days.begin(), days.end(), key,
                                [](const Day& day, uint32_t value) { return day.key < value; });
    }

public:
    explicit Schedule(const YasspCalendar& data) : empty(wxString::FromUTF8(data.label("ex_no_schedule"))) {
        days.reserve(data.count);
        for (size_t i = 0; i < data.count; ++i)
            days.push_back({data.days[i].date, wxString::FromUTF8(data.days[i].text)});
    }

    const wxString& text(const wxDateTime& date) const {
        const uint32_t key = monthKey(date) + date.GetDay();
        const auto day = from(key);
        return day != days.end() && day->key == key ? day->text : empty;
    }

    uint32_t marks(const wxDateTime& date) const {
        const uint32_t month = monthKey(date);
        uint32_t mask = 0;
        for (auto it = from(month + 1); it != days.end() && it->key <= month + 31; ++it)
            mask |= 1u << (it->key - month);
        return mask;
    }
};

wxColour colour(int rgb) {
    return wxColour((rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255);
}

using Skin = std::array<int, 4>;
struct CalendarWindow {
    Skin skin;
    Schedule schedule;
    wxDialog dialog;
    wxCalendarCtrlBase *picker;
    wxStaticText *heading;
    wxTextCtrl *details;
    wxButton *close;
    wxTimer hover;
    wxPoint position;
    uint32_t hovered = 0, pending = 0;
    // No descriptor, subscription or previously viewed entry populates the
    // editor. A checked grant belongs to exactly one unchanged user draft.
    wxPanel *editor;
    wxTextCtrl *provider, *inbox, *title, *time;
    wxStaticText *providerLabel, *inboxLabel, *titleLabel, *timeLabel, *status;
    wxCheckBox *authorized;
    wxButton *post;
    wxString posted;
    uint64_t generation = 0;
    bool submitting = false;
    std::string providerText, inboxText, titleText, timeText;

#ifndef __WXMSW__
    // Resolve LC_ALL / LC_TIME / LANG without changing the host's locale.
    const locale_t timeLocale = newlocale(LC_TIME_MASK, "", nullptr);
    ~CalendarWindow() {
        if (timeLocale) freelocale(timeLocale);
    }
#endif

    wxString shortDate(const wxDateTime& date) const {
        // The picker supplies a civil date, not an instant to convert via UTC.
        auto day = date.GetTm();
        std::array<wchar_t, 128> text;
#ifdef __WXMSW__
        SYSTEMTIME selected{};
        selected.wYear = static_cast<WORD>(day.year);
        selected.wMonth = static_cast<WORD>(day.mon + 1);
        selected.wDay = day.mday;
        if (GetDateFormatEx(LOCALE_NAME_USER_DEFAULT, DATE_SHORTDATE, &selected, nullptr,
                            text.data(), static_cast<int>(text.size()), nullptr))
            return wxString(text.data());
#else
        std::tm selected{};
        selected.tm_year = day.year - 1900;
        selected.tm_mon = day.mon;
        selected.tm_mday = day.mday;
        selected.tm_wday = day.GetWeekDay();
        selected.tm_yday = day.yday;
        if (timeLocale && wcsftime_l(text.data(), text.size(), L"%x", &selected, timeLocale))
            return wxString(text.data());
#endif
        return date.FormatISODate();
    }

    void resetGrant() {
        authorized->SetValue(false);
        post->Disable();
        status->SetLabelText(wxEmptyString);
        submitting = false;
    }

    void createEditor(wxSizer *outer, int gap) {
        editor = new wxPanel(&dialog);
        outer->Add(editor, 0, wxEXPAND | wxLEFT | wxRIGHT | wxBOTTOM, gap);
        auto *form = new wxBoxSizer(wxVERTICAL);
        editor->SetSizer(form);
        auto *grid = new wxFlexGridSizer(2, gap / 2, gap);
        form->Add(grid, 0, wxEXPAND);
        grid->AddGrowableCol(1);
        auto field = [&](wxStaticText *&label) {
            label = new wxStaticText(editor, wxID_ANY, wxEmptyString);
            grid->Add(label, 0, wxALIGN_CENTER_VERTICAL);
            auto *input = new wxTextCtrl(editor, wxID_ANY);
            grid->Add(input, 1, wxEXPAND);
            input->Bind(wxEVT_TEXT, [this](wxCommandEvent&) { resetGrant(); });
            return input;
        };
        provider = field(providerLabel);
        inbox = field(inboxLabel);
        title = field(titleLabel);
        time = field(timeLabel);
        authorized = new wxCheckBox(editor, wxID_ANY, wxEmptyString);
        form->Add(authorized, 0, wxTOP, gap);
        auto *buttons = new wxBoxSizer(wxHORIZONTAL);
        form->Add(buttons, 0, wxEXPAND | wxTOP, gap / 2);
        status = new wxStaticText(editor, wxID_ANY, wxEmptyString);
        buttons->Add(status, 1, wxALIGN_CENTER_VERTICAL | wxRIGHT, gap);
        post = new wxButton(editor, wxID_ANY);
        buttons->Add(post);
        authorized->Bind(wxEVT_CHECKBOX, [this](wxCommandEvent&) {
            post->Enable(authorized->IsChecked() && !provider->IsEmpty() &&
                         !inbox->IsEmpty() && !title->IsEmpty());
        });
        post->Bind(wxEVT_BUTTON, [this](wxCommandEvent&) {
            if (!authorized->IsChecked() || !post->IsEnabled()) return;
            submitting = true;
            // A disabled Post button cannot receive the next key on GTK.
            title->SetFocus();
            post->Disable();
        });
    }

    int takePost(YasspCalendarPost *out) {
        if (!out) {
            title->ChangeValue(wxEmptyString);
            time->ChangeValue(wxEmptyString);
            status->SetLabelText(posted);
            editor->Layout();
            return 1;
        }
        if (!std::exchange(submitting, false) || !authorized->IsChecked()) return 0;
        authorized->SetValue(false);
        const auto date = picker->GetDate();
        providerText = provider->GetValue().ToStdString(wxConvUTF8);
        inboxText = inbox->GetValue().ToStdString(wxConvUTF8);
        titleText = title->GetValue().ToStdString(wxConvUTF8);
        timeText = time->GetValue().ToStdString(wxConvUTF8);
        *out = {generation, monthKey(date) + date.GetDay(), providerText.c_str(),
                inboxText.c_str(), titleText.c_str(), timeText.c_str(), 1};
        return 1;
    }

    void cancelHover() {
        hover.Stop();
        hovered = pending = 0;
    }

    void motion(wxMouseEvent& event) {
        event.Skip();
        const auto point = event.GetPosition();
        if (hovered && point == position) return;
        position = point;
        wxDateTime date;
        if (picker->HitTest(point, &date) != wxCAL_HITTEST_DAY || !date.IsValid() ||
            !(schedule.marks(date) & (1u << date.GetDay()))) {
            cancelHover();
            return;
        }
        const auto day = monthKey(date) + date.GetDay();
        if (hovered == day && !hover.IsRunning()) return;
        hovered = day;
        pending = 0;
        hover.StartOnce(500);
    }

    void read(wxTimerEvent&) {
        if (dialog.IsShown() && !dialog.IsIconized() && picker->ScreenToClient(wxGetMousePosition()) == position)
            pending = hovered;
    }

    CalendarWindow(Skin skin, Schedule&& schedule) : skin(skin), schedule(std::move(schedule)) {}

    void select(const wxDateTime& date, bool page) {
        if (page) {
            const uint32_t marks = schedule.marks(date);
            for (unsigned i = 1; i <= 31; ++i) picker->Mark(i, (marks & (1u << i)) != 0);
            picker->Refresh();
        }
        heading->SetLabelText(shortDate(date));
        details->ChangeValue(schedule.text(date));
        details->ShowPosition(0);
    }

    void changed(wxCalendarEvent& event) {
        try {
            cancelHover();
            resetGrant();
            select(event.GetDate(), event.GetEventType() == wxEVT_CALENDAR_PAGE_CHANGED);
        } catch (...) {
            dialog.Hide();
        }
    }

    void update(const YasspCalendar& data) {
        cancelHover();
        dialog.SetTitle(wxString::FromUTF8(data.title));
        close->SetLabel(wxString::FromUTF8(data.label("ex_close")));
        generation = data.generation;
        editor->Enable(data.can_post != 0);
        auto label = [&](const char *key) { return wxString::FromUTF8(data.label(key)); };
        providerLabel->SetLabelText(label("ex_post_provider"));
        inboxLabel->SetLabelText(label("ex_post_inbox"));
        titleLabel->SetLabelText(label("ex_post_title"));
        timeLabel->SetLabelText(label("ex_post_time"));
        authorized->SetLabelText(label("ex_post_allow"));
        post->SetLabelText(label("ex_post_submit"));
        // wxGTK creates the native button label lazily. Disable it only now.
        resetGrant();
        posted = label("ex_post_sent");
        select(picker->GetDate(), true);
        dialog.Layout();
    }

    bool create(const YasspCalendar& data, const wxDateTime& date) {
        if (!dialog.Create(nullptr, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize,
                           wxDEFAULT_DIALOG_STYLE | wxDIALOG_NO_PARENT | wxRESIZE_BORDER | wxMINIMIZE_BOX))
            return false;
        // Native controls (notably GTK) don't all implement date HitTest.
        const long style = data.first_weekday == 0 ? wxCAL_SUNDAY_FIRST :
                           data.first_weekday == 1 ? wxCAL_MONDAY_FIRST : 0;
        picker = new wxGenericCalendarCtrl(&dialog, wxID_ANY, date, wxDefaultPosition, wxDefaultSize, style);
        hover.Bind(wxEVT_TIMER, &CalendarWindow::read, this);
        picker->Bind(wxEVT_MOTION, &CalendarWindow::motion, this);
        picker->Bind(wxEVT_LEAVE_WINDOW, [this](wxMouseEvent& event) {
            cancelHover();
            event.Skip();
        });
        heading = new wxStaticText(&dialog, wxID_ANY, wxEmptyString);
        heading->SetFont(heading->GetFont().Bold());
        details = new wxTextCtrl(&dialog, wxID_ANY, wxEmptyString, wxDefaultPosition,
                                 dialog.FromDIP(wxSize(260, 140)), wxTE_MULTILINE | wxTE_READONLY | wxTE_WORDWRAP);
        close = new wxButton(&dialog, wxID_CANCEL);
        for (wxWindow *control : std::array<wxWindow *, 3>{picker, heading, details}) {
            if (data.foreground >= 0) control->SetForegroundColour(colour(data.foreground));
            if (data.background >= 0) control->SetBackgroundColour(colour(data.background));
        }
        if (data.background >= 0) dialog.SetBackgroundColour(colour(data.background));
        if (data.highlight >= 0) {
            const wxColour bg = colour(data.highlight);
            picker->SetHighlightColours(bg.GetLuminance() > 0.5 ? *wxBLACK : *wxWHITE, bg);
        }

        const int gap = dialog.FromDIP(10);
        auto *outer = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(outer);
        auto *row = new wxBoxSizer(wxHORIZONTAL);
        outer->Add(row, 1, wxEXPAND | wxALL, gap);
        row->Add(picker, 0, wxRIGHT, gap);
        auto *day = new wxBoxSizer(wxVERTICAL);
        row->Add(day, 1, wxEXPAND);
        day->Add(heading, 0, wxBOTTOM, gap / 2);
        day->Add(details, 1, wxEXPAND);
        createEditor(outer, gap);
        outer->Add(close, 0, wxALIGN_RIGHT | wxRIGHT | wxBOTTOM, gap);
        update(data);
        outer->SetSizeHints(&dialog);
        dialog.Centre();

        picker->Bind(wxEVT_CALENDAR_SEL_CHANGED, &CalendarWindow::changed, this);
        picker->Bind(wxEVT_CALENDAR_PAGE_CHANGED, &CalendarWindow::changed, this);
        picker->Bind(wxEVT_CALENDAR_DOUBLECLICKED, [this](wxCalendarEvent&) {
            if (editor->IsEnabled()) title->SetFocus();
        });
        // The host pumps native messages without running wx's main loop.
        // Hide on dispatch; only the controller releases the window, outside
        // the callback, without relying on idle-time deferred destruction.
        dialog.Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { dialog.Hide(); }, wxID_CANCEL);
        dialog.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent&) { dialog.Hide(); });
        return true;
    }
};

CalendarWindow *current = nullptr;
} // namespace

int calendar(const YasspCalendar *data) noexcept {
    try {
        if (!data) {
            if (!current || !current->dialog.IsShown()) return 0;
            return current->pending ? static_cast<int>(std::exchange(current->pending, 0)) : 1;
        }
#ifdef __WXMSW__
        DialogDpi dpi;
#endif
        const Skin skin{data->foreground, data->background, data->highlight, data->first_weekday};
        Schedule schedule(*data);
        if (current && current->skin == skin) {
            current->schedule = std::move(schedule);
            current->update(*data);
        } else {
            auto window = std::make_unique<CalendarWindow>(skin, std::move(schedule));
            const auto date = current ? current->picker->GetDate() : wxDateTime::Today();
            if (!window->create(*data, date)) return 0;
            if (current) window->dialog.SetSize(current->dialog.GetRect());
            delete std::exchange(current, window.release());
        }
        if (current->dialog.IsIconized()) current->dialog.Iconize(false);
        current->dialog.Show();
        current->dialog.Raise();
        current->picker->SetFocus();
        return 1;
    } catch (...) {
        return 0;
    }
}

int calendarPost(YasspCalendarPost *out) noexcept try {
    if (!current || !current->dialog.IsShown()) return 0;
    return current->takePost(out);
} catch (...) { return -1; }

void closeCalendar() noexcept {
#ifdef __WXMSW__
    DialogDpi dpi;
#endif
    delete std::exchange(current, nullptr);
}
} // namespace yassp
