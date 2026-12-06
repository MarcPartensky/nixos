#!/usr/bin/env python3
"""thClaws desktop shell: a WebKitGTK window onto the served instance.

Nix port of the macOS shell (/Users/marc/git/thclaws-mac, AppKit + WKWebView):
same target, same window size, same canvas, same injected palette. The URL and
the stylesheet come from the environment, set by the wrapper:

  THCLAWS_APP_URL      served instance (default http://127.0.0.1:8453/)
  THCLAWS_THEME_CSS    theme.css, injected as a USER style sheet (the WebKitGTK
                       equivalent of the Mac's WKUserScript at document end)

Launching the thclaws binary bare would start a SECOND engine as marc, with its
own project and keys, unrelated to the systemd unit; this shell only renders the
long-lived one, exactly like the Mac renders the served pod.

`--check` imports Gtk/WebKit and prints versions without opening a display, so a
build or a deploy can prove the runtime is complete.
"""

import os
import sys

APP_ID = "com.marcpartensky.thclaws"
DEFAULT_URL = "http://127.0.0.1:8453/"
CANVAS = "#151515"  # macOS: webView.underPageBackgroundColor / window.backgroundColor


def check() -> int:
    """Prove the typelibs are present without needing a display."""
    import gi

    gi.require_version("Gtk", "3.0")
    gi.require_version("WebKit2", "4.1")
    from gi.repository import Gtk, WebKit2

    print(f"gi ok: Gtk {Gtk.get_major_version()}.{Gtk.get_minor_version()}.{Gtk.get_micro_version()}")
    print(f"gi ok: WebKit2 {WebKit2.get_major_version()}.{WebKit2.get_minor_version()}.{WebKit2.get_micro_version()}")
    print(f"target: {os.environ.get('THCLAWS_APP_URL', DEFAULT_URL)}")
    css = os.environ.get("THCLAWS_THEME_CSS", "")
    if css and os.path.exists(css):
        print(f"theme: {css} ({os.path.getsize(css)} bytes)")
    else:
        print("theme: MISSING")
    return 0


def main() -> int:
    import gi

    gi.require_version("Gtk", "3.0")
    gi.require_version("WebKit2", "4.1")
    from gi.repository import Gdk, Gtk, WebKit2

    url = os.environ.get("THCLAWS_APP_URL", DEFAULT_URL)
    theme_path = os.environ.get("THCLAWS_THEME_CSS", "")

    def make_view() -> "WebKit2.WebView":
        theme = ""
        if theme_path and os.path.exists(theme_path):
            with open(theme_path, encoding="utf-8") as handle:
                theme = handle.read()
        if not theme:
            return WebKit2.WebView()
        manager = WebKit2.UserContentManager()
        sheet = WebKit2.UserStyleSheet.new(
            theme,
            WebKit2.UserContentInjectedFrames.ALL_FRAMES,
            WebKit2.UserStyleLevel.USER,
            None,
            None,
        )
        manager.add_style_sheet(sheet)
        return WebKit2.WebView.new_with_user_content_manager(manager)

    class Shell(Gtk.Application):
        def __init__(self) -> None:
            super().__init__(application_id=APP_ID)
            self.window = None
            self.view = None

        def do_activate(self) -> None:
            if self.window is None:
                window = Gtk.ApplicationWindow(application=self)
                window.set_title("thClaws")
                window.set_default_size(1280, 1073)
                window.set_icon_name("thclaws")

                rgba = Gdk.RGBA()
                rgba.parse(CANVAS)
                window.override_background_color(Gtk.StateFlags.NORMAL, rgba)

                view = make_view()
                view.set_background_color(rgba)
                settings = view.get_settings()
                # Same escape hatches as the macOS shell: inspector on, WebGL on.
                settings.set_enable_developer_extras(True)
                settings.set_enable_webgl(True)
                view.load_uri(url)
                view.connect("load-failed", self._on_load_failed)

                window.add(view)
                window.connect("destroy", self._on_destroy)
                self.window = window
                self.view = view
            self.window.show_all()
            self.window.present()

        def _on_destroy(self, *_args) -> None:
            self.window = None
            self.view = None

        def _on_load_failed(self, _view, _event, uri, error) -> bool:
            # Keep the window and say why: an empty grey window is the classic
            # "the serve unit is down" symptom.
            print(f"thclaws-shell: load failed for {uri}: {error.message}", file=sys.stderr)
            return False

    return Shell().run([sys.argv[0]])


if __name__ == "__main__":
    if "--check" in sys.argv[1:]:
        sys.exit(check())
    sys.exit(main())
