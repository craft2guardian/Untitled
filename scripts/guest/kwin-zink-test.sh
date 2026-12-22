#!/bin/bash
# Stage 5: can KWin composite on Zink (OpenGL ES 2.0 on Venus)?
#
# Runs in the Fedora KDE live session as liveuser, from the serial console.
# It reports the KWin and Mesa versions, the DRM nodes and the live
# session's own compositing, then starts nested headless KWins
# (`kwin_wayland --virtual`, 1920x1080, each in its own D-Bus session) on
# Zink and on llvmpipe. In each it:
#   * asks KWin's supportInformation what it composites with;
#   * opens a Konsole and takes a screenshot with Spectacle;
#   * runs glmark2 (OpenGL ES 2.0, Wayland) as a client: --validate checks
#     each scene's pixels, then a timed run, during which it counts KWin's
#     presented frames (KWIN_LOG_PERFORMANCE_DATA) and KWin's CPU time, and
#     takes a second screenshot.
# Clients run on the same driver as their KWin.
#
# Use: bash kwin-zink-test.sh            (all steps)
#      SHOTS=1 bash kwin-zink-test.sh    (also print the screenshots as base64)
#      RUNS=zink FULL_LOG=1 VN_DEBUG=result bash kwin-zink-test.sh
#                                        (Zink only, whole KWin log, Venus errors)
#      RUNS=none bash kwin-zink-test.sh  (versions and the Mesa upgrade only)
#      TRACE=1 ...                       (count the virtio-gpu commands each
#                                        process queues in short windows, with the
#                                        guest kernel's virtio_gpu_cmd_queue
#                                        tracepoint; stop if KWin alone churns)
#      bash kwin-zink-test.sh traced CMD...  (run CMD inside one such window)
VENUS_ICD=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
GLMARK_SCENES=(-b build:use-vbo=true:duration=8 -b texture:duration=8 -b effect2d:duration=8 -b desktop:duration=8)
export XDG_RUNTIME_DIR=/run/user/$(id -u)

support_info() {
    gdbus call --session --dest org.kde.KWin --object-path /KWin \
        --method org.kde.KWin.supportInformation 2>&1 | sed 's/\\n/\n/g' |
        grep -iE 'error|compositing|opengl|glsl|renderer|driver|platform|backend|qpainter|egl|gpu|render node' | head -40
}

cpu_ticks() { # utime + stime of a process, in clock ticks
    awk '{print $14 + $15}' "/proc/$1/stat" 2>/dev/null
}

TR=/sys/kernel/tracing
VG_TOTAL=0
vg_trace_on() { # start counting virtio-gpu commands
    sudo sh -c "echo 0 > $TR/tracing_on; echo 8192 > $TR/buffer_size_kb; echo > $TR/trace;
        echo 1 > $TR/events/virtio_gpu/virtio_gpu_cmd_queue/enable; echo 1 > $TR/tracing_on"
}
vg_trace_report() { # label: total commands queued, then the busiest process and type pairs
    sudo sh -c "echo 0 > $TR/tracing_on; echo 0 > $TR/events/virtio_gpu/virtio_gpu_cmd_queue/enable"
    VG_TOTAL=$(sudo sh -c "cat $TR/per_cpu/cpu*/stats" |
        awk '/^entries:/ {e += $2} /^overrun:/ {o += $2} END {print e + o}')
    echo "-- [${SECONDS}s] virtio-gpu commands queued ($1): $VG_TOTAL"
    sudo cat "$TR/trace" | awk '/virtio_gpu_cmd_queue/ {
            comm = $1; sub(/-[0-9]+$/, "", comm)
            match($0, /type=0x[0-9a-f]+/); print comm, substr($0, RSTART, RLENGTH) }' |
        sort | uniq -c | sort -rn | head -12
}

frames() { # frames KWin has logged as presented
    cat /tmp/kwperf-"$1"/*.csv 2>/dev/null | grep -c '^[0-9]'
}

inner() { # runs inside dbus-run-session
    local label=$1
    local W="zk-$label"
    rm -rf "/tmp/kwperf-$label"
    mkdir -p "/tmp/kwperf-$label"
    (cd "/tmp/kwperf-$label" && KWIN_LOG_PERFORMANCE_DATA=1 exec kwin_wayland --virtual \
        --width 1920 --height 1080 --socket "$W") >"/tmp/kw-$label.log" 2>&1 &
    local K=$!
    sleep 10
    if ! kill -0 $K 2>/dev/null; then
        echo "kwin_wayland exited early"
        tail -40 "/tmp/kw-$label.log"
        return
    fi
    if [ "${TRACE:-0}" = 1 ]; then
        vg_trace_on
        sleep 8
        vg_trace_report "KWin alone, 8 s"
        echo "-- frames presented so far: $(frames "$label")"
        if [ "$VG_TOTAL" -gt 20000 ]; then
            echo "-- stopping: KWin alone churns; its log so far:"
            kill $K 2>/dev/null
            wait $K 2>/dev/null
            grep -v '^$' "/tmp/kw-$label.log" | uniq -c | tail -60
            return
        fi
    fi
    echo "-- supportInformation"
    support_info
    # KONSOLE_WAYLAND_DEBUG=1 logs Konsole's Wayland requests (its buffers)
    WAYLAND_DISPLAY=$W QT_QPA_PLATFORM=wayland env ${KONSOLE_WAYLAND_DEBUG:+WAYLAND_DEBUG=client} \
        konsole >"/tmp/konsole-$label.log" 2>&1 &
    sleep 8
    if [ "${TRACE:-0}" = 1 ]; then
        vg_trace_on
        sleep 8
        vg_trace_report "KWin and Konsole, 8 s"
        echo "-- frames presented so far: $(frames "$label")"
    fi
    WAYLAND_DISPLAY=$W timeout 30 spectacle -b -n -f -o "/tmp/shot-$label.png" >/dev/null 2>&1
    echo "-- screenshot 1 (Konsole): $(stat -c %s "/tmp/shot-$label.png" 2>/dev/null || echo none) bytes"
    if [ "${KONSOLE_ONLY:-0}" = 1 ]; then
        # KWin may buffer its frame log: count again once it has exited
        echo "-- KWin still running, frames logged: $(frames "$label")"
        kill $K 2>/dev/null
        wait $K 2>/dev/null
        echo "-- KWin exited, frames logged: $(frames "$label")"
        echo "-- layer failures in the KWin log: $(grep -c 'Rendering a layer failed' "/tmp/kw-$label.log")"
        for f in /tmp/kwperf-"$label"/*.csv; do echo "-- $(basename "$f"): $(wc -c <"$f") bytes"; head -4 "$f"; done
        return
    fi

    echo "-- glmark2 --validate"
    [ "${TRACE:-0}" = 1 ] && vg_trace_on
    WAYLAND_DISPLAY=$W timeout 120 glmark2-es2-wayland --validate 2>&1 |
        grep --line-buffered -E 'GL_RENDERER|GL_VERSION|Validation|Error|error|rror:' | head -40
    [ "${TRACE:-0}" = 1 ] && vg_trace_report "glmark2 --validate"

    echo "-- glmark2 timed run, 1920x1080 fullscreen, no vsync"
    local f0 c0 t0 f1 c1 t1
    f0=$(frames "$label"); c0=$(cpu_ticks $K); t0=$(date +%s.%N)
    WAYLAND_DISPLAY=$W timeout 120 glmark2-es2-wayland --fullscreen --swap-mode immediate \
        "${GLMARK_SCENES[@]}" >"/tmp/glmark-$label.txt" 2>&1 &
    local G=$!
    sleep 12
    WAYLAND_DISPLAY=$W timeout 30 spectacle -b -n -f -o "/tmp/shot2-$label.png" >/dev/null 2>&1
    # glmark2 runs under timeout 120; if it is still alive after that, it is
    # stuck where signals do not reach (a kernel wait): show where, then go on.
    local waited=0
    while kill -0 $G 2>/dev/null && [ $waited -lt 150 ]; do
        sleep 1
        waited=$((waited + 1))
    done
    if kill -0 $G 2>/dev/null; then
        echo "-- glmark2 still running after ${waited} s; process states:"
        ps -eo pid,stat,wchan:32,etime,time,comm | grep -E 'PID|glmark|kwin|spectacle|konsole'
        for p in $(pgrep -f 'glmark2-es2-wayland|kwin_wayland'); do
            echo "-- kernel stack of $p ($(cat /proc/$p/comm 2>/dev/null)):"
            sudo cat /proc/$p/stack 2>&1 | head -20
            for t in /proc/$p/task/*; do
                [ "$(cat $t/wchan 2>/dev/null)" = 0 ] && continue
                echo "   thread ${t##*/} $(cat $t/comm 2>/dev/null): $(cat $t/wchan 2>/dev/null)"
            done
        done
        echo "-- dmesg, last 30 lines:"
        sudo dmesg | tail -30
    else
        wait $G
    fi
    f1=$(frames "$label"); c1=$(cpu_ticks $K); t1=$(date +%s.%N)
    f0=${f0:-0} f1=${f1:-0} c0=${c0:-0} c1=${c1:-0}
    grep -E 'GL_RENDERER|GL_VERSION|\] |Score|rror' "/tmp/glmark-$label.txt" | head -20
    echo "-- screenshot 2 (glmark2): $(stat -c %s "/tmp/shot2-$label.png" 2>/dev/null || echo none) bytes"
    awk -v f="$((f1 - f0))" -v c="$((c1 - c0))" -v t0="$t0" -v t1="$t1" -v hz="$(getconf CLK_TCK)" \
        'BEGIN { s = t1 - t0; printf "-- during the timed run: %.1f s, KWin presented %d frames (%.1f/s), KWin CPU %.2f s (%.0f%% of one core)\n", s, f, f / s, c / hz, 100 * c / hz / s }'
    echo "-- kwin process: $(ps -o etime=,time=,rss= -p $K)"
    kill $K 2>/dev/null
    wait $K 2>/dev/null
    # Mesa and Venus messages of the clients (VN_DEBUG=result names failed calls)
    echo "-- konsole log, Mesa and Venus lines:"
    grep -iE 'mesa|vn_|venus|zink|vk_|egl|error|fail' "/tmp/konsole-$label.log" | grep -v '^\[' | uniq -c | head -40
    if [ -n "${KONSOLE_WAYLAND_DEBUG:-}" ]; then
        echo "-- konsole buffer requests (first 30; wl_shm_pool = shared memory, linux_buffer_params = dma-buf):"
        grep -E 'zwp_linux_buffer_params_v1.*(add|create)|wl_shm_pool.*create_buffer|wl_surface.*attach' "/tmp/konsole-$label.log" |
            sed 's/^\[[^]]*\] *//' | head -30
    fi
    echo "-- glmark2 log, Mesa and Venus lines:"
    grep -iE 'mesa|vn_|venus|zink|vk_|error|fail' "/tmp/glmark-$label.txt" | uniq -c | head -40
    if [ "${FULL_LOG:-0}" = 1 ]; then
        echo "-- kwin log, whole:"
        cat "/tmp/kw-$label.log"
        return
    fi
    echo "-- kwin log ($(wc -l <"/tmp/kw-$label.log") lines), filtered:"
    grep -iE 'egl|opengl|gles|zink|venus|llvmpipe|render dev|primary gpu|gpu|error|fail|warn|composit|qpainter|dmabuf' \
        "/tmp/kw-$label.log" | sed 's/^[^:]*kwin_/kwin_/' | sort | uniq -c | sort -rn | head -40
}

if [ "$1" = inner ]; then
    inner "$2"
    exit
fi
if [ "$1" = traced ]; then
    shift
    vg_trace_on
    "$@"
    vg_trace_report "$*"
    exit
fi

echo "== versions"
rpm -q kwin plasma-workspace mesa-dri-drivers mesa-vulkan-drivers spectacle konsole 2>&1
echo "== DRM nodes"
ls -l /dev/dri
for c in /sys/class/drm/card*; do
    echo "$(basename "$c") $(cat "$c/status" 2>/dev/null)"
done
echo "== live session KWin"
DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus" support_info
echo "== Mesa upgrade and glmark2"
sudo dnf -y -q --setopt=install_weak_deps=False upgrade "mesa-*" 2>&1 | tail -1
sudo dnf -y -q --setopt=install_weak_deps=False install glmark2 2>&1 | tail -1
rpm -q mesa-dri-drivers glmark2

run() { # label, then environment assignments
    local label=$1
    shift
    echo "== nested KWin: $label ($*)"
    env "$@" QT_LOGGING_RULES='kwin_*.debug=true' dbus-run-session -- bash "$0" inner "$label" 2>&1 |
        grep --line-buffered -v 'dbus-daemon\['
}
# NO_UDMABUF=1: without /dev/udmabuf KWin copies shared-memory windows instead
# of importing them. Only for a throwaway live guest.
if [ "${NO_UDMABUF:-0}" = 1 ]; then
    sudo rm -f /dev/udmabuf
    echo "-- /dev/udmabuf removed: $(ls /dev/udmabuf 2>&1)"
fi
for r in ${RUNS:-zink llvmpipe}; do
    case $r in
    zink) run zink KWIN_RENDER_NODES=/dev/dri/renderD129 MESA_LOADER_DRIVER_OVERRIDE=zink VK_DRIVER_FILES=$VENUS_ICD ;;
    llvmpipe) run llvmpipe LIBGL_ALWAYS_SOFTWARE=1 ;;
    esac
done

if [ "${SHOTS:-0}" = 1 ]; then
    for f in /tmp/shot-zink.png /tmp/shot2-zink.png /tmp/shot2-llvmpipe.png; do
        [ -s "$f" ] && [ "$(stat -c %s "$f")" -lt 900000 ] || continue
        echo "== SHOT-BEGIN $(basename "$f" .png) $(md5sum <"$f" | cut -c1-32)"
        base64 -w 76 "$f"
        echo "== SHOT-END $(basename "$f" .png)"
    done
fi
