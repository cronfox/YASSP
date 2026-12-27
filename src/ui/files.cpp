#include "private.hpp"

#include <wx/dirdlg.h>
#include <wx/filedlg.h>
#include <wx/filefn.h>
#include <wx/filename.h>
#include <wx/timer.h>
#ifdef __WXMSW__
#include <wx/nativewin.h>
#include <cwchar>
#include <optional>
#include <string>
#else
#include <gtk/gtk.h>
#endif

namespace yassp {
namespace {

// GTK3 globs are case sensitive and don't support character classes. Keep
// ordinary glob patterns so GtkFileChooserNative can pass them to the portal.
template<size_t N>
void addExtension(wxString& wildcard, const char (&extension)[N]) {
#ifdef __WXGTK__
    constexpr unsigned variants = 1u << (N - 1);
#else
    constexpr unsigned variants = 1;
#endif
    for (unsigned mask = 0; mask < variants; ++mask) {
        if (wildcard.Last() != '|') wildcard += ';';
        wildcard += "*.";
        for (size_t i = 0; i < N - 1; ++i) {
            const char c = extension[i];
            wildcard += static_cast<char>((mask & (1u << i)) ? c - 'a' + 'A' : c);
        }
    }
}

wxString fileFilter(const char *label, bool archive) {
    wxString wildcard = wxString::FromUTF8(label);
    // wx has no escape for the filter separator. Render that glyph as a
    // fullwidth bar, leaving the title and all other punctuation untouched.
    wildcard.Replace("|", wxS("\uFF5C"));
    wildcard += '|';
    if (archive) {
        addExtension(wildcard, "nar");
        addExtension(wildcard, "zip");
    } else {
        addExtension(wildcard, "lang");
    }
    return wildcard;
}

#ifdef __WXMSW__
// Borrow the HWND for modal ownership only. Keep the resident's original
// procedure in charge of every message (including deferred WM_CLOSE) and
// bypass wxNativeContainerWindow's delete-this handling of WM_DESTROY.
class ResidentOwner final : public wxNativeContainerWindow {
    WXLRESULT MSWWindowProc(WXUINT msg, WXWPARAM wp, WXLPARAM lp) override {
        return MSWDefWindowProc(msg, wp, lp);
    }
};

// wxMSW doesn't retain the IFileDialog HWND during ShowModal(). Identify the
// new common dialog on this thread by exact owner and title, never just by
// active window. Reject an ambiguous pre-existing match before showing it.
struct NativePicker {
    HWND owner;
    const wxString title;
    std::wstring caption;
    HWND match = nullptr;

    explicit NativePicker(wxFileDialog& dialog)
        : owner(dialog.GetParent() ? reinterpret_cast<HWND>(dialog.GetParent()->GetHandle()) : nullptr),
          title(dialog.GetMessage()), caption(title.length() + 2, L'\0') {}

    static BOOL CALLBACK findDialog(HWND window, LPARAM context) {
        auto& self = *reinterpret_cast<NativePicker *>(context);
        if (GetClassLongW(window, GCW_ATOM) != 32770 || GetWindow(window, GW_OWNER) != self.owner)
            return TRUE;
        if (GetWindowTextW(window, self.caption.data(), static_cast<int>(self.caption.size())) &&
            std::wcscmp(self.caption.c_str(), self.title.wc_str()) == 0) {
            self.match = window;
            return FALSE;
        }
        return TRUE;
    }

    HWND find() {
        match = nullptr;
        EnumThreadWindows(GetCurrentThreadId(), findDialog, reinterpret_cast<LPARAM>(this));
        return match;
    }

    static BOOL CALLBACK closeLayer(HWND window, LPARAM picker) {
        if (!IsWindowEnabled(window) || !IsWindowVisible(window) || GetClassLongW(window, GCW_ATOM) != 32770)
            return TRUE;
        HWND layer = window;
        while (layer != reinterpret_cast<HWND>(picker)) {
            layer = GetWindow(layer, GW_OWNER);
            if (!layer || IsWindowEnabled(layer) || GetWindowThreadProcessId(layer, nullptr) != GetCurrentThreadId())
                return TRUE;
        }
        PostMessageW(window, WM_CANCELMODE, 0, 0);
        PostMessageW(window, WM_CLOSE, 0, 0);
        return FALSE;
    }

    void dismiss() {
        // A validation prompt disables the picker. Close one enabled layer
        // per tick, then the picker itself when it becomes enabled again.
        if (HWND picker = find())
            EnumThreadWindows(GetCurrentThreadId(), closeLayer, reinterpret_cast<LPARAM>(picker));
    }
};
#else
// wxGTK 3.4 constructs both its own dialog and GtkFileChooserNative's private
// fallback during Create(). GetHandle() only exposes the former. Capture just
// the choosers created in that interval, not other windows in the process.
class PickerWindows {
public:
    ~PickerWindows() { g_list_free(windows); }

    void capture() {
        GList *before = windows;
        windows = gtk_window_list_toplevels();
        for (GList *item = windows, *next; item; item = next) {
            next = item->next;
            if (!GTK_IS_FILE_CHOOSER_DIALOG(item->data) || g_list_find(before, item->data))
                windows = g_list_delete_link(windows, item);
        }
        g_list_free(before);
    }

    void dismiss(wxFileDialog& dialog) {
        // File validation may itself be in gtk_dialog_run(). End only the
        // deepest modal child; the timer will revisit its parent next tick.
        GtkDialog *child = nullptr;
        int deepest = 0;
        GList *all = gtk_window_list_toplevels();
        for (GList *item = all; item; item = item->next) {
            auto *window = GTK_WINDOW(item->data);
            if (!GTK_IS_DIALOG(window) || !gtk_window_get_modal(window) ||
                !gtk_widget_get_visible(GTK_WIDGET(window))) continue;
            int depth = 0;
            for (auto *parent = gtk_window_get_transient_for(window); parent;
                 parent = gtk_window_get_transient_for(parent)) {
                ++depth;
                if (depth > deepest && g_list_find(windows, parent)) {
                    child = GTK_DIALOG(window);
                    deepest = depth;
                    break;
                }
            }
        }
        g_list_free(all);
        if (child)
            gtk_dialog_response(child, GTK_RESPONSE_CANCEL);
        else
            dialog.EndModal(wxID_CANCEL);
    }

private:
    GList *windows = gtk_window_list_toplevels();
};
#endif

// Scope the supervisor pulse strictly to ShowModal. It may itself dispatch
// messages, so cancellation must win even if the dialog accepted meanwhile.
class ModalTimer : public wxTimer {
public:
    ModalTimer(wxDialog& dialog, YasspWxPulse pulse) : dialog(dialog), pulse(pulse) {}

    int run() {
        if (pulse.stop && !Start(60)) return wxID_NONE;
        const int result = dialog.ShowModal();
        Stop();
        return cancelled ? wxID_CANCEL : result;
    }

private:
    virtual void dismiss() {
        if (dialog.IsModal()) dialog.EndModal(wxID_CANCEL);
#if defined(__WXGTK3__) && wxCHECK_VERSION(3, 3, 0)
        // GtkFileChooserNative runs its own loop, not wxDialog's modal
        // loop. wxDirDialog::EndModal also dismisses that native picker.
        else if (wxDynamicCast(&dialog, wxDirDialog)) dialog.EndModal(wxID_CANCEL);
#endif
    }

    void Notify() override {
        if (busy) return;
        busy = true;
        if (!cancelled) cancelled = pulse.stop(pulse.context) != 0;
        if (cancelled) dismiss();
        busy = false;
    }

    wxDialog& dialog;
    YasspWxPulse pulse;
    bool busy = false;
    bool cancelled = false;
};

class PickerTimer final : public ModalTimer {
public:
    PickerTimer(wxFileDialog& picker, YasspWxPulse pulse) : ModalTimer(picker, pulse), picker(picker) {}

    int run() {
#ifdef __WXMSW__
        native.emplace(picker);
        if (native->find()) return -1;
#else
        windows.capture();
#endif
        const int result = ModalTimer::run();
        if (result == wxID_CANCEL) return 0;
        return result == wxID_OK ? 1 : -1;
    }

private:
    void dismiss() override {
#ifdef __WXMSW__
        native->dismiss();
#else
        windows.dismiss(picker);
#endif
    }

    wxFileDialog& picker;
#ifdef __WXMSW__
    std::optional<NativePicker> native;
#else
    PickerWindows windows;
#endif
};

} // namespace

int runModal(wxDialog& dialog, YasspWxPulse pulse) {
    return ModalTimer(dialog, pulse).run();
}

wxString saveFile(wxWindow *parent, const wxString& title, const wxString& initial,
                  const wxString& filter, YasspWxPulse pulse) {
    wxFileName file(initial);
    wxFileDialog dialog;
    PickerTimer timer(dialog, pulse); // Snapshot GTK windows before Create().
    if (!dialog.Create(parent, title, file.GetPath(), file.GetFullName(), filter,
                       wxFD_SAVE | wxFD_OVERWRITE_PROMPT) || timer.run() != 1) return {};
    return dialog.GetPath();
}

int files(uintptr_t owner, int archive, const char *title, const char *filter, YasspWxPulse pulse,
          void *context, YasspWxPath receive) noexcept {
    try {
        wxWindow *parent = archive ? nullptr : settingsParent();
#ifdef __WXMSW__
        DialogDpi dpi;
        std::optional<ResidentOwner> resident;
        if (owner) {
            HWND hwnd = reinterpret_cast<HWND>(owner);
            if (GetWindowThreadProcessId(hwnd, nullptr) != GetCurrentThreadId() ||
                !resident.emplace().Create(hwnd)) return -1;
            parent = &*resident;
        }
#else
        wxUnusedVar(owner);
#endif
        wxFileDialog dialog;
        PickerTimer timer(dialog, pulse);
        long style = wxFD_OPEN | wxFD_FILE_MUST_EXIST;
        if (archive) style |= wxFD_MULTIPLE;
        if (!parent) style |= wxDIALOG_NO_PARENT;
        if (!dialog.Create(parent, wxString::FromUTF8(title), wxEmptyString, wxEmptyString,
                           fileFilter(filter, archive), style)) return -1;

        const int result = timer.run();
        if (result != 1) return result;
        wxArrayString paths;
        dialog.GetPaths(paths);
        for (const auto& path : paths) {
            // GtkFileChooserNative accepts typed names in existing folders
            // even when the requested file itself does not exist.
            if (!wxFileExists(path)) continue;
            const auto bytes = path.utf8_str();
            if (bytes.length() && !receive(context, bytes.data(), bytes.length())) return -1;
        }
        return 1;
    } catch (...) {
        return -1;
    }
}
} // namespace yassp
