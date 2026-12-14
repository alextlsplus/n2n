#!/system/bin/sh
# Start and stop the n2n edge on a rooted Android device.
#
#   su -c "sh /data/local/n2n/n2n-android.sh start -c mynetwork -k secret -a 10.0.0.5 -l host:443"
#   su -c "sh /data/local/n2n/n2n-android.sh status"
#   su -c "sh /data/local/n2n/n2n-android.sh stop"
#
# start passes all further arguments to the edge (it adds -f itself: the edge
# runs in the foreground of this script's background job, log in edge.log).
#
# Why a script: Android routes by its own rules ("ip rule") and does not look
# into the main routing table, where the kernel puts the route of the edge's
# interface. Without the rule added here, the overlay addresses are reachable
# by no app. The rule is removed again on stop.
#
# Everything lives next to this script: edge, edge.log, edge.pid, edge.rule,
# edge.watch.

DIR=$(cd "$(dirname "$0")" && pwd)
EDGE="$DIR/edge"
LOG="$DIR/edge.log"
PIDFILE="$DIR/edge.pid"
RULEFILE="$DIR/edge.rule"      # one destination prefix per line
WATCHFILE="$DIR/edge.watch"    # pid of the background rule keeper
PREF=5000            # before Android's own rules (10000 and up)
WATCH_EVERY=10       # seconds between two looks at the interface's routes

running () {
  [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null
}

del_rules () {
  if [ -f "$RULEFILE" ]; then
    while read -r prefix; do
      [ -n "$prefix" ] && ip rule del to "$prefix" lookup main pref "$PREF" 2>/dev/null
    done < "$RULEFILE"
    rm -f "$RULEFILE"
  fi
}

# a rule for every route of the interface in the main table: its own network and
# the routes given with -n (the edge adds those once it has its address)
sync_rules () { # <interface>
  ip -4 route show table main dev "$1" 2>/dev/null | cut -d ' ' -f 1 | while read -r prefix; do
    [ -z "$prefix" ] && continue
    [ "$prefix" = default ] && continue
    if ! grep -q -x -F "$prefix" "$RULEFILE" 2>/dev/null; then
      ip rule add to "$prefix" lookup main pref "$PREF" && echo "$prefix" >> "$RULEFILE"
    fi
  done
}

stop_watch () {
  if [ -f "$WATCHFILE" ]; then
    kill "$(cat "$WATCHFILE")" 2>/dev/null
    rm -f "$WATCHFILE"
  fi
}

# the interface name: -d <name> or -d=<name> on the command line or in a
# configuration file given as an argument, edge0 by default
find_interface () {
  IF=edge0
  prev=""
  for a in "$@"; do
    case "$a" in
      -d=*) IF=${a#-d=} ;;
      *) [ "$prev" = "-d" ] && IF=$a ;;
    esac
    if [ -f "$a" ]; then
      d=$(sed -n 's/^[[:space:]]*-d[[:space:]=]\{1,\}\([^[:space:]]\{1,\}\).*/\1/p' "$a" | tail -n 1)
      [ -n "$d" ] && IF=$d
    fi
    prev=$a
  done
}

case "$1" in
  start)
    shift
    if [ "$(id -u)" != 0 ]; then echo "needs root (su)"; exit 1; fi
    if running; then echo "edge already running (pid $(cat "$PIDFILE"))"; exit 1; fi
    [ -x "$EDGE" ] || chmod 755 "$EDGE"

    find_interface "$@"

    stop_watch
    del_rules
    # nohup: keep running when the su shell that started it ends
    nohup "$EDGE" "$@" -f >"$LOG" 2>&1 &
    echo $! >"$PIDFILE"

    # keeps the rules in step with the interface's routes while the edge runs, also
    # when it gets its address only later (supernode not reachable yet)
    nohup sh "$0" _watch "$IF" >/dev/null 2>&1 &
    echo $! >"$WATCHFILE"

    # wait for the interface and its address (registration with the supernode)
    i=0
    while [ $i -lt 30 ]; do
      if ! running; then echo "edge stopped, see $LOG:"; tail -n 20 "$LOG"; rm -f "$PIDFILE"; stop_watch; del_rules; exit 1; fi
      sync_rules "$IF"
      [ -s "$RULEFILE" ] && break
      sleep 1
      i=$((i + 1))
    done
    if [ ! -s "$RULEFILE" ]; then
      echo "edge running (pid $(cat "$PIDFILE")), but $IF has no address yet after 30 s, see $LOG"
      echo "the route rules are added as soon as it has one"
      exit 0
    fi
    echo "edge running (pid $(cat "$PIDFILE")), $IF $(ip -4 addr show dev "$IF" | grep 'inet ' | head -n 1 | sed 's/^ *inet \([^ ]*\).*/\1/'), route rules for: $(tr '\n' ' ' < "$RULEFILE")"
    ;;

  _watch)
    # internal: started by "start"
    while running; do
      sleep "$WATCH_EVERY"
      sync_rules "$2"
    done
    ;;

  stop)
    stop_watch
    del_rules
    if running; then
      kill "$(cat "$PIDFILE")"
      i=0
      while running && [ $i -lt 10 ]; do sleep 1; i=$((i + 1)); done
      running && kill -9 "$(cat "$PIDFILE")"
      echo "edge stopped"
    else
      echo "edge not running"
    fi
    rm -f "$PIDFILE"
    ;;

  status)
    if running; then
      echo "edge running (pid $(cat "$PIDFILE"))"
      [ -f "$RULEFILE" ] && echo "route rules (lookup main pref $PREF) for: $(tr '\n' ' ' < "$RULEFILE")"
      tail -n 5 "$LOG"
    else
      echo "edge not running"
    fi
    ;;

  *)
    echo "usage: $0 start <edge options> | stop | status"
    exit 1
    ;;
esac
