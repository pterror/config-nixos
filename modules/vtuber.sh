# The VTuber setup's command (modules/vtuber.nix).
#
# For the key binding and the tray item:
#   vtuber start | stop | toggle      start or stop the setup's target
#   vtuber tray                       the setup's tray item (vtuber-status tray)
#   vtuber windows [show|hide|toggle] where the setup's windows are (hidden,
#                                     here or elsewhere), or move them
# For the setup's units:
#   vtuber part STEP ARGS...          a step of a part's unit; see below
#   vtuber failed UNIT                the failure notification (OnFailure=)
#
# The preamble the module puts before this defines SETUP (the setup's name),
# TARGET, PARTS (its other units, in start order), LABELS (unit -> label),
# STATUS (the vtuber-status command) and WINDOW_EVENT.

# The text Hyprland's Lua config gives back for CODE.
lua() {
  local reply
  reply=$(hyprctl repl "$1" 2>&1) || {
    printf '%s\n' "Hyprland: $reply" >&2
    return 1
  }
  if [[ $reply == error* ]]; then
    printf '%s\n' "Hyprland: $1: $reply" >&2
    return 1
  fi
  printf '%s\n' "$reply"
}

# TEXT as a Lua long string: a bracket level that doesn't occur in it.
lua_string() {
  local level=''
  while [[ $1 == *"]$level]"* ]]; do
    level+="="
  done
  printf '[%s[%s]%s]' "$level" "$1" "$level"
}

# A desktop notification: Hyprland's own, since the session runs no
# org.freedesktop.Notifications server.
notify() {
  printf '%s\n' "$1"
  hyprctl notify 3 10000 0 "$1" >/dev/null
}

# ITEMS joined by SEPARATOR.
join() {
  local separator=$1 joined=$2
  shift 2 || return 0
  local item
  for item in "$@"; do
    joined+=$separator$item
  done
  printf '%s' "$joined"
}

# On exit, ends the step's helpers: a background process, socat and all.
# systemd starts each step as a process group of its own.
end_helpers_on_exit() {
  trap 'trap "" TERM; kill 0 2>/dev/null' EXIT
}

# A step's failure, stated for the failure notification, which takes the
# last such line of a unit's run as its reason: the step's own stderr, which
# journald attributes to the unit's run, at error priority (the stream's
# level prefix), which nothing else the steps write has.
fail() {
  printf '<3>%s\n' "$1" >&2
  exit 1
}

# How a process ended, from systemd's exit code and status: ExecStop's
# EXIT_CODE/EXIT_STATUS (exited, killed or dumped; a signal by name) or a
# unit's ExecMainCode/ExecMainStatus (CLD_* numbers; a signal by number).
describe_exit() {
  local code=$1 status=$2
  [[ $status =~ ^[0-9]+$ && $code != exited && $code != 1 ]] && status=$(kill -l "$status")
  case $code in
    exited | 1) printf 'exited with status %s' "$status" ;;
    killed | 2) printf 'was killed by SIG%s' "$status" ;;
    dumped | 3) printf 'crashed (SIG%s, core dumped)' "$status" ;;
    *) printf 'ended (%s %s)' "$code" "$status" ;;
  esac
}

hypr_events() {
  printf '%s' "UNIX-CONNECT:$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock"
}

# The address of the part's window, as Hyprland's config identified it in
# DIR, the part's runtime directory.
identified_window() {
  local address
  address=$(cat -- "$1/window" 2>/dev/null) || return 1
  [ -n "$address" ] && printf '%s' "$address"
}

# ExecStop runs when the part's main process has exited on its own too,
# without MAINPID: the part ending while the setup is up is a failure.
require_running() {
  local label=$1
  if [ -z "${MAINPID:-}" ]; then
    fail "$label $(describe_exit "${EXIT_CODE:-}" "${EXIT_STATUS:-}")"
  fi
}

# Waits for the part's main process to exit; on systemd's SIGTERM (its stop
# timeout), says the part didn't exit in time.
wait_for_exit() {
  local label=$1 timeout=$2
  trap 'fail "$label did not exit within $timeout s of being asked to, so it was terminated"' TERM
  # In the background, so the trap runs as soon as the signal arrives.
  waitpid --exited -- "$MAINPID" &
  wait "$!"
}

# vtuber part check STEAM_APP_ID STEAM_APP_LABEL [LABEL INDEX NAME]...
#   The setup's pre-start: refuses to start while Steam isn't running
#   (STEAM_APP_LABEL, Steam app STEAM_APP_ID, needs it) or any part already
#   runs -- a process whose argv[INDEX] has the basename NAME, or Steam's
#   launch wrapper for the Steam app -- since the user configures the parts
#   by starting them by hand. The setup then starts with its windows hidden.
part_check() {
  local app=$1 app_label=$2
  shift 2
  local steam_root
  steam_root=$(realpath -e -- "$HOME/.steam/root") || fail "Steam is not installed (no ~/.steam/root)"
  local -A running=()
  local steam='' dir pid i base
  local -a argv
  for dir in /proc/[0-9]*; do
    pid=${dir#/proc/}
    [ "$pid" = "$$" ] && continue
    { mapfile -d '' -t argv <"$dir/cmdline"; } 2>/dev/null || continue
    ((${#argv[@]})) || continue
    # Wine processes carry Windows paths.
    base=${argv[0]##*[/\\]}
    if [ -z "$steam" ] && [ "$base" = steam ]; then
      [[ $(realpath -e -- "${argv[0]}" 2>/dev/null) == "$steam_root"/* ]] && steam=$pid
    fi
    if [ "$base" = reaper ]; then
      for ((i = 1; i < ${#argv[@]}; i++)); do
        [ "${argv[i]}" = "AppId=$app" ] && running[$app_label]=${running[$app_label]:-$pid}
      done
    fi
    for ((i = 0; i < $#; i += 3)); do
      local -a part=("${@:i+1:3}")
      ((${#argv[@]} > part[1])) || continue
      base=${argv[part[1]]##*[/\\]}
      [ "$base" = "${part[2]}" ] && running[${part[0]}]=${running[${part[0]}]:-$pid}
    done
  done
  for ((i = 0; i < $#; i += 3)); do
    local label=${*:i+1:1}
    [ -n "${running[$label]:-}" ] && fail "$label is already running (pid ${running[$label]})"
  done
  [ -n "$steam" ] || fail "Steam is not running; start Steam first ($app_label needs it)"
  rm -f -- "$XDG_RUNTIME_DIR/$SETUP/shown"
}

# The values of the "KEY" "VALUE" lines of a Steam KeyValues file
# (case-insensitive key), unescaped, one per line.
vdf_values() {
  local key=$1 file=$2
  [ -r "$file" ] || fail "reading $file: no such readable file"
  sed -n 's/^[[:space:]]*"'"$key"'"[[:space:]]\+"\(.*\)"[[:space:]]*$/\1/Ip' -- "$file" | sed 's/\\\(.\)/\1/g'
}

# vdf_values into the array REPLY_VALUES, failing the step if it does.
vdf_read() {
  local values
  values=$(vdf_values "$1" "$2") || exit
  REPLY_VALUES=()
  [ -n "$values" ] && mapfile -t REPLY_VALUES <<<"$values"
  return 0
}

# vtuber part launch-vts APP_ID LABEL EXECUTABLE FHS_RUN...
#   Runs the Steam app APP_ID (LABEL), a Windows program EXECUTABLE in its
#   install directory, as Steam launches it: under Proton Experimental inside
#   the Steam Linux Runtime 4.0 its toolmanifest requires, in its prefix,
#   inside FHS_RUN (Steam's FHS environment), with the running Steam client
#   providing Steamworks.
part_launch_vts() {
  local app=$1 label=$2 executable=$3
  shift 3
  local proton_app=1493710 runtime_app=4183110
  local steam_root
  steam_root=$(realpath -e -- "$HOME/.steam/root") || fail "Steam is not installed (no ~/.steam/root)"
  vdf_read path "$steam_root/steamapps/libraryfolders.vdf"
  local -a libraries=("${REPLY_VALUES[@]}")
  ((${#libraries[@]})) || fail "$steam_root/steamapps/libraryfolders.vdf lists no Steam libraries"

  # Sets REPLY to the library and REPLY_DIR to the install directory of the
  # installed Steam app $1, which is $2.
  steam_app() {
    local id=$1 what=$2 library manifest
    local -a found=()
    for library in "${libraries[@]}"; do
      [ -e "$library/steamapps/appmanifest_$id.acf" ] && found+=("$library")
    done
    ((${#found[@]})) || fail "$what (Steam app $id) is not installed; install it in Steam"
    ((${#found[@]} == 1)) || fail "$what (Steam app $id) is installed in several libraries: ${found[*]}"
    manifest=${found[0]}/steamapps/appmanifest_$id.acf
    vdf_read installdir "$manifest"
    ((${#REPLY_VALUES[@]})) || fail "$manifest has no installdir"
    REPLY=${found[0]}
    REPLY_DIR=${found[0]}/steamapps/common/${REPLY_VALUES[0]}
  }

  steam_app "$app" "$label"
  local library=$REPLY game=$REPLY_DIR
  steam_app "$proton_app" "Proton Experimental"
  local proton=$REPLY_DIR
  steam_app "$runtime_app" "Steam Linux Runtime 4.0"
  local runtime=$REPLY_DIR

  local paths=() lib library_paths
  for lib in "${libraries[@]}"; do
    paths+=("$lib/steamapps")
  done
  library_paths=$(join : "${paths[@]}")
  # The per-app shader caches Steam points a game's graphics stack at, whose
  # subdirectories Steam's launches of the game created: fozmediav1 by
  # Proton's media converter, mesa_shader_cache_sf and radv_builtin_shaders
  # by Mesa, DXVK_state_cache by DXVK, nvidiav1 by NVIDIA's driver.
  local cache=$library/steamapps/shadercache/$app
  export \
    STEAM_COMPAT_CLIENT_INSTALL_PATH="$steam_root" \
    STEAM_COMPAT_DATA_PATH="$library/steamapps/compatdata/$app" \
    STEAM_COMPAT_INSTALL_PATH="$game" \
    STEAM_COMPAT_LIBRARY_PATHS="$library_paths" \
    STEAM_COMPAT_TOOL_PATHS="$runtime:$proton" \
    STEAM_COMPAT_APP_ID="$app" \
    SteamAppId="$app" \
    SteamGameId="$app" \
    STEAM_COMPAT_SHADER_PATH="$cache" \
    STEAM_COMPAT_MEDIA_PATH="$cache/fozmediav1" \
    STEAM_COMPAT_TRANSCODED_MEDIA_PATH="$cache" \
    MESA_SHADER_CACHE_DIR="$cache" \
    DXVK_STATE_CACHE_PATH="$cache/DXVK_state_cache" \
    __GL_SHADER_DISK_CACHE_PATH="$cache/nvidiav1"
  cd -- "$game" || fail "entering $game"
  local verb=waitforexitandrun
  exec "$@" "$runtime/_v2-entry-point" --verb="$verb" -- "$proton/proton" "$verb" "$game/$executable"
}

# vtuber part prepare
#   Before a windowed part starts: from now until `release`, Hyprland's
#   config parks the part's main window as it opens while the setup's
#   windows are hidden.
part_prepare() {
  touch -- "$RUNTIME_DIRECTORY/active"
  local error
  error=$(lua "vtuber.sync()" 2>&1 >/dev/null) || fail "could not prepare Hyprland for the part's window: $error"
}

# vtuber part release
#   After a windowed part has stopped.
part_release() {
  rm -f -- "$RUNTIME_DIRECTORY/active" "$RUNTIME_DIRECTORY/window"
  lua "vtuber.sync()" >/dev/null
}

# Says, as the unit's status and in one notification, that startup is stuck
# on TEXT; repeated calls with the same TEXT do nothing.
stuck() {
  [ "$1" = "${STUCK:-}" ] && return
  systemd-notify --status="$1"
  if [ -z "${STUCK:-}" ]; then
    notify "$1" || true
  fi
  STUCK=$1
}

unrecognized() {
  local label=$1
  shift
  local titles=() title
  for title in "$@"; do
    titles+=("'$title'")
  done
  printf "VTuber setup is waiting for %s's main window: it opened %s, which the setup doesn't recognize as its main window" \
    "$label" "$(join ", " "${titles[@]}")"
}

# vtuber part wait-window LABEL CLASS DIR windows|control
#   The part's window unit: returns once Hyprland's config has identified
#   the part's main window (class CLASS) in DIR, the part's runtime
#   directory; the unit is up then. Meanwhile, startup being stuck on
#   a main window the setup doesn't recognize is the unit's status, and one
#   notification says so. How a part shows that it is stuck is its own:
#   - windows: by any window of CLASS it has that looks like a main window
#     (not transient, modal or a dialog) and isn't recognized as it; for a
#     part whose main window is the only such window it opens while
#     starting (VTube Studio).
#   - control: by its main window's title once it has finished loading, as
#     the setup's OBS plugin on the control socket in DIR reports it.
#     Without the plugin (Safe Mode, or the plugin disabled) OBS never
#     answers, so startup has no sign of being stuck.
part_wait_window() {
  local label=$1 class=$2 dir=$3 how=$4
  systemd-notify --status="Waiting for $label to open its window"
  local events
  events=$(hypr_events)
  end_helpers_on_exit
  # Subscribed before looking, so a change in between is not missed.
  coproc EVENTS { exec socat -u "$events" -; }
  # Looks for signs of being stuck first, then on each change Hyprland's
  # config reports among the windows of the setup's programs.
  local event="custom>>$WINDOW_EVENT" asking='' reply
  while ! identified_window "$dir" >/dev/null; do
    if [ "$event" = "custom>>$WINDOW_EVENT" ]; then
      case $how in
        windows)
          reply=$(lua "return vtuber.unrecognized(\"$class\")" 2>&1) ||
            fail "could not ask Hyprland about $label's windows: $reply"
          local -a titles=()
          [ -n "$reply" ] && mapfile -t titles <<<"$reply"
          if ((${#titles[@]})); then
            stuck "$(unrecognized "$label" "${titles[@]}")"
          fi
          ;;
        control)
          # The plugin listens from when OBS loads it, before OBS shows any
          # window, and answers once OBS has finished loading.
          if [ -z "$asking" ] && [ -S "$dir/control" ]; then
            asking=1
            (
              reply=$(printf 'loaded\n' | socat -t 86400 - "UNIX-CONNECT:$dir/control") || exit 0
              [[ $reply == "loaded "* ]] || exit 0
              title=${reply#loaded }
              reply=$(lua "return vtuber.recognizes(\"$class\", $(lua_string "$title")) and 'yes' or 'no'") || exit 0
              [ "$reply" = yes ] || stuck "$(unrecognized "$label" "$title")"
            ) &
          fi
          ;;
      esac
    fi
    IFS= read -r event <&"${EVENTS[0]}" || fail "lost Hyprland's event socket while waiting for $label's window"
  done
  systemd-notify --status=
}

# vtuber part stop LABEL
#   A part that stops on systemd's SIGTERM.
part_stop() {
  require_running "$1"
}

# vtuber part stop-window LABEL TIMEOUT
#   Asks the part to exit by closing its main window, as when the user
#   closes it, and the next one if it recreates it meanwhile, and waits until
#   it has exited. With no main window to close there is nothing to ask, and
#   systemd's SIGTERM follows.
part_stop_window() {
  local label=$1 timeout=$2
  require_running "$label"
  local events
  events=$(hypr_events)
  end_helpers_on_exit
  coproc EVENTS { exec socat -u "$events" -; }
  local address closed reply
  address=$(identified_window "$RUNTIME_DIRECTORY") || exit 0
  close() {
    if ! reply=$(hyprctl dispatch "hl.dsp.window.close({ window = \"address:$1\" })" 2>&1) ||
      [[ $reply == error* ]]; then
      fail "$label could not be asked to exit: Hyprland: $reply"
    fi
    closed=$1
  }
  close "$address"
  # A coprocess's descriptors don't reach subshells; a copy does.
  local events_fd
  exec {events_fd}<&"${EVENTS[0]}"
  (
    while IFS= read -r event; do
      [ "$event" = "custom>>$WINDOW_EVENT" ] || continue
      address=$(identified_window "$RUNTIME_DIRECTORY") || continue
      [ "$address" = "$closed" ] || close "$address"
    done
  ) <&"$events_fd" &
  wait_for_exit "$label" "$timeout"
}

# vtuber part stop-obs LABEL TIMEOUT
#   Asks OBS to exit through the setup's plugin on the control socket in the
#   runtime directory, and waits until it has exited. The plugin makes OBS
#   exit without asking for confirmation, but leaves a modal dialog (the
#   user's unfinished interaction) for the user to answer. A request before
#   OBS has finished loading waits in the plugin until it has; before OBS
#   has loaded the plugin, the request waits for its socket.
part_stop_obs() {
  local label=$1 timeout=$2 reply
  require_running "$label"
  trap 'fail "$label did not exit within $timeout s of being asked to, so it was terminated"' TERM
  local socket=$RUNTIME_DIRECTORY/control
  if ! [ -S "$socket" ]; then
    end_helpers_on_exit
    coproc CREATED { exec inotifywait --monitor --event create --format %f -- "$RUNTIME_DIRECTORY" 2>&1; }
    local line
    # Looked for once the watch is in place, so its creation is not missed.
    until [ "${line-}" = "Watches established." ]; do
      IFS= read -r line <&"${CREATED[0]}" || fail "could not watch for $label's control socket"
    done
    # OBS exiting before it has loaded the plugin ends the watch.
    (
      waitpid --exited -- "$MAINPID" >/dev/null 2>&1 || true
      kill "$CREATED_PID" 2>/dev/null
    ) &
    while ! [ -S "$socket" ]; do
      IFS= read -r line <&"${CREATED[0]}" || exit 0
    done
  fi
  reply=$(printf 'exit\n' | socat -t 5 - "UNIX-CONNECT:$socket" 2>&1) ||
    fail "$label could not be asked to exit: $reply"
  [ "$reply" = exiting ] || fail "$label could not be asked to exit: its control plugin answered '$reply'"
  wait_for_exit "$label" "$timeout"
}

part() {
  local step=${1-}
  shift || true
  # A stop while a part starts ends the steps running for its start with
  # SIGTERM, as stopped rather than failed, which a control process's death
  # by SIGTERM would count as. (Between such a step's start and this trap,
  # SIGTERM still ends it as failed.)
  case $step in
    check | prepare) trap 'exit 0' TERM ;;
  esac
  case $step in
    check) part_check "$@" ;;
    launch-vts) part_launch_vts "$@" ;;
    prepare) part_prepare ;;
    release) part_release ;;
    wait-window) part_wait_window "$@" ;;
    stop) part_stop "$@" ;;
    stop-window) part_stop_window "$@" ;;
    stop-obs) part_stop_obs "$@" ;;
    *) usage ;;
  esac
}

# A unit property's value.
property() {
  systemctl --user show --value --property="$2" -- "$1"
}

# vtuber failed UNIT
#   OnFailure= of the parts: once the setup has stopped, one notification
#   for all its failed parts not reported yet, UNIT's failure among them.
#   One failure of the setup stops all of its parts, and stopping one can
#   fail too; waiting until the setup has stopped gathers them.
failed() {
  local unit=$1
  "${STATUS[@]}" settle "$TARGET" "${PARTS[@]}" >/dev/null || exit
  local base=$XDG_RUNTIME_DIR/$SETUP
  mkdir -p -- "$base"
  exec 9>"$base/failures.lock"
  flock 9
  local reported
  reported=$(cat -- "$base/failures.reported" 2>/dev/null || true)
  local ready
  ready=$(property "$TARGET" ActiveEnterTimestampMonotonic)
  local -a failures=() invocations=()
  local first='' first_time='' part
  for part in "${PARTS[@]}"; do
    [ "$(property "$part" ActiveState)" = failed ] || continue
    local invocation
    invocation=$(property "$part" InvocationID)
    invocations+=("$invocation")
    grep -qxF -- "$invocation" <<<"$reported" && continue
    local label=${LABELS[$part]} result code status started exited reason text
    result=$(property "$part" Result)
    code=$(property "$part" ExecMainCode)
    status=$(property "$part" ExecMainStatus)
    started=$(property "$part" InactiveExitTimestampMonotonic)
    exited=$(property "$part" ExecMainExitTimestampMonotonic)
    reason=$(journalctl --user --quiet --output=cat \
      "_SYSTEMD_INVOCATION_ID=$invocation" "SYSLOG_IDENTIFIER=vtuber" PRIORITY=3 | tail -n 1)
    local main=
    ((exited >= started && exited > 0)) && main="$label $(describe_exit "$code" "$status")"
    if [ "$result" = timeout ]; then
      text=${reason:-"$label did not stop in time"}
      [ "$code" = 2 ] && [ "$status" = 9 ] && text+="; it did not exit after SIGTERM either and was killed"
    else
      text=${reason:-${main:-"$label failed ($result)"}}
    fi
    failures+=("$text")
    local when
    when=$(property "$part" InactiveEnterTimestampMonotonic)
    if [ -z "$first_time" ] || ((when < first_time)); then
      first_time=$when
      # Whether the setup had come up since this part started.
      if ((ready > started)); then first=stopped; else first=start; fi
    fi
  done
  if ((${#failures[@]})); then
    local summary
    summary=$(join "; " "${failures[@]}")
    if [ "$first" = start ]; then
      summary="VTuber setup could not start: $summary"
    else
      summary="VTuber setup stopped: $summary"
    fi
    notify "$summary" || echo "notifying failed (triggered by $unit's failure)" >&2
  fi
  printf '%s\n' "${invocations[@]}" >"$base/failures.reported"
}

unit_job() {
  local reply
  reply=$(systemctl --user "$1" --no-block -- "$TARGET" 2>&1) || notify "VTuber setup: could not $1 it: $reply"
}

usage() {
  echo "usage: vtuber start|stop|toggle|tray|windows [show|hide|toggle]" >&2
  exit 2
}

command=${1-}
shift || true
case $command in
  start | stop) unit_job "$command" ;;
  toggle)
    state=$("${STATUS[@]}" get "$TARGET" "${PARTS[@]}")
    case ${state%% *} in
      off | failed) unit_job start ;;
      starting | running) unit_job stop ;;
    esac
    ;;
  tray) exec "${STATUS[@]}" tray "$0" "$TARGET" "${PARTS[@]}" ;;
  windows)
    case ${1-} in
      "") lua "return vtuber.windows()" ;;
      show | hide | toggle) lua "vtuber.$1()" >/dev/null ;;
      *) usage ;;
    esac
    ;;
  part) part "$@" ;;
  failed) failed "$@" ;;
  *) usage ;;
esac
