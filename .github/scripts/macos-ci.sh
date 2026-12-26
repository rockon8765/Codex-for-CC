#!/bin/bash
# macos.yml 的步驟本體。用法：macos-ci.sh setup | preflight | lint | suite | postflight
#
# 只寫 ${RUNNER_TEMP} 與 ${GITHUB_PATH}，所以本機也能跑：自己給這兩個變數與一個空的 HOME，
# 並把 $RUNNER_TEMP/ci-shim 放到 PATH 最前面（CI 上由 $GITHUB_PATH 在下一個步驟生效）。
set -euo pipefail
cd "$(dirname "$0")/../.."

: "${RUNNER_TEMP:?要有 RUNNER_TEMP}"
shim="${RUNNER_TEMP}/ci-shim"
hits="${RUNNER_TEMP}/codex-canary-hits.log"
tests="macos/skills/超級模式/tests"

err() { echo "::error::$*"; }

# 測試臺找不到 repo 內的 hook 時會退回 ~/.claude/hooks，變成驗到安裝版（假綠）；
# 測試後才出現，則代表有測試沒隔離好 HOME。
no_claude_home() {
  if [ -e "${HOME}/.claude" ]; then err "${1}：出現 ${HOME}/.claude"; return 1; fi
  echo "${1}: no ~/.claude"
}

# PATH 最前面放兩樣東西：
#   bash  → /bin/bash：有三支測試直接叫 PATH 上的 bash，不吃 SUT_BASH。macOS 內建的 3.2 最嚴格，固定驗它。
#   codex → 金絲雀：測試只能用自己的 stub；漏接時叫到的是它，留下紀錄並回 97。
setup() {
  mkdir "${shim}"
  ln -s /bin/bash "${shim}/bash"
  printf '#!/bin/sh\necho "CANARY-HIT $*" >> "%s"\nexit 97\n' "${hits}" > "${shim}/codex"
  chmod +x "${shim}/codex"
  local rc=0
  "${shim}/codex" selftest || rc=$?
  if [ "${rc}" -ne 97 ] || ! grep -q 'CANARY-HIT selftest' "${hits}"; then err "金絲雀自我測試失敗 rc=${rc}"; return 1; fi
  : > "${hits}"
  echo "${shim}" >> "${GITHUB_PATH:?要有 GITHUB_PATH}"
}

preflight() {
  sw_vers
  uname -a
  echo "image=${ImageOS:-?} ${ImageVersion:-?}  uid=$(id -u)  HOME=${HOME}  TMPDIR=${TMPDIR:-}"
  echo "LANG=${LANG:-} LC_ALL=${LC_ALL:-} charmap=$(locale charmap)"
  node -v
  git --version
  local c
  for c in bash node codex git perl stat find; do echo "${c} -> $(command -v "${c}")"; done

  no_claude_home preflight
  if [ "$(command -v codex)" != "${shim}/codex" ]; then err "PATH 上第一個 codex 不是金絲雀"; return 1; fi
  local v
  # shellcheck disable=SC2016
  v="$(bash -c 'echo "${BASH_VERSION}"')"
  case "${v}" in
    3.2.*) echo "bash under test: ${v}" ;;
    *) err "PATH 上的 bash 是 ${v}，不是 3.2"; return 1 ;;
  esac
}

lint() {
  local f n=0 bad=0
  while IFS= read -r f; do
    n=$((n+1))
    case "${f}" in
      *.js) node --check "${f}" || { err "node --check ${f}"; bad=$((bad+1)); } ;;
      *)    bash -n "${f}" || { err "bash -n ${f}"; bad=$((bad+1)); } ;;
    esac
  done < <(find macos -type f \( -name '*.js' -o -name '*.sh' -o -path '*/codex-check-stubs/*' \))
  echo "lint: files=${n} fail=${bad}"
  [ "${n}" -gt 0 ] && [ "${bad}" -eq 0 ]
}

# 任何一支都不該印出的字樣：跳過的節、沒注入進去的 mutant、沒驗到的 locale 維度。
forbid='^ *SKIP|MUTANT-(NOT-APPLICABLE|NOT-INJECTED|PERL-FAILED)|LOCALE-DIMENSION-NOT-COVERED'
ran=""; failed=""

# run <測試檔名> <成功摘要行 ERE> <指令> [參數…]：退出碼 0、有摘要行、沒有上面的字樣，三個都成立才算過。
# 失敗不中止，讓一次 CI 就看得到所有壞掉的測試。
run() {
  local name="$1" want="$2" cmd="$3"; shift 3
  local log="${RUNNER_TEMP}/${name}.log" rc=0 why=""
  ran="${ran}${name}
"
  echo "::group::${name}"
  "${cmd}" "${tests}/${name}" "$@" 2>&1 | tee "${log}" || rc=$?
  echo "::endgroup::"
  [ "${rc}" -eq 0 ] || why="rc=${rc}"
  LC_ALL=C grep -Eq "${want}" "${log}" || why="${why} 找不到成功摘要行"
  if LC_ALL=C grep -E "${forbid}" "${log}"; then why="${why} 出現禁止的字樣"; fi
  if [ -n "${why}" ]; then err "${name}: ${why}"; failed="${failed} ${name}"; else echo "OK    ${name}"; fi
}

suite() {
  export SUT_BASH=/bin/bash
  local all='([1-9][0-9]*)/\1$' pass='pass=[1-9][0-9]* fail=0' sut='\[sut-bash=3\.2\.[^]]*\]$'

  run run-gate-tests.js             "^PASS ${all}"                                   node
  run matcher-contract.test.js      '^RESULT_CODE=OK$'                               node --repo
  run canonical-alias.test.js       "^CANONICAL-ALIAS ${all}"                        node
  run run-e2e.sh                    '^---- [1-9][0-9]* passed, 0 failed ----$'       bash
  run exit-code-contract.smoke.sh   "^exit-code-contract\.smoke: ${pass} ${sut}"     bash
  run fault-injection.smoke.sh      "^fault-injection\.smoke: ${pass} ${sut}"        bash
  run off-cleanup.tests.sh          "^off-cleanup\.tests: ${pass} skip=0 ${sut}"     bash
  run project-root-marker.tests.sh  "^project-root-marker\.tests: ${pass}\$"         bash
  run super-mode-args.tests.sh      "^super-mode-args\.tests: ${pass}\$"             bash
  run exec-last-message.tests.sh    "^exec-last-message\.tests: ${pass}\$"           bash
  run exec-report.tests.sh          "^exec-report\.tests: ${pass}\$"                 bash
  run consult-credential.tests.sh   "^CONSULT-CREDENTIAL ${all}"                     bash
  run consult-schema.tests.sh       "^CONSULT-SCHEMA ${all}"                         bash
  run codex-check.tests.sh          '^TOTAL [1-9][0-9]* FAIL 0$'                     bash

  # 新增測試卻忘了接進上面的清單，要紅。
  local f
  for f in "${tests}"/*.js "${tests}"/*.sh; do
    f="$(basename "${f}")"
    grep -qxF "${f}" <<< "${ran}" || { err "${f} 沒有接進 macos-ci.sh 的 suite"; failed="${failed} ${f}"; }
  done

  if [ -n "${failed}" ]; then err "suite 失敗：${failed}"; return 1; fi
  echo "suite: 全部通過"
}

postflight() {
  local bad=0
  no_claude_home postflight || bad=1
  if [ ! -f "${hits}" ]; then err "沒有金絲雀紀錄檔（setup 沒跑完）"; bad=1
  elif [ -s "${hits}" ]; then err "有測試叫到 stub 以外的 codex："; cat "${hits}"; bad=1
  else echo "postflight: canary not hit"; fi
  return "${bad}"
}

case "${1:-}" in
  setup|preflight|lint|suite|postflight) "$1" ;;
  *) echo "usage: macos-ci.sh setup|preflight|lint|suite|postflight" >&2; exit 2 ;;
esac
