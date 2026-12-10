#!/usr/bin/env bash
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cos_claim="$script_dir/../../../../cos/skills/cos/scripts/cos-claim.sh"
[[ -x "$cos_claim" ]] || cos_claim="$script_dir/../../cos/scripts/cos-claim.sh"
root="$(mktemp -d)"
trap 'rm -r -- "$root"' EXIT
mkdir -p "$root/bin" "$root/home" "$root/repo" "$root/logs with spaces"
printf 'Read this fixture.\n' >"$root/dispatch.md"
env HOME="$root/home" SNO_PL_REGISTRY="$root/registry.tsv" \
    SNO_REACH_ROOT="$root/reach" "$cos_claim" open repo fixture >/dev/null

cat >"$root/bin/tmux" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    display-message) printf '%%1\n' ;;
    new-session)
        bash -c "${@: -1}"
        exit 1  # Stop before the launcher treats the simulated pane as live.
        ;;
    *) exit 1 ;;
esac
EOF
cat >"$root/bin/systemd-run" <<'EOF'
#!/usr/bin/env bash
while [[ "$1" != env ]]; do shift; done
exec "$@"
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$root/bin/sno"
cat >"$root/bin/opencode" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${@: -1}" >"$CAPTURE_PROMPT"
EOF
cp -- "$root/bin/opencode" "$root/bin/grok"
chmod +x "$root/bin/"*

fail=0
for runtime in opencode grok; do
    log="$root/logs with spaces/$runtime.log"
    rc=0
    env HOME="$root/home" PATH="$root/bin:$PATH" PL_REGISTRY="$root/registry.tsv" \
        PL_COS_CLAIM="$cos_claim" SNO_REACH_ROOT="$root/reach" CAPTURE_PROMPT="$log.prompt" \
        bash "$script_dir/spawn-exec.sh" --journey "j-$runtime" --repo "$root/repo" \
        --lane fixture --budget-h 0.1 --dispatch "$root/dispatch.md" --class closure \
        --callsign "$runtime" --addr "executor.$runtime@fixture" --log "$log" --runtime "$runtime" \
        >"$log.out" 2>"$log.err" || rc=$?
    if [[ "$rc" == 1 && -s "$log.prompt" ]] && grep -Fq -- "$log.dispatch" "$log.prompt"; then
        printf 'ok - %s receives the literal dispatch path\n' "$runtime"
    else
        printf 'not ok - %s receives the literal dispatch path (launcher exit %s)\n' "$runtime" "$rc"
        cat -- "$log.err" >&2
        fail=1
    fi
done
exit "$fail"
