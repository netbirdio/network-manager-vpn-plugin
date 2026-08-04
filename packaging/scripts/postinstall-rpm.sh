#!/usr/bin/env sh
set -eu

reload_dbus_policy() {
  if command -v dbus-send >/dev/null 2>&1; then
    if dbus-send --system --type=method_call --dest=org.freedesktop.DBus \
      /org/freedesktop/DBus org.freedesktop.DBus.ReloadConfig >/dev/null 2>&1; then
      echo "reloaded D-Bus system policy"
      return
    fi
  fi

  if command -v busctl >/dev/null 2>&1; then
    if busctl call org.freedesktop.DBus /org/freedesktop/DBus \
      org.freedesktop.DBus ReloadConfig >/dev/null 2>&1; then
      echo "reloaded D-Bus system policy"
      return
    fi
  fi

  if command -v systemctl >/dev/null 2>&1; then
    if systemctl reload dbus >/dev/null 2>&1; then
      echo "reloaded D-Bus system policy"
      return
    fi
  fi

  echo "warning: could not reload D-Bus policy automatically" >&2
}

reload_networkmanager() {
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager >/dev/null 2>&1; then
    if systemctl reload NetworkManager >/dev/null 2>&1; then
      echo "reloaded NetworkManager"
      return
    fi
  fi

  if command -v nmcli >/dev/null 2>&1; then
    if nmcli general reload >/dev/null 2>&1; then
      echo "reloaded NetworkManager"
      return
    fi
  fi

  echo "warning: could not reload NetworkManager automatically; restart NetworkManager if vpn-type netbird is not visible" >&2
}

module_checksum() {
  priority=$1
  modules=$2
  printf '%s\n' "$modules" | awk -v priority="$priority" '
    $1 == priority && $2 == "nm_netbird" {
      sub(/^sha256:/, "", $4)
      print $4
      found = 1
      exit
    }
    END { if (!found) exit 1 }
  '
}

cleanup_legacy_marker() {
  legacy_marker=$1

  if rm -f "$legacy_marker"; then
    rmdir /var/lib/network-manager-netbird 2>/dev/null || true
  else
    echo "warning: could not remove legacy SELinux ownership marker $legacy_marker; continuing installation" >&2
  fi
}

remove_legacy_policy_if_owned() {
  legacy_marker=/var/lib/network-manager-netbird/selinux-policy-installed

  [ -e "$legacy_marker" ] || return 0
  if [ -L "$legacy_marker" ] || [ ! -f "$legacy_marker" ] || [ -s "$legacy_marker" ]; then
    echo "warning: refusing to trust invalid legacy SELinux ownership marker $legacy_marker" >&2
    return 0
  fi

  modules=$(semodule -lfull -m 2>/dev/null) || {
    echo "warning: could not inspect SELinux policy checksums; preserving legacy priority-400 nm_netbird module" >&2
    return 0
  }

  legacy_checksum=$(module_checksum 400 "$modules") || {
    echo "legacy priority-400 SELinux policy module nm_netbird is not installed"
    cleanup_legacy_marker "$legacy_marker"
    return 0
  }

  package_checksum=$(module_checksum 200 "$modules") || {
    echo "warning: could not identify package-owned priority-200 nm_netbird module; preserving legacy priority-400 module" >&2
    return 0
  }

  if [ "$legacy_checksum" != "$package_checksum" ]; then
    echo "warning: legacy priority-400 nm_netbird policy differs from the package policy; preserving it as an administrator override" >&2
    return 0
  fi

  if semodule -n -X 400 -r nm_netbird >/dev/null 2>&1; then
    echo "removed legacy package-owned priority-400 SELinux policy module nm_netbird"
    cleanup_legacy_marker "$legacy_marker"
  else
    echo "warning: could not remove legacy package-owned priority-400 SELinux policy module nm_netbird; keeping $legacy_marker" >&2
  fi
}

install_selinux_policy() {
  policy=/usr/share/selinux/packages/nm_netbird.pp

  [ -f "$policy" ] || return 0

  if ! command -v semodule >/dev/null 2>&1; then
    echo "warning: SELinux policy module is packaged at $policy but semodule was not found" >&2
    return 0
  fi

  if semodule -n -X 200 -i "$policy" >/dev/null 2>&1; then
    echo "installed SELinux policy module nm_netbird"
  else
    echo "warning: could not install SELinux policy module $policy" >&2
    return 0
  fi

  remove_legacy_policy_if_owned

  if command -v selinuxenabled >/dev/null 2>&1 && selinuxenabled && \
    command -v load_policy >/dev/null 2>&1; then
    load_policy >/dev/null 2>&1 || true
  fi

  if command -v restorecon >/dev/null 2>&1; then
    for path in \
      /usr/libexec/nm-netbird-service \
      /usr/libexec/nm-netbird-auth-dialog \
      /run/netbird.sock \
      /var/run/netbird.sock; do
      [ -e "$path" ] && restorecon "$path" >/dev/null 2>&1 || true
    done
  fi
}

install_selinux_policy
reload_dbus_policy
reload_networkmanager

cat <<'EOF'
NetworkManager NetBird plugin installed.
Create a profile with:
  nmcli connection add type vpn con-name NetBird vpn-type netbird ifname --
EOF
