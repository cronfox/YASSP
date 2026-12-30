#pragma once
#include "bridge.h"
#include <wx/wx.h>
#ifdef __WXMSW__
#include <wx/msw/wrapwin.h>
#endif

namespace yassp {
#ifdef __WXMSW__
// Restore the host thread's DPI context on every return to Zig.
struct DialogDpi {
    DPI_AWARENESS_CONTEXT previous = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    ~DialogDpi() {
        if (previous) SetThreadDpiAwarenessContext(previous);
    }
};
#endif

extern YasspWxArtwork appIcons;
wxWindow *settingsParent() noexcept;
const YasspInspectorApi *inspector() noexcept;
const YasspMessengerApi *messengerApi() noexcept;
const YasspWxTrayApi *trayApi() noexcept;
void alert(const char *title, const char *message) noexcept;
int confirm(const YasspWxTerms *labels, const char *text, size_t length) noexcept;
int ghostTerms(const YasspWxTerms *labels, const char *text, size_t length, YasspWxPulse pulse) noexcept;
YasspWxReader *reader(const char *title, const YasspWxDocument *pages, size_t count, size_t selected,
                      const char *online, const char *close) noexcept;
int readerVisible(YasspWxReader *) noexcept;
void readerDestroy(YasspWxReader *) noexcept;
void bell() noexcept;
int prefix(const char *title, const char *heading, const char *cancel, const char *ok,
           const char *const *paths, size_t count, const char *global_label, int *global) noexcept;
int files(uintptr_t owner, int archive, const char *title, const char *filter, YasspWxPulse pulse,
          void *context, YasspWxPath receive) noexcept;
int addressBar(const YasspWxAddress *labels, YasspWxPulse pulse, void *context, YasspWxPath receive) noexcept;
int voice(const char *title, const char *heading, const char *cancel, const char *ok,
          YasspWxPulse pulse, void *context, YasspWxPath receive) noexcept;
int displayPrompt(uintptr_t owner, const char *title, size_t length, YasspLabel label,
                  int low, int high, int *percent, YasspWxPulse pulse) noexcept;
int runModal(wxDialog& dialog, YasspWxPulse pulse);
wxString saveFile(wxWindow *parent, const wxString& title, const wxString& initial,
                  const wxString& filter, YasspWxPulse pulse);
YasspWxMenu *menu(uintptr_t parent, int x, int y, const YasspWxMenuRow *rows,
                  size_t count, YasspWxPulse pulse, const YasspWxMenuStyle *style,
                  YasspThumbnails thumbnails) noexcept;
int menuResult(YasspWxMenu *popup) noexcept;
void menuDestroy(YasspWxMenu *popup) noexcept;
} // namespace yassp
