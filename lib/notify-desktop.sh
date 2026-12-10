# Default notify hook of the request broker: a desktop notification for every
# new agent request, taken down again once that request is settled. Called by
# `llm-custody serve` as
#   <hook> <event> <id> <attr> <reason> <count> <label>
# with no shell in between, and never waited on.

event="${1:-}"
id="${2:-}"
attr="${3:-}"
reason="${4:-}"
count="${5:-}"
label="${6:-}"

# A host with no session bus (ssh, a headless run) has nobody to notify, and
# notify-send would spend its D-Bus autolaunch timeout finding that out.
if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ ! -S "${XDG_RUNTIME_DIR:-/nonexistent}/bus" ]; then
  exit 0
fi

# Each event is its own process, so the server's notification id is kept in
# the broker directory between the request and its decision. The file is
# named after the request's sequence number, the part of <id> behind the last
# dot. Without a usable directory or number the notification is still shown
# and simply expires on its own.
slot=""
seq="${id##*.}"
case "$seq" in
"" | *[!0-9]*) ;;
*)
  if [ -d "${LLMCUSTODY_BROKER_DIR:-}" ]; then
    slot="$LLMCUSTODY_BROKER_DIR/notify.$seq"
  fi
  ;;
esac

close_notification() {
  gdbus call --session --timeout 2 \
    --dest org.freedesktop.Notifications \
    --object-path /org/freedesktop/Notifications \
    --method org.freedesktop.Notifications.CloseNotification "$1" \
    >/dev/null 2>&1 || true
}

# The id the server gave this request's notification, empty when none is
# recorded (yet).
recorded_id() {
  local nid=""
  if [ -r "$slot" ]; then
    read -r nid <"$slot" || true
  fi
  case "$nid" in
  "" | *[!0-9]*) nid="" ;;
  esac
  printf '%s' "$nid"
}

# A decision can overtake the hook run that is still showing its request, as
# the broker waits on neither. Both sides therefore leave their own file
# first and look for the other's second: the decision writes the marker and
# then reads the id, the request writes the id and then looks for the marker,
# so whichever comes last sees the other and closes the notification.
retract() {
  local nid
  [ -n "$slot" ] || return 0
  : >"$slot.decided" 2>/dev/null || return 0
  nid=$(recorded_id)
  if [ -n "$nid" ]; then
    close_notification "$nid"
    rm -f "$slot" "$slot.decided"
  fi
}

# Only a new request needs the operator. Every other outcome means nobody
# has to act on it any more: approved/denied are the operator's own actions,
# and `dropped` means the agent already carried on without it.
case "$event" in
request) ;;
approved | denied | dropped)
  retract
  exit 0
  ;;
*) exit 0 ;;
esac

# Notification bodies are markup, and attr and reason are written inside the
# jail: unescaped, a bare `<` or `&` makes a server such as naughty reject or
# mangle the body, and a crafted reason could style itself as something else.
# The assignments stay unquoted on purpose: `\&` has to reach the expansion as
# a literal ampersand both with bash 5.2's patsub_replacement (where a bare
# `&` means "the match") and without it.
escape_markup() {
  local s=$1
  s=${s//&/\&amp;}
  s=${s//</\&lt;}
  s=${s//>/\&gt;}
  printf '%s' "$s"
}

body="<b>$(escape_markup "$attr")</b>"
if [ -n "$reason" ]; then
  body+=$'\n'"$(escape_markup "$reason")"
fi
if [ -n "$label" ]; then
  body+=$'\n'"$(escape_markup "$label")"
fi

summary="llm-custody: agent is waiting on a request"
case "$count" in
"" | 0 | 1) ;;
*) summary="llm-custody: agent is waiting on $count requests" ;;
esac

# With user variables on, the notification carries a default action (what a
# click on it invokes) that takes the operator to the session. Only the
# terminal knows which window, tab and pane this tty belongs to, so it is
# asked through a user variable, written to the terminal device and wrapped
# in tmux's DCS passthrough like the runner's own. The value is the request
# id, so a second click is a change as well.
focus_terminal() {
  local b64 seq
  b64=$(printf '%s' "$id" | base64 -w0)
  seq=$(printf '\033]1337;SetUserVar=%s=%s\007' llm_custody_focus "$b64")
  if [ -n "${TMUX:-}" ]; then
    seq=$(printf '\033Ptmux;\033%s\033\134' "$seq")
  fi
  { printf '%s' "$seq" >/dev/tty; } 2>/dev/null || true
}

action_args=()
if [ "${LLMCUSTODY_USERVAR:-0}" = "1" ]; then
  action_args=(--action=default="Show session")
fi

# Agent-written text goes in the body only, and after `--`, so it can be
# read neither as an option nor as the summary line. notify-send prints the
# notification id at once and, with an action, stays until the notification
# is gone and then prints the name of the action that was invoked, so its
# output is read in two steps.
exec 3< <(notify-send \
  --app-name=llm-custody \
  --urgency=normal \
  --expire-time=30000 \
  --print-id \
  "${action_args[@]+"${action_args[@]}"}" \
  -- "$summary" "$body")

read -r nid <&3 || exit 0
case "$nid" in
"" | *[!0-9]*) exit 0 ;;
esac

if [ -n "$slot" ] && printf '%s\n' "$nid" >"$slot" 2>/dev/null; then
  if [ -e "$slot.decided" ]; then
    close_notification "$nid"
    rm -f "$slot" "$slot.decided"
    exit 0
  fi
fi

action=""
read -r action <&3 || true
if [ "$action" = "default" ]; then
  focus_terminal
fi
