#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
deb_postinstall="$repo_root/packaging/scripts/postinstall.sh"
deb_postremove="$repo_root/packaging/scripts/postremove.sh"
rpm_postinstall="$repo_root/packaging/scripts/postinstall-rpm.sh"
rpm_postremove="$repo_root/packaging/scripts/postremove-rpm.sh"
rpm_spec="$repo_root/packaging/rpm/network-manager-netbird.spec.tmpl"
goreleaser="$repo_root/.goreleaser.yml"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_contains() {
  local file=$1 expected=$2
  grep -Fq -- "$expected" "$file" || fail "$file does not contain: $expected"
}

assert_not_contains() {
  local file=$1 unexpected=$2
  if grep -Fq -- "$unexpected" "$file"; then
    fail "$file unexpectedly contains: $unexpected"
  fi
}

assert_log_contains() {
  local file=$1 expected=$2
  grep -Fxq -- "$expected" "$file" || fail "$file does not contain call: $expected"
}

assert_log_empty() {
  local file=$1
  [ ! -s "$file" ] || fail "$file unexpectedly contains calls: $(tr '\n' ';' <"$file")"
}

for file in \
  "$deb_postinstall" "$deb_postremove" \
  "$rpm_postinstall" "$rpm_postremove" "$rpm_spec" "$goreleaser"; do
  [ -f "$file" ] || fail "required packaging file is missing: $file"
done

# DEB packages do not ship nm_netbird.pp and must never mutate an SELinux
# module that belongs to an RPM installation or an administrator.
assert_not_contains "$deb_postinstall" 'semodule'
assert_not_contains "$deb_postremove" 'semodule'
assert_contains "$goreleaser" 'postinstall: packaging/scripts/postinstall-rpm.sh'
assert_contains "$goreleaser" 'postremove: packaging/scripts/postremove-rpm.sh'

# rpm-ostree gives package scriptlets a read-only /var. The legacy marker may
# only be read and removed during migration; package installation must not
# create custom state there.
for file in "$rpm_postinstall" "$rpm_postremove" "$rpm_spec"; do
  assert_not_contains "$file" 'mkdir -p /var/lib/network-manager-netbird'
  # The assertion checks a literal source pattern, not an expansion.
  # shellcheck disable=SC2016
  assert_not_contains "$file" ': >"$legacy_marker"'
  assert_not_contains "$file" '%{_sharedstatedir}/%{name}'
  assert_contains "$file" 'semodule -n -X 200'
done
assert_contains "$rpm_postinstall" 'semodule -lfull -m'
# The assertions check literal source patterns, not expansions.
# shellcheck disable=SC2016
assert_contains "$rpm_postinstall" '[ "$legacy_checksum" != "$package_checksum" ]'
assert_contains "$rpm_spec" 'semodule -lfull -m'
# shellcheck disable=SC2016
assert_contains "$rpm_spec" '[ "$legacy_checksum" != "$package_checksum" ]'
assert_not_contains "$rpm_postremove" '-X 400 -r nm_netbird'

# Build an executable harness around the nFPM RPM scripts. Paths are redirected
# into a temporary tree while command behavior is controlled through PATH.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fakebin="$tmp/bin"
logs="$tmp/logs"
policy="$tmp/nm_netbird.pp"
legacy_marker="$tmp/var/lib/network-manager-netbird/selinux-policy-installed"
mkdir -p "$fakebin" "$logs" "$(dirname "$legacy_marker")"
: >"$policy"

cat >"$fakebin/fake-command" <<'FAKE'
#!/usr/bin/env sh
set -eu
name=${0##*/}
case "$name" in
  semodule)
    printf '%s\n' "$*" >>"$TEST_LOG_DIR/semodule"
    case "$*" in
      '-lfull -m')
        printf '200 nm_netbird pp sha256:%s\n' "${PACKAGE_CHECKSUM:-package-policy}"
        if [ "${LEGACY_PRESENT:-0}" -eq 1 ]; then
          printf '400 nm_netbird pp sha256:%s\n' "${LEGACY_CHECKSUM:-package-policy}"
        fi
        ;;
      *'-X 400 -r nm_netbird'*) [ "${FAIL_LEGACY_REMOVE:-0}" -eq 0 ] || exit 1 ;;
      *'-X 200 -i '*) [ "${FAIL_POLICY_INSTALL:-0}" -eq 0 ] || exit 1 ;;
      *'-X 200 -r nm_netbird'*) [ "${FAIL_POLICY_REMOVE:-0}" -eq 0 ] || exit 1 ;;
    esac
    ;;
  selinuxenabled)
    [ "${SELINUX_ENABLED:-1}" -eq 1 ]
    ;;
  load_policy)
    printf 'load_policy\n' >>"$TEST_LOG_DIR/load_policy"
    ;;
  restorecon)
    printf '%s\n' "$*" >>"$TEST_LOG_DIR/restorecon"
    ;;
  rm)
    printf '%s\n' "$*" >>"$TEST_LOG_DIR/rm"
    if [ "${FAIL_MARKER_REMOVE:-0}" -eq 1 ]; then
      exit 1
    fi
    exec /usr/bin/rm "$@"
    ;;
  dbus-send)
    exit 0
    ;;
  busctl|systemctl|nmcli)
    exit 1
    ;;
esac
FAKE
chmod 0755 "$fakebin/fake-command"
for command in semodule selinuxenabled load_policy restorecon dbus-send busctl systemctl nmcli rm; do
  ln -s fake-command "$fakebin/$command"
done

rewrite_for_harness() {
  local source=$1 destination=$2
  sed \
    -e "s|/usr/share/selinux/packages/nm_netbird.pp|$policy|g" \
    -e "s|/var/lib/network-manager-netbird/selinux-policy-installed|$legacy_marker|g" \
    "$source" >"$destination"
  chmod 0755 "$destination"
}

rpm_postinstall_test="$tmp/postinstall-rpm.sh"
rpm_postremove_test="$tmp/postremove-rpm.sh"
rewrite_for_harness "$rpm_postinstall" "$rpm_postinstall_test"
rewrite_for_harness "$rpm_postremove" "$rpm_postremove_test"

reset_logs() {
  : >"$logs/semodule"
  : >"$logs/load_policy"
  : >"$logs/restorecon"
  : >"$logs/rm"
}

run_script() {
  TEST_LOG_DIR="$logs" PATH="$fakebin:/usr/bin:/bin" SELINUX_ENABLED=1 \
    LEGACY_PRESENT="${LEGACY_PRESENT:-0}" \
    LEGACY_CHECKSUM="${LEGACY_CHECKSUM:-package-policy}" \
    PACKAGE_CHECKSUM="${PACKAGE_CHECKSUM:-package-policy}" \
    sh "$@"
}

# Fresh RPM installation: install at package priority 200 and activate it on a
# mutable SELinux host without writing a marker.
reset_logs
rm -f "$legacy_marker"
run_script "$rpm_postinstall_test" >/dev/null
assert_log_contains "$logs/semodule" "-n -X 200 -i $policy"
assert_not_contains "$logs/semodule" '-X 400 -r nm_netbird'
assert_log_contains "$logs/load_policy" 'load_policy'
[ ! -e "$legacy_marker" ] || fail 'fresh install created the legacy marker'

# Upgrade from the old package: the marker proves ownership of the old default
# priority-400 module. Install priority 200, remove only that legacy layer, and
# clean up the marker. Higher-priority administrator layers remain untouched.
reset_logs
: >"$legacy_marker"
LEGACY_PRESENT=1 run_script "$rpm_postinstall_test" >/dev/null
assert_log_contains "$logs/semodule" "-n -X 200 -i $policy"
assert_log_contains "$logs/semodule" '-n -X 400 -r nm_netbird'
assert_log_contains "$logs/load_policy" 'load_policy'
[ ! -e "$legacy_marker" ] || fail 'successful migration retained the legacy marker'

# A read-only /var may allow the legacy module migration but deny deletion of
# the old ownership marker. Marker cleanup is best-effort and must not abort
# package installation or prevent activation of the new package policy.
reset_logs
: >"$legacy_marker"
TEST_LOG_DIR="$logs" PATH="$fakebin:/usr/bin:/bin" SELINUX_ENABLED=1 \
  LEGACY_PRESENT=1 LEGACY_CHECKSUM=package-policy PACKAGE_CHECKSUM=package-policy \
  FAIL_MARKER_REMOVE=1 sh "$rpm_postinstall_test" >/dev/null
assert_log_contains "$logs/semodule" '-n -X 400 -r nm_netbird'
assert_log_contains "$logs/rm" "-f $legacy_marker"
assert_log_contains "$logs/load_policy" 'load_policy'
[ -e "$legacy_marker" ] || fail 'failed marker cleanup unexpectedly removed the marker'

# A marker alone is insufficient proof of ownership. Preserve a priority-400
# module whose checksum differs from the package policy.
reset_logs
: >"$legacy_marker"
LEGACY_PRESENT=1 LEGACY_CHECKSUM=administrator-policy \
  run_script "$rpm_postinstall_test" >/dev/null
assert_not_contains "$logs/semodule" '-n -X 400 -r nm_netbird'
[ -e "$legacy_marker" ] || fail 'checksum mismatch removed the legacy marker'

# Malformed or symlinked markers are not ownership proof and must not trigger
# checksum inspection or legacy policy removal.
reset_logs
printf 'not-an-ownership-marker\n' >"$legacy_marker"
LEGACY_PRESENT=1 run_script "$rpm_postinstall_test" >/dev/null
assert_not_contains "$logs/semodule" '-lfull -m'
assert_not_contains "$logs/semodule" '-n -X 400 -r nm_netbird'

reset_logs
rm -f "$legacy_marker"
: >"$tmp/marker-target"
ln -s "$tmp/marker-target" "$legacy_marker"
LEGACY_PRESENT=1 run_script "$rpm_postinstall_test" >/dev/null
assert_not_contains "$logs/semodule" '-lfull -m'
assert_not_contains "$logs/semodule" '-n -X 400 -r nm_netbird'
rm -f "$legacy_marker"

# A failed priority-400 migration must retain the ownership marker for a future
# retry, while remaining best-effort so package installation can proceed.
reset_logs
: >"$legacy_marker"
TEST_LOG_DIR="$logs" PATH="$fakebin:/usr/bin:/bin" SELINUX_ENABLED=1 \
  LEGACY_PRESENT=1 LEGACY_CHECKSUM=package-policy PACKAGE_CHECKSUM=package-policy \
  FAIL_LEGACY_REMOVE=1 sh "$rpm_postinstall_test" >/dev/null
[ -e "$legacy_marker" ] || fail 'failed migration removed the legacy marker'

# If the marker remains but the legacy module is already absent, clean up only
# the stale marker after installing the package policy.
reset_logs
: >"$legacy_marker"
run_script "$rpm_postinstall_test" >/dev/null
[ ! -e "$legacy_marker" ] || fail 'absent legacy module retained a stale marker'

# Disabled SELinux still updates the module store, but does not load policy.
reset_logs
rm -f "$legacy_marker"
TEST_LOG_DIR="$logs" PATH="$fakebin:/usr/bin:/bin" SELINUX_ENABLED=0 \
  LEGACY_PRESENT=0 sh "$rpm_postinstall_test" >/dev/null
assert_log_contains "$logs/semodule" "-n -X 200 -i $policy"
assert_log_empty "$logs/load_policy"

# A failed priority-200 install must not inspect or remove a legacy layer and
# must not attempt to load policy.
reset_logs
: >"$legacy_marker"
TEST_LOG_DIR="$logs" PATH="$fakebin:/usr/bin:/bin" SELINUX_ENABLED=1 \
  LEGACY_PRESENT=1 FAIL_POLICY_INSTALL=1 sh "$rpm_postinstall_test" >/dev/null
assert_not_contains "$logs/semodule" '-lfull -m'
assert_not_contains "$logs/semodule" '-n -X 400 -r nm_netbird'
assert_log_empty "$logs/load_policy"
[ -e "$legacy_marker" ] || fail 'failed package policy install removed legacy marker'

# Upgrade removal must not remove policy. Final RPM removal removes only the
# priority-200 package layer and reloads live policy. Any unresolved legacy
# marker/module pair is preserved because migration could not prove ownership.
reset_logs
run_script "$rpm_postremove_test" 1 >/dev/null
assert_log_empty "$logs/semodule"

reset_logs
: >"$legacy_marker"
run_script "$rpm_postremove_test" 0 >/dev/null
assert_log_contains "$logs/semodule" '-n -X 200 -r nm_netbird'
assert_not_contains "$logs/semodule" '-n -X 400 -r nm_netbird'
assert_log_contains "$logs/load_policy" 'load_policy'
[ -e "$legacy_marker" ] || fail 'final removal discarded unresolved legacy ownership state'

reset_logs
TEST_LOG_DIR="$logs" PATH="$fakebin:/usr/bin:/bin" SELINUX_ENABLED=1 \
  FAIL_POLICY_REMOVE=1 sh "$rpm_postremove_test" 0 >/dev/null
assert_log_contains "$logs/semodule" '-n -X 200 -r nm_netbird'
assert_log_empty "$logs/load_policy"

# Exercise DEB lifecycle arguments with semodule available: no SELinux command
# may run because DEB packages do not own this policy.
reset_logs
run_script "$deb_postinstall" configure >/dev/null
run_script "$deb_postremove" remove >/dev/null
run_script "$deb_postremove" purge >/dev/null
assert_log_empty "$logs/semodule"

printf 'PASS: RPM SELinux lifecycle is rpm-ostree-safe and DEB lifecycle is isolated\n'
