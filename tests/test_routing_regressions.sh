#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf -- "$TEST_TMP"' EXIT

# shellcheck source=../tge/bin/tge-lib.sh
. "$ROOT/tge/bin/tge-lib.sh"

passes=0
fail(){ printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass(){ passes=$((passes + 1)); printf 'ok %d - %s\n' "$passes" "$*"; }
assert_contains(){ grep -Fq -- "$2" "$1" || fail "$3"; }
assert_not_contains(){ ! grep -Fq -- "$2" "$1" || fail "$3"; }

export TGE_RT_TABLES_ETC_DIR="$TEST_TMP/etc/iproute2"
export TGE_RT_TABLES_VENDOR_DIR="$TEST_TMP/usr/lib/iproute2"
export TGE_RT_TABLES_SHARE_DIR="$TEST_TMP/usr/share/iproute2"
mkdir -p "$TGE_RT_TABLES_SHARE_DIR"
printf '254 main\n255 local\n' > "$TGE_RT_TABLES_SHARE_DIR/rt_tables"

ensure_rt_table 100 v2ray
[[ -f "$TGE_RT_TABLES_ETC_DIR/rt_tables" ]] || fail 'fresh rt_tables file was not created'
assert_contains "$TGE_RT_TABLES_ETC_DIR/rt_tables" '100 v2ray' 'fresh mapping missing'
assert_contains "$TGE_RT_TABLES_ETC_DIR/rt_tables" '254 main' 'distribution mapping was hidden instead of preserved'
pass 'fresh install creates the iproute2 directory, file, and mapping'

ensure_rt_table 100 v2ray
[[ "$(grep -Ec '^[[:space:]]*100[[:space:]]+v2ray[[:space:]]*$' "$TGE_RT_TABLES_ETC_DIR/rt_tables")" -eq 1 ]] || fail 'rerun duplicated mapping'
pass 'rerun keeps one table mapping'

printf '200 custom\n' >> "$TGE_RT_TABLES_ETC_DIR/rt_tables"
ensure_rt_table 100 v2ray
assert_contains "$TGE_RT_TABLES_ETC_DIR/rt_tables" '200 custom' 'existing mapping was not preserved'
pass 'existing unrelated mappings are preserved'

mkdir -p "$TGE_RT_TABLES_ETC_DIR/rt_tables.d" "$TGE_RT_TABLES_VENDOR_DIR/rt_tables.d"
printf '101 v2ray\n' > "$TGE_RT_TABLES_ETC_DIR/rt_tables.d/name-conflict.conf"
if ensure_rt_table 100 v2ray 2>"$TEST_TMP/name-error"; then fail 'name conflict was accepted'; fi
assert_contains "$TEST_TMP/name-error" "table name 'v2ray' is already mapped" 'name conflict error is unclear'
rm "$TGE_RT_TABLES_ETC_DIR/rt_tables.d/name-conflict.conf"
printf '100 other\n' > "$TGE_RT_TABLES_VENDOR_DIR/rt_tables.d/id-conflict.conf"
if ensure_rt_table 100 v2ray 2>"$TEST_TMP/id-error"; then fail 'ID conflict was accepted'; fi
assert_contains "$TEST_TMP/id-error" 'table ID 100 is already mapped' 'ID conflict error is unclear'
rm "$TGE_RT_TABLES_VENDOR_DIR/rt_tables.d/id-conflict.conf"
pass 'name and ID conflicts in iproute2 drop-ins fail explicitly'

rt_table_mapping_ok 100 v2ray || fail 'valid mapping health check failed'
pass 'table mapping has a read-only health predicate'

service="$ROOT/tge/systemd/tge-apply.service"
path_unit="$ROOT/tge/systemd/tge-apply.path"
timer="$ROOT/tge/systemd/tge-apply.timer"
assert_not_contains "$service" 'RemainAfterExit=yes' 'apply service is still latched active'
assert_contains "$service" 'ConditionPathExists=/opt/v2raytge/active' 'activation guard missing'
assert_contains "$path_unit" 'PathChanged=/sys/class/net' 'interface-change trigger missing'
assert_not_contains "$path_unit" 'PathExists=' 'level-triggered path loop remains'
assert_contains "$timer" 'OnUnitInactiveSec=60s' 'repeat repair timer is not based on completed runs'
pass 'systemd apply is re-runnable without a PathExists loop'

apply="$ROOT/tge/bin/tge-apply"
ctl="$ROOT/tge/bin/tge-ctl"
health="$ROOT/tge/bin/tge-health"
assert_contains "$apply" 'ip route replace default dev "$TUN_IF" table "$V2RAY_TABLE"' 'default route is not repaired idempotently'
assert_contains "$apply" 'ensure_fail_closed_rule 105 "$EDGE_IF"' 'edge fail-closed rule missing'
assert_contains "$apply" 'ensure_fail_closed_rule 115 "$TUN_IF"' 'return fail-closed rule missing'
assert_contains "$apply" 'lookup "$V2RAY_TABLE" suppress_prefixlength 0' 'return lookup can still select the egress default and loop'
pass 'deleted policy default is repaired and cannot leak to main while absent'

assert_contains "$apply" 'scope link table "$V2RAY_TABLE"' 'direct on-link return route missing'
assert_contains "$apply" 'refusing to install a route to the gateway via itself' 'gateway-to-itself guard missing'
assert_contains "$health" 'direct edge next-hop return route' 'direct return route has no distinct health result'
assert_contains "$health" 'egress default route in' 'default route has no distinct health result'
pass 'Direct edge gateway and policy default are handled and reported separately'

assert_contains "$apply" 'GRE_ENDPOINT_TABLE="$(route_lookup_table_for_destination "$GRE_REMOTE_IP")"' 'GRE outer endpoint table is not resolved independently'
assert_contains "$apply" 'ip rule add pref 102 to "${GRE_REMOTE_IP}/32" lookup "$GRE_ENDPOINT_TABLE"' 'GRE outer endpoint protection missing'
assert_contains "$apply" 'ip rule add pref 101 to "$GRE_SUBNET" lookup main' 'GRE inner subnet path missing'
pass 'GRE inner peer subnet and outer transport endpoint remain distinct'

marker_line="$(grep -n 'rm -f "$ACTIVE_MARKER"' "$ctl" | cut -d: -f1)"
disable_line="$(grep -n 'disable_units' "$ctl" | tail -n1 | cut -d: -f1)"
[[ -n "$marker_line" && -n "$disable_line" && "$marker_line" -lt "$disable_line" ]] || fail 'Deactivate does not remove activation marker before stopping triggers'
assert_contains "$ctl" 'delete_rule_pref_if_matching 105' 'Deactivate leaves edge fail-closed rule'
assert_contains "$ctl" 'delete_rule_pref_if_matching 115' 'Deactivate leaves return fail-closed rule'
pass 'Deactivate blocks triggers before removing owned policy state'

printf 'all %d routing regression checks passed\n' "$passes"
