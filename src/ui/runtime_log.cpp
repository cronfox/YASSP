#include "runtime_log.h"
#include "private.hpp"

#include <wx/clipbrd.h>
#include <wx/display.h>
#include <wx/file.h>
#include <wx/listctrl.h>
#include <wx/splitter.h>
#include <wx/wupdlock.h>

#include <algorithm>
#include <chrono>
#include <deque>
#include <future>
#include <iterator>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <string_view>
#include <tuple>
#include <vector>

namespace {
enum Column { Time, Ghost, Level, Category, Flow, Event, Timing, Summary, Columns };
constexpr const char *levels[] = {"verbose", "info", "notice", "warning", "error", "critical"};
constexpr const char *categories[] = {"system", "lifecycle", "input", "shiori", "script", "player", "render",
                                      "sound", "network", "update", "ipc", "menu", "timer", "plugin"};
enum Packet { None, Captured, Private, Off, Oversized, Expired, Pending };

wxString utf8(const char *text) { return text ? wxString::FromUTF8(text) : wxString(); }
wxString number(uint64_t n) { return wxString::Format("%llu", static_cast<unsigned long long>(n)); }

wxString oneLine(wxString text) {
    text.Replace("\r\n", " ");
    constexpr int breaks[] = {'\r', '\n', '\t', 0x85, 0x2028, 0x2029};
    for (int ch : breaks) text.Replace(wxString(wxUniChar(ch)), " ");
    return text;
}

struct Entry {
    uint64_t id, flow, exchange, elapsed, packetId;
    int64_t time;
    uint32_t status, sent, received;
    int packet, severity;
    wxString source, detail, cells[Columns];

    explicit Entry(const YasspLogRow& r)
        : id(r.id), flow(r.flow), exchange(r.exchange), elapsed(r.elapsed_us), packetId(r.packet_id), time(r.time_ms),
          status(r.status), sent(r.request_bytes), received(r.response_bytes), packet(r.packet),
          source(utf8(r.source)), detail(utf8(r.detail)) {
        const wxDateTime local(static_cast<time_t>(time / 1000));
        cells[Time] = local.FormatISOTime() + wxString::Format(".%03d", int(time % 1000));
        cells[Ghost] = oneLine(utf8(r.ghost));
        cells[Level] = utf8(r.level);
        cells[Category] = utf8(r.category);
        cells[Event] = oneLine(utf8(r.event));
        severity = std::find(std::begin(levels), std::end(levels), std::string_view(r.level)) - std::begin(levels);
        if (flow) cells[Flow] = number(flow);
        if (exchange) cells[Flow] += " / " + number(exchange);
        if (status) cells[Timing] = number(status);
        if (elapsed) cells[Timing] += (status ? " / " : "") + number(elapsed / 1000) +
                                      wxString::Format(".%03d", int(elapsed % 1000));
        cells[Summary] = oneLine(detail.Left(256));
    }

    bool contains(const wxString& key) const {
        if (key.empty()) return true;
        for (int i = 0; i < Summary; ++i) if (cells[i].Lower().Contains(key)) return true;
        return source.Lower().Contains(key) || detail.Lower().Contains(key);
    }

    wxString description() const {
        wxString text = "#" + number(id) + "   " + cells[Time] + "   " + cells[Ghost] + " [" + source + "]   " +
                        cells[Level] + "   " + cells[Category] + "   " + cells[Event];
        if (flow) text += "   flow=" + number(flow);
        if (exchange) text += "   exchange=" + number(exchange);
        if (status) text += "   status=" + number(status);
        if (elapsed) text += "   elapsed_us=" + number(elapsed);
        if (sent || received) text += "   request_bytes=" + number(sent) + "   response_bytes=" + number(received);
        return text + "\n" + detail;
    }
};

struct LogList final : wxListCtrl {
    // deque end insertions preserve addresses. Remove references before popping
    // the corresponding prefix; no native callback or IPC intent borrows one.
    std::vector<Entry *> visible;
    explicit LogList(wxWindow *parent)
        : wxListCtrl(parent, wxID_ANY, wxDefaultPosition, wxDefaultSize,
                     wxLC_REPORT | wxLC_VIRTUAL | wxLC_SINGLE_SEL | wxLC_HRULES) {}
    Entry *at(long index) const { return size_t(index) < visible.size() ? visible[index] : nullptr; }
    wxString OnGetItemText(long index, long column) const override {
        const auto *row = at(index);
        return row ? row->cells[column] : wxString();
    }
};

// CSV quoting alone does not prevent spreadsheets from evaluating formulas.
constexpr bool formula(std::string_view field) {
    while (!field.empty() && static_cast<unsigned char>(field.front()) <= ' ') field.remove_prefix(1);
    return !field.empty() && (std::string_view("=+-@").find(field.front()) != std::string_view::npos ||
        field.substr(0, 3) == "\xef\xbb\xbf" || field.substr(0, 3) == "＝" || field.substr(0, 3) == "＋" ||
        field.substr(0, 3) == "－" || field.substr(0, 3) == "＠");
}
static_assert(formula(" \t=1+1") && formula("@SUM(1)") && formula("＋1") && !formula("voice/ka1.mp3"));

void csvField(std::string& line, const wxString& value) {
    const auto bytes = value.utf8_str();
    const std::string_view text(bytes.data(), bytes.length());
    line += '"';
    if (formula(text)) line += '\'';
    for (const char c : text) {
        if (c == '"') line += '"';
        line += c;
    }
    line += '"';
}

void csv(std::string& line, const Entry& row) {
    // SSP Log.csv: no header, four quoted fields, local time to seconds.
    csvField(line, row.cells[Time].Left(8));
    line += ',';
    csvField(line, row.cells[Ghost]);
    line += ',';
    csvField(line, row.cells[Category] + "/" + row.cells[Level]);
    line += ',';
    csvField(line, row.cells[Event] + " " + oneLine(row.detail));
    line += "\r\n";
}

void jsonLine(std::string& line, const Entry& row) {
    auto text = [&](const char *name, const wxString& value) {
        line += ",\"";
        line += name;
        line += "\":\"";
        const auto bytes = value.utf8_str();
        for (unsigned char c : std::string_view(bytes.data(), bytes.length())) {
            if (c < 0x20) {
                constexpr char hex[] = "0123456789abcdef";
                line += "\\u00";
                line += hex[c >> 4];
                line += hex[c & 15];
            } else {
                if (c == '"' || c == '\\') line += '\\';
                line += char(c);
            }
        }
        line += '"';
    };
    line += "{\"id\":" + std::to_string(row.id) + ",\"time_ms\":" + std::to_string(row.time);
    text("source", row.source);
    text("ghost", row.cells[Ghost]);
    text("level", row.cells[Level]);
    text("category", row.cells[Category]);
    text("event", row.cells[Event]);
    line += ",\"flow\":" + std::to_string(row.flow) + ",\"exchange\":" + std::to_string(row.exchange) +
            ",\"status\":" + std::to_string(row.status) + ",\"elapsed_us\":" + std::to_string(row.elapsed) +
            ",\"request_bytes\":" + std::to_string(row.sent) + ",\"response_bytes\":" + std::to_string(row.received);
    text("detail", row.detail);
    line += "}\n";
}

bool writeRows(const wxString& path, bool json, const std::vector<Entry>& rows) noexcept try {
    wxLogNull quiet;
    wxTempFile file(path);
    if (!file.IsOpened() || (!json && !file.Write("\xef\xbb\xbf", 3))) return false;
    std::string line;
    for (const auto& row : rows) {
        line.clear();
        if (json) jsonLine(line, row);
        else csv(line, row);
        if (!file.Write(line.data(), line.size())) return false;
    }
    return file.Flush() && file.Commit();
} catch (...) { return false; }
} // namespace

struct YasspLogView {
    struct Intent { YasspLogAction action; YasspLogInput input; };
    struct Source { wxString name; size_t count = 0; };
    std::deque<Intent> pending;
    std::future<bool> saving;
    std::deque<Entry> entries;
    std::map<wxString, Source> sources;
    wxString keyword, filterSource, filterCategory, flowSource;
    uint64_t filterFlow = 0, pauseAt = 0, dropped = 0;
    int filterLevel = 0, sortColumn = Time;
    bool ascending = false, refreshing = false, closing = false, failed = false;
    std::optional<uint64_t> selected, inspecting;
    long selection = wxNOT_FOUND;
    YasspLabel label;
    LogList *list;
    wxTextCtrl *search, *detail, *request, *response;
    wxChoice *ghost, *category, *level;
    wxCheckBox *verbose, *capture, *pause, *related, *hex;
    wxButton *copy, *open, *back, *saveCsv, *saveJson;
    wxStaticText *counts, *status, *requestTitle, *responseTitle;
    wxPanel *lower, *pair;
    wxString packets[2][2]; // [text or hex][request or response], only for the active inspection
    wxDialog dialog;

    wxString tr(const char *key) const { return utf8(label(key)); }
    int dip(int value) const { return dialog.FromDIP(value); }
    Entry *current() const { return list->at(selection); }

    void queue(YasspLogAction action, uint64_t id = 0) {
        if (!closing) pending.push_back({action, {id, verbose->GetValue(), capture->GetValue()}});
    }

    int poll(YasspLogInput *input) {
        if (failed) return -1;
        if (saving.valid() && saving.wait_for(std::chrono::seconds(0)) == std::future_status::ready) {
            if (!saving.get()) status->SetLabelText(tr("log_save_failed"));
            counters();
        }
        if (pending.empty() || (saving.valid() && pending.front().action == YLOG_CLOSE)) return YLOG_IDLE;
        const auto intent = pending.front();
        pending.pop_front();
        *input = intent.input;
        return intent.action;
    }

    void save(int json, YasspWxPulse pulse) {
        if (closing || saving.valid() || list->visible.empty()) return;
        const auto path = yassp::saveFile(&dialog, tr(json ? "log_save_json" : "log_save_csv"),
            json ? "Log.jsonl" : "Log.csv", json ? "JSONL (*.jsonl)|*.jsonl" : "CSV (*.csv)|*.csv", pulse);
        if (path.empty() || closing) return;
        // The history can evict rows while the file is being written. The
        // worker owns just the filtered metadata, no widgets or wire pairs.
        try {
            std::vector<Entry> snapshot;
            snapshot.reserve(list->visible.size());
            for (const auto *row : list->visible) snapshot.push_back(*row);
            saving = std::async(std::launch::async, writeRows, path, json != 0, std::move(snapshot));
            counters();
        } catch (...) {
            status->SetLabelText(tr("log_save_failed"));
        }
    }

    void showPackets() {
        const auto& fields = packets[hex->GetValue()];
        request->ChangeValue(fields[0]);
        response->ChangeValue(fields[1]);
        request->ShowPosition(0);
        response->ShowPosition(0);
    }

    void forgetPackets() {
        inspecting.reset();
        pending.erase(std::remove_if(pending.begin(), pending.end(), [](const Intent& intent) {
            return intent.action == YLOG_INSPECT;
        }), pending.end());
        if (!pair->IsShown()) return;
        for (auto& mode : packets) for (auto& field : mode) field.clear();
        request->ChangeValue({});
        response->ChangeValue({});
        requestTitle->SetLabelText({});
        responseTitle->SetLabelText({});
        hex->SetValue(false);
        hex->Disable();
        pair->Hide();
        detail->Show();
        lower->Layout();
    }

    void controls() {
        auto *row = current();
        if (row && row->packet == Captured && row->packetId < entries.front().id) {
            row->packet = Expired;
            forgetPackets();
        }
        const int state = row ? row->packet : None;
        related->Enable(filterFlow || (row && row->flow));
        copy->Enable(row != nullptr);
        open->Enable(state == Captured && capture->GetValue());
        back->Enable(pair->IsShown());
        const char *message = nullptr;
        switch (state) {
            case Private: message = "log_private"; break;
            case Off: message = "log_off"; break;
            case Oversized: message = "log_oversized"; break;
            case Expired: message = "log_expired"; break;
        }
        status->SetLabelText(message ? tr(message) : wxString());
    }

    void select(long index) {
        forgetPackets();
        selection = index;
        const auto *row = current();
        if (row) selected = row->id;
        else selected.reset();
        detail->ChangeValue(row ? row->description() : tr("log_hint"));
        detail->ShowPosition(0);
        controls();
    }

    void viewPacket(uint64_t id) {
        if (selected != id || !open->IsEnabled() || closing) return;
        forgetPackets();
        inspecting = id;
        status->SetLabelText(tr("ex_busy"));
        queue(YLOG_INSPECT, id);
    }

    void inspect(uint64_t id, const YasspLogPackets *data) {
        if (inspecting != id || selected != id || closing || !capture->GetValue()) return;
        inspecting.reset();
        if (!data) {
            current()->packet = Expired;
            controls();
            return;
        }
        packets[0][0] = utf8(data->request);
        packets[0][1] = utf8(data->response);
        packets[1][0] = utf8(data->request_hex);
        packets[1][1] = utf8(data->response_hex);
        requestTitle->SetLabelText(tr("log_request") + "   " + utf8(data->request_charset));
        responseTitle->SetLabelText(tr("log_response") + "   " + utf8(data->response_charset));
        detail->Hide();
        pair->Show();
        hex->Enable();
        back->Enable();
        status->SetLabelText("#" + number(id) + "   " + current()->cells[Event]);
        lower->Layout();
        showPackets();
    }

    void configure() {
        if (!capture->GetValue()) {
            forgetPackets();
            for (auto& row : entries) if (row.packet == Captured || row.packet == Pending) row.packet = Expired;
            controls();
        }
        queue(YLOG_CONFIGURE);
    }

    void copyRow() {
        if (!current()) return;
        const auto value = current()->description();
        wxClipboardLocker lock;
        if (!lock || !wxTheClipboard->SetData(new wxTextDataObject(value))) status->SetLabelText(tr("ex_failed"));
        else wxTheClipboard->Flush();
    }

    void menu(long index) {
        const auto *row = list->at(index);
        if (!row) return;
        const auto id = row->id;
        list->SetItemState(index, wxLIST_STATE_SELECTED | wxLIST_STATE_FOCUSED,
                          wxLIST_STATE_SELECTED | wxLIST_STATE_FOCUSED);
        if (selected != id) select(index);
        wxMenu popup;
        popup.Append(wxID_COPY, tr("log_copy") + "\tCtrl+C");
        popup.Append(wxID_OPEN, tr("log_inspect"))->Enable(open->IsEnabled());
        popup.Bind(wxEVT_MENU, [this, id](wxCommandEvent& e) {
            if (selected != id) return;
            if (e.GetId() == wxID_COPY) copyRow();
            else viewPacket(id);
        });
        list->PopupMenu(&popup);
    }

    bool matches(const Entry& row) const {
        return (!pause->GetValue() || row.id <= pauseAt) &&
               (filterSource.empty() || row.source == filterSource) &&
               (!filterFlow || (row.flow == filterFlow && row.source == flowSource)) &&
               (filterCategory.empty() || row.cells[Category] == filterCategory) &&
               (filterLevel == 0 || (filterLevel == 1 ? row.severity >= 4 : row.severity == filterLevel - 2)) &&
               row.contains(keyword);
    }

    bool before(const Entry *a, const Entry *b) const {
        if (!ascending) std::swap(a, b);
        switch (sortColumn) {
            case Time: return std::tie(a->time, a->id) < std::tie(b->time, b->id);
            case Level: return std::tie(a->severity, a->id) < std::tie(b->severity, b->id);
            case Flow: return std::tie(a->flow, a->exchange, a->id) < std::tie(b->flow, b->exchange, b->id);
            case Timing: return std::tie(a->status, a->elapsed, a->id) < std::tie(b->status, b->elapsed, b->id);
            default: {
                const int cmp = a->cells[sortColumn].CmpNoCase(b->cells[sortColumn]);
                return cmp ? cmp < 0 : a->id < b->id;
            }
        }
    }

    void counters() {
        counts->SetLabelText(tr("log_visible") + "  " + number(list->visible.size()) + " / " + number(entries.size()) +
                             "     " + tr("log_dropped") + "  " + number(dropped));
        const bool canSave = !list->visible.empty() && !saving.valid();
        saveCsv->Enable(canSave);
        saveJson->Enable(canSave);
    }

    // Only the new suffix needs sorting on append. Restore selection by global
    // ID, not visual position; avoid replacing the user's text selection.
    void refresh(size_t sorted = 0) {
        auto& rows = list->visible;
        auto less = [this](auto a, auto b) { return before(a, b); };
        if (sorted < rows.size()) {
            std::sort(rows.begin() + sorted, rows.end(), less);
            if (sorted) std::inplace_merge(rows.begin(), rows.begin() + sorted, rows.end(), less);
        }
        refreshing = true;
        wxWindowUpdateLocker lock(list);
        const int mask = wxLIST_STATE_SELECTED | wxLIST_STATE_FOCUSED;
        long index = wxNOT_FOUND;
        if (selected) {
            const auto it = std::find_if(rows.begin(), rows.end(), [this](auto *r) { return r->id == selected; });
            if (it != rows.end()) index = it - rows.begin();
            if (index != selection) list->SetItemState(selection, 0, mask);
        }
        list->SetItemCount(rows.size());
        if (index != selection) {
            if (index == wxNOT_FOUND) select(wxNOT_FOUND);
            else {
                selection = index;
                list->SetItemState(index, mask, mask);
            }
        }
        list->Refresh(false);
        refreshing = false;
        counters();
    }

    void filter() {
        keyword = search->GetValue().Lower();
        filterCategory = category->GetSelection() > 0 ? category->GetStringSelection() : wxString();
        filterLevel = level->GetSelection();
        list->visible.clear();
        for (auto& row : entries) if (matches(row)) list->visible.push_back(&row);
        refresh();
    }

    void reset(bool sameFlow) {
        if (sameFlow && current()) {
            filterFlow = current()->flow;
            flowSource = current()->source;
        } else {
            filterFlow = 0;
            flowSource.clear();
        }
        related->SetValue(filterFlow != 0);
        filterSource.clear();
        ghost->SetSelection(0);
        category->SetSelection(0);
        level->SetSelection(0);
        search->ChangeValue({});
        filter();
        controls();
    }

    void updateGhosts() {
        wxWindowUpdateLocker lock(ghost);
        ghost->Clear();
        ghost->Append(tr("log_ghosts"));
        int selectedGhost = 0;
        for (auto it = sources.begin(); it != sources.end();) {
            if (!it->second.count && it->first != filterSource) {
                it = sources.erase(it);
                continue;
            }
            const int index = ghost->Append(it->second.name + " [" + it->first + "]");
            if (filterSource == it->first) selectedGhost = index;
            ++it;
        }
        ghost->SetSelection(selectedGhost);
    }

    void append(const YasspLogRow *rows, size_t count, uint64_t oldest, uint64_t lost) {
        if (closing || std::any_of(pending.begin(), pending.end(), [](const Intent& intent) {
            return intent.action == YLOG_CLEAR;
        })) return;
        auto& visible = list->visible;
        bool sourceChanged = false;
        const size_t previous = visible.size();
        if (!entries.empty() && entries.front().id < oldest) {
            visible.erase(std::remove_if(visible.begin(), visible.end(), [oldest](const auto *row) {
                return row->id < oldest;
            }), visible.end());
            while (!entries.empty() && entries.front().id < oldest) {
                auto it = sources.find(entries.front().source);
                if (--it->second.count == 0 && it->first != filterSource) sourceChanged = true;
                entries.pop_front();
            }
        } else if (!count && lost == dropped) return;
        dropped = lost;
        const size_t sorted = visible.size();
        bool resolved = false;
        for (size_t i = 0; i < count; ++i) {
            if (rows[i].id < oldest) continue;
            auto& row = entries.emplace_back(rows[i]);
            auto& source = sources[row.source];
            if (!source.count++) {
                source.name = row.cells[Ghost];
                sourceChanged = true;
            }
            if (!capture->GetValue() && row.packet == Captured) row.packet = Expired;
            // request.begin may already have been sent in an earlier batch.
            const uint64_t start = rows[i].begin_id;
            if (start >= entries.front().id && start < row.id) {
                auto& begin = entries[size_t(start - entries.front().id)];
                if (begin.packet == Pending) {
                    begin.packet = row.packet;
                    begin.packetId = row.packetId;
                    if (selected == start) resolved = true;
                }
            }
            if (matches(row)) visible.push_back(&row);
        }
        if (sourceChanged) updateGhosts();
        if (previous != sorted || visible.size() != sorted) refresh(sorted);
        else counters();
        const auto *selection = current();
        if (resolved || (selection && selection->packet == Captured && selection->packetId < oldest)) controls();
    }

    void clear() {
        list->visible.clear();
        entries.clear();
        sources.clear();
        dropped = 0;
        updateGhosts();
        reset(false);
        queue(YLOG_CLEAR);
    }

    void close() {
        if (closing) return;
        forgetPackets();
        detail->ChangeValue({});
        if (saving.valid()) {
            // Revoke immediately; only native destruction waits for the file.
            capture->SetValue(false);
            queue(YLOG_CONFIGURE);
            queue(YLOG_CLEAR);
        }
        queue(YLOG_CLOSE);
        closing = true;
        dialog.Hide();
    }

    void bindList() {
        list->Bind(wxEVT_LIST_ITEM_SELECTED, [this](wxListEvent& e) {
            if (!refreshing && e.GetIndex() != selection) select(e.GetIndex());
        });
        list->Bind(wxEVT_LIST_ITEM_DESELECTED, [this](wxListEvent& e) {
            if (!refreshing && e.GetIndex() == selection) select(wxNOT_FOUND);
        });
        list->Bind(wxEVT_LIST_ITEM_ACTIVATED, [this](wxListEvent& e) {
            if (selected && selection == e.GetIndex()) viewPacket(*selected);
        });
        list->Bind(wxEVT_LIST_ITEM_RIGHT_CLICK, [this](wxListEvent& e) { menu(e.GetIndex()); });
        list->Bind(wxEVT_LIST_COL_CLICK, [this](wxListEvent& e) {
            ascending = e.GetColumn() == sortColumn ? !ascending : true;
            sortColumn = e.GetColumn();
            list->ShowSortIndicator(sortColumn, ascending);
            refresh();
        });
        list->Bind(wxEVT_SIZE, [this](wxSizeEvent& e) {
            int space = list->GetClientSize().x - dip(20);
            for (int i = 0; i < Summary; ++i) space -= list->GetColumnWidth(i);
            list->SetColumnWidth(Summary, std::max(dip(170), space));
            e.Skip();
        });
        dialog.Bind(wxEVT_CHAR_HOOK, [this](wxKeyEvent& e) {
            auto *focus = wxWindow::FindFocus();
            const bool onList = focus == list || (focus && list->IsDescendant(focus));
            if (e.CmdDown() && e.GetKeyCode() == 'F') {
                search->SetFocus();
                search->SelectAll();
            } else if (onList && e.CmdDown() && e.GetKeyCode() == 'C') copyRow();
            else if (onList && selected && e.CmdDown() && e.GetKeyCode() == 'O') viewPacket(*selected);
            else if (onList && e.ShiftDown() && e.GetKeyCode() == WXK_F10) menu(selection);
            else e.Skip();
        });
    }

    bool init(YasspLabel translate, int trace, int raw) {
        label = translate;
        if (!dialog.Create(nullptr, wxID_ANY, tr("runtime_log"), wxDefaultPosition, wxDefaultSize,
                           wxDEFAULT_DIALOG_STYLE | wxRESIZE_BORDER | wxMINIMIZE_BOX | wxMAXIMIZE_BOX |
                           wxDIALOG_NO_PARENT)) return false;
        dialog.SetEscapeId(wxID_CANCEL);
        dialog.SetAffirmativeId(wxID_NONE);
        dialog.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent& e) {
            if (e.CanVeto()) e.Veto();
            close();
        });
        dialog.Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { close(); }, wxID_CANCEL);
        const int pad = dip(6);
        auto *layout = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(layout);
        auto line = [&](wxSizer *container) {
            auto *row = new wxBoxSizer(wxHORIZONTAL);
            container->Add(row, 0, wxEXPAND | wxLEFT | wxTOP, pad);
            return row;
        };
        auto add = [&](wxSizer *row, wxWindow *widget, int weight = 0) {
            row->Add(widget, weight, wxALIGN_CENTER_VERTICAL | wxRIGHT, pad);
        };
        auto button = [&](wxWindow *owner, wxSizer *row, const char *key, auto action) {
            auto *b = new wxButton(owner, wxID_ANY, tr(key), wxDefaultPosition, wxDefaultSize, wxBU_EXACTFIT);
            b->Bind(wxEVT_BUTTON, [action](wxCommandEvent&) { action(); });
            add(row, b);
            return b;
        };
        auto *filters = line(layout);
        search = new wxTextCtrl(&dialog, wxID_ANY);
        search->SetHint(tr("ex_search") + "  (Ctrl+F)");
        search->SetName(tr("ex_search"));
        search->Bind(wxEVT_TEXT, [this](wxCommandEvent&) { filter(); });
        add(filters, search, 3);
        auto choice = [&](const char *key) {
            auto *c = new wxChoice(&dialog, wxID_ANY);
            c->SetName(tr(key));
            c->Append(tr(key));
            c->SetSelection(0);
            c->SetMinSize({dip(100), -1});
            add(filters, c, 2);
            return c;
        };
        ghost = choice("log_ghosts");
        category = choice("log_categories");
        for (const auto *name : categories) category->Append(name);
        level = choice("log_levels");
        level->Append(tr("log_errors"));
        for (const auto *name : levels) level->Append(name);
        ghost->Bind(wxEVT_CHOICE, [this](wxCommandEvent& e) {
            filterSource = e.GetSelection() > 0 ? std::next(sources.begin(), e.GetSelection() - 1)->first : wxString();
            filter();
        });
        for (auto *c : {category, level}) c->Bind(wxEVT_CHOICE, [this](wxCommandEvent&) { filter(); });
        related = new wxCheckBox(&dialog, wxID_ANY, tr("log_related"));
        related->Bind(wxEVT_CHECKBOX, [this](wxCommandEvent& e) { reset(e.IsChecked()); });
        add(filters, related);
        button(&dialog, filters, "log_reset", [this] { reset(false); });

        auto *modes = line(layout);
        verbose = new wxCheckBox(&dialog, wxID_ANY, tr("log_verbose"));
        capture = new wxCheckBox(&dialog, wxID_ANY, tr("log_capture"));
        verbose->SetValue(trace != 0);
        capture->SetValue(raw != 0);
        for (auto *c : {verbose, capture}) {
            c->Bind(wxEVT_CHECKBOX, [this](wxCommandEvent&) { configure(); });
            add(modes, c);
        }
        auto *warning = new wxStaticText(&dialog, wxID_ANY, tr("log_privacy"));
        warning->Wrap(dip(490));
        add(modes, warning, 1);

        auto *split = new wxSplitterWindow(&dialog, wxID_ANY, wxDefaultPosition, wxDefaultSize, wxSP_LIVE_UPDATE);
        layout->Add(split, 1, wxEXPAND | wxLEFT | wxRIGHT | wxTOP, pad);
        list = new LogList(split);
        list->SetName(tr("runtime_log"));
        const char *titles[Columns] = {"log_time", "ex_ghost", "log_level", "log_category", "log_flow", "log_event",
                                       "log_timing", "log_summary"};
        const int widths[Columns] = {118, 100, 76, 90, 94, 143, 113, 180};
        for (int i = 0; i < Columns; ++i) list->InsertColumn(i, tr(titles[i]), wxLIST_FORMAT_LEFT, dip(widths[i]));
        list->ShowSortIndicator(sortColumn, ascending);
        bindList();
        lower = new wxPanel(split);
        auto *content = new wxBoxSizer(wxVERTICAL);
        lower->SetSizer(content);
        auto *tools = line(content);
        back = button(lower, tools, "log_detail", [this] { forgetPackets(); controls(); });
        open = button(lower, tools, "log_inspect", [this] { if (selected) viewPacket(*selected); });
        hex = new wxCheckBox(lower, wxID_ANY, tr("log_hex"));
        hex->Bind(wxEVT_CHECKBOX, [this](wxCommandEvent&) { showPackets(); });
        hex->Disable();
        add(tools, hex);
        status = new wxStaticText(lower, wxID_ANY, {}, wxDefaultPosition, wxDefaultSize, wxST_ELLIPSIZE_END);
        add(tools, status, 1);
        auto readout = [&](wxWindow *owner, wxSizer *container, const char *key, long wrap) {
            auto *text = new wxTextCtrl(owner, wxID_ANY, {}, wxDefaultPosition, wxDefaultSize,
                                        wxTE_READONLY | wxTE_MULTILINE | wrap);
            text->SetName(tr(key));
            text->SetFont(wxFontInfo(text->GetFont().GetPointSize()).Family(wxFONTFAMILY_TELETYPE));
#ifdef __WXMSW__
            text->SetMaxLength(0);
#endif
            container->Add(text, 1, wxEXPAND | wxTOP, pad);
            return text;
        };
        detail = readout(lower, content, "log_detail", wxTE_WORDWRAP);
        pair = new wxPanel(lower);
        auto *columns = new wxBoxSizer(wxHORIZONTAL);
        pair->SetSizer(columns);
        auto half = [&](wxStaticText *&heading, const char *key) {
            auto *side = new wxBoxSizer(wxVERTICAL);
            columns->Add(side, 1, wxEXPAND);
            heading = new wxStaticText(pair, wxID_ANY, {}, wxDefaultPosition, wxDefaultSize, wxST_ELLIPSIZE_END);
            side->Add(heading, 0, wxEXPAND);
            // Wrap a long Value visually without inserting newlines in the wire text.
            return readout(pair, side, key, wxTE_CHARWRAP);
        };
        request = half(requestTitle, "log_request");
        columns->AddSpacer(pad);
        response = half(responseTitle, "log_response");
        content->Add(pair, 1, wxEXPAND | wxTOP, pad);
        pair->Hide();
        split->SetMinimumPaneSize(dip(125));
        split->SetSashGravity(0.5);

        auto *footer = line(layout);
        counts = new wxStaticText(&dialog, wxID_ANY, {}, wxDefaultPosition, wxDefaultSize, wxST_ELLIPSIZE_END);
        add(footer, counts, 1);
        pause = new wxCheckBox(&dialog, wxID_ANY, tr("log_pause"));
        pause->Bind(wxEVT_CHECKBOX, [this](wxCommandEvent& e) {
            if (e.IsChecked()) pauseAt = entries.empty() ? 0 : entries.back().id;
            else filter();
        });
        add(footer, pause);
        button(&dialog, footer, "inspector_scripts_clear", [this] { clear(); });
        copy = button(&dialog, footer, "log_copy", [this] { copyRow(); });
        copy->SetToolTip("Ctrl+C");
        saveCsv = button(&dialog, footer, "log_save_csv", [this] { queue(YLOG_SAVE_CSV); });
        saveJson = button(&dialog, footer, "log_save_json", [this] { queue(YLOG_SAVE_JSON); });
        for (auto *b : {saveCsv, saveJson}) b->SetToolTip(tr("log_save_hint"));
        add(footer, new wxButton(&dialog, wxID_CANCEL, tr("ex_close"), wxDefaultPosition, wxDefaultSize, wxBU_EXACTFIT));
        layout->AddSpacer(pad);
        select(wxNOT_FOUND);
        counters();
        dialog.SetMinClientSize({dip(790), dip(450)});
        auto size = dialog.FromDIP(wxSize(990, 670));
        size.DecTo(wxDisplay(&dialog).GetClientArea().GetSize());
        dialog.SetSize(size);
        dialog.Layout();
        split->SplitHorizontally(list, lower, split->GetClientSize().y / 2);
        dialog.CentreOnScreen();
        return true;
    }

    void present() {
        if (closing) return;
        if (!dialog.IsShown()) dialog.Show();
        if (dialog.IsIconized()) dialog.Iconize(false);
        dialog.Raise();
        search->SetFocus();
    }
};

namespace {
using View = YasspLogView;
View *create(YasspLabel label, int verbose, int packets) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    auto view = std::make_unique<View>();
    if (!view->init(label, verbose, packets)) return nullptr;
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

extern "C" YWX_EXPORT const YasspLogApi *yassp_wx_log_v1() {
    static const YasspLogApi api = {create, destroy, invoke<&View::present>, invoke<&View::append>,
                                   invoke<&View::poll, -1>, invoke<&View::inspect>, invoke<&View::save>};
    return &api;
}
