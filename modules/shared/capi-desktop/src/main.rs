//! capi: a desktop window over https://capi.intra.marcpartensky.com.
//!
//! The page is rendered by the engine of the system (WKWebView on macOS,
//! WebKitGTK on Linux). The remote pages get no access to Tauri: there is no
//! command and no capability.
//!
//! Usage: capi [URL]     CAPI_URL overrides the default address.

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "macos")]
mod macos;

use std::{
    env,
    net::{TcpStream, ToSocketAddrs},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::Duration,
};

use tauri::{
    webview::{Color, DownloadEvent, NewWindowResponse, PermissionResponse},
    AppHandle, Manager, Url, WebviewUrl, WebviewWindow, WebviewWindowBuilder,
};
use tauri_plugin_window_state::StateFlags;

const HOME: &str = "https://capi.intra.marcpartensky.com/";
const DOMAIN: &str = "marcpartensky.com";
/// Passkeys are enrolled here, and a webview cannot create one.
const BROWSER_ONLY: &str = "account.marcpartensky.com";
const MAIN: &str = "main";
/// Background of the launcher, painted before the page: no white flash.
const BACKGROUND: Color = Color(0x1e, 0x1e, 0x2e, 0xff);
const PROBE_TIMEOUT: Duration = Duration::from_secs(3);

fn home() -> Url {
    env::var("CAPI_URL")
        .ok()
        .and_then(|url| web_url(&url))
        .unwrap_or_else(|| HOME.parse().expect("HOME is a valid URL"))
}

fn web_url(text: &str) -> Option<Url> {
    text.parse()
        .ok()
        .filter(|url: &Url| matches!(url.scheme(), "http" | "https"))
}

/// Marc's own hosts: his domain, and the short names of the tailnet
/// (https://capi), which have no dot.
fn is_own(url: &Url) -> bool {
    url.host_str().is_some_and(|host| {
        !host.contains('.') || host == DOMAIN || host.ends_with(&format!(".{DOMAIN}"))
    })
}

#[derive(Debug, PartialEq)]
enum Target {
    SameWindow,
    Browser,
    Nowhere,
}

/// Where a `window.open` or a `target="_blank"` link goes. There is only one
/// window: a sub-app replaces the launcher, and Back returns to it.
fn target(url: &Url) -> Target {
    match url.scheme() {
        "blob" => Target::SameWindow,
        "http" | "https" if is_own(url) && url.host_str() != Some(BROWSER_ONLY) => {
            Target::SameWindow
        }
        "http" | "https" | "mailto" | "tel" => Target::Browser,
        // Includes the about:blank tab that capi reserves before it knows the
        // address of a sub-app: refused, capi opens the sub-app in place.
        _ => Target::Nowhere,
    }
}

fn open_in_browser(url: &Url) {
    if let Err(error) = tauri_plugin_opener::open_url(url, None::<&str>) {
        eprintln!("capi: cannot open {url}: {error}");
    }
}

/// Is the server reachable? A TCP connection is enough to tell a tailnet that
/// is down, and the webview does the rest (TLS, HTTP errors).
fn reachable(url: &Url) -> bool {
    let (Some(host), Some(port)) = (url.host_str(), url.port_or_known_default()) else {
        return false;
    };
    let address = (host.to_owned(), port);
    let (sender, receiver) = mpsc::channel();
    // In a thread: a DNS lookup has no timeout of its own.
    thread::spawn(move || {
        let connected = address.to_socket_addrs().is_ok_and(|mut addresses| {
            addresses.any(|address| TcpStream::connect_timeout(&address, PROBE_TIMEOUT).is_ok())
        });
        let _ = sender.send(connected);
    });
    receiver.recv_timeout(PROBE_TIMEOUT).unwrap_or(false)
}

fn on_local_page(window: &WebviewWindow) -> bool {
    window
        .url()
        .is_ok_and(|url| matches!(url.scheme(), "tauri" | "about"))
}

/// Leaves the offline page for capi as soon as it answers.
fn reconnect(app: &AppHandle) {
    static RUNNING: AtomicBool = AtomicBool::new(false);
    if RUNNING.swap(true, Ordering::SeqCst) {
        return;
    }
    let app = app.clone();
    thread::spawn(move || {
        while let Some(window) = app.get_webview_window(MAIN) {
            if !on_local_page(&window) {
                break;
            }
            if reachable(&home()) {
                go_home(&window);
                break;
            }
            thread::sleep(PROBE_TIMEOUT);
        }
        RUNNING.store(false, Ordering::SeqCst);
    });
}

fn go_home(window: &WebviewWindow) {
    // `replace` keeps the offline page out of the history.
    let _ = window.eval(format!("location.replace('{}')", home()));
}

fn reload(window: &WebviewWindow) {
    let window = window.clone();
    thread::spawn(move || {
        if !reachable(&home()) {
            let _ = window.navigate("tauri://localhost/index.html".parse().expect("valid URL"));
            reconnect(window.app_handle());
        } else if on_local_page(&window) {
            go_home(&window);
        } else {
            let _ = window.reload();
        }
    });
}

/// `name` in `folder`, numbered if it is taken: "report (1).pdf".
fn free_path(folder: &Path, name: &Path) -> PathBuf {
    let stem = name.file_stem().unwrap_or_default().to_string_lossy();
    let extension = name
        .extension()
        .map(|extension| format!(".{}", extension.to_string_lossy()))
        .unwrap_or_default();
    let mut path = folder.join(name);
    let mut count = 1;
    while path.exists() {
        path = folder.join(format!("{stem} ({count}){extension}"));
        count += 1;
    }
    path
}

fn build_window(app: &AppHandle, url: WebviewUrl) -> tauri::Result<WebviewWindow> {
    let handle = app.clone();
    WebviewWindowBuilder::new(app, MAIN, url)
        .title("Capi")
        .inner_size(1280.0, 800.0)
        .background_color(BACKGROUND)
        // Files dropped on the window go to the page, not to Tauri.
        .disable_drag_drop_handler()
        .on_document_title_changed(|window, title| {
            let _ = window.set_title(if title.is_empty() { "Capi" } else { &title });
        })
        .on_new_window(move |url, _| {
            if let Some(window) = handle.get_webview_window(MAIN) {
                open(&window, &url);
            }
            NewWindowResponse::Deny
        })
        // Never blocks a web page: on macOS this also sees the iframes, and
        // the SSO redirects must stay in the window.
        .on_navigation(|url| {
            let external = matches!(url.scheme(), "mailto" | "tel");
            if external {
                open_in_browser(url);
            }
            !external
        })
        // Without a handler WKWebView drops the downloads.
        .on_download(|webview, event| {
            match event {
                DownloadEvent::Requested { destination, .. } => {
                    let path = webview.path();
                    // The default destination is right, unless Linux has no
                    // ~/.config/user-dirs.dirs: it is then the current directory.
                    if let (Err(_), Ok(home)) = (path.download_dir(), path.home_dir()) {
                        let folder = home.join("Downloads");
                        let _ = std::fs::create_dir_all(&folder);
                        if let Some(name) = destination.file_name() {
                            *destination = free_path(&folder, Path::new(name));
                        }
                    }
                }
                DownloadEvent::Finished { url, success: false, .. } => {
                    eprintln!("capi: download failed: {url}");
                }
                _ => {}
            }
            true
        })
        // macOS still asks once for the microphone and the camera.
        .on_permission_request(|webview, _| match webview.url() {
            Ok(url) if is_own(&url) => PermissionResponse::Allow,
            _ => PermissionResponse::Default,
        })
        .build()
}

fn open(window: &WebviewWindow, url: &Url) {
    match target(url) {
        Target::SameWindow => {
            if let Err(error) = window.navigate(url.clone()) {
                eprintln!("capi: cannot open {url}: {error}");
            }
        }
        Target::Browser => open_in_browser(url),
        Target::Nowhere => {}
    }
}

fn setup(app: &AppHandle) -> tauri::Result<()> {
    #[cfg(target_os = "macos")]
    macos::setup(app)?;

    let online = reachable(&home());
    let requested = env::args().nth(1).and_then(|url| web_url(&url));
    let page = if online {
        WebviewUrl::External(home())
    } else {
        WebviewUrl::default()
    };
    let window = build_window(app, page)?;
    #[cfg(target_os = "linux")]
    linux::setup(&window);
    if !online {
        reconnect(app);
    } else if let Some(url) = requested {
        open(&window, &url);
    }
    Ok(())
}

fn main() {
    tauri::Builder::default()
        // First plugin, as its documentation asks: a second `capi [URL]` hands
        // its URL to the running one and exits.
        .plugin(tauri_plugin_single_instance::init(|app, args, _| {
            if let Some(window) = app.get_webview_window(MAIN) {
                if let Some(url) = args.get(1).and_then(|url| web_url(url)) {
                    open(&window, &url);
                }
                let _ = window.unminimize();
                let _ = window.set_focus();
            }
        }))
        .plugin(
            tauri_plugin_window_state::Builder::new()
                .with_state_flags(
                    StateFlags::SIZE
                        | StateFlags::POSITION
                        | StateFlags::MAXIMIZED
                        | StateFlags::FULLSCREEN,
                )
                .build(),
        )
        .setup(|app| Ok(setup(app.handle())?))
        .run(tauri::generate_context!())
        .expect("capi failed to start");
}

#[cfg(test)]
mod tests {
    use super::*;

    fn target_of(url: &str) -> Target {
        target(&url.parse().unwrap())
    }

    #[test]
    fn own_apps_stay_in_the_window() {
        for url in [
            "https://capi/",
            "https://jellyfin.intra.marcpartensky.com/web",
            "https://wiki.marcpartensky.com/",
            "https://laptop.ts.marcpartensky.com:19445/",
        ] {
            assert_eq!(target_of(url), Target::SameWindow, "{url}");
        }
    }

    #[test]
    fn the_rest_opens_in_the_browser() {
        for url in [
            "https://github.com/tauri-apps/tauri",
            "https://account.marcpartensky.com/passkeys",
            "https://evilmarcpartensky.com/",
            "https://marcpartensky.com.evil.com/",
            "mailto:someone@example.com",
        ] {
            assert_eq!(target_of(url), Target::Browser, "{url}");
        }
    }

    #[test]
    fn blank_tabs_local_files_and_unknown_schemes_are_refused() {
        for url in ["about:blank", "file:///etc/passwd", "ssh://host", "tauri://localhost/"] {
            assert_eq!(target_of(url), Target::Nowhere, "{url}");
        }
    }

    #[test]
    fn a_download_never_overwrites_a_file() {
        let folder = env::temp_dir().join(format!("capi-test-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let name = Path::new("report.pdf");
        assert_eq!(free_path(&folder, name), folder.join("report.pdf"));
        std::fs::write(folder.join("report.pdf"), "").unwrap();
        assert_eq!(free_path(&folder, name), folder.join("report (1).pdf"));
        std::fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn only_web_addresses_are_accepted_as_argument() {
        assert!(web_url("https://capi/").is_some());
        assert!(web_url("file:///etc/passwd").is_none());
        assert!(web_url("--help").is_none());
    }
}
