#pragma once
#include "private.hpp"
#include <commctrl.h>
#include <algorithm>
#include <string>
#include <utility>
#include <vector>

namespace yassp {
// The owner is a native surface HWND, not a wxWindow. Forward only our
// owner-draw messages during the modal loop. USER32 still owns the menus,
// submenu arrows, hit testing, keyboard navigation and command dispatch.
class MenuSkin {
    struct Item {
        HMENU menu;
        UINT position, type;
        ULONG_PTR data;
        std::wstring label;
        int caption, width = 0, height = 0, top = 0, total = 0;

        const wchar_t* hint() const noexcept {
            return caption < static_cast<int>(label.size()) ? label.c_str() + caption + 1 : nullptr;
        }

        bool ownerDraw(bool enable) const noexcept {
            MENUITEMINFOW info{};
            info.cbSize = sizeof(info);
            info.fMask = MIIM_FTYPE | MIIM_DATA;
            info.fType = enable ? type | MFT_OWNERDRAW : type;
            info.dwItemData = enable ? reinterpret_cast<ULONG_PTR>(this) : data;
            return SetMenuItemInfoW(menu, position, TRUE, &info) != FALSE;
        }
    };

    const YasspWxMenuStyle* style = nullptr;
    std::vector<Item> items;
    std::wstring sidebarText;
    HFONT font = nullptr, sideFont = nullptr;
    HBITMAP check = nullptr;
    UINT dpi = 0;
    int gap = 0, checkWidth = 0, checkHeight = 0, sideWidth = 0, textHeight = 0;
    bool hasChecks = false;

    bool collect(wxMenu& menu) {
        const auto handle = reinterpret_cast<HMENU>(menu.GetHMenu());
        UINT pos = 0;
        // Keep each popup contiguous, including separators. Only change
        // fType and dwItemData, never the native string, state or ID.
        for (wxMenuItem* item : menu.GetMenuItems()) {
            MENUITEMINFOW info{};
            info.cbSize = sizeof(info);
            info.fMask = MIIM_FTYPE | MIIM_DATA | MIIM_STATE;
            if (!GetMenuItemInfoW(handle, pos, TRUE, &info)) return false;
            if (info.fState & MFS_CHECKED) hasChecks = true;
            auto label = item->GetItemLabel().ToStdWstring();
            const int caption = static_cast<int>(std::min(label.find(L'\t'), label.size()));
            items.push_back({handle, pos++, info.fType, info.dwItemData, std::move(label), caption});
        }
        for (wxMenuItem* item : menu.GetMenuItems()) {
            if (item->IsSubMenu() && !collect(*item->GetSubMenu())) return false;
        }
        return true;
    }

    int scale(int pixels) const noexcept { return MulDiv(pixels, dpi, 96); }

    bool measure(HDC dc) noexcept {
        TEXTMETRICW metrics{};
        if (!SelectObject(dc, font) || !GetTextMetricsW(dc, &metrics)) return false;
        textHeight = metrics.tmHeight;
        gap = scale(4);
        checkWidth = GetSystemMetricsForDpi(SM_CXMENUCHECK, dpi);
        checkHeight = GetSystemMetricsForDpi(SM_CYMENUCHECK, dpi);
        const int standard = GetSystemMetricsForDpi(SM_CYMENU, dpi);
        const int line = std::max(standard, textHeight + gap);
        if (style->sidebar_width) sideWidth = scale(style->sidebar_width);
        else if (style->sidebar.rgba) sideWidth = scale(style->sidebar.width);
        else if (sideFont) sideWidth = textHeight + gap;

        for (size_t first = 0; first < items.size();) {
            size_t end = first;
            int total = 0;
            do {
                auto& item = items[end++];
                item.top = total;
                item.height = item.type & MFT_SEPARATOR ? standard / 2 : line;
                total += item.height;
                if (item.type & MFT_SEPARATOR) continue;
                RECT text{};
                DrawTextW(dc, item.label.c_str(), item.caption, &text, DT_CALCRECT | DT_SINGLELINE);
                item.width = sideWidth + 2 * checkWidth + 4 * gap + text.right;
                if (const auto* hint = item.hint()) {
                    RECT key{};
                    DrawTextW(dc, hint, -1, &key, DT_CALCRECT | DT_SINGLELINE | DT_NOPREFIX);
                    item.width += key.right + 4 * gap;
                }
            } while (end < items.size() && items[end].menu == items[first].menu);
            // Both bitmap layers use the full menu origin, not the top of
            // the highlighted row. This also keeps the sidebar continuous.
            while (first < end) items[first++].total = total;
        }
        if (!hasChecks) return true;
        check = CreateBitmap(checkWidth, checkHeight, 1, 1, nullptr);
        RECT mark{0, 0, checkWidth, checkHeight};
        return check && SelectObject(dc, check) && DrawFrameControl(dc, &mark, DFC_MENU, DFCS_MENUCHECK);
    }

    bool prepare(HWND owner) noexcept {
        dpi = GetDpiForWindow(owner);
        NONCLIENTMETRICSW metrics{};
        metrics.cbSize = sizeof(metrics);
        if (!dpi || !SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0, dpi)) return false;
        auto& face = metrics.lfMenuFont;
        if (style->font_height) face.lfHeight = -scale(style->font_height);
        if (style->font_name) {
            WCHAR name[LF_FACESIZE];
            const int length = MultiByteToWideChar(CP_UTF8, 0, style->font_name, -1, name, LF_FACESIZE);
            if (length) {
                std::copy_n(name, length, face.lfFaceName);
                face.lfCharSet = DEFAULT_CHARSET;
            }
        }
        font = CreateFontIndirectW(&face);
        if (!font) return false;
        if (!sidebarText.empty()) {
            face.lfEscapement = face.lfOrientation = 900;
            sideFont = CreateFontIndirectW(&face);
            if (!sideFont) return false;
        }
        HDC dc = CreateCompatibleDC(nullptr);
        if (!dc) return false;
        const bool ok = measure(dc);
        DeleteDC(dc);
        return ok;
    }

    static COLORREF color(int32_t rgb, COLORREF fallback) noexcept {
        return rgb < 0 ? fallback : RGB(rgb >> 16, rgb >> 8, rgb);
    }

    static HBRUSH brush(HDC dc, COLORREF value) noexcept {
        SetDCBrushColor(dc, value);
        return reinterpret_cast<HBRUSH>(GetStockObject(DC_BRUSH));
    }

    static int sample(int pos, int span, int pixels, bool repeat) noexcept {
        if (repeat) {
            pos %= span;
            if (pos < 0) pos += span;
        } else if (pos < 0 || pos >= span) return -1;
        return static_cast<int>(static_cast<int64_t>(pos) * pixels / span);
    }

    static RGBQUAD pixel(const uint8_t* p, COLORREF base) noexcept {
        if (p[3] == 255) return {p[2], p[1], p[0], 0};
        const auto blend = [a = p[3]](int src, int dst) {
            return static_cast<BYTE>((src * a + dst * (255 - a) + 127) / 255);
        };
        return {blend(p[2], GetBValue(base)), blend(p[1], GetGValue(base)), blend(p[0], GetRValue(base)), 0};
    }

    struct Tile {
        const YasspWxMenuLayer& layer;
        int w, h, left, top;

        Tile(const MenuSkin& skin, const YasspWxMenuLayer& image, int width, int total)
            : layer(image), w(std::max(1, skin.scale(image.width))), h(std::max(1, skin.scale(image.height))),
              left((width - w) * image.horizontal / 2), top(image.bottom ? total - h : 0) {}

        int column(int x) const noexcept { return sample(x - left, w, layer.width, layer.repeat_x); }
        int row(int y) const noexcept { return sample(y - top, h, layer.height, layer.repeat_y); }
        const uint8_t* at(int x, int y) const noexcept {
            return layer.rgba + (static_cast<size_t>(y) * layer.width + x) * 4;
        }
    };

    void paint(HDC dc, RECT rect, const Item& item, const YasspWxMenuLayer& layer, COLORREF fallback) const noexcept {
        const auto fill = color(layer.color, fallback);
        if (!layer.rgba) {
            FillRect(dc, &rect, brush(dc, fill));
            return;
        }
        const int width = rect.right - rect.left, height = rect.bottom - rect.top;
        const Tile image(*this, layer, width, item.total);
        const Tile background(*this, style->background, width, item.total);
        const bool overlay = &layer == &style->foreground;
        const auto native = GetSysColor(COLOR_MENU);
        const auto base = overlay && !background.layer.rgba ? color(background.layer.color, native) : native;
        const RGBQUAD edge{GetBValue(fill), GetGValue(fill), GetRValue(fill), 0};
        // Composite just the requested strip. Bounded tiles avoid allocating
        // another copy of each bitmap or issuing a blit for every 1px repeat.
        constexpr int cols = 128, lines = 16;
        RGBQUAD bits[cols * lines];
        BITMAPINFO dib{};
        dib.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        dib.bmiHeader.biPlanes = 1;
        dib.bmiHeader.biBitCount = 32;
        for (int x = 0; x < width; x += cols) {
            const int nx = std::min(cols, width - x);
            int sx[cols];
            for (int i = 0; i < nx; ++i) sx[i] = image.column(x + i);
            for (int y = 0; y < height; y += lines) {
                const int ny = std::min(lines, height - y);
                for (int j = 0; j < ny; ++j) {
                    const int sy = image.row(item.top + y + j);
                    for (int i = 0; i < nx; ++i) {
                        auto& dest = bits[j * nx + i];
                        if (sy < 0 || sx[i] < 0) {
                            dest = edge;
                            continue;
                        }
                        const auto* p = image.at(sx[i], sy);
                        COLORREF under = base;
                        // The corner fill is only for uncovered areas. Blend a
                        // translucent highlight over the corresponding artwork.
                        if (overlay && p[3] != 255 && background.layer.rgba) {
                            const int bx = background.column(x + i);
                            const int by = background.row(item.top + y + j);
                            if (bx < 0 || by < 0) under = color(background.layer.color, native);
                            else {
                                const auto bg = pixel(background.at(bx, by), native);
                                under = RGB(bg.rgbRed, bg.rgbGreen, bg.rgbBlue);
                            }
                        }
                        dest = pixel(p, under);
                    }
                }
                dib.bmiHeader.biWidth = nx;
                dib.bmiHeader.biHeight = -ny;
                SetDIBitsToDevice(dc, rect.left + x, rect.top + y, nx, ny, 0, 0, 0, ny, bits, &dib, DIB_RGB_COLORS);
            }
        }
    }

    void draw(const Item& item, const DRAWITEMSTRUCT& draw) const noexcept {
        const HDC dc = draw.hDC;
        const int saved = SaveDC(dc);
        if (!saved) return;
        RECT body = draw.rcItem;
        IntersectClipRect(dc, body.left, body.top, body.right, body.bottom);
        RECT frame{body.left, body.top - item.top, body.right, body.top - item.top + item.total};
        const COLORREF highlight = color(style->foreground.color, GetSysColor(COLOR_HIGHLIGHT));
        const COLORREF hotText = color(style->foreground.text_color, GetSysColor(COLOR_HIGHLIGHTTEXT));
        SetBkMode(dc, TRANSPARENT);
        if (sideWidth) {
            RECT side = body;
            body.left += sideWidth;
            side.right = body.left;
            paint(dc, side, item, style->sidebar, color(style->sidebar.color, highlight));
            if (sideFont) {
                SelectObject(dc, sideFont);
                SetTextColor(dc, color(style->sidebar.text_color, hotText));
                ExtTextOutW(dc, side.left + (sideWidth - textHeight) / 2, frame.bottom - gap,
                            ETO_CLIPPED, &side, sidebarText.c_str(), static_cast<UINT>(sidebarText.size()), nullptr);
            }
        }
        const bool selected = draw.itemState & ODS_SELECTED;
        const auto& layer = selected ? style->foreground : style->background;
        paint(dc, body, item, layer, selected ? highlight : GetSysColor(COLOR_MENU));
        const int middle = (body.top + body.bottom) / 2;
        if (item.type & MFT_SEPARATOR) {
            RECT line{body.left + gap, middle, body.right - gap, middle + 1};
            FillRect(dc, &line, brush(dc, color(style->separator_color, GetSysColor(COLOR_3DSHADOW))));
        } else {
            COLORREF text = selected ? hotText : color(layer.text_color, GetSysColor(COLOR_MENUTEXT));
            if (draw.itemState & (ODS_DISABLED | ODS_GRAYED)) text = color(style->disabled_color, GetSysColor(COLOR_GRAYTEXT));
            if (draw.itemState & ODS_CHECKED) {
                // USER32's monochrome check mask: keep white pixels, paint
                // black pixels with the current text colour (DSTCOPY/PATCOPY).
                SelectObject(dc, brush(dc, text));
                MaskBlt(dc, body.left + gap, middle - checkHeight / 2, checkWidth, checkHeight,
                        nullptr, 0, 0, check, 0, 0, MAKEROP4(0x00AA0029, PATCOPY));
            }
            RECT label = body;
            label.left += checkWidth + 2 * gap;
            label.right -= checkWidth + 2 * gap;
            SelectObject(dc, font);
            SetTextColor(dc, text);
            const UINT format = DT_SINGLELINE | DT_VCENTER;
            DrawTextW(dc, item.label.c_str(), item.caption, &label, format | (draw.itemState & ODS_NOACCEL ? DT_HIDEPREFIX : 0));
            if (const auto* hint = item.hint()) DrawTextW(dc, hint, -1, &label, format | DT_RIGHT | DT_NOPREFIX);
            if ((draw.itemState & (ODS_FOCUS | ODS_NOFOCUSRECT)) == ODS_FOCUS) DrawFocusRect(dc, &body);
        }
        if (style->frame_color >= 0) FrameRect(dc, &frame, brush(dc, color(style->frame_color, 0)));
        RestoreDC(dc, saved);
    }

    // WM_MENUCHAR is the owner-draw mnemonic fallback. Let USER32 execute
    // the command or select the next match for a duplicate mnemonic.
    LRESULT mnemonic(HMENU menu, wchar_t key) const noexcept {
        int first = -1, next = -1, current = -1, count = 0;
        for (const auto& item : items) {
            if (item.menu != menu) continue;
            const UINT state = GetMenuState(menu, item.position, MF_BYPOSITION);
            if (state & MF_HILITE) current = item.position;
            if (state & (MF_DISABLED | MF_GRAYED | MF_SEPARATOR)) continue;
            for (int i = 0; i + 1 < item.caption; ++i) {
                if (item.label[i] != L'&' || item.label[++i] == L'&') continue;
                if (CompareStringOrdinal(&item.label[i], 1, &key, 1, TRUE) == CSTR_EQUAL) {
                    if (count == 0) first = item.position;
                    ++count;
                    if (current >= 0 && static_cast<int>(item.position) > current && next < 0) next = item.position;
                }
                break;
            }
        }
        return count ? MAKELRESULT(next < 0 ? first : next, count == 1 ? MNC_EXECUTE : MNC_SELECT) : 0;
    }

    const Item* lookup(ULONG_PTR data) const noexcept {
        const auto offset = data - reinterpret_cast<ULONG_PTR>(items.data());
        if (offset >= items.size() * sizeof(Item) || offset % sizeof(Item)) return nullptr;
        return &items[offset / sizeof(Item)];
    }

    static LRESULT CALLBACK dispatch(HWND owner, UINT msg, WPARAM w, LPARAM l, UINT_PTR id, DWORD_PTR) noexcept {
        const auto& skin = *reinterpret_cast<const MenuSkin*>(id);
        if (msg == WM_MEASUREITEM) {
            auto& m = *reinterpret_cast<MEASUREITEMSTRUCT*>(l);
            if (m.CtlType == ODT_MENU) {
                if (const auto* item = skin.lookup(m.itemData)) {
                    m.itemWidth = item->width;
                    m.itemHeight = item->height;
                    return TRUE;
                }
            }
        } else if (msg == WM_DRAWITEM) {
            const auto& d = *reinterpret_cast<const DRAWITEMSTRUCT*>(l);
            if (d.CtlType == ODT_MENU) {
                if (const auto* item = skin.lookup(d.itemData)) {
                    skin.draw(*item, d);
                    return TRUE;
                }
            }
        } else if (msg == WM_MENUCHAR) {
            if (auto result = skin.mnemonic(reinterpret_cast<HMENU>(l), LOWORD(w))) return result;
        }
        return DefSubclassProc(owner, msg, w, l);
    }

public:
    MenuSkin() = default;
    MenuSkin(const MenuSkin&) = delete;
    MenuSkin& operator=(const MenuSkin&) = delete;
    ~MenuSkin() {
        if (check) DeleteObject(check);
        if (sideFont) DeleteObject(sideFont);
        if (font) DeleteObject(font);
    }

    void apply(wxMenu& menu, const YasspWxMenuStyle& skin) {
        if (!collect(menu)) return;
        if (!skin.sidebar.rgba && skin.sidebar_text) sidebarText = wxString::FromUTF8(skin.sidebar_text).ToStdWstring();
        style = &skin;
    }

    int track(HWND owner, UINT flags, POINT point, HMENU handle) noexcept {
        const auto id = reinterpret_cast<UINT_PTR>(this);
        if (style && prepare(owner) && SetWindowSubclass(owner, dispatch, id, 0)) {
            size_t installed = 0;
            while (installed < items.size() && items[installed].ownerDraw(true)) ++installed;
            const bool ready = installed == items.size();
            const int result = ready ? TrackPopupMenuEx(handle, flags, point.x, point.y, owner, nullptr) : 0;
            while (installed) items[--installed].ownerDraw(false);
            RemoveWindowSubclass(owner, dispatch, id);
            if (ready) return result;
        }
        return TrackPopupMenuEx(handle, flags, point.x, point.y, owner, nullptr);
    }
};
} // namespace yassp
