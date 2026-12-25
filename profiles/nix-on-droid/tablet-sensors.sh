#!/system/bin/sh
# Lenovo TB-J706F on LineageOS (GSI): auto-rotation is always a quarter turn off.
#
# The vendor declares the motion sensors in a portrait frame, but the panel is
# natively landscape and a GSI lacks Lenovo's framework patch that made up for
# it. This turns the declared mounting of the accelerometer, gyroscope and
# magnetometer by a quarter turn, so every app gets the right axes too.
#
# Runs as /data/adb/post-fs-data.d/nod-early.sh (Magisk, before the sensor
# services start; installed by `nod-root-sshd.sh install`). Nothing is written to
# /vendor nor to the persist partition: corrected copies are mounted over them.
#
#   undo:  rm /data/adb/post-fs-data.d/nod-early.sh, then reboot
#   test:  sh nod-early.sh prepare    (writes the copies, mounts nothing)

W=/data/adb/nod-sensors
CONF=/vendor/etc/sensors/config
REG=/mnt/vendor/persist/sensors/registry
CHIPS="bmi160 bmi26x mmc5603x"

[ "$(getprop ro.product.vendor.model)" = "Lenovo TB-J706F" ] || exit 0
mkdir -p $W/config && chmod 755 $W $W/config || exit 1

# New x = old y, new y = -(old x); z does not move. (The opposite turn was tried
# on the device: the picture came out upside down.)
turn() { # <file>: rewrites the "data" of x and y inside the .orient group
  awk '
    function neg(a) { return (substr(a,1,1) == "-" ? "+" : "-") substr(a,2) }
    { line[NR] = $0 }
    /orient"/ { on = 1 }
    on && /"[xyz]" *:/ { match($0, /"[xyz]" *:/); axis = substr($0, RSTART + 1, 1) }
    on && /"data" *: *"[+-][xyz]"/ {
      match($0, /"[+-][xyz]"/); val[axis] = substr($0, RSTART + 1, 2); at[axis] = NR
      if (axis == "z") on = 0
    }
    END {
      if (!at["x"] || !at["y"] || !at["z"]) exit 1
      new["x"] = val["y"]; new["y"] = neg(val["x"])
      for (i = 1; i <= NR; i++) {
        for (a in new) if (i == at[a]) sub(/"[+-][xyz]"/, "\"" new[a] "\"", line[i])
        print line[i]
      }
    }' "$1"
}

for c in $CHIPS; do
  f=sdmmagpie_${c}_0.json
  turn $CONF/$f > $W/config/$f && [ -s $W/config/$f ] || exit 1
  chmod 644 $W/config/$f && chcon u:object_r:vendor_configs_file:s0 $W/config/$f || exit 1
done

# The sensor service rebuilds this registry from the files above at each boot.
# It keeps the calibration too, hence a copy that stays rather than a tmpfs.
if [ ! -d $W/registry ]; then
  rm -rf $W/registry.new
  cp -a $REG $W/registry.new \
    && chcon -R u:object_r:vendor_persist_sensors_file:s0 $W/registry.new \
    && mv $W/registry.new $W/registry || exit 1
fi

# Never keep a mounting computed from an earlier version of this script.
rm -f $W/registry/registry/*_platform.orient

[ "$1" = prepare ] && exit 0

# Safety: if the previous boot never completed with this in place, skip it once.
if [ -e $W/booting ]; then rm -f $W/booting; exit 0; fi
touch $W/booting
(
  until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 5; done
  rm -f $W/booting
) </dev/null >/dev/null 2>&1 &

mount -o bind $W/registry $REG || exit 1
for c in $CHIPS; do
  mount -o bind $W/config/sdmmagpie_${c}_0.json $CONF/sdmmagpie_${c}_0.json
done
