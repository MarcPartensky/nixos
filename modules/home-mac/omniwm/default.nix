{pkgs, lib, ...}:
let
  # OmniWM = the macOS WM closest to niri on the Linux side
  # (modules/home/niri): scrolling columns, vertical-ish workspaces and,
  # above all, an Overview that zooms out every workspace (Mod+Space in niri).
  # Replaced Paneru on 07/12/2026: Paneru's overview only navigates with the
  # arrow keys and numeric badges, OmniWM takes the same hjkl keymap as niri.
  #
  # niri's Mod (= Super) becomes Command. The macOS shortcuts taken by apps
  # (Cmd+V paste, Cmd+C copy, Cmd+Q quit) are NOT hijacked: the corresponding
  # niri commands sit on Cmd+Shift or Option. The one exception is Mod+Space:
  # Spotlight's Cmd+Space is disabled on this Mac, so Cmd+Space is niri's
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
      -- niri: no gaps (modules/home/niri has no layout padding)
      gaps = {
        size = 0,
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
      },
      -- niri: overview.zoom = 0.2, which OmniWM clamps to its 50-150% range
      overview = { zoom = 0.5 },
      general = {
        defaultLayoutType = "niri",
        -- CLI bridge: the only way to query or drive OmniWM from a script
        -- (omniwmctl command|query ...). Without it omniwmctl answers
        -- NSPOSIXErrorDomain Code=2 "No such file or directory".
        ipcEnabled = true,
        -- Pinned, not left to the default: with nine workspaces, Cmd+J at 9 has
        -- to land on 1 (verified: next at 9 -> 1, prev at 1 -> 9).
        workspaceSwitchWrapAround = true,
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
          bundleId = "${bundle}",
          assignToWorkspace = "${row.workspace}",
          assignToWorkspaceForAllWindows = true,${lib.optionalString (row.maximized or false)
            "\n          layout = \"tile\",\n          initialContainerPrimarySpan = 1.0,"
          }
        })
      '')
      row.macBundleIds)
    desktopWorkspaces;

  initLuau = pkgs.writeText "omniwm-init.luau" ''
    -- OmniWM keymap: the mirror of marc's niri config
    -- (modules/home/niri/default.nix) and of the former Paneru config
    -- (modules/home-mac/paneru, before 07/12/2026).
    --
    -- Settings keeps every default (Option+arrows, Option+1..9, Option+Shift+O
    -- for Overview...); these bindings are added on top, and a script binding
    -- wins over the same chord in Settings.

    -- Load marker: read it with
    --   log show --last 5m --predicate 'subsystem == "com.barut.OmniWM" AND category == "config"'
    -- pcall on purpose: a logging helper must never reject the whole keymap.
    pcall(function() omniwm.log("hermes omniwm init.luau loaded") end)

    -- --- Applications: niri Mod+Return / Mod+F / Alt+L ---------------------
    omniwm.keymap.set("Command+Return", omniwm.act.openApp("org.alacritty"))
    omniwm.keymap.set("Option+F", omniwm.act.openApp("org.mozilla.librewolf"))
    -- No os.getenv: the Luau sandbox has no os.getenv (nil), which made
    -- Option+L fail with "attempt to call a nil value" (09/12/2026).
    -- Home is hardcoded, as for mac-screenshot below.
    omniwm.keymap.set("Option+L", omniwm.act.launch({ "/usr/bin/open", "-a", "Finder", "/Users/marc" }))
    -- niri Mod+D opens wofi (application launcher): same chord, same job.
    omniwm.keymap.set("Command+D", omniwm.cmd.openCommandPalette("applications"))

    -- --- Overview: niri Mod+Space -------------------------------------------
    -- Spotlight's Cmd+Space is already off on this Mac (com.apple.symbolichotkeys
    -- id 64, enabled = false), so Cmd+Space is free and becomes niri's
    -- Mod+Space -> toggle-overview. Cmd+Shift+Space stays as an alias.
    omniwm.keymap.set("Command+Space", omniwm.cmd.toggleOverview())
    omniwm.keymap.set("Command+Shift+Space", omniwm.cmd.toggleOverview())

    -- --- Navigation: the niri keymap, chord for chord ----------------------
    -- niri (modules/home/niri/default.nix): Mod+H/L = focus column, Mod+J/K =
    -- workspace down/up, Mod+arrows = same focus, Mod+1..9 = workspace i,
    -- Alt+1..9 = move window to workspace i. Mod = Command here.
    -- The grid, made total. The workspaces are the rows of the grid, the
    -- columns inside a workspace the cells. niri's Mod+H/L walk columns and
    -- Mod+J/K walk workspaces; on this Mac that reads as broken because a
    -- workspace with a single column makes h/l a no-op, and workspaces 5..9
    -- are empty so j/k land on a blank screen. So h/l fall back to the
    -- adjacent workspace at the column edge, and j/k walk the populated
    -- workspaces in order and WRAP (4 -> 1), never landing on an empty one:
    -- a key that changes nothing reads as a dead chord. Cmd+1..9 still jumps
    -- anywhere on purpose, empty workspaces included.
    local function columnTowards(ctx, side)
      for _, column in pairs(ctx.columns or {}) do
        if column.viewport == side then return true end
      end
      return false
    end

    local function rectOf(window)
      local f = window and window.frame
      if not f then return nil end
      return { x = f.x, y = f.y, w = f.width, h = f.height }
    end

    local function sharesRow(a, b)
      return a.y < b.y + b.h and b.y < a.y + a.h
    end

    -- Horizontal move = nearest window to the left/right ON THE SAME ROW, by
    -- geometry, not by column index. `command focus left|right` walks columns,
    -- so a row of windows that live side by side inside one column, a dwindle
    -- grid, or a tabbed column whose frames overlap all make the plain command
    -- a no-op, and the chord then reads as dead. Comparing frames works for
    -- every layout: niri columns, dwindle cells, and mixed rows.
    local function focusTowards(ctx, side)
      local current
      for _, w in pairs(ctx.workspaceWindows or {}) do
        if w.id == ctx.windowId then current = w end
      end
      local cur = rectOf(current)
      if not cur then return false end
      local best, bestScore
      for _, w in pairs(ctx.workspaceWindows or {}) do
        -- No `visible` test here: a column scrolled out of the viewport is
        -- still on this row and focusing it is what scrolls the layout back
        -- (verified: `window focus <id>` rewrote the frames and brought the
        -- column on screen). Skip only the other tabs of the same column and
        -- floating windows, which have no place in the row.
        if w.id ~= ctx.windowId and w.floating ~= true and w.hiddenReason ~= "tab-inactive" then
          local r = rectOf(w)
          if r and sharesRow(cur, r) then
            local delta = side == "right" and (r.x - cur.x) or (cur.x - r.x)
            if delta > 1 then
              -- Nearest edge first, then nearest vertical centre, so a row of
              -- windows keeps a straight line instead of jumping diagonally.
              local dy = math.abs((r.y + r.h / 2) - (cur.y + cur.h / 2))
              local score = delta * 1000 + dy
              if not bestScore or score < bestScore then
                best, bestScore = w, score
              end
            end
          end
        end
      end
      if not best then return false end
      omniwm.dispatch("window", "focus", best.id)
      return true
    end

    local function stepWorkspace(ctx, step)
      local rows = {}
      for _, row in pairs(ctx.workspaces or {}) do table.insert(rows, row) end
      table.sort(rows, function(a, b) return (a.number or 0) < (b.number or 0) end)
      if #rows == 0 then
        return omniwm.cmd.switchWorkspace(step > 0 and "next" or "prev")
      end
      local current
      for i, row in ipairs(rows) do
        if row.current == true or row.focused == true then current = i end
      end
      if not current then
        return omniwm.cmd.switchWorkspace(step > 0 and "next" or "prev")
      end
      for offset = 1, #rows - 1 do
        local i = ((current - 1 + offset * step) % #rows) + 1
        local counts = rows[i].windowCounts
        if counts and (counts.total or 0) > 0 then
          return omniwm.cmd.switchWorkspace(rows[i].number or i)
        end
      end
      -- Every other workspace is empty (a single populated workspace, or
      -- none at all): stay where we are instead of jumping to a blank grid
      -- row. Cmd+1..9 still reaches an empty workspace on purpose.
      return omniwm.cmd.switchWorkspace(rows[current].number or current)
    end

    omniwm.keymap.set("Command+H", function(ctx)
      if focusTowards(ctx, "left") then
        return
      end
      -- No window to the left on this row: keep the grid walk (previous
      -- workspace) instead of a dead chord.
      if columnTowards(ctx, "before") then
        omniwm.dispatch(omniwm.cmd.focus("left"))
      else
        omniwm.dispatch(stepWorkspace(ctx, -1))
      end
    end, { reads = { "columns", "workspaceWindows", "workspaces" } })

    omniwm.keymap.set("Command+L", function(ctx)
      if focusTowards(ctx, "right") then
        return
      end
      if columnTowards(ctx, "after") then
        omniwm.dispatch(omniwm.cmd.focus("right"))
      else
        omniwm.dispatch(stepWorkspace(ctx, 1))
      end
    end, { reads = { "columns", "workspaceWindows", "workspaces" } })

    omniwm.keymap.set("Command+J", function(ctx)
      omniwm.dispatch(stepWorkspace(ctx, 1))
    end, { reads = { "workspaces" } })

    omniwm.keymap.set("Command+K", function(ctx)
      omniwm.dispatch(stepWorkspace(ctx, -1))
    end, { reads = { "workspaces" } })
    -- Arrows keep niri's extra bindings: left/right columns, up/down windows
    -- inside the focused column (j/k already own the workspace axis).
    omniwm.keymap.set("Command+LeftArrow", omniwm.cmd.focus("left"))
    omniwm.keymap.set("Command+RightArrow", omniwm.cmd.focus("right"))
    omniwm.keymap.set("Command+UpArrow", omniwm.cmd.focus("up"))
    omniwm.keymap.set("Command+DownArrow", omniwm.cmd.focus("down"))

    -- --- Window and column movement (niri: move-window / move-column) -------
    omniwm.keymap.set("Command+Shift+H", omniwm.cmd.moveColumn("left"))
    omniwm.keymap.set("Command+Shift+L", omniwm.cmd.moveColumn("right"))
    omniwm.keymap.set("Command+Shift+J", omniwm.cmd.moveWindowDown())
    omniwm.keymap.set("Command+Shift+K", omniwm.cmd.moveWindowUp())
    -- Whole column to the workspace below/above (niri move-column-to-workspace).
    omniwm.keymap.set("Command+Option+J", omniwm.cmd.moveColumnToWorkspace("down"))
    omniwm.keymap.set("Command+Option+K", omniwm.cmd.moveColumnToWorkspace("up"))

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
    omniwm.keymap.set("Command+Shift+M", omniwm.act.launch({ "/usr/bin/open", "-a", "Mission Control" }))

    -- --- Numbered workspaces: niri Mod+1..9 / Alt+1..9 ---------------------
    -- niri: Mod+1..9 focuses workspace i, Alt+1..9 moves the window there.
    -- OmniWM defaults put workspace switching on Option+1..9; the script wins,
    -- so Option+1..9 becomes niri's move-window-to-workspace instead.
    for i = 1, 9 do
      omniwm.keymap.set("Command+" .. i, omniwm.cmd.switchWorkspace(i))
      omniwm.keymap.set("Option+" .. i, omniwm.cmd.moveToWorkspace(i))
      omniwm.keymap.set("Command+Shift+" .. i, omniwm.cmd.moveToWorkspace(i))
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

    -- Dialogs and floating windows never get tiled (niri/Paneru: floating).
    -- OmniWM refuses a rule with only a subrole matcher ("Set a bundle ID,
    -- app name, or title matcher"), so titleRegex ".*" carries the subrole.
    omniwm.rule({ id = "a9f6fd4c-dce1-4146-99aa-6db389d88386", titleRegex = ".*", axSubrole = "AXDialog", layout = "float" })
    omniwm.rule({ id = "ed0387d9-d9c3-442a-a866-3a278de698db", titleRegex = ".*", axSubrole = "AXFloatingWindow", layout = "float" })
  '';
in {
  xdg.configFile."omniwm/settings.luau".source = settingsLuau;
  xdg.configFile."omniwm/init.luau".source = initLuau;

  # Cmd+Shift+S: writes the PNG in ~/media/screenshots AND copies it to the
  # clipboard (see the script: `screencapture -c` is exclusive with a file
  # path, it takes two steps). Called by absolute path: OmniWM's PATH is
  # launchd's, not marc's shell.
  home.file.".local/bin/mac-screenshot" = {
    source = ./mac-screenshot.sh;
    executable = true;
  };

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
