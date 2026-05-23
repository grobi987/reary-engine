/*
 * Copyright © 2017 Software Freedom Conservancy Inc.
 * Copyright © 2021 Michael Gratton <mike@vee.net>
 * Copyright © 2022 Cédric Bellegarde <cedric.bellegarde@adishatz.org>
 *
 * This software is licensed under the GNU Lesser General Public License
 * (version 2.1 or later). See the COPYING file in this distribution.
 */


/**
 * The conversation list headerbar.
 *
 * @see Application.MainWindow
 */
[GtkTemplate (ui = "/org/gnome/Geary/components-headerbar-conversation-list.ui")]
public class Components.ConversationListHeaderBar : Hdy.HeaderBar {

    public string account { get; set; }
    public string folder { get; set; }
    public bool search_open { get; set; default = false; }
    public bool selection_open { get; set; default = false; }
    public bool filter_unread { get; set; default = false; }
    public bool filter_flagged { get; set; default = false; }

    [GtkChild] private unowned Gtk.ToggleButton search_button;
    [GtkChild] private unowned Gtk.ToggleButton selection_button;
    [GtkChild] public unowned Gtk.Button back_button;
    [GtkChild] private unowned Gtk.MenuButton filter_button;
    [GtkChild] private unowned Gtk.Label filter_button_label;

    private Gtk.CheckButton filter_unread_check;
    private Gtk.CheckButton filter_flagged_check;


    construct {
        // Build the filter popover programmatically (GTK3 MenuButton popover
        // cannot be specified as an internal-child in UI XML).
        var popover = new Gtk.Popover(this.filter_button);
        var box = new Gtk.Box(Gtk.Orientation.VERTICAL, 6);
        box.margin = 12;
        this.filter_unread_check = new Gtk.CheckButton.with_label("Nur ungelesene");
        this.filter_flagged_check = new Gtk.CheckButton.with_label("Nur mit Stern");
        box.add(this.filter_unread_check);
        box.add(this.filter_flagged_check);
        box.show_all();
        popover.add(box);
        this.filter_button.popover = popover;

        this.bind_property("account", this, "title", BindingFlags.SYNC_CREATE);
        this.bind_property("folder", this, "subtitle", BindingFlags.SYNC_CREATE);

        this.bind_property(
            "search-open",
            this.search_button, "active",
            SYNC_CREATE | BIDIRECTIONAL
        );
        this.bind_property(
            "selection-open",
            this.selection_button, "active",
            SYNC_CREATE | BIDIRECTIONAL
        );

        this.bind_property(
            "filter-unread",
            this.filter_unread_check, "active",
            SYNC_CREATE | BIDIRECTIONAL
        );
        this.bind_property(
            "filter-flagged",
            this.filter_flagged_check, "active",
            SYNC_CREATE | BIDIRECTIONAL
        );

        this.notify["filter-unread"].connect(update_filter_indicator);
        this.notify["filter-flagged"].connect(update_filter_indicator);
        update_filter_indicator();
    }

    private void update_filter_indicator() {
        bool active = this.filter_unread || this.filter_flagged;
        var ctx = this.filter_button.get_style_context();
        if (active) {
            ctx.add_class("suggested-action");
            // Indicate which filters are on, e.g. "Filter ●●"
            string mark = "";
            if (this.filter_unread) mark += "●";
            if (this.filter_flagged) mark += "★";
            this.filter_button_label.set_text("Filter " + mark);
        } else {
            ctx.remove_class("suggested-action");
            this.filter_button_label.set_text("Filter");
        }
    }
}
