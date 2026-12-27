#pragma once
#include "private.hpp"
#include <gtk/gtk.h>

namespace yassp {
// Keep GTK's own menu, items, labels, indicators and input handling. Only
// bitmaps and the optional left gutter need drawing outside the GTK theme.
class MenuSkin {
    const YasspWxMenuStyle* style = nullptr;
    GtkCssProvider* css = nullptr;
    PangoAttrList* font = nullptr;
    PangoLayout* title = nullptr;
    int sidebarWidth = 0, titleHeight = 0, frame = 0;
    GObject* lifetime = nullptr;

    struct Image {
        cairo_surface_t* surface = nullptr;

        ~Image() {
            if (surface) cairo_surface_destroy(surface);
        }

        void load(const YasspWxMenuLayer& layer) {
            if (!layer.rgba) return;
            // Convert straight RGBA once per popup, not on each mouse move.
            auto* pixbuf = gdk_pixbuf_new_from_data(layer.rgba, GDK_COLORSPACE_RGB, TRUE, 8,
                layer.width, layer.height, layer.width * 4, nullptr, nullptr);
            surface = gdk_cairo_surface_create_from_pixbuf(pixbuf, 1, nullptr);
            g_object_unref(pixbuf);
        }

        void paint(cairo_t* cr, const YasspWxMenuLayer& layer, int width, int height) const {
            const int w = layer.width, h = layer.height;
            const int x = (width - w) * layer.horizontal / 2;
            const int y = layer.bottom ? height - h : 0;
            const int left = layer.repeat_x ? 0 : x, top = layer.repeat_y ? 0 : y;
            const int span = layer.repeat_x ? width : w, rows = layer.repeat_y ? height : h;

            cairo_rectangle(cr, 0, 0, width, height);
            cairo_clip(cr);
            // The loader supplies the exposed corner color. Fill only outside
            // the bitmap, so its own alpha isn't composited over that color.
            if (span < width || rows < height) {
                cairo_rectangle(cr, 0, 0, width, height);
                cairo_rectangle(cr, left, top, span, rows);
                cairo_set_fill_rule(cr, CAIRO_FILL_RULE_EVEN_ODD);
                color(cr, layer.color, wxSYS_COLOUR_HIGHLIGHT);
                cairo_fill(cr);
            }
            // Cairo repeats in both directions. Bound the fill to one tile
            // on each non-repeated axis, preserving the aligned tile origin.
            cairo_set_source_surface(cr, surface, x, y);
            cairo_pattern_set_extend(cairo_get_source(cr), CAIRO_EXTEND_REPEAT);
            cairo_pattern_set_filter(cairo_get_source(cr), CAIRO_FILTER_NEAREST);
            cairo_rectangle(cr, left, top, span, rows);
            cairo_fill(cr);
        }
    } background, foreground, sidebar;

    static void color(cairo_t* cr, int value, wxSystemColour fallback) {
        if (value < 0) {
            const auto c = wxSystemSettings::GetColour(fallback);
            value = (c.Red() << 16) | (c.Green() << 8) | c.Blue();
        }
        cairo_set_source_rgb(cr, (value >> 16) / 255., ((value >> 8) & 255) / 255., (value & 255) / 255.);
    }

    void paintSidebar(cairo_t* cr, int height) const {
        if (sidebar.surface) {
            sidebar.paint(cr, style->sidebar, sidebarWidth, height);
            return;
        }
        cairo_rectangle(cr, 0, 0, sidebarWidth, height);
        cairo_clip(cr);
        color(cr, style->sidebar.color, wxSYS_COLOUR_HIGHLIGHT);
        cairo_paint(cr);
        if (title) {
            color(cr, style->sidebar.text_color, wxSYS_COLOUR_HIGHLIGHTTEXT);
            cairo_translate(cr, (sidebarWidth - titleHeight) / 2, height);
            cairo_rotate(cr, -G_PI_2);
            pango_cairo_show_layout(cr, title);
        }
    }

    static gboolean draw(GtkWidget* widget, cairo_t* cr, gpointer data) {
        auto& skin = *static_cast<MenuSkin*>(data);
        const bool item = GTK_IS_MENU_ITEM(widget);
        GtkWidget* menu = item ? gtk_widget_get_parent(widget) : widget;
        if (item) {
            if (!(gtk_widget_get_state_flags(widget) & GTK_STATE_FLAG_PRELIGHT) ||
                !gtk_widget_is_sensitive(widget)) return FALSE;
            // The highlight is a slice of a menu-sized image, not a new
            // image starting at every row. Account for GTK's scroll window.
            int x, y;
            if (!gtk_widget_translate_coordinates(widget, menu, 0, 0, &x, &y)) return FALSE;
            cairo_rectangle(cr, 0, 0, gtk_widget_get_allocated_width(widget), gtk_widget_get_allocated_height(widget));
            cairo_clip(cr);
            cairo_translate(cr, -x, -y);
        }
        const int width = gtk_widget_get_allocated_width(menu) - 2 * skin.frame - skin.sidebarWidth;
        const int height = gtk_widget_get_allocated_height(menu) - 2 * skin.frame;
        cairo_translate(cr, skin.frame, skin.frame);
        if (!item && skin.sidebarWidth) {
            cairo_save(cr);
            skin.paintSidebar(cr, height);
            cairo_restore(cr);
        }
        cairo_translate(cr, skin.sidebarWidth, 0);
        if (item) skin.foreground.paint(cr, skin.style->foreground, width, height);
        else if (skin.background.surface) skin.background.paint(cr, skin.style->background, width, height);
        return FALSE;
    }

    void decorate(GtkWidget* widget, bool after) {
        // A native reference may outlive the wx menu. Invalidate all its
        // closures before releasing the per-popup images and borrowed style.
        if (!lifetime) lifetime = G_OBJECT(g_object_new(G_TYPE_OBJECT, nullptr));
        auto* closure = g_cclosure_new(G_CALLBACK(draw), this, nullptr);
        g_object_watch_closure(lifetime, closure);
        g_signal_connect_closure(widget, "draw", closure, after);
    }

    static void install(GtkWidget* widget, gpointer data) {
        auto& skin = *static_cast<MenuSkin*>(data);
        gtk_style_context_add_provider(gtk_widget_get_style_context(widget),
            GTK_STYLE_PROVIDER(skin.css), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
        if (GTK_IS_MENU(widget)) {
            // A sidebar alone goes on top of the native menu background.
            if (skin.background.surface || skin.sidebarWidth) skin.decorate(widget, !skin.background.surface);
        } else if (GTK_IS_MENU_ITEM(widget)) {
            if (skin.foreground.surface && !GTK_IS_SEPARATOR_MENU_ITEM(widget)) skin.decorate(widget, false);
            if (auto* sub = gtk_menu_item_get_submenu(GTK_MENU_ITEM(widget))) install(sub, data);
        } else if (GTK_IS_LABEL(widget) && skin.font) {
            gtk_label_set_attributes(GTK_LABEL(widget), skin.font);
        }
        if (GTK_IS_CONTAINER(widget)) gtk_container_foreach(GTK_CONTAINER(widget), install, data);
    }

    static void fill(GString* rules, const YasspWxMenuLayer& layer) {
        if (layer.rgba) g_string_append(rules, "background: transparent;");
        else if (layer.color >= 0) g_string_append_printf(rules, "background: #%06x;", unsigned(layer.color));
    }

    static void text(GString* rules, const char* state, int value) {
        if (value >= 0) g_string_append_printf(rules,
            "menuitem%s, menuitem%s > label { color: #%06x; text-shadow: none; }", state, state, unsigned(value));
    }

public:
    MenuSkin() = default;
    MenuSkin(const MenuSkin&) = delete;
    MenuSkin& operator=(const MenuSkin&) = delete;
    ~MenuSkin() {
        if (lifetime) g_object_unref(lifetime);
        if (title) g_object_unref(title);
        if (font) pango_attr_list_unref(font);
        if (css) g_object_unref(css);
    }

    void apply(wxMenu& menu, const YasspWxMenuStyle& s) {
        style = &s;
        background.load(s.background);
        foreground.load(s.foreground);
        sidebar.load(s.sidebar);
        // Font names and sidebar captions are plain Pango data, never CSS or markup.
        if (s.font_name || s.font_height) {
            font = pango_attr_list_new();
            if (s.font_name) pango_attr_list_insert(font, pango_attr_family_new(s.font_name));
            if (s.font_height) pango_attr_list_insert(font, pango_attr_size_new_absolute(s.font_height * PANGO_SCALE));
        }
        if (!sidebar.surface && s.sidebar_text) {
            title = gtk_widget_create_pango_layout(menu.m_menu, s.sidebar_text);
            pango_layout_set_attributes(title, font);
            pango_layout_get_pixel_size(title, nullptr, &titleHeight);
        }
        sidebarWidth = s.sidebar_width ? s.sidebar_width : sidebar.surface ? int(s.sidebar.width) : titleHeight;
        frame = s.frame_color >= 0 ? 1 : 0;
        auto* rules = g_string_new("menu {");
        fill(rules, s.background);
        if (frame) g_string_append_printf(rules, "border: 1px solid #%06x; border-radius: 0;", unsigned(s.frame_color));
        if (sidebarWidth || frame) g_string_append_printf(rules, "padding: %dpx %dpx %dpx %dpx;",
            frame, frame, frame, frame + sidebarWidth);
        g_string_append(rules, "}");
        if (background.surface || s.background.color >= 0)
            g_string_append(rules, "menuitem:not(:hover), menuitem:disabled { background: transparent; }");
        if (foreground.surface || s.foreground.color >= 0) {
            g_string_append(rules, "menuitem:hover:not(:disabled) { box-shadow: none; transition: none;");
            fill(rules, s.foreground);
            g_string_append(rules, "}");
        }
        text(rules, ":not(:hover):not(:disabled)", s.background.text_color);
        text(rules, ":hover:not(:disabled)", s.foreground.text_color);
        text(rules, ":disabled", s.disabled_color);
        if (s.separator_color >= 0) g_string_append_printf(rules,
            "menu > separator { background: #%06x; border: none; min-height: 1px; }", unsigned(s.separator_color));
        css = gtk_css_provider_new();
        gtk_css_provider_load_from_data(css, rules->str, rules->len, nullptr);
        g_string_free(rules, TRUE);
        install(menu.m_menu, this);
    }
};
} // namespace yassp
