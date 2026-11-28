#!/bin/sh
# Cmd+Shift+S (paneru, Mac de marc) : capture d'ecran interactive, rangee dans
# ~/media/screenshots ET copiee dans le presse-papiers. C'est l'equivalent du
# "Print" de niri (grim | tee fichier | wl-copy) : fichier + clipboard.
#
# PIEGE verifie le 28/11/2026 sur macOS 26 : `screencapture -c <fichier>` ne fait
# PAS les deux. Avec -c le fichier n'est jamais ecrit (rc=0, presse-papiers
# rempli, aucun fichier sur le disque). Deux etapes sont donc obligatoires.
# pbcopy ne prend pas d'image : la copie d'un PNG passe par osascript.

PATH="/usr/bin:/bin:/usr/sbin:/sbin"
export PATH

dir="$HOME/media/screenshots"
mkdir -p "$dir" || exit 1
f="$dir/$(date +%Y-%m-%d_%H-%M-%S).png"

# Interactif : Esc annule (rc != 0, aucun fichier) -> on sort en silence.
screencapture -i "$f" || exit 0
[ -s "$f" ] || exit 0

# «class PNGf» : on met l'IMAGE dans le presse-papiers, pas le chemin.
osascript -e "set the clipboard to (read (POSIX file \"$f\") as «class PNGf»)"
