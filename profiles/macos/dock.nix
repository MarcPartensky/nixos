# Dock de macOS, declaratif : les epingles et les reglages qui les gouvernent
# vivent ici, plus dans com.apple.dock. Switch : `just mac`.
#
# Etat releve le 12/12/2026 avec
#   defaults export com.apple.dock - | plutil -convert xml1 -o - -
# et reproduit a l'ordre pres. Trois corrections par rapport au releve :
#   * Lightning.app etait epingle depuis ~/Downloads (le .dmg, pas l'app) ;
#     l'app installee est ~/Applications/Lightning.app ;
#   * Chromium suit my.chromiumHermes.package, donc un bump de version ne
#     laisse plus une epingle pointant vers un store path disparu ;
#   * les deux apps servies par home-manager (Supersonic, Lightning) sont
#     epinglees dans ~/Applications, la ou home-manager les installe.
#
# UNE SEULE SOURCE, et pourquoi un garde en plus du switch : nix-darwin ne
# reecrit persistent-apps qu'AU MOMENT du switch. Entre deux switches, une app
# qui s'ajoute au Dock (installeur, glisser-deposer, « Keep in Dock ») reste en
# place, et le Dock devient la somme de deux sources. Le garde ci-dessous
# (launchd : au login, puis toutes les 30 min) reapplique la meme liste par un
# `defaults write` complet, et seulement si elle a derive : une epingle ajoutee
# a la main ne survit plus a la demi-heure. Ce n'est pas un second systeme,
# c'est le meme fichier lu deux fois (switch et garde consomment tous les deux
# config.system.defaults.dock).
#
# Ce qui n'est PAS ici : les apps elles-memes. Le Dock reference des chemins ;
# une app absente donne une icone « ? ». Installer/depaqueter reste le travail
# de homebrew.nix / home-manager / des derivations.
{
  config,
  pkgs,
  lib,
  ...
}: let
  # Le Chromium « agent » est construit par modules/home/chromium-hermes
  # (derivation locale, nixpkgs n'a pas de build darwin) et expose par l'option
  # my.chromiumHermes.package. On lit l'option au lieu de reconstruire la
  # derivation : sinon les deux peuvent diverger sur la version ou le hash.
  chromium = config.home-manager.users.marc.my.chromiumHermes.package;

  homeDirectory = "/Users/marc";

  # --- Garde d'application -------------------------------------------------
  # On relit les options APRES l'`apply` de nix-darwin : `persistent-apps` vaut
  # alors une liste de tuiles ({tile-data.file-data._CFURLString; ...}),
  # exactement ce que le switch ecrit dans com.apple.dock. Le garde et le
  # switch ecrivent donc le meme plist, au caractere pres.
  dockConfig = config.system.defaults.dock;

  # Plist XML generique depuis une valeur Nix (dict / array / string / int),
  # pour ne pas re-encoder a la main la forme des tuiles.
  toPlist = value:
    if builtins.isBool value
    then "<${if value then "true" else "false"}/>"
    else if builtins.isInt value
    then "<integer>${toString value}</integer>"
    else if builtins.isString value
    then "<string>${lib.escapeXML value}</string>"
    else if builtins.isList value
    then "<array>${lib.concatMapStrings toPlist value}</array>"
    else if builtins.isAttrs value
    then "<dict>${
      lib.concatStrings (lib.mapAttrsToList (k: v: "<key>${lib.escapeXML k}</key>${toPlist v}") value)
    }</dict>"
    else throw "dock.nix: unrepresentable plist value";

  # Les tuiles d'apps portent un chemin POSIX, celles de dossiers une URL
  # file:// avec slash final : on ramene les deux a la meme forme, sinon la
  # comparaison du garde serait toujours fausse et il reecrirait pour rien.
  normPath = p: lib.removePrefix "file://" (lib.removeSuffix "/" p);
  tilePath = tile: normPath tile.tile-data.file-data._CFURLString;

  guard = pkgs.writeShellScript "dock-guard" ''
    set -eu

    want_apps=$(/bin/cat <<'APPS'
    ${lib.concatMapStrings (t: "${tilePath t}\n") dockConfig.persistent-apps}
    APPS
    )
    want_folders=$(/bin/cat <<'FOLDERS'
    ${lib.concatMapStrings (t: "${tilePath t}\n") dockConfig.persistent-others}
    FOLDERS
    )

    # Chemins seuls, normalises (file:// et slash final retires, %20 decode :
    # `defaults read` sort une URL percent-encodee alors que nos tuiles portent
    # le chemin POSIX brut) : comparer ca suffit a voir une epingle ajoutee,
    # retiree ou deplacee.
    current() {
      /usr/bin/defaults read com.apple.dock "$1" 2>/dev/null \
        | /usr/bin/sed -n 's/.*_CFURLString" = "\(.*\)";/\1/p' \
        | /usr/bin/sed -e 's|^file://||' -e 's|/*$||' -e 's|%20| |g' || true
    }

    drift=0
    if [ "$(current persistent-apps)" != "$want_apps" ]; then drift=1; fi
    if [ "$(current persistent-others)" != "$want_folders" ]; then drift=1; fi
    if [ "$drift" -eq 0 ]; then exit 0; fi

    /usr/bin/defaults write com.apple.dock persistent-apps '${toPlist dockConfig.persistent-apps}'
    /usr/bin/defaults write com.apple.dock persistent-others '${toPlist dockConfig.persistent-others}'
    /usr/bin/killall Dock || true
  '';
in {
  system.defaults.dock = {
    autohide = true;
    mineffect = "genie";
    minimize-to-application = false;
    show-recents = true;
    tilesize = 59;
    wvous-br-corner = 14; # coin bas-droit : Quick Note

    persistent-apps = [
      "/System/Applications/Calendar.app"
      "/System/Applications/System Settings.app"
      "/Applications/Signal.app"
      "/Applications/Tor Browser.app"
      "/Applications/Bitwarden.app"
      "/Applications/electron-mail.app"
      "/Applications/Prism Launcher.app"
      "/Applications/Alacritty.app"
      "/Applications/kitty.app"
      "/Applications/Spotify.app"
      "/Applications/Thunderbird.app"
      "/Applications/LibreWolf.app"
      "/Applications/Firefox.app"
      "/Applications/Zen.app"
      "/Applications/Claude.app"
      "/Applications/Claude 2.app"
      "/Applications/Hermes.app"
      "${homeDirectory}/Applications/Lightning.app"
      "/Applications/thClaws.app"
      "${homeDirectory}/Applications/Supersonic.app"
      "/Applications/Discord.app"
      "${chromium}/Applications/Chromium.app"
    ];

    persistent-others = [
      {
        folder = {
          path = "/Applications";
          arrangement = "name";
          displayas = "stack";
          showas = "automatic";
        };
      }
      {
        folder = {
          path = "${homeDirectory}/Downloads";
          arrangement = "date-added";
          displayas = "stack";
          showas = "fan";
        };
      }
    ];
  };

  # Garde : la liste revient a celle du flake au login, et dans les 30 min qui
  # suivent une derive. Rien n'est touche si elle est deja conforme (pas de
  # killall Dock inutile).
  launchd.user.agents.dock-guard = {
    serviceConfig = {
      ProgramArguments = ["${guard}"];
      RunAtLoad = true;
      StartInterval = 1800;
      StandardOutPath = "/tmp/dock-guard.log";
      StandardErrorPath = "/tmp/dock-guard.err";
    };
  };
}
