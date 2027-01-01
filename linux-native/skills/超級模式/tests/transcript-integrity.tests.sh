#!/usr/bin/env bash
# 兩支 wrapper 都應保護紀錄、保留 Codex 原有的 umask，且 stderr 或逐字稿遺失時不得交付。
set -euo pipefail
unset CDPATH
scripts="$(cd -- "$(dirname -- "$0")/../scripts" && pwd -P)"
root="$(mktemp -d)"
trap 'rm -rf -- "$root"' EXIT
[[ -d "$root" && "$root" == /* && "$root" != *:* ]] || exit 2
mkdir "$root/bin" "$root/repo"
echo brief > "$root/brief"
cat > "$root/bin/codex" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
cat >/dev/null
umask > "$HOME/mask"
logs="$HOME/.claude/super-mode-logs"
stat -c %a -- "$logs" "$logs"/*.txt > "$HOME/modes"
while (( $# )); do
  if [[ "$1" == --output-last-message ]]; then echo NEW > "$2"; fi
  shift
done
echo 'ALLOW: This mock answer is long enough to pass the consultation checks.'
echo 'stderr for transcript' >&2
case "$CASE" in
  log-*)
    files=("$logs"/codex_*[0-9a-f].txt)
    [[ ${#files[@]} == 1 && -f "${files[0]}" ]] || exit 2
    log="${files[0]}"
    echo "$log" > "$HOME/path"
    if [[ "$CASE" == log-removed ]]; then
      rm -- "$log"
    else
      mv -- "$log" "$HOME/moved"
      case "$CASE" in
        log-replaced) echo KEEP > "$log" ;;
        log-linked) echo KEEP > "$HOME/other"; ln -s "$HOME/other" "$log" ;;
      esac
    fi
    ;;
  missing|directory|symlink|failed)
    # 每個案例有獨立 TMPDIR，確認移走的是這次 Codex 的 stderr。
    files=("$TMPDIR"/codex_err_*)
    [[ ${#files[@]} == 1 && "${files[0]}" -ef /proc/self/fd/2 ]] || exit 2
    mv -- "${files[0]}" "$HOME/saved"
    case "$CASE" in
      directory) mkdir "${files[0]}" ;;
      symlink)   ln -s "$HOME/saved" "${files[0]}" ;;
      failed)    exit 7 ;;
    esac
    ;;
esac
STUB
chmod +x "$root/bin/codex"
export PATH="$root/bin:$PATH"
[[ "$(command -v codex)" == "$root/bin/codex" ]] || exit 2

umask 022
for task in consult exec; do
  for fixture in fresh existing linked missing directory symlink failed log-removed log-moved log-replaced log-linked; do
    echo "test $task $fixture"
    home="$root/$task-$fixture"
    logs="$home/.claude/super-mode-logs"
    receipt="$home/.claude/.super-mode-consult-ok"
    mkdir -p "$home/.claude" "$home/tmp"
    echo OLD > "$home/result"
    args=()
    if [[ "$task" == exec ]]; then args=(-q -o "$home/result"); fi
    case "$fixture" in
      existing) mkdir -m 755 "$logs" ;;
      linked) mkdir -m 755 "$home/other"; ln -s "$home/other" "$logs" ;;
    esac
    rc=0
    env -i HOME="$home" TMPDIR="$home/tmp" CASE="$fixture" LANG=C.UTF-8 PATH="$PATH" \
      bash "$scripts/codex-$task.sh" -d "$root/repo" -f "$root/brief" "${args[@]}" \
      > "$home/out" 2> "$home/err" || rc=$?
    if [[ "$fixture" == linked ]]; then
      [[ "$rc" == 46 && ! -e "$home/mask" && "$(stat -c %a "$home/other")" == 755 ]]
      continue
    fi
    [[ "$(<"$home/mask")" == 0022 ]]
    expected=$'700\n600'
    if [[ "$task" == exec ]]; then expected+=$'\n600'; fi
    [[ "$(<"$home/modes")" == "$expected" ]]
    if [[ "$fixture" == log-* ]]; then
      [[ "$rc" == 46 && ! -e "$receipt" && "$(<"$home/result")" == OLD ]]
      grep -q "${task^^}_TRANSCRIPT_FAILED" "$home/err"
      log="$(<"$home/path")"
      case "$fixture" in
        log-removed|log-moved) [[ ! -e "$log" && ! -L "$log" ]] ;;
        log-replaced|log-linked) [[ "$(<"$log")" == KEEP ]] ;;
      esac
      if [[ "$fixture" != log-removed ]]; then
        grep -q 'ALLOW: This mock answer' "$home/moved"
        if grep -qE '===== (STDERR|CHANGES) =====' "$home/moved"; then exit 1; fi
      fi
      continue
    fi
    [[ "$(stat -c %a -- "$logs" "$logs"/*.txt)" == "$expected" ]]
    case "$fixture" in
      fresh|existing)
        [[ "$rc" == 0 ]]
        grep -q 'stderr for transcript' "$logs"/*.txt
        if [[ "$task" == consult ]]; then
          [[ -s "$receipt" && "$(stat -c %a "$receipt")" == 600 ]]
        else
          [[ "$(<"$home/result")" == NEW ]]
        fi
        ;;
      *)
        grep -q 'stderr for transcript' "$home/saved"
        if [[ "$fixture" == failed ]]; then
          [[ "$rc" == 7 ]]
        else
          [[ "$rc" == 46 ]]
          grep -q "${task^^}_TRANSCRIPT_FAILED" "$home/err"
        fi
        [[ ! -e "$receipt" && "$(<"$home/result")" == OLD ]]
        ;;
    esac
  done
done
echo 'transcript-integrity.tests: OK'
