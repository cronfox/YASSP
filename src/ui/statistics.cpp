#include "statistics.h"
#include "private.hpp"

#include <wx/dataview.h>
#include <wx/display.h>
#include <wx/notebook.h>
#include <wx/wupdlock.h>
#include <algorithm>
#include <memory>

struct YasspStatistics {
    wxDialog dialog;
    wxNotebook *book = nullptr;
    wxButton *refresh = nullptr, *close = nullptr;
    bool requested = false;

    bool init(const YasspGraphForm& form) {
        if (!dialog.Create(nullptr, wxID_ANY, wxString::FromUTF8(form.title), wxDefaultPosition,
                           wxDefaultSize, wxDEFAULT_DIALOG_STYLE | wxRESIZE_BORDER | wxMINIMIZE_BOX)) return false;
        dialog.Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent&) { dialog.Hide(); });
        const int pad = dialog.FromDIP(10);
        auto *body = new wxBoxSizer(wxVERTICAL);
        dialog.SetSizer(body);
        book = new wxNotebook(&dialog, wxID_ANY);
        body->Add(book, 1, wxEXPAND | wxALL, pad);
        auto *actions = new wxBoxSizer(wxHORIZONTAL);
        body->Add(actions, 0, wxALIGN_RIGHT | wxRIGHT | wxBOTTOM, pad);
        refresh = new wxButton(&dialog, wxID_REFRESH);
        close = new wxButton(&dialog, wxID_CANCEL);
        actions->Add(refresh, 0, wxRIGHT, pad);
        actions->Add(close);
        dialog.Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { requested = true; }, wxID_REFRESH);
        dialog.Bind(wxEVT_BUTTON, [this](wxCommandEvent&) { dialog.Hide(); }, wxID_CANCEL);
        const auto area = wxDisplay(&dialog).GetClientArea();
        dialog.SetMinClientSize(dialog.FromDIP(wxSize(320, 180)));
        dialog.SetClientSize(std::min(area.width, dialog.FromDIP(780)), std::min(area.height, dialog.FromDIP(380)));
        if (!populate(form)) return false;
        dialog.CentreOnScreen();
        dialog.Show();
        return true;
    }

    bool populate(const YasspGraphForm& form) {
        wxWindowUpdateLocker lock(&dialog);
        const auto label = [&](const char *key) { return wxString::FromUTF8(form.label(key)); };
        dialog.SetTitle(wxString::FromUTF8(form.title));
        refresh->SetLabel(label("ex_refresh"));
        close->SetLabel(label("ex_close"));
        const int selected = book->GetSelection();
        book->DeleteAllPages();
        for (size_t i = 0; i < form.count; ++i) {
            const auto& page = form.pages[i];
            auto *panel = new wxPanel(book);
            const auto caption = form.count > 1 ? wxString::Format("%s %u", label("graph_ai"), static_cast<unsigned>(i + 1))
                                                : wxString::FromUTF8(form.title);
            if (!book->AddPage(panel, caption)) return false;
            auto *layout = new wxBoxSizer(wxVERTICAL);
            panel->SetSizer(layout);
            if (!page.count) {
                layout->Add(new wxStaticText(panel, wxID_ANY, label("graph_empty")), 0, wxALL, dialog.FromDIP(12));
                continue;
            }
            auto *list = new wxDataViewListCtrl(panel, wxID_ANY, wxDefaultPosition, wxDefaultSize,
                                                wxDV_ROW_LINES | wxDV_VERT_RULES);
            layout->Add(list, 1, wxEXPAND);
            size_t columns = 0;
            while (columns < 5 && page.columns[columns]) {
                const int width = dialog.FromDIP(columns == 0 ? 180 : 102);
                if (!list->AppendTextColumn(wxString::FromUTF8(page.columns[columns]), wxDATAVIEW_CELL_INERT,
                                            width, columns == 0 ? wxALIGN_LEFT : wxALIGN_RIGHT)) return false;
                ++columns;
            }
            if (!list->AppendProgressColumn(label("graph_ratio"), wxDATAVIEW_CELL_INERT, dialog.FromDIP(140))) return false;
            wxVector<wxVariant> cells;
            for (size_t j = 0; j < page.count; ++j) {
                const auto& row = page.rows[j];
                cells.clear();
                for (size_t k = 0; k < columns; ++k) cells.push_back(wxVariant(wxString::FromUTF8(row.text[k])));
                cells.push_back(wxVariant(static_cast<long>(row.percent)));
                list->AppendItem(cells);
            }
        }
        if (selected > 0 && static_cast<size_t>(selected) < form.count) book->ChangeSelection(selected);
        return dialog.Layout();
    }
};

namespace {
using View = YasspStatistics;
View *create(const YasspGraphForm *form) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    auto view = std::make_unique<View>();
    if (!view->init(*form)) return nullptr;
    return view.release();
} catch (...) { return nullptr; }

int update(View *view, const YasspGraphForm *form, int raise) noexcept try {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    if (!view->populate(*form)) return 0;
    if (raise) {
        if (view->dialog.IsIconized()) view->dialog.Iconize(false);
        view->dialog.Raise();
    }
    return 1;
} catch (...) { return 0; }

int poll(View *view) noexcept try {
    if (yassp::explorerApi()->poll(nullptr, nullptr) < 0) return -1;
    if (!view->dialog.IsShown()) return 2;
    if (!view->requested) return 0;
    view->requested = false;
    return 1;
} catch (...) { return -1; }

void destroy(View *view) noexcept {
#ifdef __WXMSW__
    yassp::DialogDpi dpi;
#endif
    delete view;
}
} // namespace

const YasspStatisticsApi *yassp::statistics() noexcept {
    static const YasspStatisticsApi api = {create, update, poll, destroy};
    return &api;
}
