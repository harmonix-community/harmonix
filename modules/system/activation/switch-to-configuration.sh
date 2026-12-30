#!@sh@
set -eu

out="@out@"
distroId="@distroId@"
installHook="@installHook@"
inhibitCheck="@inhibitCheck@"
logger="@logger@/bin/logger"
coreutils="@coreutils@"
servicesSwitch="@servicesSwitch@"

action="${1-}"

case "$action" in
  switch | boot | test) ;;
  *)
    "$coreutils/bin/cat" >&2 <<EOF
Usage: $0 [switch|boot|test]

switch:       make the configuration the boot default and activate now
boot:         make the configuration the boot default
test:         activate the configuration, but don't make it the boot default
EOF
    exit 1
    ;;
esac

# os-release is shell assignments; the subshell keeps them out of this one
id=$(. /etc/os-release 2>/dev/null && printf '%s' "${ID-}") || id=
if [ "$id" != "$distroId" ]; then
  echo "this is not a $distroId system" >&2
  exit 1
fi

"$logger" -t harmonix "starting switch-to-configuration ($action)"

if [ "$action" != boot ] && [ "${NIXOS_NO_CHECK-}" != 1 ]; then
  "$inhibitCheck" "$out" || exit 1
fi

# install the bootloader
if [ "$action" = switch ] || [ "$action" = boot ]; then
  "$installHook" "$out" || exit 1
fi

if [ "${NIXOS_NO_SYNC-}" != 1 ]; then
  "$coreutils/bin/sync" -f /nix/store || true
fi

if [ "$action" = boot ]; then
  exit 0
fi

"$logger" -t harmonix "switching to system configuration $out"
echo "activating the configuration..." >&2

res=0
"$out/activate" || res=2

# Reconcile running services with the new ones. Empty when the backend cannot, which warns.
if [ -n "$servicesSwitch" ]; then
  if ! "$servicesSwitch" && [ "$res" -eq 0 ]; then
    res=3
  fi
else
  echo "this system's providers.services implementation cannot reconcile units in place; a reboot is needed to apply any change to them" >&2
fi

if [ "$res" -eq 0 ]; then
  "$logger" -t harmonix "finished switching to system configuration $out"
else
  "$logger" -t harmonix -p user.err "switching to system configuration $out failed (status $res)"
fi

exit "$res"
