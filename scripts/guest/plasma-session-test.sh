#!/bin/bash
# Restarts the REAL Plasma session of a throwaway Fedora KDE live guest, once
# in software and once with KWin and the apps on Zink over our GPU, and
# measures each (Documentation/GPU.md, stage 5). It writes user config and
# restarts the display manager: only for a live guest, never an installed VM.
#
# KWin renders on renderD129 (ours, no outputs) and shows on card0 (the
# framework's display). It has no GPU path between them, so it reads each
# frame back and copies it into a card0 buffer.
#
# Run kwin-zink-test.sh with RUNS=none first (Mesa 26.3.2, glmark2).
# Use, on the serial console: bash plasma-session-test.sh [software] [zink]
#      SOAK=720 ... also opens and closes apps for that many seconds
# Needs scanout-grab.py as /tmp/grab.py.
grep -q rd.live.image /proc/cmdline || { echo "not a live guest; refusing"; exit 1; }
export XDG_RUNTIME_DIR=/run/user/$(id -u)
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
VENUS_ICD=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
TR=/sys/kernel/tracing
UNIT=plasma-kwin_wayland.service

ticks() { awk '{print $14 + $15}' "/proc/$1/stat" 2>/dev/null; }

flush_start() { # count RESOURCE_FLUSH (0x104): frames handed to the display
    sudo sh -c "echo 0 > $TR/tracing_on; echo > $TR/trace; echo 8192 > $TR/buffer_size_kb
        echo 'type == 0x104' > $TR/events/virtio_gpu/virtio_gpu_cmd_queue/filter
        echo 1 > $TR/events/virtio_gpu/virtio_gpu_cmd_queue/enable; echo 1 > $TR/tracing_on"
}
flush_stop() {
    sudo sh -c "echo 0 > $TR/tracing_on; echo 0 > $TR/events/virtio_gpu/virtio_gpu_cmd_queue/enable
        cat $TR/per_cpu/cpu*/stats" | awk '/^entries:/ {n += $2} /^overrun:/ {n += $2} END {print n + 0}'
}

measure() { # label, seconds or a command: display flushes and CPU while it runs
    local what=$1 k s c0 c1 p0 p1 t0 t1 n
    shift
    k=$(pgrep -x kwin_wayland | head -1); s=$(pgrep -x plasmashell | head -1)
    flush_start
    c0=$(ticks "$k"); p0=$(ticks "$s"); t0=$(date +%s.%N)
    "$@"
    t1=$(date +%s.%N); c1=$(ticks "$k"); p1=$(ticks "$s"); n=$(flush_stop)
    awk -v w="$what" -v n="$n" -v c="$((${c1:-0} - ${c0:-0}))" -v p="$((${p1:-0} - ${p0:-0}))" \
        -v t0="$t0" -v t1="$t1" -v hz="$(getconf CLK_TCK)" 'BEGIN { t = t1 - t0
        printf "-- %s: %.1f s, %d display flushes (%.1f/s), KWin CPU %.0f%%, plasmashell CPU %.0f%% of one core\n",
            w, t, n, n / t, 100 * c / hz / t, 100 * p / hz / t }'
}

grab() { # name
    sudo python3 /tmp/grab.py "/tmp/$1.png" && sudo chmod a+r "/tmp/$1.png"
}

rss() { awk '/^VmRSS/ {printf "%d", $2 / 1024}' "/proc/$1/status" 2>/dev/null; }

status() { # one line: what the guest side looks like now
    local k s
    k=$(pgrep -x kwin_wayland | head -1); s=$(pgrep -x plasmashell | head -1)
    echo "-- soak $((SECONDS - T0)) s, $1: KWin $k $(rss "$k") MB, plasmashell $s $(rss "$s") MB," \
        "guest free $(awk '/^MemAvailable/ {printf "%d", $2 / 1024}' /proc/meminfo) MB${2:+, $2}"
}

soak() { # seconds, KEY=VALUE...: open, load and close apps over and over
    local end n=0 pids a fps sig t T0=$SECONDS
    end=$((SECONDS + $1))
    shift
    status "start"
    while [ $SECONDS -lt $end ]; do
        n=$((n + 1)); pids=""
        for a in konsole dolphin kwrite; do
            command -v $a >/dev/null || continue
            env "$@" QT_QPA_PLATFORM=wayland $a >/dev/null 2>&1 &
            pids="$pids $!"
        done
        sleep 8
        flush_start; t=$SECONDS
        fps=$(env "$@" timeout 40 glmark2-es2-wayland --swap-mode immediate -b texture:duration=5 -b desktop:duration=5 2>&1 |
            grep -oE 'FPS: [0-9]+' | tr '\n' ' ')
        fps="$fps, $(($(flush_stop) / (SECONDS - t + (SECONDS == t)))) flushes/s, locker $(pgrep -c kscreenlocker)"
        # Every third round the apps die without cleaning up (SIGKILL)
        sig=TERM; [ $((n % 3)) = 0 ] && sig=KILL
        kill -$sig $pids 2>/dev/null
        wait $pids 2>/dev/null
        sleep 4
        status "round $n (SIG$sig)" "glmark2 $fps"
    done
    sleep 60
    status "after 60 s idle"
    echo "-- guest kernel, GPU lines: $(sudo dmesg | grep -iE 'virtio.?gpu|drm' | grep -iE 'error|fail|timed? ?out|response' | sort | uniq -c | tail -5)"
}

session() { # label, KEY=VALUE...
    local label=$1 since k p old
    shift
    echo "== real Plasma session: $label ($*)"
    mkdir -p ~/.config/environment.d ~/.config/systemd/user/$UNIT.d
    printf '%s\n' "$@" >~/.config/environment.d/90-gpu-test.conf
    { echo "[Service]"; printf 'Environment="%s"\n' "$@" "QT_LOGGING_RULES=kwin_*.debug=true"
    } >~/.config/systemd/user/$UNIT.d/90-gpu-test.conf
    # Nobody moves the mouse here: without this, Plasma locks the screen and
    # turns it off after some minutes, and nothing is composited (run 37).
    printf '[Daemon]\nAutolock=false\nLockOnResume=false\n' >~/.config/kscreenlockerrc
    printf '[AC][Display]\nDimDisplayWhenIdle=false\nTurnOffDisplayWhenIdle=false\n\n[AC][SuspendAndShutdown]\nAutoSuspendAction=0\n' \
        >~/.config/powerdevilrc
    since=$(date '+%Y-%m-%d %H:%M:%S')
    old=$(pgrep -x kwin_wayland | head -1)
    sudo systemctl daemon-reload
    sudo systemctl stop display-manager
    # The serial login keeps the user's systemd running, and with it the old
    # session's KWin and shell: stop them too, or the next session fails.
    timeout 40 systemctl --user stop plasma-workspace-wayland.target graphical-session.target $UNIT
    for i in $(seq 20); do pgrep -x 'kwin_wayland|plasmashell' >/dev/null || break; sleep 1; done
    pgrep -xl 'kwin_wayland|plasmashell|startplasma-way' | sed 's/^/-- still running after the stop: /'
    systemctl --user reset-failed
    # Leftovers of the old session's environment would win over environment.d
    systemctl --user unset-environment KWIN_RENDER_NODES MESA_LOADER_DRIVER_OVERRIDE VK_DRIVER_FILES
    systemctl --user daemon-reload
    sudo systemctl start display-manager
    sleep 35
    k=$(pgrep -x kwin_wayland | head -1)
    echo "-- kwin_wayland pid ${k:-none}, user $(ps -o user= -p "${k:-0}"), $(systemctl --user is-active $UNIT)"
    if [ -z "$k" ] || [ "$k" = "$old" ]; then
        echo "-- no new KWin (old pid ${old:-none}); not measuring"
        systemctl --user --no-pager status $UNIT | tail -25
        journalctl --user -b --since "$since" --no-pager -o cat | tail -40 | cut -c1-200
        sudo journalctl -b -u display-manager --since "$since" --no-pager -o cat | tail -20 | cut -c1-200
        return
    fi
    gdbus call --session --dest org.kde.KWin --object-path /KWin --method org.kde.KWin.supportInformation 2>&1 |
        sed 's/\\n/\n/g' | grep -E '^Name:|Compositing Type|renderer string|OpenGL version string|Geometry|Refresh|Atomic' | head -12
    for p in kwin_wayland plasmashell; do
        for i in $(pgrep -x $p); do
            echo "-- $p $i maps: $(sudo grep -oE 'libvulkan_[a-z_]+\.so|zink_dri\.so|libgallium[^ ]*\.so' /proc/$i/maps | sort -u | tr '\n' ' ')"
            echo "   opened: $(sudo ls -l /proc/$i/fd | grep -oE '/dev/(dri/[a-zA-Z0-9]+|udmabuf)' | sort | uniq -c | tr -s ' \n' ' ')"
        done
    done
    grab "$label-desktop"
    export WAYLAND_DISPLAY=$(cd $XDG_RUNTIME_DIR && ls -d wayland-? | head -1)
    measure "idle desktop" sleep 8
    env "$@" QT_QPA_PLATFORM=wayland konsole >/tmp/konsole-$label.log 2>&1 &
    sleep 6
    grab "$label-konsole"
    (sleep 14; grab "$label-glmark" >/tmp/grab-$label.txt 2>&1) &
    measure "glmark2 fullscreen" env "$@" timeout 90 glmark2-es2-wayland --fullscreen --swap-mode immediate \
        -b build:use-vbo=true:duration=8 -b texture:duration=8 -b effect2d:duration=8 -b desktop:duration=8 \
        >/tmp/glmark-$label.txt 2>&1
    grep '^-- glmark2' /tmp/glmark-$label.txt; cat /tmp/grab-$label.txt
    grep -E 'GL_RENDERER|\] |Score|rror|Surface Size' /tmp/glmark-$label.txt | head -20
    if [ "${SOAK:-0}" -gt 0 ]; then
        pkill -x konsole; sleep 2
        soak "$SOAK" "$@"
        grab "$label-after"
    fi
    echo "-- KWin still pid $(pgrep -x kwin_wayland | tr '\n' ' ')(was $k); restarts: $(systemctl --user show -p NRestarts --value $UNIT)"
    echo "-- KWin journal, filtered:"
    journalctl --user -b --since "$since" --no-pager -o short _COMM=kwin_wayland | sed "s/^[^:]* \([0-9:]*\) .*kwin_wayland\[[0-9]*\]:/\1/" |
        grep -iE 'primary GPU|render device|import|kwin_drm|mesa|vulkan|error|fail|layer' |
        cut -c1-220 | sort | uniq -c | sort -rn | head -25
    echo "-- crashes: $(coredumpctl --no-pager --no-legend list --since "$since" 2>/dev/null | tail -8)"
}

for r in ${*:-software zink}; do
    case $r in
    software) session software KWIN_RENDER_NODES=/dev/dri/renderD128 LIBGL_ALWAYS_SOFTWARE=1 ;;
    zink)
        # MESA_LOADER_DRIVER_OVERRIDE also turns KWin's software device
        # (/dev/udmabuf) into Zink on lavapipe. KWin then takes it for a real
        # GPU and prefers it, because it is the device it pairs with card0
        # (run 35). Without it, only our GPU is left to render on.
        sudo rm -f /dev/udmabuf
        session zink KWIN_RENDER_NODES=/dev/dri/renderD129 MESA_LOADER_DRIVER_OVERRIDE=zink VK_DRIVER_FILES=$VENUS_ICD ;;
    esac
done
for f in ${SHOTS:-zink-desktop zink-konsole zink-glmark}; do
    [ -s /tmp/$f.png ] && [ "$(stat -c %s /tmp/$f.png)" -lt 900000 ] || continue
    echo "== SHOT-BEGIN $f $(md5sum </tmp/$f.png | cut -c1-32)"
    base64 -w 76 /tmp/$f.png
    echo "== SHOT-END $f"
done
