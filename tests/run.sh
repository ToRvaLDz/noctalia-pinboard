#!/bin/sh
# Runs every tests/*_spec.luau from the repo root and exits 1 if any fails.
#
# The lib specs run as they always did:
#   luau tests/<name>_spec.luau
# The host_*_spec.luau specs drive the real service.luau, panel.luau,
# widget.luau and tile.luau through the fake host, so they get the entry sources as program
# arguments (the luau CLI cannot load a script with injected globals, and there
# is no io library):
#   luau tests/host_<name>_spec.luau -a service "$(cat pinboard/service.luau)" \
#     panel "$(cat pinboard/panel.luau)" widget "$(cat pinboard/widget.luau)" \
#     tile "$(cat pinboard/tile.luau)"
# A host spec started without those arguments fails with "run tests/run.sh".
cd "$(dirname "$0")/.." || exit 1

service=$(cat pinboard/service.luau) || exit 1
panel=$(cat pinboard/panel.luau) || exit 1
widget=$(cat pinboard/widget.luau) || exit 1
tile=$(cat pinboard/tile.luau) || exit 1

status=0
for spec in tests/*_spec.luau; do
  echo "== $spec"
  case "$spec" in
    tests/host_*_spec.luau)
      luau "$spec" -a service "$service" panel "$panel" widget "$widget" tile "$tile" || status=1
      ;;
    *)
      luau "$spec" || status=1
      ;;
  esac
done
exit $status
