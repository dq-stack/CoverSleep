#!/bin/sh

BASE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
BIN="$BASE/bin"
SS_DIR="/mnt/us/screensavers"

FBINK="$BIN/fbink_hf"
SHIELD="$BIN/screensaver_shield"

# kindlepw2 (soft-float) builds ship bin/fbink instead of bin/fbink_hf.
if [ ! -f "$FBINK" ]; then
    FBINK="$BIN/fbink"
fi

TARGET="$(sed -n 's/^target=//p' "$BASE/build-metadata.txt" 2>/dev/null)"

PIDFILE="/tmp/custom_ss_daemon.pid"
SHIELD_PIDFILE="/tmp/custom_ss_shield.pid"
STATEFILE="/tmp/custom_ss_restore_renderers"
INDEXFILE="/tmp/custom_ss_last"
FIFO="/tmp/custom_ss_events.fifo"

#
# toggle.sh runs us from a copy in /tmp (see stage_daemon there) and passes
# the real log path, so nothing we hold open lives on /mnt/us. When the Kindle
# enters USB drive mode it kills anything using /mnt/us without warning, which
# would skip cleanup and leave the stock screensaver unloaded.
#
LOG="${CS_LOG:-$BASE/custom_ss.log}"
LISTENER_LOG="/tmp/custom_ss_listeners.log"

cd / || exit 1

. "$BASE/blanket_renderers.sh"
. "$BASE/cover_lookup.sh"

SLEEP_PID=""
WAKE_PID=""
CLEANED=0


log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG"
}


#
# Ask X clients to repaint the whole screen (what xrefresh does). Firmware
# 5.12 ships without xrefresh, so the shield binary provides the same thing.
#
screen_refresh() {
    DISPLAY=:0 "$SHIELD" --refresh >>"$LOG" 2>&1
}


shield_down() {
    if [ -f "$SHIELD_PIDFILE" ]; then
        SPID="$(cat "$SHIELD_PIDFILE" 2>/dev/null)"

        if [ -n "$SPID" ]; then
            kill "$SPID" 2>/dev/null
            wait "$SPID" 2>/dev/null
        fi

        rm -f "$SHIELD_PIDFILE"
        log "Shield stopped"
    fi
}


shield_up() {
    shield_down

    # Stays up for the whole sleep, so its output can't hold /mnt/us open.
    DISPLAY=:0 "$SHIELD" >>"$LISTENER_LOG" 2>&1 &
    SPID=$!

    echo "$SPID" > "$SHIELD_PIDFILE"

    log "Shield started (PID $SPID)"
}


cleanup() {
    if [ "$CLEANED" -eq 1 ]; then
        return
    fi

    CLEANED=1

    log "Cleaning up"

    if [ -n "$SLEEP_PID" ]; then
        kill "$SLEEP_PID" 2>/dev/null
    fi

    if [ -n "$WAKE_PID" ]; then
        kill "$WAKE_PID" 2>/dev/null
    fi

    shield_down

    exec 3>&- 2>/dev/null
    exec 3<&- 2>/dev/null

    rm -f "$FIFO"

    if restore_original_renderers; then
        rm -f "$STATEFILE"
    else
        log "ERROR: renderer restore incomplete; preserving $STATEFILE for emergency cleanup"
    fi

    rm -f "$PIDFILE"
    rm -f "$INDEXFILE".*
    rm -f "$COVER_CACHE_PREFIX"*

    screen_refresh

    log "Cleanup complete"
}


#
# Images named *-transparent.png or *-ts.png (any case) are for sleeping in
# a book, where they're drawn over the page; the rest are for every other
# screen. When one kind is missing, the other is used instead.
#
TRANSPARENT_RE='-(transparent|ts)\.png$'

draw_screensaver() {
    ALL_IMAGES="$(ls "$SS_DIR"/*.png 2>/dev/null)"

    if [ -z "$ALL_IMAGES" ]; then
        log "ERROR: no *.png files"
        return 1
    fi

    POOL="$1"

    if [ "$POOL" = "book" ]; then
        IMAGES="$(echo "$ALL_IMAGES" | grep -i -E -e "$TRANSPARENT_RE")"
    else
        IMAGES="$(echo "$ALL_IMAGES" | grep -v -i -E -e "$TRANSPARENT_RE")"
    fi

    if [ -z "$IMAGES" ]; then
        log "No $POOL images - using the other kind"
        IMAGES="$ALL_IMAGES"
        POOL="all"
    fi

    COUNT="$(echo "$IMAGES" | wc -l)"

    LAST="$(cat "$INDEXFILE.$POOL" 2>/dev/null)"

    #
    # Pick a random image, avoiding an immediate repeat when there is
    # more than one. BusyBox ash may lack $RANDOM, so read /dev/urandom.
    #
    RAND="$(od -An -N2 -tu2 /dev/urandom | tr -d ' ')"

    if [ "$COUNT" -gt 1 ] && [ -n "$LAST" ]; then
        NEXT=$(( (LAST + 1 + RAND % (COUNT - 1)) % COUNT ))
    else
        NEXT=$(( RAND % COUNT ))
    fi

    echo "$NEXT" > "$INDEXFILE.$POOL"

    IMG="$(echo "$IMAGES" | sed -n "$((NEXT + 1))p")"

    log "Drawing ($POOL): $IMG"

    "$FBINK" -q \
        -g file="$IMG",w=-1,h=-1 \
        -f >>"$LOG" 2>&1

    RESULT=$?

    if [ "$RESULT" -ne 0 ]; then
        log "ERROR: FBInk returned $RESULT"
        return "$RESULT"
    fi

    return 0
}


draw_cover() {
    log "Drawing cover: $1"

    # Clear to black so covers that don't fill the screen get black bars
    # (matching the bezel and the stock "Show cover" look), not white ones.
    "$FBINK" -q \
        -c -B BLACK -f -W GC16 \
        -g file="$1",w=-2,h=-2,halign=CENTER,valign=CENTER,dither >>"$LOG" 2>&1

    RESULT=$?

    if [ "$RESULT" -ne 0 ]; then
        log "ERROR: FBInk returned $RESULT for cover"
        return "$RESULT"
    fi

    return 0
}


#
# ----- startup validation -----
#

echo "" >> "$LOG"
log "=== Custom screensaver starting ==="

if [ "$TARGET" = "kindlepw2" ]; then
    LOADER="/lib/ld-linux.so.3"
else
    LOADER="/lib/ld-linux-armhf.so.3"
fi

if [ ! -f "$LOADER" ]; then
    log "ERROR: loader $LOADER not found (build target: ${TARGET:-kindlehf})"
    exit 1
fi

if [ ! -f "$FBINK" ]; then
    log "ERROR: fbink missing"
    exit 1
fi

if [ ! -f "$SHIELD" ]; then
    log "ERROR: ss_shield missing"
    exit 1
fi

if ! ls "$SS_DIR"/*.png >/dev/null 2>&1; then
    log "ERROR: no screensaver images"
    exit 1
fi

chmod +x "$FBINK" "$SHIELD" "$COVER_EXTRACT" 2>/dev/null

echo $$ > "$PIDFILE"


#
# Remember the original renderer state before modifying Blanket.
#

if ! capture_renderer_state; then
    rm -f "$PIDFILE" "$STATEFILE"
    exit 1
fi


#
# Clean up every resource acquired from this point onward.
#

trap 'cleanup; exit 0' HUP INT TERM
trap 'cleanup' EXIT


#
# Event listeners
#

rm -f "$FIFO"

mkfifo "$FIFO" || {
    log "ERROR: couldn't create FIFO"
    exit 1
}

exec 3<>"$FIFO"

lipc-wait-event \
    -m com.lab126.powerd \
    goingToScreenSaver >&3 2>>"$LISTENER_LOG" &
SLEEP_PID=$!

lipc-wait-event \
    -m com.lab126.powerd \
    outOfScreenSaver,goingToPasswdDlg >&3 2>>"$LISTENER_LOG" &
WAKE_PID=$!

#
# Disable the Amazon renderer(s) that were active at startup.
#

if ! disable_original_renderers; then
    log "ERROR: renderer startup changes failed; shutting daemon down"
    exit 1
fi

log "READY"


#
# ----- main loop -----
#

while read -r LINE <&3; do

    log "EVENT: $LINE"

    case "$LINE" in

        *goingToScreenSaver*)

            # Uptime in seconds (read builtin, no fork) for timing logs.
            read -r SLEEP_START _ < /proc/uptime

            BOOK="$(current_book_path)" || BOOK=""
            COVER=""

            if [ -n "$BOOK" ]; then
                POOL="book"

                if cover_mode_enabled; then
                    COVER="$(book_cover_path "$BOOK")" || COVER=""
                fi
            else
                POOL="menu"
            fi

            #
            # Nothing of ours to show: step aside so the stock screensaver
            # takes over (the EXIT trap restores the Amazon renderers).
            #
            if [ -z "$COVER" ] && ! ls "$SS_DIR"/*.png >/dev/null 2>&1; then
                log "No cover and no custom images - restoring stock screensaver"
                exit 0
            fi

            shield_up

            if [ -n "$COVER" ] && draw_cover "$COVER"; then
                read -r SLEEP_END _ < /proc/uptime
                log "Book cover drawn (${SLEEP_START} -> ${SLEEP_END} s uptime)"
            elif draw_screensaver "$POOL"; then
                read -r SLEEP_END _ < /proc/uptime
                log "Custom screensaver drawn (${SLEEP_START} -> ${SLEEP_END} s uptime)"
            else
                log "Drawing failed - shutting daemon down"
                exit 1
            fi

            ;;


        *goingToPasswdDlg*)

          if [ -f "$SHIELD_PIDFILE" ]; then
            SPID="$(cat "$SHIELD_PIDFILE" 2>/dev/null)"

            if ! kill -USR1 "$SPID" 2>>"$LOG"; then
              log "ERROR: could not notify shield of PIN entry"
            fi
          fi

          log "PIN dialog requested; keeping screensaver behind dialog"

          ;;


        *outOfScreenSaver*)

            #
            # Flash-clear while the shield is still up. The reader repaints
            # as soon as the shield unmaps, so clearing afterwards would wipe
            # that repaint and cause a second flash + redraw in books.
            #
            "$FBINK" -q \
                -k -f -W GC16 >>"$LOG" 2>&1

            shield_down

            #
            # The reader repaints by itself when the shield unmaps; forcing
            # another repaint there makes the page draw twice. Home and other
            # screens don't, so they still need the refresh.
            #
            if [ -n "$(webreader_book)" ]; then
                log "Wake: reader repainted itself"
            else
                screen_refresh
            fi

            log "Wake refresh complete"

            ;;

    esac
done
