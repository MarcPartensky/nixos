//! Linux has no menu bar: the same navigation, on keys the web apps do not use.
//! Ctrl+R and Ctrl+W stay with the page, where the terminal needs them.

use gtk::{
    gdk::{keys::constants as key, EventKey, ModifierType},
    glib::Propagation,
    prelude::*,
};
use tauri::WebviewWindow;
use webkit2gtk::{SettingsExt, WebViewExt};

use crate::{go_home, reload};

pub fn setup(window: &WebviewWindow) {
    let _ = window.with_webview(|webview| {
        if let Some(settings) = WebViewExt::settings(&webview.inner()) {
            // Off by default in WebKitGTK: microphone and camera.
            settings.set_enable_media_stream(true);
        }
    });
    let Ok(gtk_window) = window.gtk_window() else {
        return;
    };
    let window = window.clone();
    gtk_window.connect_key_press_event(move |_, event| {
        if on_key(&window, event) {
            Propagation::Stop
        } else {
            Propagation::Proceed
        }
    });
}

fn on_key(window: &WebviewWindow, event: &EventKey) -> bool {
    let state = event.state();
    let ctrl = state.contains(ModifierType::CONTROL_MASK);
    let shift = state.contains(ModifierType::SHIFT_MASK);
    let alt = state.contains(ModifierType::MOD1_MASK);
    match event.keyval() {
        key::F5 => reload(window),
        key::R if ctrl && shift => reload(window),
        key::F11 => {
            let _ = window.set_fullscreen(!window.is_fullscreen().unwrap_or(false));
        }
        key::Home if alt => go_home(window),
        key::Left if alt => drop(window.eval("history.back()")),
        key::Right if alt => drop(window.eval("history.forward()")),
        _ => return false,
    }
    true
}
