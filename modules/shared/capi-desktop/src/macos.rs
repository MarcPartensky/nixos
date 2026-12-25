//! Menu bar: the default menu (its Edit entries carry Cmd+C and Cmd+V) plus the
//! navigation a browser would have.

use std::sync::atomic::{AtomicI32, Ordering};

use tauri::{
    menu::{Menu, MenuItem, PredefinedMenuItem, Submenu},
    AppHandle, Manager, WebviewWindow,
};

use crate::{go_home, open_in_browser, reload, MAIN};

/// Position of the menu, right after View.
const POSITION: usize = 4;

pub fn setup(app: &AppHandle) -> tauri::Result<()> {
    let item = |id, text, key| MenuItem::with_id(app, id, text, true, Some(key));
    let navigation = Submenu::with_items(
        app,
        "Navigation",
        true,
        &[
            &item("back", "Back", "Cmd+[")?,
            &item("forward", "Forward", "Cmd+]")?,
            &item("reload", "Reload", "Cmd+R")?,
            &item("home", "Home", "Cmd+Shift+H")?,
            &PredefinedMenuItem::separator(app)?,
            &item("zoom-in", "Zoom In", "Cmd+=")?,
            &item("zoom-out", "Zoom Out", "Cmd+-")?,
            &item("zoom-reset", "Actual Size", "Cmd+0")?,
            &PredefinedMenuItem::separator(app)?,
            &item("browser", "Open in Browser", "Cmd+Shift+O")?,
        ],
    )?;
    let menu = Menu::default(app)?;
    menu.insert(&navigation, POSITION)?;
    app.set_menu(menu)?;
    app.on_menu_event(|app, event| on_menu(app, event.id().as_ref()));
    Ok(())
}

fn on_menu(app: &AppHandle, id: &str) {
    let Some(window) = app.get_webview_window(MAIN) else {
        return;
    };
    match id {
        "back" => drop(window.eval("history.back()")),
        "forward" => drop(window.eval("history.forward()")),
        "reload" => reload(&window),
        "home" => go_home(&window),
        "zoom-in" => zoom(&window, |percent| percent + 10),
        "zoom-out" => zoom(&window, |percent| percent - 10),
        "zoom-reset" => zoom(&window, |_| 100),
        "browser" => {
            if let Ok(url) = window.url() {
                open_in_browser(&url);
            }
        }
        _ => {}
    }
}

fn zoom(window: &WebviewWindow, change: impl Fn(i32) -> i32) {
    static PERCENT: AtomicI32 = AtomicI32::new(100);
    let percent = change(PERCENT.load(Ordering::Relaxed)).clamp(50, 300);
    PERCENT.store(percent, Ordering::Relaxed);
    let _ = window.set_zoom(f64::from(percent) / 100.0);
}
