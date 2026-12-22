#!/bin/bash
# Day-to-day smoothness of a running Plasma session: frames that reach the
# display while a window moves, and while video plays in mpv and Firefox
# (Documentation/GPU.md). Installs mpv and ffmpeg-free; for test VMs.
# Use, as the logged-in user: bash desktop-feel-test.sh [move] [mpv] [firefox]
export XDG_RUNTIME_DIR=/run/user/$(id -u)
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
export WAYLAND_DISPLAY=$(cd $XDG_RUNTIME_DIR && ls -d wayland-? | head -1) QT_QPA_PLATFORM=wayland MOZ_ENABLE_WAYLAND=1
G=/etc/systemd/user-environment-generators/90-hypervisor-gpu
[ -x $G ] && { set -a; eval "$($G)"; set +a; }
TR=/sys/kernel/tracing
W=~/feel; mkdir -p $W

kwinscript() { # file: runs it, prints its id
    gdbus call --session --dest org.kde.KWin --object-path /Scripting --method org.kde.kwin.Scripting.loadScript "$1" "$2" >/dev/null
    gdbus call --session --dest org.kde.KWin --object-path /Scripting --method org.kde.kwin.Scripting.start >/dev/null
}
unkwin() { gdbus call --session --dest org.kde.KWin --object-path /Scripting --method org.kde.kwin.Scripting.unloadScript "$1" >/dev/null; }

ticks() { awk '{print $14 + $15}' "/proc/$1/stat" 2>/dev/null; }
measure() { # label, seconds: display flushes, their spacing, CPU use
    local k c0 c1 i0 i1
    k=$(pgrep -x kwin_wayland | head -1)
    sudo sh -c "echo 0 > $TR/tracing_on; echo > $TR/trace; echo 16384 > $TR/buffer_size_kb
        echo 'type == 0x104' > $TR/events/virtio_gpu/virtio_gpu_cmd_queue/filter
        echo 1 > $TR/events/virtio_gpu/virtio_gpu_cmd_queue/enable; echo 1 > $TR/tracing_on"
    c0=$(ticks $k); i0=$(awk '/^cpu /{print $2+$3+$4+$7+$8}' /proc/stat)
    sleep "$2"
    c1=$(ticks $k); i1=$(awk '/^cpu /{print $2+$3+$4+$7+$8}' /proc/stat)
    sudo sh -c "echo 0 > $TR/tracing_on; cat $TR/trace; echo 0 > $TR/events/virtio_gpu/virtio_gpu_cmd_queue/enable" |
        grep -oE '[0-9]+\.[0-9]+: virtio_gpu_cmd_queue' | cut -d: -f1 |
        python3 -c '
import sys
label, secs, kc, all_ = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
t = sorted(float(x) for x in sys.stdin)
d = sorted((b - a) * 1000 for a, b in zip(t, t[1:])) or [0]
q = lambda p: d[min(len(d) - 1, int(p * len(d)))]
print(f"FEEL {label}: {len(t)/secs:.1f} frames/s, gap ms p50 {q(.5):.1f} p95 {q(.95):.1f} p99 {q(.99):.1f} max {d[-1]:.0f}, over 25 ms: {sum(x > 25 for x in d)}; KWin {kc/secs:.0f}%, guest CPU {all_/secs:.0f}% of one core")
' "$1" "$2" $((c1 - c0)) $((i1 - i0))
}

echo "FEEL display $(gdbus call --session --dest org.kde.KWin --object-path /KWin --method org.kde.KWin.supportInformation | sed 's/\\n/\n/g' | grep -E 'Geometry|renderer string|Scale' | tr '\n' ' ')"
if [ ! -f $W/v60.webm ]; then
    sudo dnf -y -q install mpv ffmpeg-free firefox 2>&1 | tail -1
    ffmpeg -v error -y -f lavfi -i testsrc2=s=1920x1080:r=60:d=30 -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -row-mt 1 -b:v 8M $W/v60.webm
    ls -l $W/v60.webm
fi

for t in ${*:-move mpv firefox}; do case $t in
move)
    konsole >/dev/null 2>&1 & p=$!; sleep 5
    cat >$W/move.js <<'JS'
var w = workspace.activeWindow, n = 0, t = new QTimer();
t.interval = 4;
t.timeout.connect(function () {
    n++;
    w.frameGeometry = { x: 300 + 250 * Math.cos(n / 60), y: 220 + 180 * Math.sin(n / 60), width: 900, height: 600 };
});
t.start();
JS
    kwinscript $W/move.js feelmove; sleep 2
    measure "window move" 10
    unkwin feelmove; kill $p; sleep 2 ;;
mpv)
    for vo in ${VOS:-gpu wlshm dmabuf-wayland}; do
        mpv --no-config --vo=$vo --gpu-api=opengl --hwdec=no --no-audio --fullscreen $W/v60.webm >$W/mpv-$vo.txt 2>&1 & p=$!
        sleep 6; measure "mpv $vo 1080p60 fullscreen" 12
        kill -INT $p; wait $p 2>/dev/null
        echo "FEEL   mpv $vo: $(tr '\r' '\n' <$W/mpv-$vo.txt | grep -oE 'Dropped: [0-9]+' | tail -1) $(grep -E '^VO|rror|Failed' $W/mpv-$vo.txt | head -3 | tr '\n' ' ')"
    done ;;
firefox)
    cat >$W/v.html <<'HTML'
<body style="margin:0;background:#222"><video id=v src=v60.webm autoplay muted loop style="width:100%"></video><script>
let l=0; setInterval(()=>{let q=v.getVideoPlaybackQuality(); document.title="VQ t="+v.currentTime.toFixed(1)+" total="+q.totalVideoFrames+" dropped="+q.droppedVideoFrames; },1000)</script>
HTML
    cat >$W/s.html <<'HTML'
<body style="font:18px sans-serif"><script>
for (let i=0;i<400;i++) document.write("<p style='background:hsl("+i*7%360+",60%,85%);padding:12px;border-radius:8px;box-shadow:0 2px 6px #888'>Paragraph "+i+" "+"lorem ipsum dolor sit amet ".repeat(12)+"</p>");
let n=0,s=performance.now(),last=s,bad=0; function f(t){n++; if(t-last>25)bad++; last=t; scrollTo(0,(n*12)%20000); if(n%60==0) document.title="SC fps="+(1000*n/(t-s)).toFixed(1)+" late="+bad; requestAnimationFrame(f)} requestAnimationFrame(f)</script>
HTML
    cat >$W/title.js <<'JS'
workspace.windowList().forEach(function (w) { if (/VQ |SC /.test(w.caption)) print("FEELTITLE " + w.caption); });
JS
    for page in v s; do
        rm -rf $W/prof; mkdir -p $W/prof
        printf 'user_pref("browser.shell.checkDefaultBrowser", false);\nuser_pref("browser.aboutwelcome.enabled", false);\nuser_pref("datareporting.policy.dataSubmissionEnabled", false);\nuser_pref("media.autoplay.default", 0);\n%s\n' "$FFPREFS" >$W/prof/user.js
        firefox --profile $W/prof --new-instance "file://$W/$page.html" >$W/ff-$page.txt 2>&1 & p=$!
        sleep 14; measure "firefox $page" 12
        since=$(date '+%Y-%m-%d %H:%M:%S'); kwinscript $W/title.js feeltitle$page; sleep 1; unkwin feeltitle$page
        echo "FEEL   page says: $(journalctl --user --since "$since" -o cat | grep -o 'FEELTITLE.*' | tail -1)"
        echo "FEEL   firefox maps: $(for i in $(pgrep -f "$W/prof|firefox"); do sudo grep -ohE 'libvulkan_[a-z_]+\.so|libgallium[^ ]*' /proc/$i/maps 2>/dev/null; done | sort | uniq -c | wc -l) lines; top: $(ps -eo %cpu,comm --sort=-%cpu | sed -n 2,5p | tr '\n' ' ')"
        kill $p; pkill firefox; sleep 3
    done ;;
esac; done
echo "FEEL done"
