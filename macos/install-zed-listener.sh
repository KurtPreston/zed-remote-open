#!/usr/bin/env bash

# Install the socket-activated listener and register a reverse forward with
# tunneld. Keep this checkout in place: launchd runs the handler from here.
# Use --no-tunnel to manage forwarding yourself. --no-start only stages
# the listener plist and does not register or remove any forward.
#
#   ./install-zed-listener.sh --remote-host devbox
#   ./install-zed-listener.sh
#   ./install-zed-listener.sh --uninstall
#
# --remote-host is required on the first install. It is saved, so a re-install
# without it reuses the last one.

set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=zed-lib.sh
. "$here/zed-lib.sh"

port=$ZED_OPEN_PORT
remote_host=""
zed_bin=""
no_tunnel=false
no_start=false
uninstall=false

listener_label="zed-remote-open.listener"
tunnel_label="zed-remote-open.tunnel"
agents_dir="$HOME/Library/LaunchAgents"
listener_plist="$agents_dir/$listener_label.plist"
tunnel_plist="$agents_dir/$tunnel_label.plist"

listener_log="$ZED_LISTENER_LOG_DIR/zed-listener.log"
launchd_out="$ZED_LISTENER_LOG_DIR/launchd.out.log"

handler_script="$here/zed-remote-open-listener"

domain="gui/$(id -u)"

step() { printf '==> %s\n' "$1"; }
detail() { printf '    %s\n' "$1"; }
warn() { printf 'warning: %s\n' "$1" >&2; }

while [[ $# -gt 0 ]]; do
    case $1 in
        --port) port=$2; shift 2 ;;
        --remote-host) remote_host=$2; shift 2 ;;
        --zed-bin) zed_bin=$2; shift 2 ;;
        --no-tunnel) no_tunnel=true; shift ;;
        --no-start) no_start=true; shift ;;
        --uninstall) uninstall=true; shift ;;
        -h|--help)
            sed -n '3,13p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) echo "install-zed-listener: unknown option '$1'" >&2; exit 2 ;;
    esac
done

bootout() {
    # bootout LABEL; quiet, and not an error if it was not loaded.
    launchctl bootout "$domain/$1" 2>/dev/null || true

    # bootout can return while the old instance is still shutting down, and a
    # bootstrap in that window fails, so wait up to 10s for it to be gone.
    local i
    for ((i = 0; i < 50; i++)); do
        launchctl print "$domain/$1" >/dev/null 2>&1 || return 0
        sleep 0.2
    done
    return 1
}

if [[ $uninstall == true ]]; then
    step "uninstalling"
    remove_zed_forward || exit 1
    bootout "$listener_label" || exit 1
    bootout "$tunnel_label" || exit 1
    for p in "$listener_plist" "$tunnel_plist"; do
        if [[ -f $p ]]; then
            rm -f "$p"
            detail "removed $p"
        fi
    done
    for d in "$ZED_LISTENER_LOG_DIR" "$ZED_LISTENER_STATE_DIR"; do
        if [[ -d $d ]]; then
            rm -rf "$d"
            detail "removed $d"
        fi
    done
    echo
    echo "Uninstalled."
    exit 0
fi

step "resolving dependencies"
# Only the tunnel needs the dev box; fail before touching anything if it is unknown.
if [[ $no_tunnel == false ]]; then
    if ! remote_host=$(resolve_remote_host "$remote_host"); then
        echo "install-zed-listener: remote host unknown; pass --remote-host <alias>" >&2
        echo "  the ssh_connections host alias Zed uses for the dev box" >&2
        exit 2
    fi
    detail "remote  : $remote_host"
fi
if ! zed_bin=$(resolve_zed_cli "$zed_bin"); then
    echo "install-zed-listener: could not locate the Zed CLI; pass --zed-bin" >&2
    exit 1
fi
detail "zed cli : $zed_bin"
if [[ $no_tunnel == false && $no_start == false ]] && ! command -v tunneld >/dev/null 2>&1; then
    echo "Install https://github.com/KurtPreston/tunneld or use --no-tunnel." >&2
    exit 1
fi

for f in "$handler_script" "$here/zed-lib.sh" "$here/zed-placement.sh"; do
    [[ -f $f ]] || { echo "install-zed-listener: missing $f" >&2; exit 1; }
done
[[ -x $handler_script ]] || chmod +x "$handler_script" || exit 1

mkdir -p "$agents_dir" "$ZED_LISTENER_LOG_DIR" "$ZED_LISTENER_STATE_DIR"

# XML-escape a value going into a plist <string>. The paths here are ours, but
# a home directory or host with an & or < would still corrupt the plist.
xml_escape() {
    printf '%s' "$1" |
        sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
            -e 's/"/\&quot;/g'
}

step "writing $listener_plist"
# inetdCompatibility with Wait=false is the classic inetd-nowait shape: launchd
# owns the listening socket from Sockets and passes each accepted connection to a
# fresh handler over stdio. ThrottleInterval 1 keeps a burst of requests from
# being rate-limited into failures. No KeepAlive: inetdCompatibility does not take
# it, and the socket alone keeps the service reachable.
cat >"$listener_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$listener_label</string>
    <key>ProgramArguments</key>
    <array>
        <string>$(xml_escape "$handler_script")</string>
        <string>--zed-bin</string>
        <string>$(xml_escape "$zed_bin")</string>
        <string>--log</string>
        <string>$(xml_escape "$listener_log")</string>
        <string>--state</string>
        <string>$(xml_escape "$ZED_STATE_FILE")</string>
    </array>
    <key>inetdCompatibility</key>
    <dict>
        <key>Wait</key>
        <false/>
    </dict>
    <key>Sockets</key>
    <dict>
        <key>Listeners</key>
        <dict>
            <key>SockNodeName</key>
            <string>127.0.0.1</string>
            <key>SockServiceName</key>
            <string>$port</string>
            <key>SockFamily</key>
            <string>IPv4</string>
            <key>SockType</key>
            <string>stream</string>
        </dict>
    </dict>
    <key>ThrottleInterval</key>
    <integer>1</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>StandardErrorPath</key>
    <string>$(xml_escape "$launchd_out")</string>
</dict>
</plist>
PLIST
detail "wrote $listener_plist"

if [[ $no_start == true ]]; then
    echo
    echo "Installed (not started; --no-start was given)."
    echo "  rerun without --no-start to activate the installation"
    exit 0
fi

wait_for_port() {
    local deadline=$(( $(date +%s) + 30 ))
    while [[ $(date +%s) -lt $deadline ]]; do
        if nc -z 127.0.0.1 "$port" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.5
    done
    return 1
}

if [[ $no_tunnel == true ]]; then
    remove_zed_forward || exit 1
else
    tunneld add zed-remote-open --host "$remote_host" --reverse "$port" || exit 1
    save_remote_host "$remote_host" || { warn "could not save remote host to $ZED_ENV_FILE"; exit 1; }
fi

# Only retire the legacy tunnel once the new registration has succeeded.
bootout "$tunnel_label" || { warn "could not unload $tunnel_label"; exit 1; }
rm -f "$tunnel_plist" || exit 1

step "loading listener"
# Reload from scratch: bootout any previous instance, then bootstrap the plist.
bootout "$listener_label" || exit 1
if launchctl bootstrap "$domain" "$listener_plist" 2>/dev/null; then
    detail "bootstrapped $listener_label"
else
    warn "could not bootstrap $listener_label; check $launchd_out"
    exit 1
fi

if wait_for_port; then
    detail "listening on 127.0.0.1:$port"
else
    warn "not listening on 127.0.0.1:$port yet -- check $listener_log"
fi

echo
echo "Installed."
echo "  agent  : $listener_label"
echo "  logs   : $ZED_LISTENER_LOG_DIR"
echo "  port   : 127.0.0.1:$port"
if [[ $no_tunnel == false ]]; then
    echo
    echo "Registered the reverse forward with tunneld. Check: tunneld status"
    echo "  Remove -R from the ssh_connections args in Zed settings.json, or the two"
    echo "  will compete for the same port on the dev box. Run check-zed-remote-open.sh"
    echo "  to confirm."
fi
