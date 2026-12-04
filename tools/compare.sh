#!/usr/bin/env bash
# Compare aconfig dump against real ansible-config across scenarios.
#
# Every scenario runs both tools in the same controlled environment (same
# HOME, cwd, env vars) and requires byte-identical stdout after
# normalizing the nondeterministic tmppath value and absolute paths of
# the reference environment.
set -uo pipefail
cd "$(dirname "$0")/.."

VENV_BIN="$(cd .compare-env/venv/bin && pwd)"
ANSIBLE_CONFIG_BIN="$VENV_BIN/ansible-config"
export PATH="$VENV_BIN:$PATH"
ANSIBLE_HOME="$("$VENV_BIN/python3" -c 'import ansible, os; print(os.path.dirname(ansible.__file__))')"
ANSIBLE_HOME="$(cd "$ANSIBLE_HOME" && pwd)"
ROOT="$(pwd)"
COLL_ROOT="$(cd .compare-env/collections && pwd)"
HOME_DIR="$ROOT/.compare-env/home"
LEGACY_DIR="$ROOT/.compare-env/legacy"
ACONFIG="$ROOT/zig-out/bin/aconfig"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "ansible-config: $(ANSIBLE_HOME=$ANSIBLE_HOME $ANSIBLE_CONFIG_BIN --version | head -1)"
echo "ansible-home: $ANSIBLE_HOME"

norm() {
    sed -e "s|ansible-local-[0-9]*[A-Za-z0-9_]*|ansible-local-X|g" \
        -e "s|$COLL_ROOT|<COLL>|g" \
        -e "s|$ANSIBLE_HOME|<CORE>|g" \
        -e "s|$ROOT|<ROOT>|g" \
        -e "s|$HOME_DIR|<HOME>|g" \
        -e "s|$WORK|<WORK>|g" "$1"
}

PASS=0
FAIL=0

runbin() {
    local name="$1" args="$2" envs="$3" cwd="$4"
    local want="$WORK/want" mine="$WORK/mine"
    ( cd "$cwd" && env -i PATH="$PATH" HOME="$HOME_DIR" $envs \
        bash -c "exec $ANSIBLE_CONFIG_BIN dump $args" ) > "$want" 2> "$WORK/want.err"
    ( cd "$cwd" && env -i PATH="$PATH" HOME="$HOME_DIR" $envs \
        bash -c "exec $ACONFIG dump --ansible-home $ANSIBLE_HOME $args" ) > "$mine" 2> "$WORK/mine.err"
    if cmp -s <(norm "$want") <(norm "$mine"); then
        PASS=$((PASS + 1))
        echo "PASS: $name"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $name"
        diff <(norm "$want") <(norm "$mine") | head -12
    fi
}

CB="$ROOT/test/fixtures/cfg"

# 1. Default dump (-t all): base + galaxy + all plugin types.
runbin "default full dump" "" "" "$WORK"

# 2. Base only.
runbin "base" "-t base" "" "$WORK"

# 3. Every plugin type alone (enumeration over ansible.builtin).
for t in become cache callback cliconf connection httpapi inventory lookup netconf shell vars; do
    runbin "type $t" "-t $t" "" "$WORK"
done

# 4. Env overrides: typed values, templated defaults, galaxy servers,
#    empty env var falling back to default.
runbin "env overrides" "-t base" \
    "ANSIBLE_CACHE_PLUGIN_TIMEOUT=90 ANSIBLE_NOCOLOR=1 ANSIBLE_PIPELINING=true ANSIBLE_GALAXY_SERVER_LIST=srv1,srv2 ANSIBLE_GALAXY_SERVER_SRV1_URL=https://x ANSIBLE_GALAXY_SERVER_TIMEOUT=77 ANSIBLE_ACONFIG_STR=from-env" \
    "$WORK"

# 5. Config file discovered via cwd.
runbin "cfg via cwd" "" "" "$CB"

# 6. Config file via -c (fresh manager: empty galaxy/plugin sections).
runbin "-c all" "-c $CB/ansible.cfg" "" "$WORK"
runbin "-c base" "-c $CB/ansible.cfg -t base" "" "$WORK"
runbin "-c lookup (empty)" "-c $CB/ansible.cfg -t lookup" "" "$WORK"

# 7. json and only-changed formats.
runbin "json" "-f json" "" "$CB"
runbin "json base" "-f json -t base" "" "$WORK"
runbin "only-changed" "--only-changed" "" "$CB"

# 8. Collection plugins by name: community.general + the test collection
#    (fragments, redirects, tombstones, broken python, sidecar-only,
#    repeated args exercising the shared-class mutation quirk).
CG_ARGS="community.general.dig community.general.dependent community.general.bitwarden"
runbin "community.general args" "-t lookup $CG_ARGS" \
    "ANSIBLE_COLLECTIONS_PATH=$COLL_ROOT" "$WORK"
runbin "community.general json" "-t lookup -f json $CG_ARGS" \
    "ANSIBLE_COLLECTIONS_PATH=$COLL_ROOT" "$WORK"

TC_ARGS="aconfig_test.testcoll.full aconfig_test.testcoll.frag aconfig_test.testcoll.noopts aconfig_test.testcoll.sidecar aconfig_test.testcoll.broken aconfig_test.testcoll.old aconfig_test.testcoll.removed aconfig_test.testcoll.full"
runbin "test collection args" "-t lookup $TC_ARGS" \
    "ANSIBLE_COLLECTIONS_PATH=$COLL_ROOT ANSIBLE_ACONFIG_STR=from-env ANSIBLE_ACONFIG_LIST=a,b,c ANSIBLE_ACONFIG_MULTI_TWO=second" "$WORK"
runbin "test collection json" "-t lookup -f json $TC_ARGS" \
    "ANSIBLE_COLLECTIONS_PATH=$COLL_ROOT" "$WORK"
runbin "builtin fqcn + plain name" "-t lookup ansible.builtin.env env ansible.builtin.ini" \
    "ANSIBLE_COLLECTIONS_PATH=$COLL_ROOT" "$WORK"

# 9. Test collection values from env/ini.
runbin "test collection with cfg" "-t lookup aconfig_test.testcoll.full aconfig_test.testcoll.frag" \
    "ANSIBLE_COLLECTIONS_PATH=$COLL_ROOT" "$CB"

# 10. Callback args across the test collection.
runbin "callback args" "-t callback aconfig_test.testcoll.full" \
    "ANSIBLE_COLLECTIONS_PATH=$COLL_ROOT ANSIBLE_ACONFIG_CB=cb-env" "$WORK"

# 11. Legacy (configured) plugin paths: enumeration with subdirectories,
#     deprecated _file, symlinked alias, env override.
runbin "legacy lookup paths" "-t lookup" \
    "ANSIBLE_LOOKUP_PLUGINS=$LEGACY_DIR ANSIBLE_ACONFIG_LEGACY=leg-env" "$WORK"
runbin "legacy lookup by name" "-t lookup mycustom _deprecated inner env" \
    "ANSIBLE_LOOKUP_PLUGINS=$LEGACY_DIR" "$WORK"

# 12. ANSIBLE_CONFIG env var pointing at the fixture config.
runbin "ANSIBLE_CONFIG env" "-t base" \
    "ANSIBLE_CONFIG=$CB/ansible.cfg" "$WORK"

echo
echo "passed: $PASS, failed: $FAIL"
[[ $FAIL -eq 0 ]]
