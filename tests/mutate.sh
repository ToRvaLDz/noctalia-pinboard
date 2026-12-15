#!/bin/sh
# Mutation check of the host specs: each row below breaks one literal of an
# entry in memory (pinboard/ is never written) and the spec that guards it
# must fail. Run it after tests/run.sh; it exits 0 only if every mutation was
# caught, and 1 when one survived, did not apply or the baseline is red.
#
# A mutation is caught only by a real test failure: a non-zero exit with a
# "FAIL " line in the output, so a crash of the harness is never read as a
# caught mutation. Each literal must occur exactly once in its entry, so a
# refactor of the entry fails loudly with "did not apply" instead of passing.
#
# Rows: spec | entry (service, panel, widget or tile) | literal to replace | replacement (leading spaces count)
cd "$(dirname "$0")/.." || exit 1

ROWS=$(cat <<'ROWS_END'
host_service_spec.luau|service|if res.timedOut then|if false then
host_service_spec.luau|service|      notifyDeleted(id)|
host_service_spec.luau|service|  local list = store ~= nil and store.list or {}|  local list = store ~= nil and store.order or {}
host_panel_spec.luau|panel|view.capChildren(ui, children, "grp")|children
host_panel_spec.luau|panel|sendCmd("move", payload, value)|sendCmd("move", value, payload)
host_interrupt_spec.luau|service|    summary = view.summaryPreview,|    summary = view.preview,
host_interrupt_spec.luau|service|    if store:takeRecoveryWish() then|    if false then
host_panel_spec.luau|panel|query = view.flatPreview(found.query)|query = found.query
host_search_spec.luau|panel|  if answer.req ~= searchSeq then|  if false then
host_search_spec.luau|panel|  if answer.rev ~= snapshotRev() then|  if false then
host_search_spec.luau|panel|  local draggable = needle == ""|  local draggable = true
host_search_spec.luau|panel|    requestSearch("") -- stops a search nobody looks at|
host_service_spec.luau|service|  if ready then|  if true then
host_service_spec.luau|service|    if src == WIDGET_SRC then|    if true then
host_history_spec.luau|service|  elseif cmd.action == "pin-history" then|  elseif false then
host_history_panel_spec.luau|panel|    if token ~= copyToken then|    if false then
host_history_panel_spec.luau|panel|  local token = copyToken + 1|  local token = copyToken
host_history_panel_spec.luau|panel|  isOpen = false|  isOpen = false; copyToken -= 1
host_history_panel_spec.luau|panel|  sendCmd("pin-history", id)|  sendCmd("pin", id)
host_history_panel_spec.luau|panel|local PIN_WAIT_MS = 5000|local PIN_WAIT_MS = 50000000
host_history_panel_spec.luau|panel|  if checkedPin ~= nil and now >= checkedPin.expires then|  if false then
host_widget_spec.luau|widget|if noctalia.getConfig("show_count") == true then|if true then
host_widget_spec.luau|widget|  if type(count) == "number" and count >= 1 then|  if type(count) == "number" and count >= 0 then
host_widget_spec.luau|widget|  noctalia.togglePanel(PANEL_ID)|
host_widget_spec.luau|widget|local SRC = "widget"|local SRC = "panel"
host_tile_spec.luau|tile|  noctalia.state.set(TAB_KEY, TAB_PINS)|
host_tile_spec.luau|tile|local TAB_PINS = "pins"|local TAB_PINS = "notes"
host_tile_spec.luau|tile|  noctalia.togglePanel(PANEL_ID)|
host_interrupt_spec.luau|service|  notify("notify.operation_failed", nil, true)|
host_interrupt_spec.luau|service|    queue:pushFront(loadJob("reload"), LOAD_JOB)|
host_interrupt_spec.luau|service|    store:block()|
host_texts_spec.luau|service|    if text == nil or #text ~= pin.size then -- gone, or changed by hand|    if text == nil then
host_texts_spec.luau|service|    store:tick()|
host_texts_spec.luau|service|    elseif outcome == "removed" and ctx.alive() then|    elseif false then
host_search_spec.luau|panel|  if found.tooLong then|  if false then
host_search_spec.luau|panel|  elseif found.partial then|  elseif false then
host_history_panel_spec.luau|panel|  return top.size == pending.size|  return true
host_notes_spec.luau|service|  notifyDeleted = notifyNoteDeleted,|  notifyDeleted = notifyDeleted,
host_notes_selection_spec.luau|service|  elseif cmd.action:sub(1, 5) == "note-" then|  elseif false then
host_notes_panel_spec.luau|panel|        notesTab.leave()|
host_notes_panel_spec.luau|panel|  notesTab.onClose()|
host_notes_panel_spec.luau|panel|  notesTab.onFrame()|
ROWS_END
)

# Occurrences of $MUT_FROM in the file given as $1 (literal, not a pattern).
occurrences() {
  awk '
    { buf = buf $0 "\n" }
    END {
      from = ENVIRON["MUT_FROM"]
      n = 0
      while ((i = index(buf, from)) > 0) {
        n++
        buf = substr(buf, i + length(from))
      }
      print n
    }' "$1"
}

# The file given as $1 with the first $MUT_FROM replaced by $MUT_TO.
mutated() {
  awk '
    { buf = buf $0 "\n" }
    END {
      from = ENVIRON["MUT_FROM"]
      to = ENVIRON["MUT_TO"]
      i = index(buf, from)
      printf "%s%s%s", substr(buf, 1, i - 1), to, substr(buf, i + length(from))
    }' "$1"
}

# Runs one host spec with the given entry sources; prints its output.
run_spec() {
  luau "tests/$1" -a service "$2" panel "$3" widget "$4" tile "$5"
}

service=$(cat pinboard/service.luau) || exit 1
panel=$(cat pinboard/panel.luau) || exit 1
widget=$(cat pinboard/widget.luau) || exit 1
tile=$(cat pinboard/tile.luau) || exit 1

status=0
for spec in $(echo "$ROWS" | cut -d'|' -f1 | sort -u); do
  if ! run_spec "$spec" "$service" "$panel" "$widget" "$tile" >/dev/null 2>&1; then
    echo "baseline: $spec fails without any mutation"
    status=1
  fi
done
[ "$status" -eq 0 ] || exit 1

n=0
OLD_IFS=$IFS
IFS='
'
for row in $ROWS; do
  IFS='|'
  # shellcheck disable=SC2086
  set -- $row
  IFS=$OLD_IFS
  spec=$1
  entry=$2
  from=$3
  to=$4
  n=$((n + 1))
  file="pinboard/$entry.luau"
  MUT_FROM=$from
  MUT_TO=$to
  export MUT_FROM MUT_TO
  count=$(occurrences "$file")
  if [ "$count" -ne 1 ]; then
    echo "mutation $n did not apply: '$from' occurs $count times in $file"
    status=1
    continue
  fi
  changed=$(mutated "$file")
  case "$entry" in
    service) out=$(run_spec "$spec" "$changed" "$panel" "$widget" "$tile" 2>&1) ;;
    panel) out=$(run_spec "$spec" "$service" "$changed" "$widget" "$tile" 2>&1) ;;
    widget) out=$(run_spec "$spec" "$service" "$panel" "$changed" "$tile" 2>&1) ;;
    tile) out=$(run_spec "$spec" "$service" "$panel" "$widget" "$changed" 2>&1) ;;
    *)
      echo "mutation $n has an unknown entry: $entry"
      status=1
      continue
      ;;
  esac
  code=$?
  if [ "$code" -ne 0 ] && printf '%s\n' "$out" | grep -q '^FAIL '; then
    echo "mutation $n caught by $spec: $from"
  else
    echo "mutation $n SURVIVED in $spec (exit $code): $from"
    status=1
  fi
  IFS='
'
done
IFS=$OLD_IFS
exit $status
