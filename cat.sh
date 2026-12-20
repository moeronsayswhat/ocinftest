#!/usr/bin/env bash
statedir="${ocistate:-${XDG_CONFIG_HOME:-$HOME/.config}/opencodeinfinite}"
conffile="$statedir/config"
logfile="$statedir/launcher.log"
limitflag="$statedir/limit.flag"
pidfile="$statedir/opencode.pid"
rotlog="$statedir/rotations.log"
datadir="${XDG_DATA_HOME:-$HOME/.local/share}/opencode"
egress=none
proxylist='https://proxylist.geonode.com/api/proxy-list?protocols=https&speed=fast&page=1&limit=500&sort_by=responseTime&sort_type=asc'
traceurl=https://www.cloudflare.com/cdn-cgi/trace
gatewayurl=https://opencode.ai/
warpport=40000
torsocks=9050
torhttp=8118
waitsecs=20
proxytrymax=25
proxytimeout=8
rotatetries=4
cooldown=10
targetcountry=
targetprefix=
targettries=20
targetminutes=15
targetinterval=15
probe=1
probemodel=
probemsg='reply with the word ok'
probetimeout=120
burnedmax=0
brokenmax=3
autorotate=1
resumemsg=continue
resumeauto=1
autoupdate=1
updateurl=https://raw.githubusercontent.com/moeronsayswhat/ocinftest/refs/heads/main/cat.sh
resumetimeout=90
patrotate='usage limit|out of usage|insufficient credits|payment required|ip (is )?blocked|blocked ip|403.*region|region.*403|rate limit|rate_limit_exceeded|too many requests|status(code)?[=: ]*429|http 429|ssl handshake failed|ssl error code|net_error -[0-9]+|cert_authority_invalid|err_cert|tlsv1 alert|unable to get local issuer|certificate verify failed|self signed certificate|unexpected eof while reading'
patnoop='compaction|context length exceeded|context_length_exceeded|maximum context|model not found|invalid model|providermodelnotfound|content filter|content policy|content_policy'
mkdir -p "$statedir"
chmod 700 "$statedir" 2>/dev/null
[ -f "$conffile" ] && . "$conffile"
log() {
    printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$logfile"
}

selfupdate() {
    local tmp self
    [ "$autoupdate" = 1 ] || return 0
    [ -z "$ociupdated" ] || return 0
    self=$(readlink -f "$0")
    [ -w "$self" ] || return 0
    tmp=$(mktemp) || return 0
    if curl -fsSL -m 10 -o "$tmp" "$updateurl" && [ -s "$tmp" ] && bash -n "$tmp" && ! cmp -s "$tmp" "$self"; then
        cp "$tmp" "$self.new" && chmod +x "$self.new" && mv "$self.new" "$self" || { rm -f "$tmp" "$self.new"; return 0; }
        rm -f "$tmp"
        log 'script updated'
        echo 'script updated, restarting'
        ociupdated=1 exec bash "$self" "$@"
    fi
    rm -f "$tmp"
    return 0
}
findopencode() {
    local path
    path=${ocbin:-$(command -v opencode)}
    [ -n "$path" ] || return 1
    ocreal=$(readlink -f "$path")
    case $ocreal in
        *.js|*.mjs|*.cjs) runner=(node "$ocreal");;
        *) runner=("$ocreal");;
    esac
}
traceget() {
    local args=()
    [ -n "$proxyurl" ] && args=(-x "$proxyurl")
    curl -s -m 15 "${args[@]}" "$traceurl" 2>/dev/null
}
currentip() {
    traceget | sed -n 's/^ip=//p'
}
routeok() {
    if [ "$egress" = warp ]; then
        printf '%s' "$1" | grep -Eq '^warp=(on|plus)' || return 1
    fi
    return 0
}
gatewayok() {
    local code args=()
    [ -n "$proxyurl" ] && args=(-x "$proxyurl")
    code=$(curl -s -o /dev/null -m 12 -w '%{http_code}' "${args[@]}" "$gatewayurl" 2>/dev/null)
    case $code in
        2*|3*|401|403|404) return 0;;
    esac
    log "gateway probe http $code, route rejected"
    return 1
}
targetmatch() {
    [ -z "$targetcountry" ] || [ "${2^^}" = "${targetcountry^^}" ] || return 1
    [ -z "$targetprefix" ] || [[ $1 == "$targetprefix"* ]] || return 1
    return 0
}
exportproxy() {
    export NO_PROXY="localhost,127.0.0.1,::1" no_proxy="localhost,127.0.0.1,::1"
    if [ -n "$proxyurl" ]; then
        export HTTP_PROXY="$proxyurl" HTTPS_PROXY="$proxyurl" ALL_PROXY="$proxyurl" http_proxy="$proxyurl" https_proxy="$proxyurl" all_proxy="$proxyurl"
    else
        unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
    fi
}
probeip() {
    local out ret sid flags=()
    [ "$probe" = 1 ] || return 0
    exportproxy
    [ -n "$probemodel" ] && flags=(--model "$probemodel")
    "${runner[@]}" run --help 2>&1 | grep -q -- --standalone && flags+=(--standalone)
    out=$(cd "$HOME" && timeout -k 5 "$probetimeout" "${runner[@]}" run --format json "${flags[@]}" "$probemsg" 2>&1)
    ret=$?
    sid=$(printf '%s' "$out" | grep -o 'ses_[A-Za-z0-9]*' | head -n1)
    [ -n "$sid" ] && "${runner[@]}" session delete "$sid" >/dev/null 2>&1
    printf '%s' "$out" | grep -Eiq "$patrotate|free usage" && return 1
    [ "$ret" = 0 ] && return 0
    return 2
}
warpcli() {
    timeout 15 warp-cli --accept-tos "$@" >> "$statedir/warp.log" 2>&1 && return 0
    [ "$(id -u)" -eq 0 ] && return 1
    timeout 15 sudo -n warp-cli --accept-tos "$@" >> "$statedir/warp.log" 2>&1
}
warpup() {
    local cnt
    command -v warp-cli >/dev/null || { log 'warp-cli missing'; return 1; }
    proxyurl=
    warpcli registration show || warpcli registration new || return 1
    warpcli mode proxy || return 1
    warpcli proxy port "$warpport" || return 1
    warpcli connect || return 1
    for ((cnt = 0; cnt < waitsecs; cnt++)); do
        if { warp-cli --accept-tos status 2>/dev/null || sudo -n warp-cli --accept-tos status 2>/dev/null; } | grep -q Connected; then
            proxyurl="http://127.0.0.1:$warpport"
            return 0
        fi
        sleep 1
    done
    log 'warp did not connect'
    return 1
}
warprotate() {
    warpcli registration delete && warpcli registration new && warpup
}
torstart() {
    local cnt
    command -v tor >/dev/null && command -v privoxy >/dev/null || { log 'tor or privoxy missing'; return 1; }
    if ! pgrep -f "DataDirectory $statedir/tor" >/dev/null; then
        : > "$statedir/tor.log"
        tor --SocksPort "127.0.0.1:$torsocks" --DataDirectory "$statedir/tor" --Log "notice file $statedir/tor.log" >/dev/null 2>&1 &
        for ((cnt = 0; cnt < 120; cnt++)); do
            grep -q 'Bootstrapped 100%' "$statedir/tor.log" && break
            sleep 1
        done
        grep -q 'Bootstrapped 100%' "$statedir/tor.log" || { log 'tor did not bootstrap'; return 1; }
    fi
    printf 'listen-address 127.0.0.1:%s\nforward-socks5t / 127.0.0.1:%s .\n' "$torhttp" "$torsocks" > "$statedir/privoxy.conf"
    if ! pgrep -f "$statedir/privoxy.conf" >/dev/null; then
        privoxy --no-daemon "$statedir/privoxy.conf" >/dev/null 2>&1 &
        sleep 2
    fi
    proxyurl="http://127.0.0.1:$torhttp"
}
torstop() {
    pkill -f "DataDirectory $statedir/tor" 2>/dev/null
    pkill -f "$statedir/privoxy.conf" 2>/dev/null
    return 0
}
proxypick() {
    local raw list addr cnt=0 prev=${proxyurl#*//}
    echo 'fetching proxy list'
    case $proxylist in
        http*) raw=$(curl -fsS -m 20 --max-filesize 1048576 "$proxylist" 2>/dev/null | head -c 1048576);;
        *) [ -f "$proxylist" ] && raw=$(head -c 1048576 "$proxylist");;
    esac
    list=$(printf '%s' "$raw" | grep -oE '[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]{2,5}' | sort -u)
    if [ -z "$list" ]; then
        list=$(printf '%s' "$raw" | grep -oE '"(ip|port)": *"[^"]*"' | sed -E 's/.*: *"([^"]*)"/\1/' | paste -d: - - | grep -E '^[0-9.]+:[0-9]+$' | sort -u)
    fi
    list=$(printf '%s\n' "$list" | shuf | head -n 200)
    [ -n "$list" ] || { echo 'proxy list empty or unreadable'; log 'proxy list empty or unreadable'; return 1; }
    while IFS= read -r addr; do
        [ "$addr" = "$prev" ] && continue
        cnt=$((cnt + 1))
        [ "$cnt" -gt "$proxytrymax" ] && break
        echo "[$cnt/$proxytrymax] testing $addr"
        curl -s -m "$proxytimeout" -x "http://$addr" "$traceurl" 2>/dev/null | grep -q '^ip=' || continue
        proxyurl="http://$addr"
        echo 'answers the trace, checking the gateway'
        if gatewayok; then
            echo "using $addr"
            return 0
        fi
    done <<< "$list"
    proxyurl=
    echo 'no working proxy found'
    return 1
}
egressup() {
    local trace
    proxyurl=
    case $egress in
        warp) warpup;;
        tor) torstart;;
        proxy) proxypick;;
        *) return 0;;
    esac || return 1
    [ "$egress" = none ] && return 0
    [ "$egress" = proxy ] && return 0
    trace=$(traceget)
    printf '%s' "$trace" | grep -q '^ip=' || { log 'route does not answer'; return 1; }
    routeok "$trace" || return 1
    gatewayok
}
egressnew() {
    case $egress in
        warp) warprotate;;
        tor) torstop; sleep 2; torstart;;
        proxy) proxypick;;
        *) return 1;;
    esac
}
hunt() {
    local cnt tries=$rotatetries pause=$cooldown trace ip loc seen end begin ret burned=0 broken=0
    [ "$egress" = none ] && { echo 'egress is none, nothing to rotate'; return 1; }
    if [ -n "$targetcountry$targetprefix" ]; then
        tries=$targettries
        pause=$targetinterval
    fi
    begin=$(date +%s)
    seen=$(currentip)
    for ((cnt = 1; cnt <= tries; cnt++)); do
        if [ $(($(date +%s) - begin)) -gt $((targetminutes * 60)) ] && [ -n "$targetcountry$targetprefix" ]; then
            echo 'target hunt: time is up'
            return 1
        fi
        echo "[$cnt/$tries] rotating"
        if ! egressnew; then
            echo 'rotation failed'
            log "rotate failed try=$cnt"
            sleep "$pause"
            continue
        fi
        end=$((SECONDS + waitsecs))
        while :; do
            trace=$(traceget)
            ip=$(printf '%s' "$trace" | sed -n 's/^ip=//p')
            loc=$(printf '%s' "$trace" | sed -n 's/^loc=//p')
            [ -n "$ip" ] && routeok "$trace" && break
            [ "$SECONDS" -ge "$end" ] && break
            sleep 1
        done
        if [ -z "$ip" ] || ! routeok "$trace"; then
            echo 'route not answering'
            log "route down try=$cnt"
            sleep "$pause"
            continue
        fi
        if ! gatewayok; then
            echo 'route fails tls to the gateway'
            sleep "$pause"
            continue
        fi
        echo "exit ip $ip (country $loc)"
        if [ "$ip" = "$seen" ]; then
            echo 'same ip as before'
            log "same ip try=$cnt"
            sleep "$pause"
            continue
        fi
        seen=$ip
        if ! targetmatch "$ip" "$loc"; then
            log "target mismatch country=$loc try=$cnt"
            sleep "$pause"
            continue
        fi
        probeip
        ret=$?
        case $ret in
            0)
                log "accepted ip=$ip country=$loc try=$cnt"
                return 0;;
            1)
                burned=$((burned + 1))
                echo 'ip already burned, rotating again'
                log "burned ip=$ip try=$cnt"
                if [ "$burnedmax" -gt 0 ] && [ "$burned" -ge "$burnedmax" ]; then
                    echo 'burned ip limit reached'
                    return 1
                fi;;
            *)
                broken=$((broken + 1))
                echo "probe failed for a reason that is not a limit ($broken of $brokenmax)"
                log "probe failed ip=$ip try=$cnt"
                if [ "$broken" -ge "$brokenmax" ]; then
                    echo 'the probe looks broken, check probemodel'
                    return 1
                fi;;
        esac
        sleep "$pause"
    done
    log "gave up after $tries tries"
    return 1
}
gate() {
    local now stamp keep=()
    now=$(date +%s)
    if [ -f "$rotlog" ]; then
        while read -r stamp; do
            [[ $stamp =~ ^[0-9]+$ ]] && [ $((now - stamp)) -lt 1800 ] && keep+=("$stamp")
        done < "$rotlog"
    fi
    [ "${#keep[@]}" -ge 5 ] && return 1
    keep+=("$now")
    printf '%s\n' "${keep[@]}" > "$rotlog"
}
stopopencode() {
    local pid
    pid=$(cat "$pidfile" 2>/dev/null)
    [[ $pid =~ ^[0-9]+$ ]] || return 0
    grep -qaF "$ocreal" "/proc/$pid/cmdline" 2>/dev/null || return 0
    kill "$pid" 2>/dev/null
    sleep 1
    kill -9 "$pid" 2>/dev/null
    return 0
}
watchlog() {
    local file newest pos=0 size chunk
    file=$(ls -t "$datadir"/log/*.log 2>/dev/null | head -n1)
    [ -n "$file" ] && pos=$(stat -c%s "$file")
    while sleep 2; do
        newest=$(ls -t "$datadir"/log/*.log 2>/dev/null | head -n1)
        [ -n "$newest" ] || continue
        if [ "$newest" != "$file" ]; then
            file=$newest
            pos=0
        fi
        size=$(stat -c%s "$file")
        [ "$size" -gt "$pos" ] || continue
        chunk=$(tail -c +$((pos + 1)) "$file" | grep -Ei 'level=ERROR')
        pos=$size
        if printf '%s\n' "$chunk" | grep -Eiv "$patnoop" | grep -Eiq "$patrotate"; then
            if ! gate; then
                log 'watcher stopped: 5 rotations in 30 minutes'
                : > "$statedir/watch.stopped"
                exit 0
            fi
            log "limit line seen in $(basename "$file")"
            : > "$limitflag"
            stopopencode
            exit 0
        fi
    done
}
resumerun() {
    local folder=$1 flags=() msg=$resumemsg ret
    [ "$resumeauto" = 1 ] && flags=(--auto)
    exportproxy
    ( cd "$folder" && timeout -k 5 "$resumetimeout" "${runner[@]}" run "${flags[@]}" -c "$msg" ) > "$statedir/resume.out" 2>&1
    ret=$?
    grep -Eiq "$patrotate" "$statedir/resume.out" && return 2
    return $ret
}
runsession() {
    local folder=$1 cont= watchpid= ret
    shift
    [ -d "$folder" ] || { echo "folder not found: $folder"; return 1; }
    [ -n "$ocreal" ] || { echo 'opencode not found'; return 1; }
    while :; do
        rm -f "$limitflag" "$statedir/watch.stopped"
        exportproxy
        watchpid=
        if [ "$autorotate" = 1 ]; then
            watchlog &
            watchpid=$!
        fi
        ( cd "$folder" && echo $BASHPID > "$pidfile" && exec "${runner[@]}" ${cont:+-c} "$@" )
        ret=$?
        [ -n "$watchpid" ] && kill "$watchpid" 2>/dev/null
        : > "$pidfile"
        log "opencode exited ret=$ret"
        [ -f "$statedir/watch.stopped" ] && echo 'watcher stopped: 5 rotations in 30 minutes, rotate by hand'
        [ -f "$limitflag" ] || return 0
        rm -f "$limitflag"
        echo 'limit hit, rotating and resuming'
        while :; do
            hunt || { echo 'no new route'; return 1; }
            resumerun "$folder"
            ret=$?
            [ "$ret" = 2 ] || [ "$ret" = 124 ] || break
            gate || { echo 'too many rotations'; return 1; }
        done
        cont=1
    done
}
start() {
    [ "$egress" = proxy ] || egressup || { echo "$egress did not come up"; return 1; }
    runsession "$PWD" "$@"
}
startnew() {
    [ "$egress" = proxy ] || egressup || { echo "$egress did not come up"; return 1; }
    hunt || return 1
    runsession "$PWD" "$@"
}
menu() {
    local choice
    PS3='> '
    echo "folder: $PWD"
    echo "egress: $egress"
    select choice in 'start opencode' 'new ip and start opencode' 'change ip' 'quit'; do
        case $REPLY in
            1) start;;
            2) startnew;;
            3) { [ "$egress" = proxy ] || egressup; } && hunt;
            4) return 0;;
        esac
    done
}
usage() {
    printf '%s\n' \
        'opencodeinf                 menu' \
        'opencodeinf --run [args]    start opencode here, args go to opencode' \
        'opencodeinf --egress NAME   warp, tor, proxy or none' \
        'opencodeinf --new-ip        rotate before starting' \
        'opencodeinf --help          this text' \
        '' \
        "settings are shell lines in $conffile:" \
        'egress proxylist traceurl gatewayurl warpport torsocks torhttp waitsecs' \
        'proxytrymax proxytimeout rotatetries cooldown' \
        'targetcountry targetprefix targettries targetminutes targetinterval' \
        'probe probemodel probemsg probetimeout burnedmax brokenmax' \
        'autorotate resumemsg resumeauto resumetimeout autoupdate updateurl'
}
cleanup() {
    [ "$egress" = tor ] && torstop
    return 0
}
trap cleanup EXIT
trap 'exit 130' INT TERM
selfupdate "$@"
findopencode
direct=0
newip=0
runargs=()
while [ $# -gt 0 ]; do
    case $1 in
        -h|--help) usage; exit 0;;
        --egress) egress=${2:-none}; shift;;
        --new-ip) newip=1;;
        --run) direct=1; shift; runargs=("$@"); break;;
        *) echo "unknown option: $1"; exit 2;;
    esac
    shift
done
case $egress in
    warp|tor|proxy|none) ;;
    *) echo "unknown egress: $egress"; exit 2;;
esac
if [ "$direct" = 1 ]; then
    if [ "$newip" = 1 ]; then
        startnew "${runargs[@]}"
    else
        start "${runargs[@]}"
    fi
    exit $?
fi
menu
