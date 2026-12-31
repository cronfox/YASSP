#include "explorer.h"
#include "private.hpp"
#include "thumbnail.hpp"

#include <wx/clipbrd.h>
#include <wx/dataview.h>
#include <wx/display.h>
#include <wx/dnd.h>
#include <wx/evtloop.h>
#include <wx/filename.h>
#include <wx/timer.h>
#include <wx/tokenzr.h>
#include <wx/wupdlock.h>
#ifdef __WXGTK3__
#include <gtk/gtk.h>
#else
#include <shlobj.h>
#include <shellapi.h>
#endif

#include <algorithm>
#include <array>
#include <climits>
#include <iterator>
#include <deque>
#include <memory>
#include <sstream>
#include <string>
#include <string_view>
#include <unordered_set>
#include <utility>
#include <vector>

namespace {
using Action = YasspExplorerAction;
constexpr uint64_t bit(Action action) { return uint64_t{1} << action; }
constexpr uint64_t multiple = bit(YEX_FAVORITE) | bit(YEX_CALL) | bit(YEX_FOLDER) | bit(YEX_SITE) |
    bit(YEX_WEBSITE) | bit(YEX_TRASH) | bit(YEX_MOVE) | bit(YEX_UPDATE) | bit(YEX_CHECK) |
    bit(YEX_SHORTCUT) | bit(YEX_STARTUP);

// The type token is the translation key without "ex_".
const char *const kinds[] = {"ex_ghost", "ex_shell", "ex_balloon", "ex_dress", "ex_language",
                             "ex_headline", "ex_plugin", "ex_calendar_skin", "ex_calendar_plugin"};
enum Kind { Ghost, Shell, Balloon, Dress, Language, Headline, Plugin, CalendarSkin, Sensor };
enum Column { Favorite, Name, Status, Author, Path, Group, Sakura, Kero, Installed, Updated, Result, Columns };
const char *const headings[] = {"ex_favorite_column", "ex_name", "ex_status", "ex_author", "ex_path",
                                "ex_group", "ex_sakura", "ex_kero", "ex_installed", "ex_updated", "ex_result"};
struct ColumnLayout {
    unsigned hidden = 0;
    int width[Columns] = {85, 185, 130, 145, 265, 120, 115, 115, 172, 172, 170};
};

struct Layout {
    int x = 0, y = 0, width = 0, height = 0;
    unsigned sort = Name;
    bool descending = false, favorites = false, stay = true;
    ColumnLayout columns[std::size(kinds)];

    bool read(const char *text) {
        std::istringstream in(text);
        in.imbue(std::locale::classic());
        int version;
        if (!(in >> version >> x >> y >> width >> height >> sort >> descending >> favorites >> stay) ||
            version != 1 || sort >= Columns || width < 1 || width > 32768 || height < 1 || height > 32768 ||
            x < -100000 || x > 100000 || y < -100000 || y > 100000) return false;
        for (auto& set : columns) {
            if (!(in >> set.hidden) || (set.hidden & (1u << Name))) return false;
            for (int& size : set.width)
                if (!(in >> size) || size < 24 || size > 4096) return false;
        }
        return true;
    }

    std::string write() const {
        std::ostringstream out;
        out.imbue(std::locale::classic());
        out << 1 << ' ' << x << ' ' << y << ' ' << width << ' ' << height << ' ' << sort << ' '
            << descending << ' ' << favorites << ' ' << stay;
        for (const auto& set : columns) {
            out << ' ' << set.hidden;
            for (int size : set.width) out << ' ' << size;
        }
        return out.str();
    }
};

// Fold to hiragana, including two-code-point half-width voiced kana. Do
// this before case conversion so full-width Latin folds even in the C locale.
constexpr char32_t foldChar(char32_t c) {
    constexpr char32_t half[] = U"。「」、・ヲァィゥェォャュョッーアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワン\u3099\u309a";
    if (c == 0x3000) return U' ';
    if (c >= 0xff01 && c <= 0xff5e) c -= 0xfee0;
    if (c >= U'A' && c <= U'Z') return c + 32;
    if (c >= 0xff61 && c <= 0xff9f) c = half[c - 0xff61];
    if ((c >= 0x30a1 && c <= 0x30f6) || c == 0x30fd || c == 0x30fe) return c - 0x60;
    if (c == 0x309b || c == 0x309c) return c - 2;
    return c;
}

constexpr char32_t voiced(char32_t c, char32_t mark) {
    if (c >= U'は' && c <= U'ほ' && (c - U'は') % 3 == 0) return c + (mark == 0x3099 ? 1 : 2);
    if (mark == 0x3099) {
        if (c == U'う') return U'ゔ';
        for (char32_t base : std::u32string_view(U"かきくけこさしすせそたちつてとゝ"))
            if (base == c) return c + 1;
    }
    return 0;
}

static_assert(foldChar(U'Ａ') == foldChar(U'a') && foldChar(U'　') == U' ');
static_assert(foldChar(U'カ') == foldChar(U'ｶ') && foldChar(U'ｶ') == U'か');
static_assert(voiced(foldChar(U'ｶ'), foldChar(U'ﾞ')) == foldChar(U'ガ'));
static_assert(voiced(foldChar(U'ﾊ'), foldChar(U'ﾟ')) == U'ぱ' && voiced(U'た', U'\u309a') == 0);

wxString fold(const wxString& text) {
    wxString result;
    result.reserve(text.size());
    for (wxUniChar ch : text) {
        const auto c = foldChar(ch.GetValue());
        if ((c == 0x3099 || c == 0x309a) && !result.empty()) {
            if (const auto combined = voiced(wxUniChar(result.Last()).GetValue(), c)) {
                result.Last() = wxUniChar(combined);
                continue;
            }
        }
        result += wxUniChar(c);
    }
    return result.MakeLower();
}

wxString utf8(const char *text) { return text ? wxString::FromUTF8(text) : wxString(); }
wxString date(int64_t seconds) {
    if (seconds <= 0 || seconds > 253402300799LL) return {};
    const wxDateTime time(static_cast<time_t>(seconds));
    return time.IsValid() ? time.FormatISOCombined(' ') : wxString();
}

struct Row {
    std::string key;
    wxString cells[Columns], url, searchable;
    uint64_t actions;
    bool current, favorite, disabled, logging;
    int rank;

    explicit Row(const YasspExplorerRow& source)
        : key(source.key), cells{{}, utf8(source.name), utf8(source.status), utf8(source.author),
          utf8(source.path), utf8(source.group), utf8(source.sakura), utf8(source.kero),
          date(source.installed), date(source.updated), utf8(source.result)}, url(utf8(source.url)),
          actions(source.actions), current(source.current), favorite(source.favorite),
          disabled(source.disabled), logging(source.logging), rank(source.rank) {}

    bool matches(const wxArrayString& words) {
        if (words.empty()) return true;
        if (searchable.empty()) {
            wxString text;
            for (auto field : {Name, Author, Path, Sakura, Kero}) text << cells[field] << '\t';
            searchable = fold(text);
        }
        for (const auto& word : words) if (!searchable.Contains(word)) return false;
        return true;
    }
};

struct Event {
    Action action;
    uint64_t generation;
    bool stay;
    std::string value;
    std::vector<size_t> indices;
};

enum Command {
    ActionId = wxID_HIGHEST + 100, TypeId = ActionId + YEX_DROP + 1,
    ColumnId = TypeId + std::size(kinds), CopyId = ColumnId + Columns,
    AllId, SearchId, StayId, ClearId,
};
struct Shortcut { int id; char key; };
constexpr Shortcut shortcuts[] = {
    {AllId, 'A'}, {CopyId, 'C'}, {SearchId, 'F'}, {ActionId + YEX_FAVORITE, 'D'},
    {ActionId + YEX_PRIMARY, 'H'}, {ActionId + YEX_CALL, 'G'}, {ActionId + YEX_FOLDER, 'O'},
    {ActionId + YEX_SITE, 'J'}, {ActionId + YEX_WEBSITE, 'W'}, {ActionId + YEX_UPDATE, 'U'},
};

struct Selection {
    uint64_t actions = 0;
    bool favorite = false, enabled = false, logging = false;
    size_t count = 0;
};
} // namespace

struct YasspExplorer {
    // The virtual list has no second, mutable copy of the controller's rows.
    // The display order maps directly into the untouched page indices.
    class Model final : public wxDataViewVirtualListModel {
        YasspExplorer& view;
    public:
        explicit Model(YasspExplorer& owner) : view(owner) {}
        unsigned GetColumnCount() const override { return Columns; }
        wxString GetColumnType(unsigned col) const override { return col == Favorite ? "bool" : "string"; }
        void GetValueByRow(wxVariant& value, unsigned pos, unsigned col) const override {
            const auto& row = view.row(pos);
            if (col == Favorite) value = row.favorite;
            else value = row.cells[col];
        }
        bool IsEnabledByRow(unsigned pos, unsigned col) const override {
            return col != Favorite || (!view.startup && !view.busy && (view.row(pos).actions & bit(YEX_FAVORITE)));
        }
        bool GetAttrByRow(unsigned pos, unsigned col, wxDataViewItemAttr& attr) const override {
            const auto& row = view.row(pos);
            if (row.current && col == Name) attr.SetBold(true);
            if (row.disabled) attr.SetColour(wxSystemSettings::GetColour(wxSYS_COLOUR_GRAYTEXT));
            return row.disabled || (row.current && col == Name);
        }
        bool SetValueByRow(const wxVariant&, unsigned pos, unsigned col) override try {
            if (col == Favorite && IsEnabledByRow(pos, col)) {
                if (view.list->IsSelected(GetItem(pos))) view.dispatch(YEX_FAVORITE);
                else view.emit(YEX_FAVORITE, {}, {view.order[pos]});
            }
            // Only the next controller page can confirm the write.
            return false;
        } catch (...) {
            view.failed = true;
            return false;
        }
    };

    class DropTarget final : public wxDropTarget {
        YasspExplorer& view;
    public:
        explicit DropTarget(YasspExplorer& owner) : wxDropTarget(new wxFileDataObject), view(owner) {
            SetDefaultAction(wxDragCopy);
        }
        wxDragResult OnData(wxCoord, wxCoord, wxDragResult) override try {
            if (view.busy || !view.frame.IsEnabled()) return wxDragNone;
#ifdef __WXGTK3__
            // wxFileDataObject strips the authority from file URIs. Reject
            // remote hosts before converting the single local path.
            std::unique_ptr<gchar*, decltype(&g_strfreev)> uris(gtk_selection_data_get_uris(m_dragData), g_strfreev);
            if (!uris || !uris.get()[0] || uris.get()[1]) return wxDragNone;
            gchar *host = nullptr;
            std::unique_ptr<gchar, decltype(&g_free)> file(g_filename_from_uri(uris.get()[0], &host, nullptr), g_free);
            const bool local = !host || !*host || !g_ascii_strcasecmp(host, "localhost");
            g_free(host);
            if (!local || !file) return wxDragNone;
            const auto path = utf8(file.get());
#else
            if (!GetData()) return wxDragNone;
            const auto& files = static_cast<wxFileDataObject *>(GetDataObject())->GetFilenames();
            if (files.size() != 1 || files[0].StartsWith("\\\\") || files[0].StartsWith("//")) return wxDragNone;
            const auto& path = files[0];
#endif
            const wxFileName name(path);
            if (!name.IsAbsolute() || name.GetExt().CmpNoCase("nar") ||
                path.find_first_of("\r\n\x01") != wxString::npos) return wxDragNone;
            view.emit(YEX_DROP, path.ToStdString(wxConvUTF8));
            return wxDragCopy;
        } catch (...) {
            view.failed = true;
            return wxDragNone;
        }
    };

    Layout layout;
    std::string saved, answer;
    std::deque<Event> pending;
    Event delivered{};
    std::vector<Row> rows;
    std::vector<size_t> order;
    using Keys = std::unordered_set<std::string>;
    Keys ghostSelection;
    wxString ghostQuery, owner;
    YasspLabel label = nullptr;
    Kind kind = Ghost;
    uint64_t generation = 0;
    bool startup = false, busy = false, developer = false, updating = true, failed = false;
    bool resumeSearch = false;
    wxPanel *panel = nullptr;
    wxDataViewCtrl *list = nullptr;
    Model *model = nullptr;
    wxCheckBox *favorites = nullptr;
    wxTextCtrl *search = nullptr;
    wxButton *primary = nullptr, *close = nullptr, *back = nullptr;
    wxMenu *functions = nullptr;
    std::unique_ptr<wxMenu> popup;
    YasspThumbnails thumbnails{};
    yassp::Thumbnail preview;
    wxTimer hoverTimer;
    wxPoint hoverPoint;
    size_t hoverIndex = SIZE_MAX;
    int hoverDelay = 400;
    bool quickHover = false;
    // Destroy the widgets (and their bound handlers) before their data.
#ifdef __WXMSW__
    class PopupFrame final : public wxFrame {
        YasspExplorer& view;
        bool tracking = false;
    public:
        explicit PopupFrame(YasspExplorer& owner) : view(owner) {}

        void showMenu(wxMenu& menu) {
            const auto handle = reinterpret_cast<HMENU>(menu.GetHMenu());
            MENUINFO info{};
            info.cbSize = sizeof(info);
            info.fMask = MIM_STYLE;
            if (!GetMenuInfo(handle, &info)) { view.failed = true; return; }
            info.dwStyle |= MNS_MODELESS | MNS_NOTIFYBYPOS;
            if (!SetMenuInfo(handle, &info)) { view.failed = true; return; }
            const auto point = wxGetMousePosition();
            tracking = true;
            if (!TrackPopupMenuEx(handle, TPM_RIGHTBUTTON, point.x, point.y,
                                  reinterpret_cast<HWND>(GetHandle()), nullptr))
                tracking = false;
        }
        void endMenu() {
            if (!tracking) return;
            tracking = false;
            if (!EndMenu()) SendMessageW(reinterpret_cast<HWND>(GetHandle()), WM_CANCELMODE, 0, 0);
        }
        wxMenu *MSWFindMenuFromHMENU(WXHMENU menu) override {
            if (view.popup && view.popup->GetHMenu() == menu) return view.popup.get();
            return wxFrame::MSWFindMenuFromHMENU(menu);
        }
        WXLRESULT MSWWindowProc(WXUINT message, WXWPARAM w, WXLPARAM l) override {
            // A modeless menu outlives the call that opens it. Route only the
            // command belonging to this handle, not a delayed ID from an old page.
            if (message == WM_MENUCOMMAND && view.popup &&
                reinterpret_cast<WXHMENU>(l) == view.popup->GetHMenu()) {
                endMenu();
                try {
                    auto *item = view.popup->FindItemByPosition(w);
                    if (!view.updating && !view.failed && item && item->IsEnabled() && !item->IsSeparator())
                        view.command(item->GetId());
                } catch (...) { view.failed = true; }
                return 0;
            }
            if (message == WM_UNINITMENUPOPUP && view.popup &&
                reinterpret_cast<WXHMENU>(w) == view.popup->GetHMenu()) tracking = false;
            if (message == WM_ACTIVATE && LOWORD(w) == WA_INACTIVE) endMenu();
            return wxFrame::MSWWindowProc(message, w, l);
        }
    } frame{*this};
#else
    wxFrame frame;
#endif

    ~YasspExplorer() {
        updating = true;
        cancelHover();
#ifdef __WXGTK3__
        if (list) watchScroll(false);
#endif
        dismissPopup();
    }

    const Row& row(unsigned pos) const { return rows[order[pos]]; }
    int dip(int n) const { return frame.FromDIP(n); }
    wxString tr(const char *key) const {
        wxString text = utf8(label(key));
        // A translation must not introduce a second keyboard shortcut.
        text.Replace("\t", " ");
        text.Replace("\r", " ");
        text.Replace("\n", " ");
        return text;
    }
    const char *primaryKey() const {
        if (startup || kind == Sensor) return "ex_run";
        if (kind == Headline) return "ex_read";
        if (kind == Plugin) return "ex_execute";
        if (kind == Dress) return "ex_toggle";
        return "ex_switch";
    }

    template<class E, class F>
    void bind(wxEvtHandler& target, const wxEventTypeTag<E>& type, F handle) {
        target.Bind(type, [this, handle](E& event) {
            if (failed || updating) { event.Skip(); return; }
            try { handle(event); } catch (...) { failed = true; }
        });
    }

    void cancelHover() {
        if (hoverIndex == SIZE_MAX) return;
        hoverTimer.Stop();
        hoverIndex = SIZE_MAX;
        quickHover = false;
        preview.hide();
    }

    void hover(const wxDataViewItem& item, wxPoint point) {
        if (busy || !thumbnails.load || !item.IsOk()) {
            cancelHover();
            return;
        }
        const size_t index = order[model->GetRow(item)];
        if (index == hoverIndex && (!hoverTimer.IsRunning() || point == hoverPoint)) return;
        if (quickHover && !hoverTimer.IsRunning()) preview.hide();
        hoverIndex = index;
        hoverPoint = point;
        // After the first dwell, moving directly between rows is quicker.
        hoverTimer.StartOnce(quickHover ? std::max(1, hoverDelay / 4) : hoverDelay);
    }

#ifdef __WXGTK3__
    // GtkTreeView consumes button and motion events before the enclosing
    // wx control. Hit-test in bin-window coordinates, excluding the header.
    static gboolean treeEvent(GtkWidget *widget, GdkEvent *event, gpointer context) {
        auto& view = *static_cast<YasspExplorer *>(context);
        if (view.updating || view.failed) return FALSE;
        if (event->type == GDK_MOTION_NOTIFY) {
            const auto& motion = event->motion;
            auto *tree = GTK_TREE_VIEW(widget);
            GtkTreePath *path = nullptr;
            if (motion.window == gtk_tree_view_get_bin_window(tree) &&
                !(motion.state & (GDK_BUTTON1_MASK | GDK_BUTTON2_MASK | GDK_BUTTON3_MASK)) &&
                gtk_tree_view_get_path_at_pos(tree, motion.x, motion.y, &path, nullptr, nullptr, nullptr)) {
                const auto item = view.list->GTKPathToItem(path);
                gtk_tree_path_free(path);
                view.hover(item, wxPoint(int(motion.x), int(motion.y)));
            } else view.cancelHover();
        } else if (event->type == GDK_BUTTON_PRESS || event->type == GDK_LEAVE_NOTIFY ||
                   event->type == GDK_SCROLL || event->type == GDK_KEY_PRESS) {
            view.cancelHover();
        }
        return FALSE;
    }

    void watchScroll(bool enable) {
        auto *tree = GTK_SCROLLABLE(list->GtkGetTreeView());
        for (auto *axis : {gtk_scrollable_get_hadjustment(tree), gtk_scrollable_get_vadjustment(tree)}) {
            if (enable) {
                g_signal_connect(axis, "value-changed", G_CALLBACK(+[](GtkAdjustment *, gpointer data) {
                    static_cast<YasspExplorer *>(data)->cancelHover();
                }), this);
            } else g_signal_handlers_disconnect_by_data(axis, this);
        }
    }
#endif

    void bindHover() {
        auto& body = *list->GetMainWindow();
        const auto cancel = [this](wxEvent& e) { cancelHover(); e.Skip(); };
        bind(body, wxEVT_KILL_FOCUS, cancel);
        bind(body, wxEVT_MOUSEWHEEL, cancel);
        bind(frame, wxEVT_MENU_OPEN, cancel);
        bind(frame, wxEVT_ACTIVATE, [this](wxActivateEvent& e) {
            if (!e.GetActive()) cancelHover();
            e.Skip();
        });
        bind(hoverTimer, wxEVT_TIMER, [this](wxTimerEvent&) {
            if (hoverIndex == SIZE_MAX) return;
            quickHover = true;
            preview.show(reinterpret_cast<uintptr_t>(frame.GetHandle()), thumbnails, hoverIndex);
        });
#ifdef __WXGTK3__
        g_signal_connect(list->GtkGetTreeView(), "event", G_CALLBACK(treeEvent), this);
        watchScroll(true);
#else
        UINT delay;
        if (SystemParametersInfoW(SPI_GETMOUSEHOVERTIME, 0, &delay, 0) && delay && delay <= INT_MAX)
            hoverDelay = static_cast<int>(delay);
        bind(body, wxEVT_MOTION, [this](wxMouseEvent& e) {
            e.Skip();
            if (e.Dragging()) { cancelHover(); return; }
            wxDataViewItem item;
            wxDataViewColumn *column = nullptr;
            const auto point = e.GetPosition();
            list->HitTest(list->ScreenToClient(list->GetMainWindow()->ClientToScreen(point)), item, column);
            hover(item, point);
        });
        for (const auto& type : {wxEVT_LEAVE_WINDOW, wxEVT_LEFT_DOWN, wxEVT_RIGHT_DOWN,
                                 wxEVT_MIDDLE_DOWN, wxEVT_AUX1_DOWN, wxEVT_AUX2_DOWN})
            bind(body, type, cancel);
        for (const auto& type : {wxEVT_SCROLLWIN_TOP, wxEVT_SCROLLWIN_BOTTOM, wxEVT_SCROLLWIN_LINEUP,
                                 wxEVT_SCROLLWIN_LINEDOWN, wxEVT_SCROLLWIN_PAGEUP, wxEVT_SCROLLWIN_PAGEDOWN,
                                 wxEVT_SCROLLWIN_THUMBTRACK, wxEVT_SCROLLWIN_THUMBRELEASE})
            bind(*list, type, cancel);
#endif
    }

#ifdef __WXGTK3__
    static gboolean groupPress(GtkWidget *widget, GdkEventButton *event, gpointer context) {
        auto& view = *static_cast<YasspExplorer *>(context);
        auto *tree = GTK_TREE_VIEW(widget);
        if (event->button != 1 || event->type != GDK_BUTTON_PRESS || view.updating || view.failed ||
            event->window != gtk_tree_view_get_bin_window(tree) || view.list->GetSelectedItemsCount() < 2)
            return FALSE;
        GtkTreePath *path = nullptr;
        GtkTreeViewColumn *column = nullptr;
        if (!gtk_tree_view_get_path_at_pos(tree, event->x, event->y, &path, &column, nullptr, nullptr))
            return FALSE;
        const bool group = column == GTK_TREE_VIEW_COLUMN(view.list->GetColumn(Favorite)->GetGtkHandle()) &&
                           gtk_tree_selection_path_is_selected(gtk_tree_view_get_selection(tree), path);
        gtk_tree_path_free(path);
        if (!group) return FALSE;
        try { view.dispatch(YEX_FAVORITE); } catch (...) { view.failed = true; }
        return TRUE;
    }
#endif

    bool create(const char *state) {
        if (!frame.Create(nullptr, wxID_ANY, wxEmptyString)) return false;
        if (state && *state && !layout.read(state)) layout = {};
        panel = new wxPanel(&frame);
        auto *box = new wxBoxSizer(wxVERTICAL);
        panel->SetSizer(box);
        list = new wxDataViewCtrl(panel, wxID_ANY, wxDefaultPosition, wxDefaultSize,
                                  wxDV_MULTIPLE | wxDV_ROW_LINES | wxBORDER_THEME);
        wxObjectDataPtr<Model> data(new Model(*this));
        if (!list->AssociateModel(data.get())) return false;
        model = data.get();
        for (unsigned col = 0; col < Columns; ++col) {
            auto *column = col == Favorite ? list->AppendToggleColumn(wxString(), col, wxDATAVIEW_CELL_ACTIVATABLE) :
                                           list->AppendTextColumn(wxString(), col, wxDATAVIEW_CELL_INERT);
            if (!column) return false;
            column->SetMinWidth(dip(24));
        }
        box->Add(list, 1, wxEXPAND);
        auto *footer = new wxBoxSizer(wxHORIZONTAL);
        box->Add(footer, 0, wxALL | wxEXPAND, dip(8));
        favorites = new wxCheckBox(panel, wxID_ANY, wxEmptyString);
        favorites->SetValue(layout.favorites);
        back = new wxButton(panel, wxID_ANY);
        search = new wxTextCtrl(panel, wxID_ANY, wxEmptyString, wxDefaultPosition, wxDefaultSize, wxTE_PROCESS_ENTER);
        close = new wxButton(panel, wxID_ANY);
        primary = new wxButton(panel, wxID_ANY);
        primary->SetDefault();
        for (auto *item : {static_cast<wxWindow *>(favorites), static_cast<wxWindow *>(back)})
            footer->Add(item, 0, wxRIGHT | wxALIGN_CENTER_VERTICAL, dip(8));
        footer->Add(search, 1, wxALIGN_CENTER_VERTICAL);
        for (auto *button : {close, primary}) footer->Add(button, 0, wxLEFT | wxALIGN_CENTER_VERTICAL, dip(8));
        frame.CreateStatusBar();
        frame.SetDropTarget(new DropTarget(*this));
        list->SetDropTarget(new DropTarget(*this));
        frame.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent& event) {
            if (event.CanVeto()) event.Veto();
            try { emit(YEX_CLOSE); } catch (...) { failed = true; }
        });
        bind(frame, wxEVT_MENU, [this](wxCommandEvent& e) { command(e.GetId()); });
        bind(frame, wxEVT_CHAR_HOOK, [this](wxKeyEvent& e) { key(e); });
        bind(*close, wxEVT_BUTTON, [this](wxCommandEvent&) { emit(YEX_CLOSE); });
        bind(*primary, wxEVT_BUTTON, [this](wxCommandEvent&) { dispatch(YEX_PRIMARY); });
        bind(*back, wxEVT_BUTTON, [this](wxCommandEvent&) { emit(YEX_TYPE, "ghost"); });
        bind(*search, wxEVT_TEXT, [this](wxCommandEvent&) { rebuild(selectedKeys()); });
        bind(*search, wxEVT_TEXT_ENTER, [this](wxCommandEvent&) { focusList(); });
        // CHAR is sent after the IME has had a chance to consume Escape.
        bind(*search, wxEVT_CHAR, [this](wxKeyEvent& e) {
            if (e.GetKeyCode() != WXK_ESCAPE || e.HasAnyModifiers()) { e.Skip(); return; }
            if (search->IsEmpty()) emit(YEX_CLOSE);
            else search->Clear();
        });
        bind(*favorites, wxEVT_CHECKBOX, [this](wxCommandEvent&) {
            layout.favorites = favorites->GetValue();
            rebuild(selectedKeys());
        });
        bind(*list, wxEVT_DATAVIEW_SELECTION_CHANGED, [this](wxDataViewEvent&) { sync(); });
        // Keep multi-selection intact when activating a selected check cell.
        // GtkTreeView processes button presses before wxEVT_LEFT_DOWN.
#ifdef __WXGTK3__
        g_signal_connect(list->GtkGetTreeView(), "button-press-event", G_CALLBACK(groupPress), this);
#else
        bind(*list->GetMainWindow(), wxEVT_LEFT_DOWN, [this](wxMouseEvent& e) {
            if (list->GetSelectedItemsCount() > 1) {
                wxDataViewItem item;
                wxDataViewColumn *column = nullptr;
                list->HitTest(list->ScreenToClient(list->GetMainWindow()->ClientToScreen(e.GetPosition())),
                              item, column);
                if (column == list->GetColumn(Favorite) && item.IsOk() && list->IsSelected(item)) {
                    dispatch(YEX_FAVORITE);
                    return;
                }
            }
            e.Skip();
        });
#endif
        bind(*list, wxEVT_DATAVIEW_COLUMN_HEADER_CLICK, [this](wxDataViewEvent& e) {
            const unsigned col = e.GetDataViewColumn()->GetModelColumn();
            layout.descending = layout.sort == col ? !layout.descending : col == Installed || col == Updated;
            layout.sort = col;
            titles();
            rebuild(selectedKeys());
        });
        bind(*list, wxEVT_DATAVIEW_COLUMN_HEADER_RIGHT_CLICK, [this](wxDataViewEvent&) { showPopup(true); });
        bind(*list, wxEVT_DATAVIEW_ITEM_CONTEXT_MENU, [this](wxDataViewEvent& e) {
            if (e.GetItem().IsOk() && !list->IsSelected(e.GetItem())) {
                list->UnselectAll();
                list->Select(e.GetItem());
                sync();
            }
            if (list->HasSelection()) showPopup(false);
        });
        bind(*list, wxEVT_DATAVIEW_ITEM_ACTIVATED, [this](wxDataViewEvent& e) {
            if (!e.GetItem().IsOk() || e.GetDataViewColumn() == list->GetColumn(Favorite) ||
                wxGetKeyState(WXK_CONTROL) || wxGetKeyState(WXK_SHIFT)) return;
            list->UnselectAll();
            list->Select(e.GetItem());
            sync();
            dispatch(YEX_PRIMARY);
        });
        bindHover();
        return true;
    }

    void geometry() {
        const auto monitor = wxDisplay::GetFromPoint({layout.x, layout.y});
        const auto work = wxDisplay(monitor == wxNOT_FOUND ? 0u : static_cast<unsigned>(monitor)).GetClientArea();
        wxSize size = layout.width ? frame.FromDIP(wxSize(layout.width, layout.height)) :
                                     frame.FromDIP(wxSize(1000, 570));
        const auto minimum = frame.ClientToWindowSize({std::max(dip(530), panel->GetSizer()->GetMinSize().x), dip(255)});
        size.IncTo(minimum);
        size.DecTo(work.GetSize());
        frame.SetMinSize({std::min(minimum.x, size.x), std::min(minimum.y, size.y)});
        frame.SetSize(size);
        if (layout.width && monitor != wxNOT_FOUND)
            frame.Move(std::clamp(layout.x, work.x, work.x + work.width - size.x),
                       std::clamp(layout.y, work.y, work.y + work.height - size.y));
        else frame.CentreOnScreen();
    }

    void captureWidths() {
        if (!frame.IsShown()) return;
        for (unsigned col = 0; col < Columns; ++col) {
            auto *column = list->GetColumn(col);
            if (!column->IsHidden() && column->GetWidth() > 0)
                layout.columns[kind].width[col] = std::clamp(frame.ToDIP(column->GetWidth()), 24, 4096);
        }
    }
    const char *save() {
        captureWidths();
        if (!frame.IsIconized()) {
            const auto size = frame.ToDIP(frame.GetSize());
            layout.width = size.x;
            layout.height = size.y;
            frame.GetPosition(&layout.x, &layout.y);
        }
        saved = layout.write();
        return saved.c_str();
    }
    bool applicable(unsigned col) const {
        if (col == Favorite) return kind != Kind::Shell;
        if (col == Sakura || col == Kero) return kind == Ghost;
        return true;
    }
    void titles() {
        for (unsigned col = 0; col < Columns; ++col) {
            wxString text = tr(headings[col]);
            if (col == layout.sort) text << utf8(layout.descending ? " ▼" : " ▲");
            list->GetColumn(col)->SetTitle(text);
        }
    }
    void columns() {
        titles();
        const auto& set = layout.columns[kind];
        for (unsigned col = 0; col < Columns; ++col) {
            auto *column = list->GetColumn(col);
            column->SetHidden(!applicable(col) || (set.hidden & (1u << col)));
            column->SetWidth(dip(set.width[col]));
        }
    }

    void add(wxMenu& menu, int id, const char *key, wxItemKind style = wxITEM_NORMAL) {
        auto text = tr(key);
        for (const auto& shortcut : shortcuts) if (id == shortcut.id) text << "\tCtrl+" << shortcut.key;
        // A menu accelerator would steal Delete from the native text editor.
        if (id == ActionId + YEX_TRASH) text << " (Del)";
        if (id == ActionId + YEX_REFRESH) text << "\tF5";
        menu.Append(id, text, wxEmptyString, style);
    }
    void columnMenu(wxMenu& menu) {
        for (unsigned col = 0; col < Columns; ++col) if (applicable(col)) {
            add(menu, ColumnId + col, headings[col], wxITEM_CHECK);
            menu.Check(ColumnId + col, !list->GetColumn(col)->IsHidden());
            if (col == Name) menu.Enable(ColumnId + col, false);
        }
    }
    void functionMenu(wxMenu& menu) {
        add(menu, ActionId + YEX_PRIMARY, primaryKey());
        if (kind == Ghost) add(menu, ActionId + YEX_GHOST_OPTIONS, "menu_ghost_preferences");
        if (startup) return;
        if (kind == Ghost) {
            add(menu, ActionId + YEX_CALL, "ex_call");
            add(menu, ActionId + YEX_SHELLS, "ex_shells");
            add(menu, ActionId + YEX_SHORTCUT, "ex_shortcut");
            add(menu, ActionId + YEX_STARTUP, "ex_startup");
            add(menu, ActionId + YEX_PRIORITY, "ex_priority");
        }
        if (kind == Ghost || kind == Balloon) add(menu, ActionId + YEX_DEFAULT, "ex_default");
        if (kind == Headline) add(menu, ActionId + YEX_WEBSITE, "ex_website");
        if (kind == Plugin) {
            add(menu, ActionId + YEX_ENABLE, "ex_enable", wxITEM_CHECK);
            if (developer) add(menu, ActionId + YEX_LOGGING, "ex_logging", wxITEM_CHECK);
        }
        if (kind == Sensor) add(menu, ActionId + YEX_EXPORT, "ex_export");
        if (kind != Kind::Shell) add(menu, ActionId + YEX_FAVORITE, "ex_favorite", wxITEM_CHECK);
        if (kind == Dress) return;
        menu.AppendSeparator();
        add(menu, ActionId + YEX_FOLDER, "ex_folder");
        add(menu, ActionId + YEX_SITE, "ex_site");
        add(menu, ActionId + YEX_README, "ex_readme");
        if (kind == Ghost || kind == Balloon || kind == Plugin || kind == Headline)
            add(menu, ActionId + YEX_MOVE, "ex_move");
        add(menu, ActionId + YEX_TRASH, "ex_trash");
        menu.AppendSeparator();
        add(menu, ActionId + YEX_UPDATE, "ex_update");
        if (kind == Ghost) add(menu, ActionId + YEX_CHECK, "ex_check");
        add(menu, ActionId + YEX_CLEAR_RESULTS, "ex_clear_results");
        if (!developer) return;
        menu.AppendSeparator();
        add(menu, ActionId + YEX_MANIFESTS, "ex_manifests");
        add(menu, ActionId + YEX_NAR, "ex_nar");
        add(menu, ActionId + YEX_BOTH, "ex_both");
        add(menu, ActionId + YEX_ZIP, "ex_zip");
    }
    void menus() {
        auto bar = std::make_unique<wxMenuBar>();
        auto *file = new wxMenu;
        bar->Append(file, tr("ex_file"));
        add(*file, ActionId + YEX_REFRESH, "ex_refresh");
        add(*file, ActionId + YEX_INSTALL, "ex_install");
        if (!startup) add(*file, ActionId + YEX_CALENDAR, "ex_calendar");
#ifdef __linux__
        if (startup) add(*file, ActionId + YEX_WINE, "wine_settings");
#endif
        file->AppendSeparator();
        add(*file, ActionId + YEX_CLOSE, "ex_close");
        auto *edit = new wxMenu;
        bar->Append(edit, tr("ex_edit"));
        add(*edit, CopyId, "ex_copy");
        add(*edit, AllId, "ex_select_all");
        edit->Append(ClearId, wxGetStockLabel(wxID_CLEAR, wxSTOCK_NOFLAGS) + "\tCtrl+Shift+A");
        add(*edit, SearchId, "ex_search");
        if (!startup) {
            auto *types = new wxMenu;
            bar->Append(types, tr("ex_type"));
            for (unsigned i = 0; i < std::size(kinds); ++i) add(*types, TypeId + i, kinds[i], wxITEM_RADIO);
            types->Check(TypeId + kind, true);
        }
        functions = new wxMenu;
        bar->Append(functions, tr("ex_functions"));
        functionMenu(*functions);
        auto *columnsMenu = new wxMenu;
        if (!startup) {
            auto *settings = new wxMenu;
            bar->Append(settings, tr("ex_settings"));
            add(*settings, StayId, "ex_stay", wxITEM_CHECK);
            settings->Check(StayId, layout.stay);
            settings->AppendSubMenu(columnsMenu, tr("ex_columns"));
            settings->AppendSeparator();
            add(*settings, ActionId + YEX_PREFERENCES, "ex_preferences");
            add(*settings, ActionId + YEX_IMPORT_LANGUAGE, "ex_import_language");
        } else edit->AppendSubMenu(columnsMenu, tr("ex_columns"));
        columnMenu(*columnsMenu);
        auto *old = frame.GetMenuBar();
        frame.SetMenuBar(bar.release());
        delete old;
    }

    Selection selection(std::vector<size_t> *indices = nullptr) const {
        wxDataViewItemArray selected;
        list->GetSelections(selected);
        if (selected.empty()) return {};
        Selection result{~uint64_t{0}, true, true, true, selected.size()};
        if (indices) indices->reserve(selected.size());
        for (const auto& item : selected) {
            const auto index = order[model->GetRow(item)];
            const auto& entry = rows[index];
            result.actions &= entry.actions;
            result.favorite &= entry.favorite;
            result.enabled &= !entry.disabled;
            result.logging &= entry.logging;
            if (indices) indices->push_back(index);
        }
        if (startup) result.actions &= kind == Ghost ? bit(YEX_PRIMARY) | (result.count == 1 ? bit(YEX_GHOST_OPTIONS) : 0) : 0;
        else if (result.count > 1) result.actions &= multiple;
        if (!owner.empty()) result.actions &= ~bit(YEX_PRIMARY);
        if (busy) result.actions = 0;
        return result;
    }
    void syncFunctions(wxMenu& menu, const Selection& selected) {
        for (auto *item : menu.GetMenuItems()) {
            if (item->IsSeparator()) continue;
            const auto action = static_cast<Action>(item->GetId() - ActionId);
            item->Enable(action == YEX_CLEAR_RESULTS ? !busy : (selected.actions & bit(action)) != 0);
            if (action == YEX_FAVORITE) item->Check(selected.favorite);
            if (action == YEX_ENABLE) item->Check(selected.enabled);
            if (action == YEX_LOGGING) item->Check(selected.logging);
        }
    }
    void sync() {
        const auto selected = selection();
        syncFunctions(*functions, selected);
        primary->Enable((selected.actions & bit(YEX_PRIMARY)) != 0);
        auto *bar = frame.GetMenuBar();
        bar->Enable(CopyId, !busy && (selected.count || search->HasFocus()));
        bar->Enable(AllId, !busy && (!order.empty() || search->HasFocus()));
        bar->Enable(ClearId, !busy && selected.count);
        auto status = tr(kinds[kind]);
        if (!owner.empty()) status << " / " << owner;
        status << "    ";
        if (busy) status << tr("ex_busy");
        else if (order.empty()) status << tr(rows.empty() ? "ex_no_items" : "ex_no_results");
        else status << tr("ex_count") << ": " << order.size() << "    " << tr("ex_selected") << ": " << selected.count;
        frame.SetStatusText(status);
    }

    void dismissPopup() {
#ifdef __WXGTK3__
        if (popup && gtk_widget_get_visible(popup->m_menu)) gtk_menu_popdown(GTK_MENU(popup->m_menu));
#else
        frame.endMenu();
#endif
        popup.reset();
    }
    void showPopup(bool headers) {
        cancelHover();
        if (busy) return;
        dismissPopup();
        popup = std::make_unique<wxMenu>();
        if (headers) columnMenu(*popup);
        else {
            functionMenu(*popup);
            syncFunctions(*popup, selection());
        }
#ifdef __WXGTK3__
        bind(*popup, wxEVT_MENU, [this](wxCommandEvent& e) { command(e.GetId()); });
        // wxWindow::PopupMenu runs a nested GTK loop. Leave the native grab
        // in place and let the controller keep polling jobs and other windows.
        auto *menu = GTK_MENU(popup->m_menu);
        gtk_menu_attach_to_widget(menu, frame.GetHandle(), nullptr);
        gtk_menu_popup_at_pointer(menu, nullptr);
#else
        frame.showMenu(*popup);
#endif
    }

    Keys selectedKeys() const {
        wxDataViewItemArray selected;
        list->GetSelections(selected);
        Keys keys;
        keys.reserve(selected.size());
        for (const auto& item : selected) keys.insert(row(model->GetRow(item)).key);
        return keys;
    }
    void rebuild(const Keys& keys, bool preselect = false) {
        cancelHover();
        updating = true;
        wxWindowUpdateLocker lock(list);
        list->UnselectAll();
        model->Reset(0);
        order.clear();
        order.reserve(rows.size());
        const auto words = wxStringTokenize(fold(search->GetValue()), " \t\r\n", wxTOKEN_STRTOK);
        for (size_t i = 0; i < rows.size(); ++i) {
            if (kind != Kind::Shell && layout.favorites && !rows[i].favorite) continue;
            if (rows[i].matches(words)) order.push_back(i);
        }
        const unsigned col = layout.sort;
        // The model supplies the default Ghost order used by sequential change.
        if (kind != Ghost || col != Name || layout.descending) {
            std::sort(order.begin(), order.end(), [this, col](size_t i, size_t j) {
                const auto& a = rows[i];
                const auto& b = rows[j];
                if (col == Name && kind == Ghost && a.rank != b.rank) return a.rank > b.rank;
                const int compare = col == Favorite ? int(a.favorite) - int(b.favorite) :
                                                     a.cells[col].CmpNoCase(b.cells[col]);
                if (!compare) return i < j;
                return layout.descending ? compare > 0 : compare < 0;
            });
        }
        model->Reset(static_cast<unsigned>(order.size()));
        wxDataViewItemArray selected;
        for (unsigned pos = 0; pos < order.size(); ++pos) {
            if (preselect ? row(pos).current : keys.count(row(pos).key) != 0) selected.Add(model->GetItem(pos));
        }
        if (!selected.empty()) list->SetSelections(selected);
        if (!order.empty()) {
            const auto cursor = selected.empty() ? model->GetItem(0) : selected[0];
            list->SetCurrentItem(cursor);
            list->EnsureVisible(cursor);
        }
        updating = false;
        sync();
    }

    int page(const YasspExplorerPage *source) {
        cancelHover();
        if (failed || source->count > INT_MAX) return 0;
        const auto found = std::find_if(std::begin(kinds), std::end(kinds), [source](const char *key) {
            return std::string_view(key + 3) == source->kind;
        });
        if (found == std::end(kinds)) return 0;
        const auto next = static_cast<Kind>(found - std::begin(kinds));
        const auto nextOwner = utf8(source->owner);
        const bool first = !label;
        const bool changed = first || kind != next || owner != nextOwner;
        const bool returning = !owner.empty() && next == Ghost;
        const bool finished = busy && !source->busy;
        if (!busy && source->busy) resumeSearch = search->HasFocus();
        auto keys = !changed || (kind == Ghost && !nextOwner.empty()) ? selectedKeys() : Keys{};
        updating = true;
        wxWindowUpdateLocker lock(panel);
        dismissPopup();
        captureWidths();
        if (changed) {
            if (kind == Ghost && !nextOwner.empty()) {
                ghostSelection = std::move(keys);
                ghostQuery = search->GetValue();
            }
            search->ChangeValue(returning ? ghostQuery : wxString());
            keys = returning ? std::move(ghostSelection) : Keys{};
        }
        label = source->label;
        thumbnails = source->thumbnails;
        kind = next;
        owner = nextOwner;
        generation = source->generation;
        startup = source->startup;
        busy = source->busy;
        developer = source->developer;
        frame.SetTitle(utf8(source->title));
        favorites->SetLabel(tr("ex_favorites_only"));
        favorites->Show(kind != Kind::Shell);
        back->SetLabel(tr("ex_back"));
        back->Show(!owner.empty());
        search->SetHint(tr("ex_search"));
        search->SetName(tr("ex_search"));
        close->SetLabel(tr("ex_close"));
        primary->SetLabel(tr(primaryKey()));
        panel->Layout();
        columns();
        menus();
        auto *bar = frame.GetMenuBar();
        for (size_t i = 1; i < bar->GetMenuCount(); ++i) bar->EnableTop(i, !busy);
        bar->Enable(ActionId + YEX_REFRESH, !busy);
        bar->Enable(ActionId + YEX_INSTALL, !busy);
        if (!startup) bar->Enable(ActionId + YEX_CALENDAR, !busy);
        list->Enable(!busy);
        favorites->Enable(!busy);
        back->Enable(!busy);
        search->Enable(!busy);
        if (first) geometry();
        model->Reset(0);
        rows.clear();
        rows.reserve(source->count);
        for (size_t i = 0; i < source->count; ++i) rows.emplace_back(source->rows[i]);
        rebuild(keys, changed && (!returning || keys.empty()));
        if ((changed || finished) && frame.IsShown() && !busy) {
            if (!changed && resumeSearch) search->SetFocus();
            else list->SetFocus();
        }
        return 1;
    }

    void present() {
        if (!frame.IsShown()) {
            frame.Show();
            list->SetFocus();
        } else if (frame.IsIconized()) frame.Iconize(false);
        frame.Raise();
    }
    void emit(Action action, std::string value = {}, std::vector<size_t> indices = {}) {
        cancelHover();
        if (busy && action != YEX_CLOSE) return;
        pending.push_back({action, generation, layout.stay && !startup, std::move(value), std::move(indices)});
    }
    void dispatch(Action action) {
        if (action >= YEX_REFRESH) {
            emit(action);
            return;
        }
        std::vector<size_t> indices;
        if (!(selection(&indices).actions & bit(action))) return;
        emit(action, {}, std::move(indices));
        // A native check item toggles itself before delivering the command.
        // Keep showing the acknowledged state if the controller declines it.
        if (action == YEX_FAVORITE || action == YEX_ENABLE || action == YEX_LOGGING) sync();
    }
    void copy() {
        wxDataViewItemArray selected;
        if (!list->GetSelections(selected)) return;
        const auto& first = row(model->GetRow(selected[0]));
        auto text = first.cells[Name];
        if (kind == Ghost) text << ' ' << first.cells[Sakura] << ' ' << first.cells[Kero];
        text << ' ' << first.cells[Author] << ' ' << first.url;
        wxClipboardLocker lock;
        if (!lock || !wxTheClipboard->SetData(new wxTextDataObject(text))) {
            frame.SetStatusText(tr("ex_failed"));
            return;
        }
#ifdef __WXMSW__
        wxTheClipboard->Flush();
#endif
    }
    void command(int id) {
        if (busy && id != ActionId + YEX_CLOSE) return;
        if (id >= ActionId && id < TypeId) dispatch(static_cast<Action>(id - ActionId));
        else if (id >= TypeId && id < ColumnId) {
            frame.GetMenuBar()->Check(TypeId + kind, true);
            emit(YEX_TYPE, kinds[id - TypeId] + 3);
        } else if (id >= ColumnId && id < CopyId && id != ColumnId + Name) {
            const unsigned col = id - ColumnId;
            captureWidths();
            layout.columns[kind].hidden ^= 1u << col;
            columns();
            frame.GetMenuBar()->Check(id, !list->GetColumn(col)->IsHidden());
        } else if (id == StayId) layout.stay = frame.GetMenuBar()->IsChecked(id);
        else if (id == SearchId) { search->SetFocus(); search->SelectAll(); }
        else if (id == CopyId) {
            if (search->HasFocus()) search->Copy();
            else copy();
        } else if (id == AllId || id == ClearId) {
            if (search->HasFocus() && id == AllId) { search->SelectAll(); return; }
            if (id == AllId) list->SelectAll();
            else list->UnselectAll();
            sync();
        }
    }
    void focusList() {
        list->SetFocus();
        if (!order.empty() && !list->HasSelection()) {
            const auto first = model->GetItem(0);
            list->Select(first);
            list->SetCurrentItem(first);
            list->EnsureVisible(first);
            sync();
        }
    }
    void key(wxKeyEvent& e) {
        cancelHover();
        const int code = e.GetKeyCode();
        const bool editing = search->HasFocus();
        if (!e.HasAnyModifiers()) {
            if (editing && (code == WXK_ESCAPE || code == WXK_RETURN ||
                            code == WXK_NUMPAD_ENTER || code == WXK_DELETE)) {
                e.Skip();
                return;
            }
            if (code == WXK_ESCAPE) { emit(YEX_CLOSE); return; }
            if (code == WXK_RETURN || code == WXK_NUMPAD_ENTER) {
                if (close->HasFocus()) emit(YEX_CLOSE);
                else if (back->HasFocus()) emit(YEX_TYPE, "ghost");
                else dispatch(YEX_PRIMARY);
                return;
            }
            if (code == WXK_F5) { emit(YEX_REFRESH); return; }
            if (code == WXK_DELETE) { dispatch(YEX_TRASH); return; }
        } else if (e.GetModifiers() == wxMOD_CONTROL) {
            for (const auto& shortcut : shortcuts) if (code == shortcut.key) {
                if (!editing || shortcut.id == SearchId || shortcut.id == AllId || shortcut.id == CopyId)
                    command(shortcut.id);
                return;
            }
        } else if (e.GetModifiers() == (wxMOD_CONTROL | wxMOD_SHIFT) && code == 'A') {
            command(ClearId);
            return;
        }
        e.Skip();
    }

    // Long confirmations (e.g. a selection of update addresses) must not
    // push the buttons off the desktop or truncate the item list.
    int document(const char *title, const char *content, bool question, YasspWxPulse pulse) {
        wxDialog dialog(&frame, wxID_ANY, utf8(title), wxDefaultPosition, wxDefaultSize,
                        wxDEFAULT_DIALOG_STYLE | wxRESIZE_BORDER);
        auto *box = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(box);
        auto *body = new wxTextCtrl(&dialog, wxID_ANY, utf8(content), wxDefaultPosition, wxDefaultSize,
                                    wxTE_MULTILINE | wxTE_READONLY | wxTE_BESTWRAP);
        box->Add(body, 1, wxEXPAND | wxALL, dip(10));
        box->Add(dialog.CreateButtonSizer(question ? wxYES_NO | wxNO_DEFAULT : wxOK),
                 0, wxALIGN_RIGHT | wxBOTTOM | wxRIGHT, dip(10));
        if (question) {
            dialog.SetEscapeId(wxID_NO);
            dialog.SetAffirmativeId(wxID_YES);
            auto *no = static_cast<wxButton *>(dialog.FindWindow(wxID_NO));
            no->SetDefault();
            no->SetFocus();
        }
        auto size = frame.FromDIP(wxSize(720, 485));
        size.DecTo(wxDisplay(&frame).GetClientArea().GetSize());
        dialog.SetSize(size);
        dialog.CentreOnParent();
        body->ShowPosition(0);
        return yassp::runModal(dialog, pulse);
    }
    int confirm(const char *title, const char *content, YasspWxPulse pulse) {
        return document(title, content, true, pulse) == wxID_YES;
    }
    void text(const char *title, const char *content, YasspWxPulse pulse) {
        document(title, content, false, pulse);
    }
    const char *prompt(const char *title, const char *message, const char *initial, const char *filter,
                       YasspWxPulse pulse) {
        if (filter && *filter) {
            const auto path = yassp::saveFile(&frame, utf8(title), utf8(initial), utf8(filter), pulse);
            if (path.empty()) return nullptr;
            answer = path.ToStdString(wxConvUTF8);
        } else {
            wxTextEntryDialog dialog(&frame, utf8(message), utf8(title), utf8(initial));
            if (yassp::runModal(dialog, pulse) != wxID_OK) return nullptr;
            answer = dialog.GetValue().ToStdString(wxConvUTF8);
        }
        return answer.c_str();
    }
};

namespace {
using View = YasspExplorer;
View *create(const char *layout) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    auto view = std::make_unique<View>();
    if (!view->create(layout)) return nullptr;
    return view.release();
} catch (...) { return nullptr; }

void destroy(View *view) noexcept {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    delete view;
}

template<auto Method, class Result, class... Args>
Result invoke(View *view, Args... args) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    return (view->*Method)(args...);
} catch (...) {
    view->failed = true;
    return Result();
}

int poll(View *view, YasspExplorerEvent *out) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    // Scope the active loop to one poll. Settings may be opened or destroyed
    // independently, and Calendar may be the only remaining top-level window.
    wxGUIEventLoop loop;
    wxEventLoopActivator active(&loop);
    for (int i = 0; i < 64 && (!view || (!view->failed && view->pending.empty())); ++i) {
#ifdef __WXMSW__
        MSG message;
        if (!PeekMessageW(&message, nullptr, 0, 0, PM_NOREMOVE)) break;
        if (message.message == WM_QUIT) return -1;
        if (auto *settings = yassp::settingsParent()) {
            const auto owner = reinterpret_cast<HWND>(settings->GetHandle());
            if (owner == message.hwnd || IsChild(owner, message.hwnd)) break;
        }
        if (!PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) break;
        loop.ProcessMessage(reinterpret_cast<WXMSG *>(&message));
#else
        if (!g_main_context_iteration(nullptr, FALSE)) break;
#endif
    }
    if (wxTheApp->HasPendingEvents()) wxTheApp->ProcessPendingEvents();
    wxTheApp->ProcessIdle();
    if (!view) return 0;
    if (view->failed) return -1;
    if (view->pending.empty()) return 0;
    view->delivered = std::move(view->pending.front());
    view->pending.pop_front();
    const auto& event = view->delivered;
    *out = {event.action, event.value.c_str(), event.indices.data(), event.indices.size(), event.generation, event.stay};
    return 1;
} catch (...) { return -1; }

#ifdef __WXGTK3__
// Bind the type explicitly: a file's executable bit or sniffed content must
// never choose a launcher. Pass a GFile or a single URI, not a command line.
bool launchFile(const char *path, const char *type) {
    auto *handler = g_app_info_get_default_for_type(type, FALSE);
    if (!handler) return false;
    // A bare Windows tool request launches the handler without a document.
    // openTarget accepts only absolute paths or the built-in trash URI.
    auto *file = !*path ? nullptr : (*path == '/' ? g_file_new_for_path(path) : g_file_new_for_uri(path));
    GList files{file, nullptr, nullptr};
    const bool ok = g_app_info_launch(handler, file ? &files : nullptr, nullptr, nullptr);
    if (file) g_object_unref(file);
    g_object_unref(handler);
    return ok;
}

bool launchUri(const char *uri, const char *scheme) {
    auto *handler = g_app_info_get_default_for_uri_scheme(scheme);
    if (!handler) return false;
    GList uris{const_cast<char *>(uri), nullptr, nullptr};
    const bool ok = g_app_info_launch_uris(handler, &uris, nullptr, nullptr);
    g_object_unref(handler);
    return ok;
}

bool reveal(const char *path) {
    auto *bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
    if (!bus) return false;
    auto *uri = g_filename_to_uri(path, nullptr, nullptr);
    const char *items[] = {uri, nullptr};
    GVariant *reply = uri ? g_dbus_connection_call_sync(
        bus, "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
        "org.freedesktop.FileManager1", "ShowItems", g_variant_new("(^ass)", items, ""),
        G_VARIANT_TYPE_UNIT, G_DBUS_CALL_FLAGS_NONE, 1500, nullptr, nullptr) : nullptr;
    g_free(uri);
    g_object_unref(bus);
    if (!reply) return false;
    g_variant_unref(reply);
    return true;
}
#endif

int openTarget(const char *path, int mode) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    const auto target = utf8(path);
#ifdef __WXGTK3__
    if (mode == 0 && (target.empty() || target == "trash:///")) return launchFile(path, "inode/directory");
    if (mode == 5 && target.empty()) return launchFile(path, "text/plain");
#endif
    if (mode == 1 || mode == 3) {
        const auto prefix = target.BeforeFirst(':').Lower();
        if (mode == 1 ? (prefix != "http" && prefix != "https") : prefix != "mailto") return 0;
#ifdef __WXGTK3__
        return launchUri(path, prefix.utf8_str());
#else
        if (mode == 1) return wxLaunchDefaultBrowser(target);
        SHELLEXECUTEINFOW info{};
        info.cbSize = sizeof(info);
        info.fMask = SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC;
        info.lpVerb = L"open";
        info.lpFile = target.wc_str();
        info.nShow = SW_SHOWNORMAL;
        return ShellExecuteExW(&info) != FALSE;
#endif
    }
    const wxFileName name(target);
    if (!name.IsAbsolute()) return 0;
    if (mode == 0 && wxDirExists(target)) {
#ifdef __WXGTK3__
        return launchFile(path, "inode/directory");
#else
        return wxLaunchDefaultApplication(target);
#endif
    }
    if (!wxFileExists(target) && !(mode == 4 && wxDirExists(target))) return 0;
#ifdef __WXGTK3__
    // A Notepad command explicitly requests a text editor even for .dic
    // and .ini files. Never dispatch by the document's own association.
    if (mode == 5) return launchFile(path, "text/plain");
#endif
    if (mode == 2 && !name.GetExt().CmpNoCase("ics")) return wxLaunchDefaultApplication(target);
    if (mode == 4) {
#ifdef __WXGTK3__
        // Not all file managers support selection. Opening the parent folder
        // is safe; never fall back to opening the file itself.
        return reveal(path) || launchFile(name.GetPath().utf8_str(), "inode/directory");
#else
        PIDLIST_ABSOLUTE item = nullptr;
        if (FAILED(SHParseDisplayName(target.wc_str(), nullptr, &item, 0, nullptr))) return 0;
        const auto result = SHOpenFolderAndSelectItems(item, 0, nullptr, 0);
        CoTaskMemFree(item);
        return SUCCEEDED(result);
#endif
    }
    const auto ext = name.GetExt().Lower();
    const char *type = nullptr;
    if (mode == 5 && ext == "txt") type = "text/plain";
    if (mode == 6 && ext == "png") type = "image/png";
    if (mode == 7 && (ext == "jpeg" || ext == "jpg")) type = "image/jpeg";
    if (mode == 8 && ext == "gif") type = "image/gif";
    if (mode == 9 && ext == "webp") type = "image/webp";
    if (!type) return 0;
#ifdef __WXGTK3__
    return launchFile(path, type);
#else
    return wxLaunchDefaultApplication(target);
#endif
} catch (...) { return 0; }
} // namespace

const YasspExplorerApi *yassp::explorerApi() noexcept {
    static const YasspExplorerApi api = {
        create, destroy, invoke<&View::page>, invoke<&View::present>, poll, invoke<&View::save>,
        invoke<&View::confirm>, invoke<&View::text>, invoke<&View::prompt>, openTarget,
        yassp::calendar, yassp::closeCalendar, yassp::shortcut, yassp::calendarPost,
    };
    return &api;
}
