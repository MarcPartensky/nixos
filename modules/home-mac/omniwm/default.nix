{pkgs, lib, ...}:
let
  # OmniWM = the macOS WM closest to niri on the Linux side
  # (modules/home/niri): scrolling columns, vertical-ish workspaces and,
  # above all, an Overview that zooms out every workspace (Mod+Space in niri).
  # Replaced Paneru on 07/12/2026: Paneru's overview only navigates with the
  # arrow keys and numeric badges, OmniWM takes the same hjkl keymap as niri.
  #
  # niri's Mod (= Super) becomes Command. Cmd+V paste, Cmd+C copy and Cmd+F find
  # are NOT hijacked: the corresponding niri commands sit on Cmd+Shift or Option.
  # Cmd+Q closes the focused window like niri's Mod+Q, not the whole app
  # (Option+Cmd+Q or the app menu still quits). The one exception is Mod+Space:
  # Spotlight's Cmd+Space is disabled below (home.activation), so it is niri's
  # toggle-overview.
  #
  # Everything lives in two Luau files, both managed here (read-only links to
  # the store, so OmniWM's Settings window edits nothing: change the repo and
  # rebuild, the file is reloaded live):
  #   settings.luau = the deltas from the built-in defaults (layout, gaps,
  #                   borders, overview zoom) — absent keys keep their default;
  #   init.luau     = marc's keymap + window rules. Script shortcuts take
  #                   precedence over the same chord in Settings.
  settingsLuau = pkgs.writeText "omniwm-settings.luau" ''
    --!strict
    -- OmniWM settings: only what differs from the built-in defaults
    -- (every absent key keeps its default value).
    local settings: OmniWMSettings = {
      -- niri: layout.gaps is unset in modules/home/niri, so the laptop runs on
      -- niri's default, 16 px, screen edges included (niri.edgeGaps, on by default).
      gaps = {
        size = 16,
        outer = { top = 0, bottom = 0, left = 0, right = 0 },
      },
      -- niri: layout.focus-ring.enable = false
      borders = { enabled = false },
      niri = {
        -- niri: layout.default-column-width.proportion = 0.5
        defaultContainerPrimarySpan = 0.5,
        -- niri: preset-column-widths, plus the two niri presets that do not
        -- exist as OmniWM defaults (full width and 2/3).
        containerPrimarySpanPresets = { 0.3333333333333333, 0.5, 0.6666666666666666, 1.0 },
        -- niri: preset-width-increment 5% (OmniWM defaults to 5 as well)
        resizeStepPercent = 5,
        -- niri: a lone column keeps its own width instead of filling the screen
        singleWindowFit = "container_primary_span",
      },
      -- niri: input.focus-follows-mouse.enable = true, pointer never warped.
      -- edgeNavigation (hover the edge to scroll) does not exist in niri.
      focus = {
        followsMouse = true,
        moveMouseToFocusedWindow = false,
        -- niri: move-window-to-workspace follows the window (Alt+1..9 takes you
        -- to its row), and so do the other moves to a workspace.
        followsWindowToMonitor = true,
        edgeNavigationEnabled = false,
      },
      -- niri touchpad: 3 fingers sideways = columns, 3 fingers up/down =
      -- workspaces (one empty workspace past the last), 4 fingers up = overview.
      -- The macOS gestures on the same fingers are off: system.defaults.trackpad
      -- in profiles/macos AND the per-host copy written by home.activation below.
      -- OmniWM ports niri's gesture code (16 units to pick an axis, 1200 per
      -- screen width, 300 per workspace) but measures a swipe as a fraction of
      -- the pad (500 units edge to edge) where libinput measures millimetres
      -- (about 10.5 units/mm, estimated). On the Air's pad (about 127 x 80 mm) the
      -- same finger travel needs roughly x2.7 sideways and x1.7 vertically: these
      -- two sensitivities are the ones to tune by feel.
      gestures = {
        scrollEnabled = true,
        scrollSensitivity = 2.7,
        -- niri: touchpad.natural-scroll (niri-flake default), content follows
        -- the fingers; released, the view lands on a column edge.
        invertDirection = true,
        trackpadScrollStyle = "snap",
        fingerCount = 3,
        workspaceSwipeEnabled = true,
        workspaceSwipeFingerCount = 3,
        workspaceSwipeAxis = "vertical",
        workspaceSwipeEdgeBehavior = "onePast",
        workspaceSwipeSensitivity = 1.7,
        overviewGestureEnabled = true,
        overviewGestureFingerCount = 4,
        -- niri: Mod + left drag moves a window, Mod + right drag resizes it, from
        -- anywhere in the window (Alacritty has no title bar). OmniWM >= 0.9.5.
        mouseMoveModifier = "command",
        mouseResizeModifier = "command",
      },
      -- niri: overview.zoom = 0.2, which OmniWM clamps to its 50-150% range.
      -- Backdrop = niri's default grey. The selected card needs its own colour
      -- since borders are off (Catppuccin Mocha lavender).
      overview = {
        zoom = 0.5,
        backdrop = { red = 0.15, green = 0.15, blue = 0.15, alpha = 1 },
        matchFocusBorder = false,
        windowBorders = {
          normal = { red = 0.3, green = 0.3, blue = 0.35, alpha = 0.5 },
          hovered = { red = 0.54, green = 0.71, blue = 0.98, alpha = 1 },
          selected = { red = 0.71, green = 0.75, blue = 1, alpha = 1 },
        },
      },
      -- OmniWM's own default shortcuts are ALL off: a `hotkeys` table unassigns
      -- every action it does not list (undo/redo excepted, hence the two rows).
      -- Left on, they swallow keys every app needs: Option+arrows (move by word),
      -- Option+` (accents), Option+Tab, Option+- ... The keymap is init.luau.
      hotkeys = {
        -- Cmd+J/K while the Overview is open: row by row, through overview-keys.c
        -- (started at the end of init.luau). These two are only the fallback when
        -- that helper is not running: they walk through every window of a row.
        { id = "overview.nextSelection", binding = "Command+J" },
        { id = "overview.previousSelection", binding = "Command+K" },
        { id = "undo", binding = "Unassigned" },
        { id = "redo", binding = "Unassigned" },
      },
      -- niri's built-in recent-windows switcher (Mod+Tab and Alt+Tab): windows,
      -- not apps, most recent first, with previews.
      windowSwitcher = {
        enabled = true,
        commandTab = "allWorkspaces",
        optionTab = "allWorkspaces",
        order = "lastUsed",
      },
      -- The bar itself stays off. This key also drives the Overview: like niri,
      -- it only lists the workspaces in use, not nine rows of blanks.
      workspaceBar = { enabled = false, hideEmptyWorkspaces = true },
      general = {
        defaultLayoutType = "niri",
        -- CLI bridge: the only way to query or drive OmniWM from a script
        -- (omniwmctl command|query ...). Without it omniwmctl answers
        -- NSPOSIXErrorDomain Code=2 "No such file or directory".
        ipcEnabled = true,
        -- niri: the stack has two ends, no wrap-around.
        workspaceSwitchWrapAround = false,
        -- niri: workspaces slide vertically (needs Screen Recording, as the
        -- Overview thumbnails do; instant without it).
        slideWorkspaceSwitches = true,
        workspaceSlideDirection = "vertical",
      },
    }
    return settings
  '';

  # The workspace stack (app -> row), imported from
  # modules/shared/desktop-workspaces.nix: niri renders it as window-rules, this
  # module as omniwm.rule() calls, and the two cannot drift apart.
  desktopWorkspaces = import ../../shared/desktop-workspaces.nix;

  # A rule id MUST be a UUID (OmniWM answers "Invalid rule UUID" and rejects
  # the whole script otherwise, observed 08/12/2026). Derived from
  # (workspace, bundle id) instead of pinned by hand, so adding an app to the
  # shared table cannot forget its id — and stable across rebuilds, since a
  # fresh random id would re-register the rule on every switch.
  ruleUuid = ws: bundle: let
    h = builtins.hashString "md5" "omniwm-rule:${ws}:${bundle}";
  in "${builtins.substring 0 8 h}-${builtins.substring 8 4 h}-4${builtins.substring 13 3 h}-8${builtins.substring 17 3 h}-${builtins.substring 20 12 h}";

  # Send each app to its row of the shared table, one family per workspace. Cmd+H/L
  # then walk the windows of that family, Cmd+J/K go from one family to the next.
  # An app absent from the table opens on the current row. false = everything opens
  # side by side on the current row.
  pinAppsToWorkspaces = true;

  workspaceRulesLuau =
    lib.concatMapStrings
    (row:
      ''
        -- workspace ${row.workspace}: ${row.note}
      ''
      + lib.concatMapStrings
      (bundle: ''
        omniwm.rule({
          id = "${ruleUuid row.workspace bundle}",
          bundleId = "${bundle}",${lib.optionalString pinAppsToWorkspaces
            "\n          assignToWorkspace = \"${row.workspace}\",\n          assignToWorkspaceForAllWindows = true,"
          }${lib.optionalString (row.maximized or false)
            "\n          layout = \"tile\",\n          initialContainerPrimarySpan = 1.0,"
          }
        })
      '')
      row.macBundleIds)
    # Unpinned, only the "open maximized" rows still have something to say.
    (lib.filter (row: pinAppsToWorkspaces || (row.maximized or false)) desktopWorkspaces);

  # Keys an app keeps for itself while one of its windows has focus (OmniWM
  # `passThrough`). THE place to settle a shortcut conflict: add the chord to the
  # app's list, `just mac`, done. Bundle id: osascript -e 'id of app "Name"'.
  # Cmd+arrows = start/end of line and of page: kept where text gets typed.
  textKeys = ["Command+LeftArrow" "Command+RightArrow" "Command+UpArrow" "Command+DownArrow"];
  # + new tab, reopen closed tab, bold (web editors)
  browserKeys = textKeys ++ ["Command+T" "Command+Shift+T" "Command+B"];
  writingKeys = textKeys ++ ["Command+B"];
  appKeys = {
    # No title bar, so no close button for OmniWM to press: the native Cmd+Q
    # quits that one window (one process per window, see Command+Return).
    # (Cmd+Shift+C does the same, see programs.alacritty below.)
    "org.alacritty" = ["Command+Q" "Command+Shift+C"];
    "org.mozilla.librewolf" = browserKeys;
    "org.mozilla.firefox" = browserKeys;
    "app.zen-browser.zen" = browserKeys;
    "io.ungoogled-software.ungoogled-chromium" = browserKeys;
    "com.google.Chrome" = browserKeys;
    "com.openai.atlas" = browserKeys;
    "com.apple.Safari" = browserKeys;
    "com.hnc.Discord" = writingKeys;
    "com.anthropic.claudefordesktop" = writingKeys;
    "com.nousresearch.hermes" = writingKeys;
    "com.automattic.beeper.desktop" = writingKeys;
    "org.mozilla.thunderbird" = writingKeys;
    "com.microsoft.Word" = writingKeys;
    "com.microsoft.Excel" = writingKeys;
    # Remote niri desktop: its own Mod binds must reach it, Overview included.
    # Leave the window with Cmd+Tab, the mouse or a 3-finger swipe.
    "com.tigervnc.tigervnc" =
      map (key: "Command+${key}")
      (["Space" "Return" "H" "J" "K" "L" "M" "T" "Y" "D" "B" "LeftArrow" "RightArrow" "UpArrow" "DownArrow" "Shift+C"] ++ map toString (lib.range 1 9));
  };
  appKeysLuau = lib.concatStrings (lib.mapAttrsToList (bundle: keys: ''
      omniwm.rule({ id = "${ruleUuid "keys" bundle}", bundleId = "${bundle}", passThrough = { ${lib.concatMapStringsSep ", " (key: "\"${key}\"") keys} } })
    '')
    appKeys);

  # Cmd+J/K in the Overview = one row at a time, as in niri (see the .c file).
  overviewKeys = pkgs.runCommandCC "omniwm-overview-keys" {} ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Wextra ${./overview-keys.c} -framework ApplicationServices -o $out/bin/omniwm-overview-keys
  '';

  initLuau = pkgs.writeText "omniwm-init.luau" ''
    -- OmniWM keymap: the mirror of marc's niri config
    -- (modules/home/niri/default.nix) and of the former Paneru config
    -- (modules/home-mac/paneru, before 07/12/2026).
    --
    -- This is the WHOLE keymap: OmniWM's own defaults are unassigned in
    -- settings.luau, so a chord absent from here belongs to the apps.

    -- Load marker: read it with
    --   log show --last 5m --predicate 'subsystem == "com.barut.OmniWM" AND category == "config"'
    -- pcall on purpose: a logging helper must never reject the whole keymap.
    pcall(function() omniwm.log("hermes omniwm init.luau loaded") end)

    -- --- Applications: niri Mod+Return / Mod+F / Alt+L ---------------------
    -- niri spawns a new terminal every time. act.openApp would only focus the
    -- existing one, hence `open -n` (one process per window, as on niri).
    omniwm.keymap.set("Command+Return", omniwm.act.launch({ "/usr/bin/open", "-n", "-a", "Alacritty" }))
    omniwm.keymap.set("Option+F", omniwm.act.openApp("org.mozilla.librewolf"))
    -- No os.getenv: the Luau sandbox has no os.getenv (nil), which made
    -- Option+L fail with "attempt to call a nil value" (09/12/2026).
    -- Home is hardcoded, as for mac-screenshot below.
    omniwm.keymap.set("Option+L", omniwm.act.launch({ "/usr/bin/open", "-a", "Finder", "/Users/marc" }))
    -- niri Mod+D opens wofi (application launcher): same chord, same job.
    omniwm.keymap.set("Command+D", omniwm.cmd.openCommandPalette("applications"))
    -- niri Mod+B opens blueberry (Bluetooth): the Bluetooth pane of Settings.
    omniwm.keymap.set("Command+B", omniwm.act.launch({ "/usr/bin/open", "x-apple.systempreferences:com.apple.BluetoothSettings" }))
    -- niri Alt+W: next wallpaper, from the same ~/git/wallpapers.
    omniwm.keymap.set("Option+W", omniwm.act.launch({ "/Users/marc/.local/bin/mac-wallpaper" }))
    -- niri Mod+R (niri-reset): reconnect Bluetooth, restart the network. On
    -- Option+R: Cmd+R is "reload" in every macOS app, and a stray one must not
    -- cut the Wi-Fi.
    omniwm.keymap.set("Option+R", omniwm.act.launch({ "/Users/marc/.local/bin/mac-reset" }))

    -- --- Overview: niri Mod+Space -------------------------------------------
    -- Spotlight's Cmd+Space is turned off by home.activation below.
    -- Cmd+Shift+Space stays as an alias.
    omniwm.keymap.set("Command+Space", omniwm.cmd.toggleOverview())
    omniwm.keymap.set("Command+Shift+Space", omniwm.cmd.toggleOverview())

    -- --- Navigation: the niri keymap, chord for chord ----------------------
    -- niri (modules/home/niri/default.nix): Mod+H/L = focus column, Mod+J/K =
    -- workspace down/up, Mod+arrows = same focus, Mod+1..9 = workspace i,
    -- Alt+1..9 = move window to workspace i. Mod = Command here.
    --
    -- H/L are the BUILT-IN focus commands on purpose: they stop at the last
    -- column like niri, and they are the only kind of binding the open Overview
    -- accepts (a Lua callback is ignored there), so Cmd+H/L walk it too.
    omniwm.keymap.set("Command+H", omniwm.cmd.focus("left"))
    omniwm.keymap.set("Command+L", omniwm.cmd.focus("right"))

    -- J/K are the BUILT-IN next/previous for the same reason as H/L: fluidity. A Lua
    -- callback goes through the script worker on every press (8 presses queued at
    -- most) and aims at the workspace read when the key was hit; the native command
    -- starts from the one the running slide is heading to, so a held key or quick
    -- presses chain into one movement. Same spring as niri's workspace-switch.
    -- Empty workspaces are skipped (workspaceBar.hideEmptyWorkspaces) and both ends
    -- stop (workspaceSwitchWrapAround = false). The empty workspace niri keeps after
    -- the last one is reached with a 3-finger swipe or Cmd+number.
    omniwm.keymap.set("Command+J", omniwm.cmd.switchWorkspace("next"))
    omniwm.keymap.set("Command+K", omniwm.cmd.switchWorkspace("prev"))
    -- Arrows: left/right columns, up/down windows inside the focused column (j/k
    -- own the workspace axis). Apps where text gets typed keep them (textKeys).
    omniwm.keymap.set("Command+LeftArrow", omniwm.cmd.focus("left"))
    omniwm.keymap.set("Command+RightArrow", omniwm.cmd.focus("right"))
    omniwm.keymap.set("Command+UpArrow", omniwm.cmd.focus("up"))
    omniwm.keymap.set("Command+DownArrow", omniwm.cmd.focus("down"))

    -- --- Window and column movement (niri: move-window / move-column) -------
    omniwm.keymap.set("Command+Shift+H", omniwm.cmd.moveColumn("left"))
    omniwm.keymap.set("Command+Shift+L", omniwm.cmd.moveColumn("right"))
    omniwm.keymap.set("Command+Shift+J", omniwm.cmd.moveWindowDown())
    omniwm.keymap.set("Command+Shift+K", omniwm.cmd.moveWindowUp())

    -- --- Close: niri Mod+Q (close-window) -----------------------------------
    -- niri also closes on Super+Shift+C. Mod+C stays "copy" on this side.
    omniwm.keymap.set("Command+Q", omniwm.cmd.closeFocusedWindow())
    omniwm.keymap.set("Command+Shift+C", omniwm.cmd.closeFocusedWindow())

    -- --- Columns: niri Mod+M / Mod+T / Mod+Y / Mod+V -----------------------
    omniwm.keymap.set("Command+M", omniwm.cmd.toggleContainerFullPrimarySpan())
    omniwm.keymap.set("Command+T", omniwm.cmd.setContainerPrimarySpan("50%"))
    omniwm.keymap.set("Command+Y", omniwm.cmd.setContainerPrimarySpan("33%"))
    omniwm.keymap.set("Command+Period", omniwm.cmd.cycleSize("forward"))
    omniwm.keymap.set("Command+Shift+V", omniwm.cmd.toggleFocusedWindowFloating())
    omniwm.keymap.set("Command+Shift+T", omniwm.cmd.toggleColumnTabbed())

    -- --- Multimedia: niri Alt+D / Alt+S / Alt+K (Spotify via playerctl) ----
    omniwm.keymap.set("Option+D", omniwm.cmd.mediaNext())
    omniwm.keymap.set("Option+S", omniwm.cmd.mediaPrevious())
    omniwm.keymap.set("Option+K", omniwm.cmd.mediaPlayPause())

    -- --- Screenshot and overview of macOS: niri Print / former Paneru ------
    -- omniwm.act.launch builds the action at load time: the documented form
    -- for keymap.set, one indirection less than a callback calling
    -- omniwm.launch, and the same argv list.
    omniwm.keymap.set("Command+Shift+S", omniwm.act.launch({ "/Users/marc/.local/bin/mac-screenshot" }))
    -- An external PC keyboard sends F13 for Print: same two chords as niri,
    -- Print = area to file + clipboard, Mod+Print = area, then edit it (Preview).
    omniwm.keymap.set("F13", omniwm.act.launch({ "/Users/marc/.local/bin/mac-screenshot" }))
    omniwm.keymap.set("Command+F13", omniwm.act.launch({ "/usr/sbin/screencapture", "-i", "-P", "/tmp/mac-screenshot-edit.png" }))
    omniwm.keymap.set("Command+Shift+M", omniwm.act.launch({ "/usr/bin/open", "-a", "Mission Control" }))

    -- --- Numbered workspaces: niri Mod+1..9 / Alt+1..9 ---------------------
    -- niri: Mod+1..9 focuses workspace i, Alt+1..9 moves the window there.
    -- No Cmd+Shift+1..9 alias: Cmd+Shift+3/4/5 are the macOS screenshots.
    for i = 1, 9 do
      omniwm.keymap.set("Command+" .. i, omniwm.cmd.switchWorkspace(i))
      omniwm.keymap.set("Option+" .. i, omniwm.cmd.moveToWorkspace(i))
    end

    -- --- Native fullscreen workspaces --------------------------------------
    -- A window in macOS fullscreen (green button / Control+Command+F) lives in
    -- its own macOS Space. Switching to its workspace then only selects its
    -- placeholder, so the previous app stays on screen: exactly the "the
    -- workspace changes but my app does not" symptom this was reported as.
    -- Documented recipe: bring the real fullscreen window forward when its
    -- workspace becomes active.
    omniwm.on("workspace.active", function(event)
      local target = event.focusTarget
      if target and target.nativeFullscreen and event.id then
        omniwm.dispatch("window", "focus", target.id, { targetOf = event.id, nativeFullscreen = true })
      end
    end, { reads = { "focusTarget" } })

    -- --- Window rules: the shared workspace stack --------------------------
    -- Same table as niri (modules/shared/desktop-workspaces.nix), rendered here
    -- as omniwm.rule() calls: 1 terminals, 2 browsers, 3 music + agent
    -- harnesses, 4 the CDP browser and the messaging apps, 6 mail.
    -- One generated rule per (row of the stack, bundle id); the id of a rule
    -- is the md5 of those two, computed in Nix.

    ${workspaceRulesLuau}

    -- --- Keys left to the apps (appKeys, in the Nix module) -----------------
    ${appKeysLuau}

    -- Dialogs and floating windows never get tiled (niri/Paneru: floating).
    -- OmniWM refuses a rule with only a subrole matcher ("Set a bundle ID,
    -- app name, or title matcher"), so titleRegex ".*" carries the subrole.
    omniwm.rule({ id = "a9f6fd4c-dce1-4146-99aa-6db389d88386", titleRegex = ".*", axSubrole = "AXDialog", layout = "float" })
    omniwm.rule({ id = "ed0387d9-d9c3-442a-a866-3a278de698db", titleRegex = ".*", axSubrole = "AXFloatingWindow", layout = "float" })

    -- --- Cmd+J/K row by row in the Overview (overview-keys.c) ---------------
    -- A launch is only allowed inside a callback, hence the one-shot timer. A
    -- reload starts a new helper, which replaces the previous one.
    omniwm.timer({ afterSeconds = 1 }, function()
      omniwm.launch({ "${overviewKeys}/bin/omniwm-overview-keys" })
    end)
  '';
in {
  xdg.configFile."omniwm/settings.luau".source = settingsLuau;
  xdg.configFile."omniwm/init.luau".source = initLuau;

  # Spotlight off Cmd+Space (symbolic hotkey 64). The entry this Mac had was
  # malformed: `enabled` was the STRING "false" and the parameters strings too,
  # which macOS does not have to honour. Written as XML to get real types, with
  # -dict-add so the other system shortcuts are left alone. Spotlight itself stays
  # available from the menu bar, and Finder search on Option+Cmd+Space.
  home.activation.omniwmFreeCmdSpace = lib.hm.dag.entryAfter ["writeBoundary"] ''
    run /usr/bin/defaults write com.apple.symbolichotkeys AppleSymbolicHotKeys -dict-add 64 \
      '<dict><key>enabled</key><false/><key>value</key><dict><key>type</key><string>standard</string><key>parameters</key><array><integer>32</integer><integer>49</integer><integer>1048576</integer></array></dict></dict>'
  '';

  # Trackpad, the copy nix-darwin does not write: macOS keeps these settings in
  # THREE places (two com.apple.*Trackpad domains, handled by
  # system.defaults.trackpad in profiles/macos, plus the per-host global domain).
  # With the third one left at 2, Mission Control and the Spaces swipe still fired
  # on OmniWM's fingers (measured 23/12/2026). Same list as profiles/macos.
  home.activation.omniwmTrackpad = lib.hm.dag.entryAfter ["omniwmFreeCmdSpace"] ''
    for gesture in threeFingerHorizSwipe threeFingerVertSwipe fourFingerHorizSwipe \
      fourFingerVertSwipe fourFingerPinchSwipe fiveFingerPinchSwipe; do
      run /usr/bin/defaults -currentHost write -g "com.apple.trackpad.''${gesture}Gesture" -int 0
    done
    for domain in com.apple.AppleMultitouchTrackpad com.apple.driver.AppleBluetoothMultitouch.trackpad; do
      run /usr/bin/defaults write "$domain" TrackpadFiveFingerPinchGesture -int 0
    done
    # Tap to click (niri: touchpad.tap): per-host half of trackpad.Clicking.
    run /usr/bin/defaults -currentHost write -g com.apple.mouse.tapBehavior -int 1
    run /System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u || true
  '';

  # Cmd+Shift+S: writes the PNG in ~/media/screenshots AND copies it to the
  # clipboard (see the script: `screencapture -c` is exclusive with a file
  # path, it takes two steps). Called by absolute path: OmniWM's PATH is
  # launchd's, not marc's shell.
  home.file.".local/bin/mac-screenshot" = {
    source = ./mac-screenshot.sh;
    executable = true;
  };

  # Alt+W on niri (auto-wallpaper): a random picture of ~/git/wallpapers on every
  # screen. Through NSWorkspace, so no Automation permission is involved.
  home.file.".local/bin/mac-wallpaper" = {
    executable = true;
    text = ''
      #!/bin/sh
      f=$(/usr/bin/find "$HOME/git/wallpapers" -maxdepth 1 -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \) | /usr/bin/sort -R | /usr/bin/head -n 1)
      [ -n "$f" ] || exit 1
      exec /usr/bin/osascript -l JavaScript -e 'ObjC.import("AppKit");
      function run(argv) {
        const ws = $.NSWorkspace.sharedWorkspace, url = $.NSURL.fileURLWithPath(argv[0]), screens = $.NSScreen.screens;
        for (let i = 0; i < screens.count; i++) ws.setDesktopImageURLForScreenOptionsError(url, screens.objectAtIndex(i), $.NSDictionary.dictionary, null);
      }' "$f"
    '';
  };

  # Mod+R on niri (niri-reset): reconnect every paired Bluetooth device, then
  # restart the network (here: Wi-Fi off and on, a few seconds without network).
  home.file.".local/bin/mac-reset" = {
    executable = true;
    text = ''
      #!/bin/sh
      ${pkgs.blueutil}/bin/blueutil --paired 2>/dev/null | /usr/bin/sed -nE 's/^address: ([0-9a-f-]+),.*/\1/p' | while read -r mac; do
        ${pkgs.blueutil}/bin/blueutil --connect "$mac" >/dev/null 2>&1 &
      done
      dev=$(/usr/sbin/networksetup -listallhardwareports | /usr/bin/awk '/Wi-Fi/ {getline; print $2; exit}')
      /usr/sbin/networksetup -setairportpower "$dev" off
      /bin/sleep 1
      /usr/sbin/networksetup -setairportpower "$dev" on
    '';
  };

  # Cmd+Shift+C closes the terminal as on niri (no title bar, so OmniWM cannot).
  # Merged with the shared module's bindings.
  programs.alacritty.settings.keyboard.bindings = [
    {
      key = "C";
      mods = "Command|Shift";
      action = "Quit";
    }
  ];

  # The app itself is copied to /Applications by profiles/macos (TCC keys the
  # Accessibility and Input Monitoring grants on the bundle path, so it cannot
  # run from the store). This agent keeps it running; the app's own
  # "Start at Login" login item stays off so there is a single source of truth.
  launchd.agents.omniwm = {
    enable = true;
    config = {
      ProgramArguments = ["/Applications/OmniWM.app/Contents/MacOS/OmniWM"];
      RunAtLoad = true;
      KeepAlive = {
        Crashed = true;
        SuccessfulExit = false;
      };
      ProcessType = "Interactive";
      StandardOutPath = "/tmp/omniwm.log";
      StandardErrorPath = "/tmp/omniwm.err.log";
    };
  };
}
