# "Claude 2": a second Claude Desktop for a second account.
#
# The profile is separated by Electron's --user-data-dir. CLAUDE_USER_DATA_DIR,
# which most guides mention, is ignored by the signed builds.
#
# The Wayland app_id comes from desktopName in app.asar's package.json and no
# flag or variable overrides it, so the variant carries its own app.asar with
# that one string changed. An asar indexes its files by offset: the replacement
# must keep the same length, hence "Claud2" and not "Claude2". Everything else
# is a symlink to the stock package, except the binary: Chromium resolves its
# own directory through /proc/self/exe.
{ pkgs, claudeDesktop }:
let
  appId = "com.anthropic.Claud2";
  stock = "${claudeDesktop}/lib/claude-desktop";
in
pkgs.runCommandLocal "claude-desktop-2-${claudeDesktop.version}"
  {
    nativeBuildInputs = [
      pkgs.imagemagick
      pkgs.makeWrapper
    ];
    meta = claudeDesktop.meta // {
      description = "Claude Desktop, second account (own profile, indigo icon)";
      mainProgram = "claude-desktop-2";
    };
  }
  ''
    lib=$out/lib/claude-desktop-2
    mkdir -p $lib $out/bin $out/share/applications

    ln -s ${stock}/* $lib/
    rm $lib/claude-desktop $lib/resources
    mkdir $lib/resources
    ln -s ${stock}/resources/* $lib/resources/
    rm $lib/resources/app.asar

    cp ${stock}/claude-desktop $lib/claude-desktop
    cp ${stock}/resources/app.asar $lib/resources/app.asar
    chmod u+w $lib/resources/app.asar
    LC_ALL=C sed -i 's/\("desktopName": \{0,1\}"\)com\.anthropic\.Claude\.desktop"/\1${appId}.desktop"/' \
      $lib/resources/app.asar
    # Fail at build time if a bump changes the string or shifts the offsets.
    grep -aqE '"desktopName": ?"${appId}\.desktop"' $lib/resources/app.asar
    [ "$(stat -c %s $lib/resources/app.asar)" = "$(stat -Lc %s ${stock}/resources/app.asar)" ]

    # Same artwork, hue rotated from coral to indigo.
    for png in ${claudeDesktop}/share/icons/hicolor/*/apps/claude-desktop.png; do
      size=$(basename $(dirname $(dirname $png)))
      mkdir -p $out/share/icons/hicolor/$size/apps
      magick $png -modulate 100,100,30 $out/share/icons/hicolor/$size/apps/claude-desktop-2.png
    done

    # No MimeType: claude:// links keep opening the first app.
    sed -e 's/^Name=Claude$/Name=Claude 2/' \
        -e 's/^Exec=claude-desktop/Exec=claude-desktop-2/' \
        -e 's/^Icon=.*/Icon=claude-desktop-2/' \
        -e 's/^StartupWMClass=.*/StartupWMClass=${appId}/' \
        -e '/^MimeType=/d' \
        ${claudeDesktop}/share/applications/com.anthropic.Claude.desktop \
        > $out/share/applications/${appId}.desktop

    # runtimeLibs and --password-store: see ./package.nix.
    makeWrapper $lib/claude-desktop $out/bin/claude-desktop-2 \
      --add-flags "--no-sandbox" \
      --add-flags "--password-store=gnome-libsecret" \
      --add-flags '--user-data-dir="''${XDG_CONFIG_HOME:-$HOME/.config}/Claude-2"' \
      --prefix XDG_DATA_DIRS : "${pkgs.xdg-utils}/share:${pkgs.gtk3}/share" \
      --prefix LD_LIBRARY_PATH : "${claudeDesktop.runtimeLibs}" \
      --set CHROME_DESKTOP "${appId}.desktop"
  ''
