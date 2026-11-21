#!/bin/sh

set -u

# Einige alte OpenATV-Images liefern bei nicht-interaktiven SSH-Aufrufen einen
# leeren oder unvollstaendigen PATH. Kernelwerkzeuge wie modprobe liegen dort
# dennoch regulaer unter /sbin.
PATH="/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

VERSION="${1:-}"
HOSTNAME_VALUE="${2:-}"
MANAGEMENT_URL="${3:-}"
ARCHIVE='/tmp/netbird-install.tar.gz'
WORKDIR="/tmp/netbird-install.$$"
DAEMON='/usr/bin/netbird'
INIT_SCRIPT='/etc/init.d/netbird'
DAEMON_BACKUP='/usr/bin/netbird.before-install'
INIT_BACKUP='/etc/init.d/netbird.before-install'
HAD_DAEMON=0
HAD_INIT=0
STANDALONE=0
OPKG_UPDATED=0
DISABLE_IPV6=0
DISABLE_FIREWALL=0

fail() {
    echo "INSTALL_ERROR: $*" >&2
    exit 1
}

rollback() {
    echo 'Installation fehlgeschlagen; vorherigen Zustand wiederherstellen.' >&2
    if [ "$HAD_DAEMON" -eq 1 ] && [ -f "$DAEMON_BACKUP" ]; then
        cp "$DAEMON_BACKUP" "$DAEMON"
        chmod 755 "$DAEMON"
    else
        rm -f "$DAEMON"
    fi
    if [ "$HAD_INIT" -eq 1 ] && [ -f "$INIT_BACKUP" ]; then
        cp "$INIT_BACKUP" "$INIT_SCRIPT"
        chmod 755 "$INIT_SCRIPT"
    else
        rm -f "$INIT_SCRIPT"
    fi
    if [ -x "$INIT_SCRIPT" ]; then
        "$INIT_SCRIPT" restart >/dev/null 2>&1 || true
    fi
}

ensure_kernel_module() {
    MODULE_NAME="$1"
    PACKAGE_NAME="$2"

    if modprobe "$MODULE_NAME" 2>/dev/null; then
        touch /etc/modules
        grep -qx "$MODULE_NAME" /etc/modules 2>/dev/null || echo "$MODULE_NAME" >> /etc/modules
        return 0
    fi

    echo "Kernelmodul $MODULE_NAME installieren..."
    if [ "$OPKG_UPDATED" -eq 0 ]; then
        # Alte Images enthalten mitunter einzelne, nicht mehr erreichbare
        # Zusatzfeeds. opkg update liefert dann Fehlercode 1, obwohl die
        # offiziellen OpenATV-Paketlisten erfolgreich aktualisiert wurden.
        # Entscheidend ist deshalb die anschliessende Paketinstallation.
        if ! opkg update; then
            echo 'Warnung: Mindestens ein opkg-Feed konnte nicht aktualisiert werden; Paketinstallation wird trotzdem versucht.' >&2
        fi
        OPKG_UPDATED=1
    fi
    opkg install "$PACKAGE_NAME" || fail "$PACKAGE_NAME konnte nicht installiert werden"
    modprobe "$MODULE_NAME" 2>/dev/null || fail "Kernelmodul $MODULE_NAME konnte nicht geladen werden"
    touch /etc/modules
    grep -qx "$MODULE_NAME" /etc/modules 2>/dev/null || echo "$MODULE_NAME" >> /etc/modules
}

try_kernel_module() {
    MODULE_NAME="$1"
    PACKAGE_NAME="$2"

    if modprobe "$MODULE_NAME" 2>/dev/null; then
        touch /etc/modules
        grep -qx "$MODULE_NAME" /etc/modules 2>/dev/null || echo "$MODULE_NAME" >> /etc/modules
        return 0
    fi

    echo "Optionales Kernelmodul $MODULE_NAME installieren..."
    if [ "$OPKG_UPDATED" -eq 0 ]; then
        if ! opkg update; then
            echo 'Warnung: Mindestens ein opkg-Feed konnte nicht aktualisiert werden; Paketinstallation wird trotzdem versucht.' >&2
        fi
        OPKG_UPDATED=1
    fi

    if ! opkg install "$PACKAGE_NAME"; then
        return 1
    fi
    if ! modprobe "$MODULE_NAME" 2>/dev/null; then
        return 1
    fi

    touch /etc/modules
    grep -qx "$MODULE_NAME" /etc/modules 2>/dev/null || echo "$MODULE_NAME" >> /etc/modules
    return 0
}

if [ -z "$VERSION" ] && [ -z "$HOSTNAME_VALUE" ] && [ -z "$MANAGEMENT_URL" ]; then
    STANDALONE=1

    printf 'NetBird Management-URL eingeben (z.B. https://netbird.example.de): '
    IFS= read -r MANAGEMENT_URL || fail 'Management-URL konnte nicht gelesen werden'
    MANAGEMENT_URL="${MANAGEMENT_URL%/}"
    case "$MANAGEMENT_URL" in
        http://*|https://*) ;;
        *) fail 'Die Management-URL muss mit http:// oder https:// beginnen' ;;
    esac
    case "$MANAGEMENT_URL" in
        *[[:space:]]*|*'['*|*']'*|*'('*|*')'*)
            fail 'Die Management-URL enthaelt ungueltige Zeichen'
            ;;
    esac

    printf 'Wie soll die Box in NetBird heissen: '
    IFS= read -r HOSTNAME_VALUE || fail 'Boxname konnte nicht gelesen werden'
    case "$HOSTNAME_VALUE" in
        ''|*[!A-Za-z0-9-]*|-*|*-)
            fail 'Der Boxname darf nur Buchstaben, Zahlen und Bindestriche enthalten und nicht mit einem Bindestrich beginnen oder enden'
            ;;
    esac

    echo 'Neueste stabile NetBird-Version ermitteln...'
    command -v wget >/dev/null 2>&1 || fail 'wget fehlt auf der Box'
    RELEASE_JSON="$(wget -qO- 'https://api.github.com/repos/netbirdio/netbird/releases/latest')" || fail 'GitHub-Versionsabfrage fehlgeschlagen'
    VERSION="$(printf '%s\n' "$RELEASE_JSON" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\([^"]*\)".*/\1/p' | head -n 1)"
    case "$VERSION" in
        [0-9]*.[0-9]*.[0-9]*) ;;
        *) fail "Unerwartete Versionsangabe von GitHub: $VERSION" ;;
    esac
    echo "Stabile NetBird-Version: $VERSION"

    MACHINE="$(uname -m)"
    OPKG_ARCH="$(opkg print-architecture 2>/dev/null || true)"
    case "$MACHINE" in
        armv7l) PACKAGE_ARCH='armv6' ;;
        aarch64) PACKAGE_ARCH='arm64' ;;
        x86_64) PACKAGE_ARCH='amd64' ;;
        mips)
            if printf '%s\n' "$OPKG_ARCH" | grep -Eq 'mips32el|mipsel'; then
                PACKAGE_ARCH='mipsle_hardfloat'
            else
                fail "Nicht unterstuetzte MIPS-Architektur: $OPKG_ARCH"
            fi
            ;;
        *) fail "Nicht unterstuetzte Architektur: $MACHINE" ;;
    esac
    echo "Paketarchitektur: $PACKAGE_ARCH"

    ASSET="netbird_${VERSION}_linux_${PACKAGE_ARCH}.tar.gz"
    CHECKSUMS="/tmp/netbird_${VERSION}_checksums.txt"
    BASE_URL="https://github.com/netbirdio/netbird/releases/download/v$VERSION"
    rm -f "$ARCHIVE" "$CHECKSUMS"
    echo 'Offizielle Pruefsummen herunterladen...'
    wget -O "$CHECKSUMS" "$BASE_URL/netbird_${VERSION}_checksums.txt" || fail 'Pruefsummen konnten nicht heruntergeladen werden'
    echo "$ASSET herunterladen..."
    wget -O "$ARCHIVE" "$BASE_URL/$ASSET" || fail 'NetBird-Paket konnte nicht heruntergeladen werden'

    command -v sha256sum >/dev/null 2>&1 || fail 'sha256sum fehlt auf der Box'
    EXPECTED_HASH="$(awk -v asset="$ASSET" '$2 == asset {print $1; exit}' "$CHECKSUMS")"
    [ -n "$EXPECTED_HASH" ] || fail "Keine offizielle Pruefsumme fuer $ASSET gefunden"
    ACTUAL_HASH="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
    [ "$EXPECTED_HASH" = "$ACTUAL_HASH" ] || fail 'SHA-256-Pruefsumme stimmt nicht'
    echo 'SHA-256-Pruefsumme ist korrekt.'

    printf 'NetBird Setup-Key eingeben: '
    STTY_CHANGED=0
    if command -v stty >/dev/null 2>&1 && [ -t 0 ]; then
        stty -echo
        STTY_CHANGED=1
    fi
    IFS= read -r SETUP_KEY_INPUT || {
        [ "$STTY_CHANGED" -eq 1 ] && stty echo
        echo
        fail 'Setup-Key konnte nicht gelesen werden'
    }
    if [ "$STTY_CHANGED" -eq 1 ]; then
        stty echo
    fi
    echo
else
    [ -n "$VERSION" ] || fail 'Versionsnummer fehlt'
    [ -n "$HOSTNAME_VALUE" ] || fail 'Hostname fehlt'
    [ -n "$MANAGEMENT_URL" ] || fail 'Management-URL fehlt'
    IFS= read -r SETUP_KEY_INPUT || fail 'Setup-Key konnte nicht gelesen werden'
fi

MANAGEMENT_URL="${MANAGEMENT_URL%/}"
case "$MANAGEMENT_URL" in
    http://*|https://*) ;;
    *) fail 'Die Management-URL muss mit http:// oder https:// beginnen' ;;
esac
case "$MANAGEMENT_URL" in
    *[[:space:]]*|*'['*|*']'*|*'('*|*')'*)
        fail 'Die Management-URL enthaelt ungueltige Zeichen'
        ;;
esac

[ -f "$ARCHIVE" ] || fail "$ARCHIVE fehlt"
SETUP_KEY="$(printf '%s' "$SETUP_KEY_INPUT" | grep -Eo '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}' | head -n 1)"
SETUP_KEY_INPUT=''
[ -n "$SETUP_KEY" ] || fail 'Kein gueltiger Setup-Key gefunden. Erwartet wird nur die 36-stellige UUID, zum Beispiel 12345678-1234-1234-1234-123456789abc'

ensure_kernel_module tun kernel-module-tun

# NetBird ab 0.81 verwendet fuer die lokale Peer-Firewall normalerweise diese
# Netfilter-Module. Manche Receiver-Images liefern jedoch einen Kernel ganz
# ohne ip_tables-Unterbau und bieten dafuer auch keine passenden Pakete an.
# TUN bleibt zwingend; in diesem klar erkennbaren Sonderfall wird nur die
# lokale NetBird-Firewall deaktiviert, statt die gesamte Installation
# abzubrechen.
if ! try_kernel_module iptable_mangle "kernel-module-iptable-mangle-$(uname -r)"; then
    DISABLE_FIREWALL=1
elif ! try_kernel_module xt_conntrack "kernel-module-xt-conntrack-$(uname -r)"; then
    DISABLE_FIREWALL=1
elif ! try_kernel_module xt_mark "kernel-module-xt-mark-$(uname -r)"; then
    DISABLE_FIREWALL=1
fi

if [ "$DISABLE_FIREWALL" -eq 0 ]; then
    if ! command -v iptables >/dev/null 2>&1; then
        echo 'iptables-Werkzeug installieren...'
        if [ "$OPKG_UPDATED" -eq 0 ]; then
            opkg update || true
            OPKG_UPDATED=1
        fi
        opkg install iptables || DISABLE_FIREWALL=1
    fi
    if [ "$DISABLE_FIREWALL" -eq 0 ] && ! iptables -t mangle -L >/dev/null 2>&1; then
        DISABLE_FIREWALL=1
    fi
fi

if [ "$DISABLE_FIREWALL" -eq 1 ]; then
    echo 'Warnung: Kernel-Netfilter fehlt; die lokale NetBird-Firewall wird deaktiviert.' >&2
fi

mkdir -p /dev/net /var/run /var/log/netbird /var/lib/netbird || fail 'Verzeichnisse konnten nicht angelegt werden'
[ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200 || fail '/dev/net/tun konnte nicht angelegt werden'
chmod 666 /dev/net/tun
touch /etc/modules
grep -qx 'tun' /etc/modules 2>/dev/null || echo 'tun' >> /etc/modules

# Manche alte Receiver-Kernel bieten keine IPv6-Mangle-Tabelle und das
# passende Kernelmodul ist in deren Feed nicht vorhanden. Das IPv4-NetBird-
# Netz funktioniert trotzdem vollstaendig; nur das IPv6-Overlay wird dann
# gezielt deaktiviert.
if ! command -v ip6tables >/dev/null 2>&1 || ! ip6tables -t mangle -L >/dev/null 2>&1; then
    DISABLE_IPV6=1
    echo 'IPv6-Mangle-Tabelle fehlt; NetBird-IPv6-Overlay wird deaktiviert.'
fi

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR" || fail 'Arbeitsverzeichnis konnte nicht angelegt werden'
tar -xzf "$ARCHIVE" -C "$WORKDIR" || fail 'NetBird-Archiv konnte nicht entpackt werden'
[ -f "$WORKDIR/netbird" ] || fail 'NetBird-Binaerdatei fehlt im Archiv'
chmod 755 "$WORKDIR/netbird"

PACKAGE_VERSION="$($WORKDIR/netbird version 2>/dev/null | tail -n 1)"
case "$PACKAGE_VERSION" in
    *"$VERSION"*) ;;
    *) fail "Binaerdatei meldet unerwartete Version: $PACKAGE_VERSION" ;;
esac

if [ -f "$DAEMON" ]; then
    HAD_DAEMON=1
    cp "$DAEMON" "$DAEMON_BACKUP" || fail 'Vorhandene NetBird-Binaerdatei konnte nicht gesichert werden'
fi
if [ -f "$INIT_SCRIPT" ]; then
    HAD_INIT=1
    cp "$INIT_SCRIPT" "$INIT_BACKUP" || fail 'Vorhandenes Init-Skript konnte nicht gesichert werden'
fi

if [ -x "$INIT_SCRIPT" ]; then
    "$INIT_SCRIPT" stop >/dev/null 2>&1 || true
fi

cp "$WORKDIR/netbird" "$DAEMON.new" || fail 'NetBird konnte nicht nach /usr/bin kopiert werden'
chmod 755 "$DAEMON.new"
mv -f "$DAEMON.new" "$DAEMON"

cat > "$INIT_SCRIPT" <<'INITEOF'
#!/bin/sh

PATH="/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"
export PATH

DAEMON="/usr/bin/netbird"
PIDFILE="/var/run/netbird.pid"
SOCKET="/var/run/netbird.sock"
LOGFILE="/var/log/netbird/client.log"

running_pids() {
    PIDS=''
    if [ -s "$PIDFILE" ]; then
        PID="$(cat "$PIDFILE")"
        if kill -0 "$PID" 2>/dev/null; then
            PIDS="$PID"
        fi
    fi
    if command -v pidof >/dev/null 2>&1; then
        for PID in $(pidof netbird 2>/dev/null); do
            case " $PIDS " in
                *" $PID "*) ;;
                *) PIDS="$PIDS $PID" ;;
            esac
        done
    fi
    echo "$PIDS"
}

start_netbird() {
    modprobe tun 2>/dev/null
    mkdir -p /var/run /var/log/netbird /var/lib/netbird

    PIDS="$(running_pids)"
    if [ -n "$PIDS" ]; then
        PID="$(echo "$PIDS" | awk '{print $1}')"
        echo "$PID" > "$PIDFILE"
        echo "NetBird läuft bereits mit PID $PID."
        return 0
    fi

    rm -f "$PIDFILE" "$SOCKET"
    echo "NetBird wird gestartet..."
    if command -v start-stop-daemon >/dev/null 2>&1; then
        start-stop-daemon -S -b -m -p "$PIDFILE" -x "$DAEMON" -- \
            service run \
            --daemon-addr unix:///var/run/netbird.sock \
            --log-file "$LOGFILE"
    else
        # Einige alte OpenATV-Images enthalten kein start-stop-daemon.
        # Dort wird der Prozess direkt im Hintergrund gestartet und seine PID
        # gespeichert. Durch "exec" im Low-Flash-Wrapper bleibt die PID gleich.
        nohup "$DAEMON" service run \
            --daemon-addr unix:///var/run/netbird.sock \
            --log-file "$LOGFILE" \
            >>/var/log/netbird/netbird.err 2>&1 </dev/null &
        echo $! > "$PIDFILE"
    fi

    sleep 10
    if [ -S "$SOCKET" ] && [ -s "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
        echo "NetBird wurde gestartet."
        return 0
    fi

    echo "Fehler: NetBird-Socket wurde nicht erstellt."
    return 1
}

stop_netbird() {
    echo "NetBird wird beendet..."
    PIDS="$(running_pids)"
    if [ -n "$PIDS" ]; then
        if command -v start-stop-daemon >/dev/null 2>&1; then
            [ -s "$PIDFILE" ] && start-stop-daemon -K -p "$PIDFILE" 2>/dev/null || true
        else
            kill $PIDS 2>/dev/null || true
        fi
        i=0
        while [ -n "$(running_pids)" ] && [ "$i" -lt 10 ]; do
            sleep 1
            i=$((i + 1))
        done
        PIDS="$(running_pids)"
        [ -n "$PIDS" ] && kill -9 $PIDS 2>/dev/null || true
    fi
    rm -f "$PIDFILE" "$SOCKET"
}

status_netbird() {
    PIDS="$(running_pids)"
    if [ -n "$PIDS" ]; then
        PID="$(echo "$PIDS" | awk '{print $1}')"
        echo "$PID" > "$PIDFILE"
        echo "NetBird läuft mit PID $PID."
        return 0
    fi
    echo "NetBird läuft nicht."
    return 1
}

case "$1" in
    start) start_netbird ;;
    stop) stop_netbird ;;
    restart) stop_netbird; start_netbird ;;
    status) status_netbird ;;
    *) echo "Verwendung: $0 {start|stop|restart|status}"; exit 1 ;;
esac
INITEOF

chmod 755 "$INIT_SCRIPT"
if command -v update-rc.d >/dev/null 2>&1; then
    update-rc.d -f netbird remove >/dev/null 2>&1 || true
    update-rc.d netbird defaults >/dev/null 2>&1 || {
        rollback
        fail 'NetBird-Autostart konnte nicht eingerichtet werden'
    }
else
    # Sehr alte OpenATV-Images (unter anderem einige VU+ Zero Images) haben
    # weder update-rc.d noch insserv. Sie verwenden trotzdem klassische
    # SysV-Runlevel-Verzeichnisse, daher werden die Links dort direkt gesetzt.
    for RUNLEVEL in 2 3 4 5; do
        mkdir -p "/etc/rc${RUNLEVEL}.d" || {
            rollback
            fail 'SysV-Runlevel-Verzeichnis konnte nicht angelegt werden'
        }
        ln -sf ../init.d/netbird "/etc/rc${RUNLEVEL}.d/S99netbird" || {
            rollback
            fail 'NetBird-Autostart-Link konnte nicht angelegt werden'
        }
    done
    for RUNLEVEL in 0 1 6; do
        mkdir -p "/etc/rc${RUNLEVEL}.d" || true
        ln -sf ../init.d/netbird "/etc/rc${RUNLEVEL}.d/K01netbird" || true
    done
fi

# Manche alten update-rc.d-Versionen melden Erfolg, legen fuer ein schlichtes
# Init-Skript ohne LSB-Header aber keine Links an. In diesem Fall greifen wir
# ebenfalls auf die direkten SysV-Links zurueck.
AUTOSTART_FOUND=0
for LINK in /etc/rc2.d/S*netbird /etc/rc3.d/S*netbird /etc/rc4.d/S*netbird /etc/rc5.d/S*netbird; do
    if [ -L "$LINK" ]; then
        AUTOSTART_FOUND=1
        break
    fi
done
if [ "$AUTOSTART_FOUND" -eq 0 ]; then
    for RUNLEVEL in 2 3 4 5; do
        mkdir -p "/etc/rc${RUNLEVEL}.d" || {
            rollback
            fail 'SysV-Runlevel-Verzeichnis konnte nicht angelegt werden'
        }
        ln -sf ../init.d/netbird "/etc/rc${RUNLEVEL}.d/S99netbird" || {
            rollback
            fail 'NetBird-Autostart-Link konnte nicht angelegt werden'
        }
    done
    for RUNLEVEL in 0 1 6; do
        mkdir -p "/etc/rc${RUNLEVEL}.d" || true
        ln -sf ../init.d/netbird "/etc/rc${RUNLEVEL}.d/K01netbird" || true
    done
fi

if ! "$INIT_SCRIPT" restart; then
    rollback
    fail 'NetBird-Dienst konnte nicht gestartet werden'
fi

i=0
while [ "$i" -lt 12 ] && [ ! -S /var/run/netbird.sock ]; do
    sleep 5
    i=$((i + 1))
done
if [ ! -S /var/run/netbird.sock ]; then
    rollback
    fail 'NetBird-Socket wurde nicht erstellt'
fi

if [ "$DISABLE_IPV6" -eq 1 ]; then
    i=0
    while [ "$i" -lt 10 ] && [ ! -f /var/lib/netbird/default.json ]; do
        sleep 1
        i=$((i + 1))
    done
    [ -f /var/lib/netbird/default.json ] || fail 'NetBird-Konfiguration wurde nicht angelegt'
    sed -i 's/"DisableIPv6":[[:space:]]*false/"DisableIPv6": true/' /var/lib/netbird/default.json || fail 'IPv6-Einstellung konnte nicht gespeichert werden'
    grep -q '"DisableIPv6":[[:space:]]*true' /var/lib/netbird/default.json || fail 'IPv6-Einstellung wurde nicht uebernommen'
    "$INIT_SCRIPT" restart || {
        rollback
        fail 'NetBird-Dienst konnte nach der IPv6-Anpassung nicht gestartet werden'
    }
fi

echo 'Box am NetBird-Management anmelden...'
UP_EXTRA_ARGS=''
[ "$DISABLE_IPV6" -eq 1 ] && UP_EXTRA_ARGS="$UP_EXTRA_ARGS --disable-ipv6"
[ "$DISABLE_FIREWALL" -eq 1 ] && UP_EXTRA_ARGS="$UP_EXTRA_ARGS --disable-firewall"
UP_OUTPUT="$($DAEMON up --management-url "$MANAGEMENT_URL" --setup-key "$SETUP_KEY" --hostname "$HOSTNAME_VALUE" $UP_EXTRA_ARGS 2>&1)"
UP_EXIT=$?
SETUP_KEY=''
printf '%s\n' "$UP_OUTPUT"
if [ "$UP_EXIT" -ne 0 ]; then
    echo 'netbird up meldete einen Fehler; Verbindungsstatus wird trotzdem geprüft.' >&2
fi

i=0
LAST_STATUS=''
while [ "$i" -lt 18 ]; do
    sleep 5
    LAST_STATUS="$($DAEMON status 2>&1 || true)"
    if printf '%s\n' "$LAST_STATUS" | grep -q 'Management:[[:space:]]*Connected'; then
        NETBIRD_IP="$(printf '%s\n' "$LAST_STATUS" | awk '/NetBird IP:/ {print $3; exit}' | cut -d/ -f1)"
        echo "INSTALL_OK: $($DAEMON version 2>/dev/null | tail -n 1)"
        echo "NETBIRD_IP=$NETBIRD_IP"
        if [ "$STANDALONE" -eq 1 ]; then
            INVENTORY_NAME="$(printf '%s' "$HOSTNAME_VALUE" | tr 'A-Z' 'a-z')"
            echo "INVENTAR_EINTRAG=$INVENTORY_NAME,$NETBIRD_IP"
        fi
        printf '%s\n' "$LAST_STATUS"
        rm -rf "$WORKDIR" "$ARCHIVE" "/tmp/netbird_${VERSION}_checksums.txt"
        exit 0
    fi
    i=$((i + 1))
done

printf '%s\n' "$LAST_STATUS" >&2
fail 'Management wurde nicht als Connected gemeldet'
