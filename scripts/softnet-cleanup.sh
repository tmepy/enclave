#!/bin/bash
# softnet-cleanup.sh — inspect or undo the system changes Softnet makes.
#
# Softnet (tart's network isolation) changes two things on macOS:
#   1. Its own binary is made setuid root ("Enable Softnet" in Enclave).
#   2. The DHCP server that macOS runs only for VMs (192.168.64.x) gets a
#      10-minute lease time instead of 24 hours, plus dhcp_ignore_client_identifier.
#      Stored in /Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist
#      (key "bootpd"). Your Wi-Fi/home network is not affected.
#
# Note: tart re-applies (2) every time a VM starts with Softnet, so undoing it
# only sticks if you stop using "Internet only"/"Offline" networking.
#
# Usage:
#   softnet-cleanup.sh status        show what is currently changed (no sudo)
#   softnet-cleanup.sh reset-dhcp    remove the DHCP lease change
#   softnet-cleanup.sh disable       remove softnet's root permission
#   softnet-cleanup.sh all           both of the above
set -euo pipefail

PLIST=/Library/Preferences/SystemConfiguration/com.apple.InternetSharing.default.plist

softnet_path() {
  local s
  s="$(command -v softnet 2>/dev/null || true)"
  [[ -z "$s" && -x /opt/homebrew/bin/softnet ]] && s=/opt/homebrew/bin/softnet
  [[ -z "$s" && -x /usr/local/bin/softnet ]] && s=/usr/local/bin/softnet
  [[ -n "$s" ]] && readlink -f "$s" || true
}

status() {
  local sn; sn="$(softnet_path)"
  echo "== Softnet binary"
  if [[ -z "$sn" ]]; then
    echo "   not installed"
  else
    echo "   $sn"
    if [[ "$(stat -f %u "$sn")" == "0" && -u "$sn" ]]; then
      echo "   setuid root: YES (network isolation enabled)"
    else
      echo "   setuid root: no"
    fi
  fi
  echo "== VM DHCP settings ($PLIST)"
  if [[ -f "$PLIST" ]] && defaults read "$PLIST" bootpd >/dev/null 2>&1; then
    defaults read "$PLIST" bootpd | sed 's/^/   /'
  else
    echo "   unchanged (macOS default: 24-hour leases)"
  fi
}

reset_dhcp() {
  if [[ -f "$PLIST" ]] && defaults read "$PLIST" bootpd >/dev/null 2>&1; then
    echo "Removing the bootpd settings from $PLIST (needs your password)…"
    sudo defaults delete "$PLIST" bootpd
    echo "Done. The VM DHCP server is back to macOS defaults."
  else
    echo "Nothing to reset: the DHCP settings were never changed."
  fi
}

disable() {
  local sn; sn="$(softnet_path)"
  if [[ -z "$sn" ]]; then echo "softnet is not installed."; return; fi
  if [[ -u "$sn" ]]; then
    echo "Removing root permission from $sn (needs your password)…"
    sudo chmod u-s "$sn"
    sudo chown "$(id -un)":admin "$sn"
    echo "Done. 'Internet only' and 'Offline' sandboxes will ask to re-enable it."
  else
    echo "softnet is not setuid; nothing to do."
  fi
}

case "${1:-status}" in
  status) status ;;
  reset-dhcp) reset_dhcp ;;
  disable) disable ;;
  all) disable; reset_dhcp ;;
  -h|--help|help) sed -n '2,20p' "$0" ;;
  *) echo "usage: $0 [status|reset-dhcp|disable|all]" >&2; exit 1 ;;
esac
