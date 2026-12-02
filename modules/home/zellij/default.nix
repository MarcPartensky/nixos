{ lib, config, ... }:
let
  cfg = config.my.zellij;

  # Catppuccin Mocha, the palette the rest of the desktop uses (btop, GTK,
  # Hermes dashboard).
  mocha = {
    crust = "#11111b";
    mantle = "#181825";
    base = "#1e1e2e";
    surface0 = "#313244";
    text = "#cdd6f4";
    lavender = "#b4befe";
    blue = "#89b4fa";
    sapphire = "#74c7ec";
    sky = "#89dceb";
    teal = "#94e2d5";
    green = "#a6e3a1";
    yellow = "#f9e2af";
    peach = "#fab387";
    red = "#f38ba8";
    mauve = "#cba6f7";
    pink = "#f5c2e7";
  };

  # Zellij's stock catppuccin-mocha paints the unselected tab ribbons on the pale
  # text colour (#cdd6f4) and the selected ribbon green, which reads as a white
  # bar next to the rest of the desktop. This variant keeps the mocha surfaces
  # and makes lavender the only accent.
  # Keys: https://zellij.dev/documentation/themes
  barTheme = {
    text_unselected = {
      base = mocha.text;
      background = mocha.mantle;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.green;
      emphasis_3 = mocha.pink;
    };
    text_selected = {
      base = mocha.base;
      background = mocha.lavender;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.green;
      emphasis_3 = mocha.pink;
    };
    ribbon_selected = {
      base = mocha.base;
      background = mocha.lavender;
      emphasis_0 = mocha.red;
      emphasis_1 = mocha.peach;
      emphasis_2 = mocha.pink;
      emphasis_3 = mocha.blue;
    };
    ribbon_unselected = {
      base = mocha.text;
      background = mocha.surface0;
      emphasis_0 = mocha.red;
      emphasis_1 = mocha.text;
      emphasis_2 = mocha.blue;
      emphasis_3 = mocha.pink;
    };
    table_title = {
      base = mocha.lavender;
      background = mocha.crust;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.green;
      emphasis_3 = mocha.pink;
    };
    table_cell_selected = {
      base = mocha.base;
      background = mocha.lavender;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.green;
      emphasis_3 = mocha.pink;
    };
    table_cell_unselected = {
      base = mocha.text;
      background = mocha.mantle;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.green;
      emphasis_3 = mocha.pink;
    };
    list_selected = {
      base = mocha.base;
      background = mocha.lavender;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.green;
      emphasis_3 = mocha.pink;
    };
    list_unselected = {
      base = mocha.text;
      background = mocha.mantle;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.green;
      emphasis_3 = mocha.pink;
    };
    frame_selected = {
      base = mocha.lavender;
      background = mocha.crust;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.pink;
      emphasis_3 = mocha.green;
    };
    frame_highlight = {
      base = mocha.peach;
      background = mocha.crust;
      emphasis_0 = mocha.pink;
      emphasis_1 = mocha.peach;
      emphasis_2 = mocha.peach;
      emphasis_3 = mocha.peach;
    };
    frame_playing = {
      base = mocha.green;
      background = mocha.crust;
      emphasis_0 = mocha.peach;
      emphasis_1 = mocha.sky;
      emphasis_2 = mocha.pink;
      emphasis_3 = mocha.green;
    };
    exit_code_success = {
      base = mocha.green;
      background = mocha.crust;
      emphasis_0 = mocha.sky;
      emphasis_1 = mocha.mantle;
      emphasis_2 = mocha.pink;
      emphasis_3 = mocha.blue;
    };
    exit_code_error = {
      base = mocha.red;
      background = mocha.crust;
      emphasis_0 = mocha.yellow;
      emphasis_1 = mocha.text;
      emphasis_2 = mocha.text;
      emphasis_3 = mocha.text;
    };
    multiplayer_user_colors = {
      player_1 = mocha.lavender;
      player_2 = mocha.blue;
      player_3 = mocha.sapphire;
      player_4 = mocha.teal;
      player_5 = mocha.green;
      player_6 = mocha.yellow;
      player_7 = mocha.peach;
      player_8 = mocha.red;
      player_9 = mocha.mauve;
      player_10 = mocha.pink;
    };
  };
in
{
  options.my.zellij.autostart = lib.mkEnableOption "auto-launch of zellij in interactive shells";

  config.programs.zellij = {
    enable = true;
    enableZshIntegration = cfg.autostart;
    enableBashIntegration = cfg.autostart;
    attachExistingSession = true;  # attaches instead of creating a new session
    exitShellOnExit = true;        # quitting zellij closes the connection

    settings = {
      on_force_close = "detach";       # cutoff = detach, kills nothing
      session_serialization = true;    # restores sessions after reboot
      default_mode = "locked";         # no shortcut conflicts (Ctrl+g to unlock)
      # mkForce: since the catppuccin input bump, its home-manager module
      # also defines programs.zellij.settings.theme (value "catppuccin-mocha",
      # taken from catppuccin.flavor) and the eval fails with "conflicting definition
      # values" without an explicit priority. We keep marc's choice here.
      theme = lib.mkForce "catppuccin-mocha-lavender";
      default_layout = "compact";      # a single bar, more space
      pane_frames = false;
      scroll_buffer_size = 50000;
      copy_on_select = true;
      show_startup_tips = false;
      show_release_notes = false;

      # Ctrl+o belongs to the pane application: the Hermes TUI opens its model
      # picker with it (Ctrl+o), nvim opens Neo-tree. In "locked" mode zellij
      # takes only Ctrl+g, so both keep working. The session manager is bound
      # here so it can be opened without unlocking zellij first: Ctrl+Shift+o is
      # distinct from Ctrl+o under the kitty keyboard protocol, which zellij
      # requests and Alacritty implements.
      keybinds.locked._children = [
        {
          bind = {
            _args = [ "Ctrl Shift o" ];
            _children = [
              {
                LaunchOrFocusPlugin = {
                  _args = [ "session-manager" ];
                  _children = [
                    { floating = true; }
                    { move_to_focused_tab = true; }
                  ];
                };
              }
            ];
          };
        }
      ];
    };

    # A file dropped in themes/ has to be a whole `themes { <name> { ... } }`
    # document: the bare theme body makes zellij fail to parse its config at
    # startup ("Failed to parse Zellij configuration"), which would break the
    # shell autostart. home-manager only renders the body, so the wrapper is
    # written here.
    themes.catppuccin-mocha-lavender = ''
      themes {
        catppuccin-mocha-lavender {
      ${lib.hm.generators.toKDL { } barTheme}
        }
      }
    '';
  };
}
