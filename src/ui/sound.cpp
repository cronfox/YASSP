#include "private.hpp"
#include <wx/slider.h>
#include <wx/weakref.h>
#include <memory>

namespace {
class SeekFrame final : public wxFrame {
public:
    SeekFrame(const wxString& title, int position)
        : wxFrame(nullptr, wxID_ANY, title, wxDefaultPosition, wxDefaultSize,
                  wxCAPTION | wxCLOSE_BOX | wxRESIZE_BORDER | wxFRAME_TOOL_WINDOW) {
        slider = new wxSlider(this, wxID_ANY, position, 0, 1000, wxDefaultPosition,
                              FromDIP(wxSize(300, -1)), wxSL_HORIZONTAL);
        auto *sizer = new wxBoxSizer(wxVERTICAL);
        sizer->Add(slider, 1, wxEXPAND | wxALL, FromDIP(8));
        SetSizerAndFit(sizer);
        slider->Bind(wxEVT_SLIDER, [this](wxCommandEvent& e) { seek = e.GetInt(); });
        Bind(wxEVT_CLOSE_WINDOW, [this](wxCloseEvent& e) {
            closed = true;
            Hide();
            if (e.CanVeto()) e.Veto(); else e.Skip();
        });
    }
    int poll(int position) {
        if (closed) return -1;
        if (seek >= 0) {
            int result = seek;
            seek = -2;
            return result;
        }
        if (!slider->HasCapture() && position != slider->GetValue()) slider->SetValue(position);
        return -2;
    }
private:
    wxSlider *slider;
    bool closed = false;
    int seek = -2;
};
using View = wxWeakRef<SeekFrame>;
} // namespace

// Optional, separately versioned extension to the main wx bridge. The
// desktop owns the weak reference; wx may destroy the frame on OS shutdown.
extern "C" YWX_EXPORT int yassp_wx_sound_v1(void **slot, const char *title, size_t length, int position) {
    try {
#ifdef __WXMSW__
        yassp::DialogDpi dpi;
#endif
        auto *view = static_cast<View *>(*slot);
        if (position < 0) {
            if (view && view->get()) view->get()->Destroy();
            delete view;
            *slot = nullptr;
            return -2;
        }
        if (!view) {
            auto frame = std::make_unique<SeekFrame>(wxString::FromUTF8(title, length), position);
            auto owner = std::make_unique<View>(frame.get());
            frame->Show();
            frame.release();
            *slot = owner.release();
            return -2;
        }
        return view->get() ? view->get()->poll(position) : -1;
    } catch (...) {
        return -3;
    }
}
