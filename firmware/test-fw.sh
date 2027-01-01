#!/bin/sh
# Only the three fakes below are on PATH while fw.sh runs.
set -eu
case ${0##*/} in
ssh)
  [ "$mode" != offline ] || exit 255
  for command do :; done
  printf '%s\n' "$command" | /bin/sh -e
  exit 0
  ;;
killall)
  [ "$1" = jetkvm_app_debug ]
  echo stop >> "$trace"
  [ "$mode" != stopped ]
  exit
  ;;
reboot)
  echo reboot >> "$trace"
  case $mode in
    disconnect) exit 255 ;;
    refused) exit 1 ;;
  esac
  exit 0
  ;;
esac

cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for fake in ssh killall reboot; do
  cp test-fw.sh "$tmp/$fake"
  chmod +x "$tmp/$fake"
done
export JETKVM_HOST=example.invalid JETKVM_SSH_KEY=unused
export trace="$tmp/trace" mode
for mode in running stopped disconnect offline refused; do
  : > "$trace"
  code=0
  PATH="$tmp" ./fw.sh stock || code=$?
  case $mode in
    offline) [ "$code" = 255 ] && [ ! -s "$trace" ] || exit 1; continue ;;
    refused) [ "$code" = 1 ] ;;
    *) [ "$code" = 0 ] ;;
  esac
  [ "$(cat "$trace")" = "$(printf 'stop\nreboot')" ]
done
unset JETKVM_HOST JETKVM_SSH_KEY
for arg in '' unknown; do
  if message=$(PATH="$tmp" ./fw.sh ${arg:+"$arg"} 2>&1); then exit 1; fi
  case $message in usage:*) ;; *) exit 1 ;; esac
done
echo "fw.sh tests passed"
