#include "private.hpp"
#include <wx/clipbrd.h>
#include <wx/display.h>
#include <wx/dnd.h>
#include <wx/evtloop.h>
#include <wx/filename.h>
#include <wx/scrolwin.h>
#include <wx/statline.h>
#include <wx/wupdlock.h>
#ifdef __WXGTK3__
#include <gtk/gtk.h>
#elif defined(__WXMSW__)
using yassp::DialogDpi;
#else
#error YASSP requires wxGTK 3 or wxMSW
#endif

#include <algorithm>
#include <deque>
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

YasspWxArtwork yassp::appIcons{};

namespace {
#ifdef __WXMSW__
const wxIconBundle& windowIcons(bool dark) {
    const int id = (dark ? 3 : 1) + yassp::appIcons.japanese;
    static wxIconBundle groups[4];
    auto& icons = groups[id - 1];
    if (icons.IsEmpty()) icons = wxIconBundle(wxString::Format("#%d", id), GetModuleHandleW(nullptr));
    return icons;
}

void setWindowIcon(wxTopLevelWindow& window) {
    // Windows lets the title bar and taskbar use different color schemes.
    const auto appearance = wxSystemSettings::GetAppearance();
    const bool system = appearance.IsSystemDark(), app = appearance.IsDark();
    auto icons = windowIcons(system);
    if (app != system) {
        const int edge = GetSystemMetricsForDpi(SM_CXSMICON, window.GetDPI().x);
        icons.AddIcon(windowIcons(app).GetIcon(edge, wxIconBundle::FALLBACK_NEAREST_LARGER));
    }
    window.SetIcons(icons);
}
#endif

void artwork(YasspWxArtwork next) noexcept {
    yassp::appIcons = next;
#ifdef __WXMSW__
    try {
        DialogDpi dpi;
        for (auto* window : wxTopLevelWindows) {
            if (auto* top = wxDynamicCast(window, wxTopLevelWindow)) setWindowIcon(*top);
        }
    } catch (...) {}
#endif
}

class DesktopApp final : public wxApp {
public:
    bool OnInit() override {
        // The supervisor owns the command line, locale and lifetime.
        SetExitOnFrameDelete(false);
#ifdef __WXGTK3__
        // GTK 3 identifies Wayland windows by the desktop entry's basename.
        SetClassName("yassp");
        SetAppDisplayName("YASSP");
#else
        SetAppearance(Appearance::System);
#endif
        return true;
    }

#ifdef __WXMSW__
    int FilterEvent(wxEvent& event) override {
        if (event.GetEventType() == wxEVT_SHOW || event.GetEventType() == wxEVT_SYS_COLOUR_CHANGED ||
            event.GetEventType() == wxEVT_DPI_CHANGED) {
            if (auto* top = wxDynamicCast(event.GetEventObject(), wxTopLevelWindow)) {
                if (top->IsShown()) setWindowIcon(*top);
            }
        }
        return wxApp::FilterEvent(event);
    }
#endif
};

bool startToolkit() {
#ifdef __WXGTK3__
    static char name[] = "yassp"; // GDK's app_id for native as well as wx windows
#else
    static char name[] = "YASSP";
#endif
    static char *argv[] = {name, nullptr};
    int argc = 1;
    wxApp::SetInstance(new DesktopApp);
    if (!wxEntryStart(argc, argv)) return false;
    // Never put a modal wx log viewer on top of the host's dialogs.
    delete wxLog::SetActiveTarget(new wxLogStderr);
    return wxTheApp->CallOnInit();
}

wxWindow *settingsWindow = nullptr;

struct Page {
    wxPanel *panel;
    wxControl *first = nullptr;
};

struct Field {
    wxControl *caption;
    wxControl *input = nullptr;
    wxStaticText *readout = nullptr;
    bool note = false;
};

void displayNumber(wxStaticText *text, int value) {
    text->SetLabel(wxString::Format("%d", value));
}

// Only translate the few keys that need handling before native dialog
// navigation. Leave typing, slider steps, list movement and Space to wx.
#ifdef __WXMSW__
enum Key : unsigned {
    enter = VK_RETURN, escape = VK_ESCAPE, tab = VK_TAB, space = VK_SPACE,
    left = VK_LEFT, right = VK_RIGHT, down = VK_DOWN,
};
#else
enum Key : unsigned {
    enter = GDK_KEY_Return, escape = GDK_KEY_Escape, tab = GDK_KEY_Tab, space = GDK_KEY_space,
    left = GDK_KEY_Left, right = GDK_KEY_Right, down = GDK_KEY_Down,
};
#endif
} // namespace

struct YasspWxView {
    // IDs have static storage in Zig. The maps and callbacks never borrow
    // captions, category arrays or row descriptors.
    std::map<std::string_view, Page> pages;
    std::map<std::string_view, Field> fields;
    std::vector<const char *> visible;
    std::deque<const char *> actions;
    std::deque<std::string> drops;
    std::string delivered;
    Page *building = nullptr;
    Page *current = nullptr;
    wxStaticBoxSizer *group = nullptr;
    wxBoxSizer *body = nullptr;
    wxListBox *sidebar = nullptr;
    wxChoice *language = nullptr;
    std::vector<wxChoice *> choices;
    wxWindow *suspendedFocus = nullptr;
    bool updating = false;
    bool failed = false;
#ifdef __WXGTK3__
    guint observer = 0;
    guint held = 0;
#endif
    wxGUIEventLoop loop;
    wxEventLoopActivator active{&loop};
    // Destroy the dialog and its children before their callback targets.
    wxDialog dialog;

    bool init() {
        if (!dialog.Create(nullptr, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize,
                           wxDEFAULT_DIALOG_STYLE | wxMINIMIZE_BOX)) return false;
        dialog.SetEscapeId(wxID_NONE);
        dialog.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent& event) {
            if (event.CanVeto()) event.Veto();
            emit("cancel");
        });
        dialog.SetDropTarget(new FileTarget(*this));
        auto *layout = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(layout);
        body = new wxBoxSizer(wxHORIZONTAL);
        layout->Add(body, 1, wxEXPAND | wxALL, dip(8));
        sidebar = new wxListBox(&dialog, wxID_ANY, wxDefaultPosition, wxDefaultSize,
                                0, nullptr, wxLB_SINGLE | wxBORDER_SIMPLE);
        sidebar->SetMinSize({std::max(dip(140), 8 * dialog.GetCharHeight()), -1});
        body->Add(sidebar, 0, wxEXPAND | wxRIGHT, dip(9));
        sidebar->Bind(wxEVT_LISTBOX, [this](wxCommandEvent& event) {
            if (!updating && event.GetSelection() != wxNOT_FOUND)
                emit(visible.at(event.GetSelection()));
        });
        return true;
    }

    int dip(int n) const { return dialog.FromDIP(n); }

    wxStaticText *text(wxWindow *parent, const char *id, bool note = false) {
        // Let GTK and USER32 break prose at their native word boundaries,
        // including CJK text without spaces. Keep the other labels one line.
        const long style = note ? wxST_NO_AUTORESIZE : wxST_NO_AUTORESIZE | wxST_ELLIPSIZE_END;
        auto *label = new wxStaticText(parent, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize, style);
        label->SetMinSize({1, label->GetCharHeight() + dip(1)});
        fields.emplace(id, Field{label, nullptr, nullptr, note});
        return label;
    }

    wxButton *button(wxWindow *parent, const char *id, long style = 0) {
        auto *control = new wxButton(parent, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize, style);
#ifdef __WXMSW__
        // BS_FLAT still draws a rim. Matching the parent background lets
        // wxMSW render the borderless button itself, including on classic themes.
        if (style & wxBORDER_NONE) control->SetBackgroundColour(parent->GetBackgroundColour());
#endif
        control->SetMinSize({1, -1});
        control->Bind(wxEVT_BUTTON, [this, id](wxCommandEvent&) { emit(id); });
        fields.emplace(id, Field{control, control});
        return control;
    }

    int page(const char *id, const char *heading) {
        wxPanel *panel;
        if (std::string_view(id) == "general") {
            // Keep startup controls reachable with large fonts or a short work area.
            auto *scroller = new wxScrolledWindow(&dialog, wxID_ANY, wxDefaultPosition, wxDefaultSize,
                                                   wxVSCROLL | wxTAB_TRAVERSAL);
            scroller->SetScrollRate(0, dip(10));
            panel = scroller;
        } else {
            panel = new wxPanel(&dialog);
        }
        panel->Hide();
        auto *layout = new wxBoxSizer(wxVERTICAL);
        panel->SetSizer(layout);
        auto *title = text(panel, heading);
        title->SetFont(title->GetFont().Bold());
        title->SetMinSize({1, title->GetCharHeight()});
        layout->Add(title, 0, wxEXPAND | wxBOTTOM, dip(3));
        body->Add(panel, 1, wxEXPAND);
        building = &pages.emplace(id, Page{panel}).first->second;
        return 1;
    }

    int section(const char *id) {
        auto *panel = building->panel;
        group = new wxStaticBoxSizer(wxVERTICAL, panel);
        panel->GetSizer()->Add(group, 0, wxEXPAND | wxTOP, dip(6));
        fields.emplace(id, Field{group->GetStaticBox()});
        return 1;
    }

    int row(const YasspWxRow *item) {
        auto *parent = group->GetStaticBox();
        auto *line = new wxBoxSizer(wxHORIZONTAL);
        const char *id = item->id;
        if (item->kind == YWX_LANGUAGE)
            group->Add(text(parent, id), 0, wxEXPAND | wxLEFT | wxRIGHT | wxTOP, dip(5));
        group->Add(line, 0, wxEXPAND | wxALL, dip(4));
        switch (item->kind) {
        case YWX_LANGUAGE:
        case YWX_CHOICE: {
            if (item->kind == YWX_CHOICE)
                line->Add(text(parent, id), 2, wxALIGN_CENTER_VERTICAL | wxRIGHT, dip(7));
            auto *choice = new wxChoice(parent, wxID_ANY);
            choice->SetMinSize({1, -1});
            choice->Bind(wxEVT_CHOICE, [this, choice](wxCommandEvent&) { choiceChanged(choice); });
            choices.push_back(choice);
            fields.at(id).input = choice;
            line->Add(choice, 1, wxALIGN_CENTER_VERTICAL);
            if (item->kind == YWX_LANGUAGE) {
                language = choice;
                line->AddSpacer(dip(7));
                line->Add(button(parent, item->other), 1, wxALIGN_CENTER_VERTICAL);
            }
            break;
        }
        case YWX_CHECK: {
            auto *box = new wxCheckBox(parent, wxID_ANY, wxEmptyString);
            box->SetMinSize({1, -1});
            fields.emplace(id, Field{box, box});
            line->Add(box, 1, wxALIGN_CENTER_VERTICAL);
            break;
        }
        case YWX_SLIDER: {
            auto *caption = text(parent, id);
            auto *slider = new wxSlider(parent, wxID_ANY, item->min, item->min, item->max);
            slider->SetLineSize(1);
            auto *number = new wxStaticText(parent, wxID_ANY, wxEmptyString, wxDefaultPosition,
                                            wxDefaultSize, wxALIGN_RIGHT | wxST_NO_AUTORESIZE);
            number->SetMinSize({std::max(dip(35), 4 * number->GetCharWidth()), number->GetCharHeight()});
            slider->Bind(wxEVT_SLIDER, [number](wxCommandEvent& event) {
                displayNumber(number, event.GetInt());
            });
            fields.at(id) = {caption, slider, number};
            line->Add(caption, 2, wxALIGN_CENTER_VERTICAL | wxRIGHT, dip(4));
            line->Add(slider, 3, wxALIGN_CENTER_VERTICAL);
            line->Add(number, 0, wxALIGN_CENTER_VERTICAL);
            break;
        }
        case YWX_PAIR:
            line->Add(button(parent, id), 1);
            line->AddSpacer(dip(7));
            line->Add(button(parent, item->other), 1);
            break;
        case YWX_VERSION:
        case YWX_BUTTON:
            line->Add(button(parent, id, item->kind == YWX_VERSION ? wxBORDER_NONE : 0), 1);
            break;
        case YWX_NOTE:
        case YWX_BUILD:
        case YWX_STATUS:
            line->Add(text(parent, id, item->kind == YWX_NOTE), 1);
            break;
        }
        if (!building->first) building->first = fields.at(id).input;
        return 1;
    }

    int finish() {
        auto *layout = dialog.GetSizer();
        layout->Add(new wxStaticLine(&dialog), 0, wxEXPAND | wxLEFT | wxRIGHT, dip(8));
        layout->Add(text(&dialog, "import_status"), 0, wxEXPAND | wxLEFT | wxRIGHT | wxTOP, dip(8));
        auto *footer = new wxBoxSizer(wxHORIZONTAL);
        layout->Add(footer, 0, wxEXPAND | wxALL, dip(8));
        for (const char *id : {"help", "ok", "cancel", "apply"}) {
            auto *control = button(&dialog, id);
            control->SetMinSize({std::max(dip(100), 6 * dialog.GetCharHeight()), -1});
            if (std::string_view(id) == "ok") control->SetDefault();
            if (std::string_view(id) == "help") {
                footer->Add(control);
                footer->AddStretchSpacer();
            } else {
                footer->Add(control, 0, wxLEFT, dip(6));
            }
        }
        // Size for the whole form, not for the selected page or translation.
        const int em = dialog.GetCharHeight();
        // At 200% a 1280-wide monitor has only 640 logical pixels. Limit
        // the request before centering; GTK may otherwise clip the sidebar.
        const auto work = dialog.WindowToClientSize(wxDisplay(&dialog).GetClientArea().GetSize());
        dialog.SetClientSize(std::min(work.x, std::max(dip(660), 37 * em)),
                             std::min(work.y, std::max(dip(500), 28 * em)));
#ifdef __WXGTK3__
        // GTK 3's combo menu grabs input outside the wx event hierarchy.
        G_GNUC_BEGIN_IGNORE_DEPRECATIONS
        observer = gtk_key_snooper_install(observeKey, this);
        G_GNUC_END_IGNORE_DEPRECATIONS
#endif
        return 1;
    }

    void present() {
        if (!dialog.IsEnabled()) return;
        if (!dialog.IsShown()) {
            dialog.CentreOnScreen();
            dialog.Show();
            sidebar->SetFocus();
        } else if (dialog.IsIconized()) {
            dialog.Iconize(false);
        }
        dialog.Raise();
    }

    wxWindow *focusedControl() const {
#ifdef __WXGTK3__
        // Tabbing into a GtkComboBox may focus its internal toggle button,
        // which has no wxWindow. Resolve it to the enclosing wxChoice.
        auto *widget = gtk_window_get_focus(GTK_WINDOW(dialog.GetHandle()));
        if (widget) {
            for (auto *choice : choices) {
                auto *combo = choice->GetHandle();
                if (widget == combo || gtk_widget_is_ancestor(widget, combo)) return choice;
            }
        }
#endif
        return wxWindow::FindFocus();
    }

    void enable(int enabled, [[maybe_unused]] unsigned held_keycode) {
        if (!enabled) {
            auto *focus = focusedControl();
            suspendedFocus = focus && dialog.IsDescendant(focus) ? focus : nullptr;
            if (auto *choice = openPopup()) popup(choice, false);
            dialog.Disable();
        } else {
#ifdef __WXGTK3__
            if (held_keycode) held = held_keycode;
#endif
            dialog.Enable();
            if (suspendedFocus) {
                dialog.Raise();
                suspendedFocus->SetFocus();
                suspendedFocus = nullptr;
            }
        }
    }

    int label(const char *id, const char *value) {
        const wxString caption = wxString::FromUTF8(value);
        if (std::string_view(id) == "settings_title") {
            dialog.SetTitle(caption);
        } else {
            const auto& field = fields.at(id);
            if (std::string_view(id) == "wine_settings") field.caption->SetLabel(caption);
            else field.caption->SetLabelText(caption);
            if (field.note) {
                // The CJK fallback face can be taller than the UI font.
                const int line = std::max(field.caption->GetCharHeight(), field.caption->GetTextExtent(caption).y);
                field.caption->SetMinSize({1, 2 * (line + dip(1))});
            }
            if (field.input && field.input != field.caption) field.input->SetName(caption);
        }
        return 1;
    }

    int categories(const char *const *ids, const char *const *names, int count, const char *selected) {
        wxWindowUpdateLocker lock(sidebar);
        updating = true;
        sidebar->Clear();
        visible.assign(ids, ids + count);
        for (int i = 0; i < count; ++i) {
            sidebar->Append(wxString::FromUTF8(names[i]));
            if (std::string_view(ids[i]) == selected) sidebar->SetSelection(i);
        }
        updating = false;
        return sidebar->GetSelection() != wxNOT_FOUND;
    }

    void showPage(const char *id) {
        auto *next = &pages.at(id);
        if (current != next) {
            if (current) {
                if (auto *choice = openPopup()) popup(choice, false);
                auto *focus = focusedControl();
                if (focus && current->panel->IsDescendant(focus)) sidebar->SetFocus();
                current->panel->Hide();
            }
            current = next;
            current->panel->Show();
        }
        dialog.Layout();
        current->panel->Layout();
    }

    void setValue(const char *id, int value) {
        const auto& field = fields.at(id);
        if (field.readout) {
            auto *slider = static_cast<wxSlider *>(field.input);
            slider->SetValue(value);
            displayNumber(field.readout, slider->GetValue());
        } else {
            static_cast<wxCheckBox *>(field.input)->SetValue(value != 0);
        }
    }

    int getValue(const char *id) {
        const auto& field = fields.at(id);
        if (field.readout) return static_cast<wxSlider *>(field.input)->GetValue();
        if (auto *choice = wxDynamicCast(field.input, wxChoice)) return choice->GetSelection();
        return static_cast<wxCheckBox *>(field.input)->GetValue();
    }

    int setChoices(const char *id, const char *const *names, int count, int selected) {
        auto *choice = wxDynamicCast(fields.at(id).input, wxChoice);
        if (!choice || selected < 0 || selected >= count) return 0;
        wxWindowUpdateLocker lock(choice);
        updating = true;
        // Clearing the focused combo on GTK moves focus to the next control.
        // Relabel in place on Apply when the number of choices is unchanged.
        if (choice->GetCount() != static_cast<unsigned>(count)) {
            choice->Clear();
            for (int i = 0; i < count; ++i) choice->Append(wxString::FromUTF8(names[i]));
        } else {
            for (int i = 0; i < count; ++i) {
                const auto name = wxString::FromUTF8(names[i]);
                if (choice->GetString(i) != name) choice->SetString(i, name);
            }
        }
        choice->SetSelection(selected);
        choice->SetToolTip(choice->GetStringSelection());
        updating = false;
        return choice->GetSelection() == selected;
    }

    int languages(const char *const *names, int count, int selected) {
        return setChoices("language", names, count, selected);
    }

    int selectedLanguage() { return language->GetSelection(); }

    void choiceChanged(wxChoice *choice) {
        if (updating) return;
        choice->SetToolTip(choice->GetStringSelection());
        if (choice == language) emit("language_changed");
    }

    void emit(const char *id) {
        if (dialog.IsEnabled() && !updating) actions.push_back(id);
    }

    wxChoice *openPopup() const {
        for (auto *choice : choices) {
#ifdef __WXMSW__
            if (SendMessageW(reinterpret_cast<HWND>(choice->GetHandle()), CB_GETDROPPEDSTATE, 0, 0)) return choice;
#else
            gboolean shown = FALSE;
            g_object_get(choice->GetHandle(), "popup-shown", &shown, nullptr);
            if (shown) return choice;
#endif
        }
        return nullptr;
    }

    static void popup(wxChoice *choice, bool show) {
#ifdef __WXMSW__
        SendMessageW(reinterpret_cast<HWND>(choice->GetHandle()), CB_SHOWDROPDOWN, show, 0);
#else
        auto *combo = GTK_COMBO_BOX(choice->GetHandle());
        if (show) gtk_combo_box_popup(combo);
        else gtk_combo_box_popdown(combo);
#endif
    }

    bool key(unsigned code, bool ctrl, bool shift, bool alt, bool repeat) {
        if (repeat && (code == enter || code == escape || code == space || (ctrl && code == 'O')))
            return true;
        auto *opened = openPopup();
        if (ctrl && code == 'O') {
            if (opened) popup(opened, false);
            emit("import_language");
            return true;
        }
        if (opened) return false;
        auto *focus = focusedControl();
        auto *choice = wxDynamicCast(focus, wxChoice);
        if (code == tab) {
            if (!shift && focus == sidebar) current->first->SetFocus();
            else if (shift && focus == current->first) sidebar->SetFocus();
            else return false;
        } else if (code == escape) {
            emit("cancel");
        } else if (code == enter) {
            if (ctrl) emit("apply");
            else if (auto *button = wxDynamicCast(focus, wxButton)) {
                wxCommandEvent click(wxEVT_BUTTON, button->GetId());
                click.SetEventObject(button);
                button->HandleWindowEvent(click);
            } else emit("ok");
        } else if (choice && (code == space || (alt && code == down))) {
            popup(choice, true);
        } else if (choice && (code == left || code == right)) {
            const int index = choice->GetSelection() + (code == left ? -1 : 1);
            if (index >= 0 && index < static_cast<int>(choice->GetCount())) {
                choice->SetSelection(index);
                choiceChanged(choice);
            }
        } else return false;
        return true;
    }

#ifdef __WXGTK3__
    // wxGTK doesn't set IsAutoRepeat. Track releases even after the first
    // press hid its page or dismissed a native menu, not just on the button.
    static gint observeKey(GtkWidget *widget, GdkEventKey *event, gpointer data) {
        auto& view = *static_cast<YasspWxView *>(data);
        if (event->type == GDK_KEY_RELEASE) {
            if (view.held == event->hardware_keycode) view.held = 0;
            return FALSE;
        }
        // The chooser owns the first press. Remember it across the grab so
        // an auto-repeat after focus returns cannot accept/cancel the draft.
        unsigned code = gdk_keyval_to_upper(event->keyval);
        if (code == GDK_KEY_KP_Enter) code = enter;
        if (code == GDK_KEY_ISO_Left_Tab) code = tab;
        const bool ctrl = event->state & GDK_CONTROL_MASK;
        const bool repeat = view.held != 0 && view.held == event->hardware_keycode;
        if (code == enter || code == escape || code == space || (ctrl && code == 'O'))
            view.held = event->hardware_keycode;
        if (!view.dialog.IsEnabled() || !view.dialog.IsShown()) return FALSE;
        if ((!widget || gtk_widget_get_toplevel(widget) != view.dialog.GetHandle()) && !view.openPopup())
            return FALSE;
        try {
            return view.key(code, ctrl, event->state & GDK_SHIFT_MASK, event->state & GDK_MOD1_MASK, repeat);
        } catch (...) {
            view.failed = true;
            return TRUE;
        }
    }
#endif

    bool dispatch() {
#ifdef __WXMSW__
        MSG message;
        // Native combo popups and OLE drop targets own separate windows.
        // Pump the whole thread, but keep dialog shortcuts local to the view.
        if (!PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) return false;
        if (message.message == WM_QUIT) {
            PostQuitMessage(static_cast<int>(message.wParam));
            failed = true;
            return false;
        }
        const auto owner = reinterpret_cast<HWND>(dialog.GetHandle());
        if (message.hwnd != owner && !IsChild(owner, message.hwnd)) {
            // A modeless Explorer or Calendar on this thread has its own
            // accelerators and focus traversal. Leave those to wxMSW.
            loop.ProcessMessage(reinterpret_cast<WXMSG *>(&message));
            return true;
        }
        if (!dialog.IsEnabled() && message.message >= WM_KEYFIRST && message.message <= WM_KEYLAST)
            return true;
        if ((message.message == WM_KEYDOWN || message.message == WM_SYSKEYDOWN) &&
            key(static_cast<unsigned>(message.wParam), GetKeyState(VK_CONTROL) < 0, GetKeyState(VK_SHIFT) < 0,
                GetKeyState(VK_MENU) < 0, (message.lParam & (1L << 30)) != 0)) return true;
        loop.ProcessMessage(reinterpret_cast<WXMSG *>(&message));
        return true;
#else
        return g_main_context_iteration(nullptr, FALSE);
#endif
    }

    const char *poll() {
        delivered.clear();
        // Return to Zig at each action, before processing any follow-up input
        // against a page, translation or chooser that should already change.
        for (int i = 0; i < 64 && !failed && actions.empty() && drops.empty(); ++i) {
            if (!dispatch()) break;
        }
        if (failed) return "cancel";
        if (actions.empty()) return nullptr;
        const char *id = actions.front();
        actions.pop_front();
        return id;
    }

    const char *takeDrop() {
        if (drops.empty()) return nullptr;
        delivered = std::move(drops.front());
        drops.pop_front();
        return delivered.c_str();
    }

    class FileTarget final : public wxDropTarget {
        YasspWxView& view;
    public:
        explicit FileTarget(YasspWxView& owner) : wxDropTarget(new wxFileDataObject), view(owner) {
            SetDefaultAction(wxDragCopy);
        }

        wxString localPath() {
#ifdef __WXGTK3__
            // wxFileDataObject discards URI authorities and skips invalid
            // entries. Inspect GTK's list before that lossy conversion.
            gchar **uris = gtk_selection_data_get_uris(m_dragData);
            if (!uris) return {};
            gchar *host = nullptr;
            gchar *path = uris[0] && !uris[1] ? g_filename_from_uri(uris[0], &host, nullptr) : nullptr;
            g_strfreev(uris);
            wxString result;
            if (path && (!host || !*host || g_ascii_strcasecmp(host, "localhost") == 0))
                result = wxString::FromUTF8(path);
            g_free(host);
            g_free(path);
            return result;
#else
            if (!GetData()) return {};
            const auto& files = static_cast<wxFileDataObject *>(GetDataObject())->GetFilenames();
            if (files.size() != 1 || files[0].StartsWith("\\\\") || files[0].StartsWith("//")) return {};
            return files[0];
#endif
        }

        wxDragResult OnData(wxCoord, wxCoord, wxDragResult) override try {
            if (!view.dialog.IsEnabled()) return wxDragNone;
            const auto path = localPath();
            if (path.empty() || !wxFileName(path).IsAbsolute() || path.find_first_of("\r\n\x01") != wxString::npos) {
                view.emit("invalid_drop");
                return wxDragNone;
            }
            view.drops.emplace_back(path.ToStdString(wxConvUTF8));
            return wxDragCopy;
        } catch (...) {
            view.failed = true;
            return wxDragNone;
        }
    };

    int helpItem(const char *const *items, size_t count, YasspWxPulse pulse) {
        auto *button = fields.at("help").input;
        wxMenu menu;
        for (size_t i = 0; i < count; ++i) {
            if (i == 1) menu.AppendSeparator();
            auto caption = wxString::FromUTF8(items[i]);
            caption.Replace("&", "&&");
            menu.Append(wxID_HIGHEST + 1 + static_cast<int>(i), caption);
        }
        // The native popup runs a nested event loop. Keep the supervisor
        // servicing inbox and resident traffic, not the settings pump itself.
        struct Tracker final : wxTimer {
            wxMenu& menu;
            YasspWxPulse pulse;
            bool busy = false, cancelled = false;

            Tracker(wxMenu& menu, YasspWxPulse pulse) : menu(menu), pulse(pulse) {}
            void Notify() override {
                if (busy) return;
                busy = true;
                if (!cancelled) cancelled = pulse.stop(pulse.context) != 0;
                if (cancelled) {
#ifdef __WXGTK3__
                    gtk_menu_shell_cancel(GTK_MENU_SHELL(menu.m_menu));
#else
                    EndMenu();
#endif
                }
                busy = false;
            }
        } tracker(menu, pulse);
        if (pulse.stop && !tracker.Start(60)) return 0;
        const int selected = button->GetPopupMenuSelectionFromUser(menu, 0, button->GetSize().y);
        tracker.Stop();
        return tracker.cancelled || selected == wxID_NONE ? 0 : selected - wxID_HIGHEST;
    }

    int copy(const char *value) {
        wxClipboardLocker lock;
        if (!lock) return 0;
        if (!wxTheClipboard->SetData(new wxTextDataObject(wxString::FromUTF8(value)))) return 0;
#ifdef __WXMSW__
        // Materialize the data while the dialog still owns the clipboard.
        return wxTheClipboard->Flush();
#else
        return 1;
#endif
    }

    int openUrl(const char *url) { return wxLaunchDefaultBrowser(wxString::FromUTF8(url)); }

    ~YasspWxView() {
#ifdef __WXGTK3__
        G_GNUC_BEGIN_IGNORE_DEPRECATIONS
        if (observer) gtk_key_snooper_remove(observer);
        G_GNUC_END_IGNORE_DEPRECATIONS
#endif
        if (auto *choice = openPopup()) popup(choice, false);
    }
};

namespace {
YasspWxView *create() noexcept {
    try {
#ifdef __WXMSW__
        DialogDpi scope;
#endif
        auto view = std::make_unique<YasspWxView>();
        if (!view->init()) return nullptr;
        settingsWindow = &view->dialog;
        return view.release();
    } catch (...) {
        return nullptr;
    }
}

void destroy(YasspWxView *view) noexcept {
#ifdef __WXMSW__
    DialogDpi scope;
#endif
    settingsWindow = nullptr;
    delete view;
}

// This is the only exception boundary for ABI calls into the view. Fail a
// fallible call immediately and cancel the draft on a failed void operation.
template<auto Method, class Result, class... Args>
Result invoke(YasspWxView *view, Args... args) noexcept {
    try {
#ifdef __WXMSW__
        // Child creation and layout happen after create() has returned.
        // Keep USER32 from scaling wx's FromDIP dimensions a second time.
        DialogDpi scope;
#endif
        return (view->*Method)(args...);
    } catch (...) {
        view->failed = true;
        return Result();
    }
}
} // namespace

wxWindow *yassp::settingsParent() noexcept {
    return settingsWindow;
}

extern "C" YWX_EXPORT int yassp_wx_choice_v1(YasspWxView *view, const char *id, const char *const *names,
                                             int count, int selected) {
    return invoke<&YasspWxView::setChoices, int>(view, id, names, count, selected);
}

extern "C" YWX_EXPORT const YasspWxApi *yassp_wx_api_v8() {
    // The first UI in a process can be a popup, installation terms or a
    // Wine prefix choice, with no settings window open.
    try {
#ifdef __WXMSW__
        DialogDpi scope;
#endif
        static const bool ready = startToolkit();
        if (!ready) return nullptr;
    } catch (...) {
        return nullptr;
    }
    using View = YasspWxView;
    static const YasspWxApi api = {
        create, destroy,
        invoke<&View::page>, invoke<&View::section>, invoke<&View::row>, invoke<&View::finish>,
        invoke<&View::present>, invoke<&View::enable>, invoke<&View::label>,
        invoke<&View::categories>, invoke<&View::showPage>, invoke<&View::setValue>, invoke<&View::getValue>,
        invoke<&View::languages>, invoke<&View::selectedLanguage>, invoke<&View::poll>, invoke<&View::takeDrop>,
        invoke<&View::copy>, invoke<&View::openUrl>,
        yassp::alert, yassp::confirm, yassp::prefix, yassp::files,
        yassp::menu, yassp::menuResult, yassp::menuDestroy,
        yassp::explorerApi(),
        yassp::ghostOptions(),
        yassp::addressBar,
        yassp::statistics(),
        invoke<&View::helpItem>, yassp::reader, yassp::readerVisible, yassp::readerDestroy,
        yassp::ghostTerms, yassp::bell,
        yassp::inspector(),
        yassp::voice,
        yassp::messengerApi(),
        yassp::displayPrompt,
        yassp::trayApi(), artwork,
    };
    return &api;
}
