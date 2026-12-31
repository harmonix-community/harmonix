# Links /etc to a configuration's etc tree through /etc/static, as NixOS's setup-etc.pl does,
# without perl.
#
# No `set -e`: one failed entry (a stale link, a permission error) should not stop the rest.

etc="$1"
shift
static="/etc/static"

if [ -z "$etc" ]; then
  echo "setup-etc.sh: no etc path provided" >&2
  exit 1
fi

# mktemp needs /tmp
mkdir -p /tmp

# TMPDIR may leak in from outside the chroot (e.g. nixos-install sets it before chrooting into /mnt) pointing mktemp at a path that doesn't exist
unset TMPDIR

# Point /etc/static at this configuration's etc.
ln -sfn "$etc" "$static"

# Remove dangling symlinks that point to a previous /etc/static.
# A link that still resolves is not obsolete: that builtin check spares a readlink for nearly
# every link.
find /etc -path /etc/nixos -prune -o -type l -print 2>/dev/null | while IFS= read -r link; do
  [ -e "$link" ] && continue
  target="$(readlink "$link" 2>/dev/null)" || continue
  case "$target" in
  "$static"*)
    relative="${link#/etc/}"
    if [ ! -e "$static/$relative" ]; then
      echo "removing obsolete symlink '$link'..." >&2
      rm -f "$link"
    fi
    ;;
  esac
done

# Track copied files for cleanup across generations.
if [ -f /etc/.clean ]; then
  while IFS= read -r line; do
    set -- "$@" "$line"
  done </etc/.clean
fi

clean_tmp="$(mktemp)"
created_tmp="$(mktemp)"
etc_dirs="$(mktemp)"

find "$etc" -mindepth 1 >"$etc_dirs"

# For every file in the etc tree, create a corresponding symlink in /etc. Read from a file, not
# a pipe, so the loop runs in this shell and its writes stay visible.
while IFS= read -r entry; do
  fn="${entry#"${etc}"/}"
  [ -n "$fn" ] || continue

  # Skip sidecar metadata files
  case "$fn" in
  *.mode | *.uid | *.gid) continue ;;
  esac

  target="/etc/$fn"
  echo "$fn" >>"$created_tmp"
  # builtins, not dirname and mkdir: this runs for every entry
  [ -d "${target%/*}" ] || mkdir -p "${target%/*}"

  # Skip directories
  if [ -d "$entry" ] && [ ! -L "$entry" ]; then
    continue
  fi

  if [ -f "$entry.mode" ]; then
    read -r mode <"$entry.mode"
    if [ "$mode" = "direct-symlink" ]; then
      src_store="$(readlink "$static/$fn" 2>/dev/null)" || true
      dst_store="$(readlink "$target" 2>/dev/null)" || true
      if [ ! -L "$target" ] || [ "$src_store" != "$dst_store" ]; then
        ln -sfn "$src_store" "$target"
      fi
    else
      uid=root
      gid=root
      [ -f "$entry.uid" ] && read -r uid <"$entry.uid"
      [ -f "$entry.gid" ] && read -r gid <"$entry.gid"
      cp "$static/$fn" "$target.tmp" 2>/dev/null || continue
      case "$uid" in
      +*) uid="${uid#+}" ;;
      *) uid="$(id -u "$uid" 2>/dev/null)" || uid=0 ;;
      esac
      case "$gid" in
      +*) gid="${gid#+}" ;;
      *) gid="$(getent group "$gid" 2>/dev/null | cut -d: -f3)" || gid=0 ;;
      esac
      chown "$uid:$gid" "$target.tmp" 2>/dev/null
      chmod "$mode" "$target.tmp" 2>/dev/null
      mv "$target.tmp" "$target" 2>/dev/null || rm -f "$target.tmp"
    fi
    echo "$fn" >>"$clean_tmp"
  elif [ -L "$entry" ]; then
    ln -sfn "$static/$fn" "$target"
  fi
done <"$etc_dirs"

# Delete files that were copied in a previous version but not in the current.
while [ "$#" != "0" ]; do
  if [ ! -n "$1" ]; then
    shift
    continue
  fi

  if ! grep -qxF "$1" "$created_tmp" 2>/dev/null; then
    echo "removing obsolete file '/etc/$1'..." >&2
    rm -f "/etc/$1"
  fi
  shift
done

# Rewrite /etc/.clean
sort "$clean_tmp" >/etc/.clean 2>/dev/null || true
rm -f "$clean_tmp" "$created_tmp" "$etc_dirs"

# Create /etc/NIXOS tag
touch /etc/NIXOS
