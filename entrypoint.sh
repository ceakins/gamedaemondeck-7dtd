#!/usr/bin/env bash
# 7 Days to Die Automated Startup Script
set -uo pipefail

SERVER_DIR="/home/steam/7dtd"
DATA_DIR="/home/steam/.local/share/7DaysToDie"
SAVE_DIR="$DATA_DIR/Saves"
CONFIG_FILE="$SERVER_DIR/serverconfig.xml"
ADMIN_FILE="$SAVE_DIR/serveradmin.xml"
APP_ID="294420"

PUID="${PUID:-1000}"
PGID="${PGID:-1000}"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
die() { printf '[%s] FATAL: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Phase 1 (root): align the steam user with the host UID/GID and take ownership
# of the bind mounts, then drop privileges and re-exec this script.
# Bind-mounted host directories arrive owned by root, which masks the chown
# baked into the image and makes SteamCMD fail to write anything.
# ---------------------------------------------------------------------------
if [ "$(id -u)" = "0" ]; then
    log "Running privileged setup (target UID:GID = ${PUID}:${PGID})"

    if [ "$(id -g steam)" != "$PGID" ]; then
        groupmod -o -g "$PGID" steam || die "could not set steam GID to $PGID"
    fi
    if [ "$(id -u steam)" != "$PUID" ]; then
        usermod -o -u "$PUID" steam || die "could not set steam UID to $PUID"
    fi

    mkdir -p "$SERVER_DIR" "$SAVE_DIR" /home/steam/.steam

    # The game's Epic (EOS) SDK keeps its login in ~/.local/share/.eos_sdk, so the
    # parent directories must belong to steam too, not just the mount inside them.
    mkdir -p /home/steam/.local/share /home/steam/.config
    chown "$PUID:$PGID" /home/steam /home/steam/.local /home/steam/.local/share /home/steam/.config

    # Always fix the mount points themselves; only walk the (large) trees when
    # ownership is actually wrong, so restarts stay fast.
    for d in "$SERVER_DIR" "$DATA_DIR" /home/steam/steamcmd /home/steam/.steam; do
        [ -e "$d" ] || continue
        chown "$PUID:$PGID" "$d"
        if [ -n "$(find "$d" -maxdepth 2 ! -uid "$PUID" -print -quit 2>/dev/null)" ]; then
            log "Fixing ownership of $d (this can take a minute on first run)"
            chown -R "$PUID:$PGID" "$d"
        fi
    done

    # Verify the drop-in user can actually write before we commit to it.
    for d in "$SERVER_DIR" "$SAVE_DIR"; do
        gosu steam test -w "$d" || die "steam (uid $PUID) cannot write to $d -- on the host run: sudo chown -R ${PUID}:${PGID} ./server-files ./server-saves"
    done

    # The game opens /dev/stdout by path (-logfile), which re-checks permissions
    # on the root-owned pipe Docker gave us. Hand it to steam or that open fails.
    chown "$PUID:$PGID" /dev/stdout /dev/stderr || log "  ! could not chown stdout/stderr; server log output may be missing"

    log "Dropping to steam user"
    exec gosu steam "$0" "$@"
fi

# ---------------------------------------------------------------------------
# Phase 2 (steam): install/update, configure, launch.
# ---------------------------------------------------------------------------
log "Running as $(id -un) (uid $(id -u), gid $(id -g))"

# 1. Download/update the game files ------------------------------------------
BRANCH_ARGS=()
if [ -n "${SERVER_BRANCH:-}" ]; then
    BRANCH_ARGS=(-beta "$SERVER_BRANCH")
    if [ -n "${SERVER_BRANCH_PASSWORD:-}" ]; then
        BRANCH_ARGS+=(-betapassword "$SERVER_BRANCH_PASSWORD")
    fi
    log "Using Steam branch: $SERVER_BRANCH"
fi

if [ "${SKIP_UPDATE:-false}" = "true" ]; then
    log "SKIP_UPDATE=true - not contacting Steam"
else
    steam_ok=false
    for attempt in 1 2 3; do
        log "Downloading 7 Days to Die Server via SteamCMD (attempt ${attempt}/3)..."
        if /home/steam/steamcmd/steamcmd.sh \
                +force_install_dir "$SERVER_DIR" \
                +login anonymous \
                +app_update "$APP_ID" ${BRANCH_ARGS[@]+"${BRANCH_ARGS[@]}"} validate \
                +quit; then
            steam_ok=true
            break
        fi
        log "SteamCMD exited with an error; retrying in 15s"
        sleep 15
    done
    if [ "$steam_ok" != true ]; then
        die "SteamCMD failed 3 times. Check the output above (disk space, network, or a Steam outage)."
    fi
fi

# 2. Locate the server binary -------------------------------------------------
GAME_BIN="$SERVER_DIR/7DaysToDieServer.x86_64"
if [ ! -f "$GAME_BIN" ]; then
    GAME_BIN="$(find "$SERVER_DIR" -maxdepth 1 -type f -name '*.x86_64' -print -quit 2>/dev/null || true)"
fi
if [ -z "$GAME_BIN" ] || [ ! -f "$GAME_BIN" ]; then
    log "Contents of $SERVER_DIR:"
    ls -la "$SERVER_DIR"
    die "Game binary not found in $SERVER_DIR - the SteamCMD download did not complete."
fi
chmod +x "$GAME_BIN" 2>/dev/null || true
log "Server binary: $GAME_BIN"

# Steam runtime libraries the dedicated server expects to find under ~/.steam
mkdir -p /home/steam/.steam/sdk64 /home/steam/.steam/sdk32
if [ -f /home/steam/steamcmd/linux64/steamclient.so ]; then
    cp -u /home/steam/steamcmd/linux64/steamclient.so /home/steam/.steam/sdk64/ 2>/dev/null || true
fi
if [ -f /home/steam/steamcmd/linux32/steamclient.so ]; then
    cp -u /home/steam/steamcmd/linux32/steamclient.so /home/steam/.steam/sdk32/ 2>/dev/null || true
fi

# 3. Apply automated XML configuration ----------------------------------------
# Escape the XML predefined entities so a value like "Bob & Co" or a password
# containing a quote cannot produce a malformed serverconfig.xml.
# Built char by char on purpose: in bash 5.2+ an unescaped & in a
# ${var//pat/repl} replacement expands to the matched text, which silently
# mangles entities. A case statement has no such surprises on any bash.
xml_escape() {
    local s="$1" out="" i c
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            '&') out+="&amp;"  ;;
            '<') out+="&lt;"   ;;
            '>') out+="&gt;"   ;;
            '"') out+="&quot;" ;;
            "'") out+="&apos;" ;;
            *)   out+="$c"     ;;
        esac
    done
    printf '%s' "$out"
}

# Replaces the value="..." attribute on the line carrying name="<key>".
# Uses awk string operations rather than sed so that regex and replacement
# metacharacters in the value (& | \) are never reinterpreted.
set_prop() {
    local key="$1" val="$2" esc tmp
    if ! grep -q "name=\"$key\"" "$CONFIG_FILE"; then
        log "  ! no such property: $key"
        return
    fi
    esc="$(xml_escape "$val")"
    tmp="$(mktemp)"
    # Values go through the environment, not -v: awk expands backslash escape
    # sequences in -v assignments, which would eat \ in names and passwords.
    PROP_KEY="$key" PROP_VAL="$esc" awk '
        BEGIN { key = ENVIRON["PROP_KEY"]; val = ENVIRON["PROP_VAL"] }
        index($0, "name=\"" key "\"") {
            p = index($0, "value=\"")
            if (p > 0) {
                pre  = substr($0, 1, p + 6)
                rest = substr($0, p + 7)
                q    = index(rest, "\"")
                if (q > 0) { $0 = pre val substr(rest, q) }
            }
        }
        { print }
    ' "$CONFIG_FILE" > "$tmp" && cat "$tmp" > "$CONFIG_FILE"
    rm -f "$tmp"
    log "  $key = $val"
}

if [ ! -f "$CONFIG_FILE" ]; then
    die "serverconfig.xml not found at $CONFIG_FILE"
fi

log "Applying automated configuration to serverconfig.xml..."
set_prop "ServerName"           "${SERVER_NAME:-7 Days to Die}"
set_prop "ServerMaxPlayerCount" "${MAX_PLAYERS:-8}"
set_prop "ServerPassword"       "${SERVER_PASSWORD:-}"
[ -n "${SERVER_DESCRIPTION:-}" ]    && set_prop "ServerDescription"    "$SERVER_DESCRIPTION"
if [ -n "${SERVER_REGION:-}" ]; then
    case "$SERVER_REGION" in
        NorthAmericaEast|NorthAmericaWest|CentralAmerica|SouthAmerica|Europe|Russia|Asia|MiddleEast|Africa|Oceania)
            set_prop "Region" "$SERVER_REGION" ;;
        *)
            log "  ! SERVER_REGION '$SERVER_REGION' is not a region the game knows - ignoring it (see README for the list)" ;;
    esac
fi
[ -n "${SERVER_CROSSPLAY:-}" ]      && set_prop "ServerAllowCrossplay" "$SERVER_CROSSPLAY"
[ -n "${GAME_WORLD:-}" ]            && set_prop "GameWorld"            "$GAME_WORLD"
[ -n "${GAME_NAME:-}" ]             && set_prop "GameName"             "$GAME_NAME"
[ -n "${WORLD_GEN_SEED:-}" ]        && set_prop "WorldGenSeed"         "$WORLD_GEN_SEED"
[ -n "${TELNET_ENABLED:-}" ]        && set_prop "TelnetEnabled"        "$TELNET_ENABLED"
[ -n "${TELNET_PASSWORD:-}" ]       && set_prop "TelnetPassword"       "$TELNET_PASSWORD"
[ -n "${WEB_DASHBOARD_ENABLED:-}" ] && set_prop "WebDashboardEnabled"  "$WEB_DASHBOARD_ENABLED"

# 4. Configure admins ----------------------------------------------------------
mkdir -p "$SAVE_DIR"
if [ ! -f "$ADMIN_FILE" ] && [ -f "$SERVER_DIR/serveradmin.xml" ]; then
    log "Seeding serveradmin.xml into the save volume"
    cp "$SERVER_DIR/serveradmin.xml" "$ADMIN_FILE"
fi

if [ -n "${ADMIN_STEAM_ID:-}" ] && [ ! -f "$ADMIN_FILE" ]; then
    log "  ! serveradmin.xml does not exist yet (the game creates it on first start). Restart the container once the server is up to apply ADMIN_STEAM_ID."
fi

if [ -n "${ADMIN_STEAM_ID:-}" ] && [ -f "$ADMIN_FILE" ]; then
    if grep -q "$ADMIN_STEAM_ID" "$ADMIN_FILE"; then
        log "Admin $ADMIN_STEAM_ID already present"
    else
        log "Adding admin SteamID: $ADMIN_STEAM_ID"
        NEW_USER="<user platform=\"Steam\" userid=\"${ADMIN_STEAM_ID}\" permission_level=\"0\" />"
        OLD_ADMIN="<admin steamID=\"${ADMIN_STEAM_ID}\" permission_level=\"0\" />"
        if grep -q "<users */>" "$ADMIN_FILE"; then
            sed -i "s|<users */>|<users>\n\t\t${NEW_USER}\n\t</users>|" "$ADMIN_FILE"
        elif grep -q "<users>" "$ADMIN_FILE"; then
            sed -i "/<users>/a \\\t\t${NEW_USER}" "$ADMIN_FILE"
        elif grep -q "<admins */>" "$ADMIN_FILE"; then
            sed -i "s|<admins */>|<admins>\n\t\t${OLD_ADMIN}\n\t</admins>|" "$ADMIN_FILE"
        elif grep -q "<admins>" "$ADMIN_FILE"; then
            sed -i "/<admins>/a \\\t\t${OLD_ADMIN}" "$ADMIN_FILE"
        else
            log "  ! no <users> or <admins> block in serveradmin.xml - add the admin in-game instead"
        fi
    fi
fi

# 5. Start the server -----------------------------------------------------------
GAME_DATA_DIR="${GAME_BIN%.x86_64}_Data"
for libdir in "$GAME_DATA_DIR/Plugins/x86_64" "$GAME_DATA_DIR/Plugins"; do
    if [ -d "$libdir" ]; then
        export LD_LIBRARY_PATH="$libdir:${LD_LIBRARY_PATH:-}"
    fi
done

cd "$SERVER_DIR" || die "cannot cd to $SERVER_DIR"

# The game gets an anonymous login from Epic (EOS) and caches it in
# ~/.local/share/.eos_sdk. Epic only allows a few new logins before refusing
# more for about an hour, so keep the cache on the saves volume, where it
# survives rebuilds. The game rejects it if the permissions are too open.
EOS_LINK="$HOME/.local/share/.eos_sdk"
EOS_STORE="$DATA_DIR/.eos_sdk"
mkdir -p "$EOS_STORE"
if [ -d "$EOS_LINK" ] && [ ! -L "$EOS_LINK" ]; then
    cp -a "$EOS_LINK/." "$EOS_STORE/" && rm -rf "$EOS_LINK"
fi
ln -sfn "$EOS_STORE" "$EOS_LINK"
find "$EOS_STORE" -type d -exec chmod 700 {} +
find "$EOS_STORE" -type f -exec chmod 600 {} +

# If we are being restarted in quick succession, slow down so a crash loop does
# not run into that limit.
LAST_START_FILE=/tmp/7dtd-last-start
NOW="$(date +%s)"
LAST_START="$(cat "$LAST_START_FILE" 2>/dev/null || echo 0)"
if [ $((NOW - LAST_START)) -lt "${CRASH_WINDOW:-120}" ]; then
    log "  ! last start was under ${CRASH_WINDOW:-120}s ago; waiting ${CRASH_DELAY:-90}s before trying again"
    trap 'exit 143' TERM INT
    sleep "${CRASH_DELAY:-90}" &
    wait $!
    trap - TERM INT
fi
date +%s > "$LAST_START_FILE" || true

log "Starting 7 Days to Die Server..."
# shellcheck disable=SC2086
exec "$GAME_BIN" \
    -logfile /dev/stdout \
    -batchmode \
    -nographics \
    -dedicated \
    -configfile="$CONFIG_FILE" \
    ${EXTRA_ARGS:-}
