#!/usr/bin/env python3
"""capi: a single-window desktop shell for https://capi.intra.marcpartensky.com.

GTK3 + WebKitGTK 4.1 (the system web engine, already in the laptop closure:
no bundled Chromium like Electron, no Rust compile like Tauri). One window,
back/forward/reload, internal tabs for popups and for the doors capi opens
with window.open. Only a navigation that really leaves the tailnet (a link
to the public web) is handed to the system browser.

Usage: capi [URL]     (default: https://capi.intra.marcpartensky.com/)
       CAPI_URL overrides the default URL. CAPI_DEBUG=1 enables WebKit extras.
"""

import os
import sys
from urllib.parse import urlparse

import gi

gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
gi.require_version("WebKit2", "4.1")
from gi.repository import Gdk, Gio, Gtk, WebKit2  # noqa: E402

APP_ID = "com.marcpartensky.capi"
DEFAULT_URL = os.environ.get("CAPI_URL", "https://capi.intra.marcpartensky.com/")
INTERNAL_HOSTS = {"capi.intra.marcpartensky.com"}


def is_internal(uri: str) -> bool:
    """Inside the window: the capi origin and every *.intra door it opens."""
    parsed = urlparse(uri)
    if parsed.scheme in ("about", "data", "blob"):
        return True
    host = parsed.hostname or ""
    return host in INTERNAL_HOSTS or host.endswith(".intra.marcpartensky.com")


def open_external(uri: str) -> None:
    Gio.AppInfo.launch_default_for_uri(uri, None)


class CapiWindow(Gtk.Window):
    def __init__(self, app: Gtk.Application, initial_url: str) -> None:
        super().__init__(application=app, title="capi")
        self.set_role(APP_ID)
        self.set_default_size(1280, 800)
        self.set_icon_name("capi")

        header = Gtk.HeaderBar()
        header.set_show_close_button(True)
        self.set_titlebar(header)

        self._buttons: dict[str, Gtk.Button] = {}
        for name, icon, tooltip in [
            ("back", "go-previous-symbolic", "Back"),
            ("forward", "go-next-symbolic", "Forward"),
            ("reload", "view-refresh-symbolic", "Reload"),
        ]:
            btn = Gtk.Button(name=name)
            btn.set_image(Gtk.Image.new_from_icon_name(icon, Gtk.IconSize.MENU))
            btn.set_tooltip_text(tooltip)
            btn.set_relief(Gtk.ReliefStyle.NONE)
            btn.connect("clicked", lambda _b, n=name: self._on_nav(n))
            header.pack_start(btn)
            self._buttons[name] = btn

        self._notebook = Gtk.Notebook()
        self._notebook.set_show_tabs(False)
        self.add(self._notebook)
        self._notebook.connect("switch-page", lambda *_: self._sync_buttons())

        self._views: list[WebKit2.WebView] = []
        self._open_tab(initial_url)
        self.connect("key-press-event", self._on_key)

    # -- tabs -----------------------------------------------------------------
    def _new_view(self) -> WebKit2.WebView:
        view = WebKit2.WebView()
        settings = view.get_settings()
        settings.set_enable_developer_extras(bool(os.environ.get("CAPI_DEBUG")))
        settings.set_hardware_acceleration_policy(
            WebKit2.HardwareAccelerationPolicy.ON_DEMAND
        )
        view.connect("decide-policy", self._on_decide_policy)
        view.connect("create", self._on_create)
        view.connect("close", self._on_view_close)
        view.connect("notify::can-go-back", lambda *_: self._sync_buttons())
        view.connect("notify::can-go-forward", lambda *_: self._sync_buttons())
        view.connect("notify::title", lambda v, _p: self._on_title(v))
        view.connect("load-failed", self._on_load_failed)
        self._views.append(view)
        page = Gtk.ScrolledWindow()
        page.add(view)
        self._notebook.append_page(page, Gtk.Label("capi"))
        return view

    def _open_tab(self, url: str) -> WebKit2.WebView:
        view = self._new_view()
        self._notebook.set_current_page(len(self._views) - 1)
        view.load_uri(url)
        self._sync_buttons()
        return view

    def _active_view(self) -> WebKit2.WebView:
        return self._views[self._notebook.get_current_page()]

    def _on_title(self, view: WebKit2.WebView) -> None:
        if view is self._active_view():
            self.set_title(view.get_title() or "capi")

    def _on_load_failed(self, view, _event, failing_uri, error) -> bool:  # noqa: ANN001
        if view is self._active_view():
            self.set_title(f"capi — failed to load ({error.message})")
        return False

    def _on_view_close(self, view: WebKit2.WebView) -> None:
        if len(self._views) <= 1:
            self.close()
            return
        idx = self._views.index(view)
        self._views.remove(view)
        self._notebook.remove_page(idx)
        self._sync_buttons()

    # -- navigation policy ------------------------------------------------------
    def _on_decide_policy(self, view, decision, decision_type):  # noqa: ANN001
        request = getattr(decision, "get_request", None)
        uri = ((request().get_uri() or "") if request else "")
        if decision_type == WebKit2.PolicyDecisionType.NEW_WINDOW_ACTION:
            if is_internal(uri):
                self._open_tab(uri)
            elif uri:
                open_external(uri)
            decision.ignore()
            return True
        if decision_type == WebKit2.PolicyDecisionType.NAVIGATION_ACTION:
            action = decision.get_navigation_action()
            # Only a user gesture may leave the window: capi's own redirects
            # (SSO, door ladder) stay inside whatever the origin.
            if action.is_user_gesture() and uri and not is_internal(uri):
                open_external(uri)
                decision.ignore()
                return True
        decision.use()
        return True

    def _on_create(self, _view, action):  # noqa: ANN001
        uri = action.get_request().get_uri() or ""
        if is_internal(uri):
            return self._open_tab(uri)
        if uri:
            open_external(uri)
        return None

    # -- chrome -----------------------------------------------------------------
    def _on_nav(self, name: str) -> None:
        view = self._active_view()
        if name == "back":
            view.go_back()
        elif name == "forward":
            view.go_forward()
        else:
            view.reload()

    def _sync_buttons(self) -> None:
        view = self._active_view()
        self._buttons["back"].set_sensitive(view.can_go_back())
        self._buttons["forward"].set_sensitive(view.can_go_forward())

    def _on_key(self, _win, event) -> bool:  # noqa: ANN001
        ctrl = bool(event.get_state() & Gtk.accelerator_get_default_mod_mask())
        keyval = event.keyval
        view = self._active_view()
        if keyval == Gdk.KEY_F5 or (ctrl and keyval in (Gdk.KEY_r, Gdk.KEY_R)):
            view.reload()
            return True
        if keyval == Gdk.KEY_F11:
            if self.is_fullscreen:
                self.unfullscreen()
            else:
                self.fullscreen()
            return True
        if ctrl and keyval == Gdk.KEY_Page_Down:
            self._notebook.next_page()
            return True
        if ctrl and keyval == Gdk.KEY_Page_Up:
            self._notebook.prev_page()
            return True
        return False


class CapiApp(Gtk.Application):
    def __init__(self) -> None:
        super().__init__(
            application_id=APP_ID,
            flags=Gio.ApplicationFlags.HANDLES_COMMAND_LINE,
        )

    def _window(self) -> "CapiWindow | None":
        for window in self.get_windows():
            if isinstance(window, CapiWindow):
                return window
        return None

    def do_command_line(self, command_line) -> int:  # noqa: ANN001
        args = command_line.get_arguments()
        url = args[1] if len(args) > 1 else DEFAULT_URL
        window = self._window()
        if window is None:
            window = CapiWindow(self, url)
        else:
            window._open_tab(url)
        window.present()
        return 0

    def do_activate(self) -> None:
        window = self._window()
        if window is None:
            window = CapiWindow(self, DEFAULT_URL)
        window.present()


def main() -> int:
    app = CapiApp()
    return app.run(sys.argv)


if __name__ == "__main__":
    sys.exit(main())

