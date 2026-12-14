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
# Everything lives next to this script: edge, edge.log, edge.pid, edge.rule.

DIR=$(cd "$(dirname "$0")" && pwd)
EDGE="$DIR/edge"
LOG="$DIR/edge.log"
PIDFILE="$DIR/edge.pid"
RULEFILE="$DIR/edge.rule"
PREF=5000            # before Android's own rules (10000 and up)

running () {
  [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null
}

del_rule () {
  if [ -f "$RULEFILE" ]; then
    ip rule del to "$(cat "$RULEFILE")" lookup main pref "$PREF" 2>/dev/null
    rm -f "$RULEFILE"
  fi
}

case "$1" in
  start)
    shift
    if [ "$(id -u)" != 0 ]; then echo "needs root (su)"; exit 1; fi
    if running; then echo "edge already running (pid $(cat "$PIDFILE"))"; exit 1; fi
    [ -x "$EDGE" ] || chmod 755 "$EDGE"

    # the interface name: -d <name>, edge0 by default
    IF=edge0
    prev=""
    for a in "$@"; do
      [ "$prev" = "-d" ] && IF=$a
      prev=$a
    done

    del_rule
    # nohup: keep running when the su shell that started it ends
    nohup "$EDGE" "$@" -f >"$LOG" 2>&1 &
    echo $! >"$PIDFILE"

    # wait for the interface and its address (registration with the supernode)
    i=0
    PREFIX=""
    while [ $i -lt 30 ]; do
      if ! running; then echo "edge stopped, see $LOG:"; tail -n 20 "$LOG"; rm -f "$PIDFILE"; exit 1; fi
      PREFIX=$(ip -4 route show table main dev "$IF" 2>/dev/null | grep 'proto kernel' | head -n 1 | cut -d ' ' -f 1)
      [ -n "$PREFIX" ] && break
      sleep 1
      i=$((i + 1))
    done
    if [ -z "$PREFIX" ]; then
      echo "interface $IF has no address after 30 s (edge keeps running), see $LOG"
      exit 1
    fi
    ip rule add to "$PREFIX" lookup main pref "$PREF" && echo "$PREFIX" >"$RULEFILE"
    echo "edge running (pid $(cat "$PIDFILE")), $IF $(ip -4 addr show dev "$IF" | grep 'inet ' | head -n 1 | sed 's/^ *inet \([^ ]*\).*/\1/'), route to $PREFIX added"
    ;;

  stop)
    del_rule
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
      [ -f "$RULEFILE" ] && echo "route rule: to $(cat "$RULEFILE") lookup main pref $PREF"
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
