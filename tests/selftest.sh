#!/usr/bin/env bash
#
# The toolkit's own check, run on every PR by .github/workflows/selftest.yml
# and required on main. Needs only bash, python3, git and openssl, so it runs on Linux.
# Every "must refuse" case asserts the exact exit code AND that nothing was
# written, so a script that silently does nothing cannot pass.
set -euo pipefail
K="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf -- "${T:?}"' EXIT
export GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@example.com
export GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@example.com
FAILS=0
ok()   { echo "ok    $1"; }
bad()  { echo "FAIL  $1"; FAILS=$((FAILS + 1)); }
fake() { # fake <dir> <name> [noscheme]
  mkdir -p "$1/$2.xcodeproj" "$1/$2Tests" "$1/$2"
  if [[ "${3:-}" != noscheme ]]; then
    mkdir -p "$1/$2.xcodeproj/xcshareddata/xcschemes"; touch "$1/$2.xcodeproj/xcshareddata/xcschemes/$2.xcscheme"
  fi
}
snapshot() { # every path with its size, modification time and content hash
  python3 - "$1" <<'PY'
import hashlib, os, sys
for dp, dns, fns in sorted(os.walk(sys.argv[1])):
    dns.sort()
    for n in sorted(fns):
        p = os.path.join(dp, n); st = os.lstat(p)
        h = hashlib.sha1(open(p, "rb").read()).hexdigest() if os.path.isfile(p) and not os.path.islink(p) else "-"
        print(p, st.st_size, st.st_mtime_ns, h)
    print(dp, "dir")
PY
}
refuses() { # refuses <label> <dir> <cmd...>: exit 2 and the folder untouched (names, contents, times)
  local label=$1 dir=$2; shift 2
  local before after code=0
  before=$(snapshot "$dir")
  "$@" >/dev/null 2>&1 || code=$?
  after=$(snapshot "$dir")
  if [[ $code -eq 2 && "$before" == "$after" ]]; then ok "$label"; else bad "$label (exit $code, changed: $([[ $before == "$after" ]] && echo no || echo yes))"; fi
}

# Syntax.
for f in "$K"/bin/*.sh "$K"/templates/app/scripts/*.sh "$K"/tests/*.sh; do
  bash -n "$f" || bad "bash syntax: $f"
done
python3 -m py_compile "$K"/lib/*.py && ok "python compiles"
# bin/asc.py: request building and token signing, no network (needs the openssl command).
if out=$(PYTHONDONTWRITEBYTECODE=1 python3 "$K/tests/test_asc.py" 2>&1); then ok "asc.py unit tests ($(grep -o 'Ran [0-9]* tests' <<<"$out"))"
else bad "asc.py unit tests: $out"; fi
# bin/scorecard.py: invented reports, no network.
if out=$(PYTHONDONTWRITEBYTECODE=1 python3 "$K/tests/test_scorecard.py" 2>&1); then ok "scorecard.py unit tests ($(grep -o 'Ran [0-9]* tests' <<<"$out"))"
else bad "scorecard.py unit tests: $out"; fi
# Templates: compiled in memory, since a __pycache__ there would be copied into every new app.
for f in "$K"/templates/app/scripts/*.py; do
  python3 -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$f" || bad "python syntax: $f"
done

# new-app on a well-formed project.
fake "$T/Kiln" Kiln
if "$K/bin/new-app.sh" "$T/Kiln" FreeScoopDev/Kiln --local-only >/dev/null; then ok "new-app accepts a well-formed project"
else bad "new-app on a well-formed project (the checks that need its output are skipped)"; echo; echo "$FAILS check(s) failed"; exit 1; fi
COMMITTED=$(git -C "$T/Kiln" show --name-only --format= HEAD 2>/dev/null || true)
MISSING=0; N=0
while IFS= read -r f; do
  N=$((N + 1)); d=$(dirname "$f"); d=${d//__PROJECT__/Kiln}; b=$(basename "$f")
  case "$b" in gitignore) b=.gitignore ;; swiftlint.yml) b=.swiftlint.yml ;; esac
  [[ "$d" == . ]] && want="$b" || want="$d/$b"
  grep -qxF "$want" <<<"$COMMITTED" || { MISSING=$((MISSING + 1)); echo "      not committed: $want"; }
done < <(cd "$K/templates/app" && find . -type f | sed 's#^\./##')
[[ $MISSING -eq 0 && $N -gt 0 ]] && ok "commit has all $N template files" || bad "$MISSING of $N template files not committed"
if grep -rnE "__[A-Z_]+__" "$T/Kiln" --exclude-dir=.git; then bad "placeholders left in generated files"; else ok "no placeholders left"; fi
python3 "$K/lib/app_config.py" "$T/Kiln" >/dev/null && ok "generated app.json reads" || bad "generated app.json rejected"
ACTUAL=$(awk '/^excluded:/{f=1;next} /^[^ -]/{f=0} f&&/^ *- /{gsub(/^ *- */,"");print}' "$T/Kiln/.swiftlint.yml" | sort | tr '\n' ' ')
EXPECTED=$(python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1]))["lintExcluded"]))+" ")' "$T/Kiln/.claude/app.json")
[[ "$ACTUAL" == "$EXPECTED" ]] && ok "lint exclusions agree ($ACTUAL)" || bad "lint exclusions differ: yml '$ACTUAL' vs app.json '$EXPECTED'"
for s in test lint ci_pick_simulator; do [[ -x "$T/Kiln/scripts/$s.sh" ]] || bad "scripts/$s.sh not executable"; done
# tests.yml runs this toolkit's own commit and the app's unit target, and the
# privacy manifest lands in the app's folder, where Xcode's synchronized group
# picks it up.
KSHA=$(git -C "$K" rev-parse HEAD)
if grep -qE "^ *ref: $KSHA\$" "$T/Kiln/.github/workflows/tests.yml" && grep -q 'name: Run the tests (KilnTests)' "$T/Kiln/.github/workflows/tests.yml" \
   && grep -q 'name: Unit tests (iOS)' "$T/Kiln/.github/workflows/tests.yml"; then ok "tests.yml pins this toolkit's commit and runs KilnTests"; else bad "tests.yml placeholders: $(grep -nE 'ref:|Run the tests' "$T/Kiln/.github/workflows/tests.yml")"; fi
[[ -f "$T/Kiln/Kiln/PrivacyInfo.xcprivacy" && ! -e "$T/Kiln/__PROJECT__" ]] && ok "privacy manifest is in the app's folder" || bad "privacy manifest not at Kiln/PrivacyInfo.xcprivacy"
python3 -c 'import plistlib,sys; d=plistlib.load(open(sys.argv[1],"rb")); sys.exit(0 if d["NSPrivacyTracking"] is False and d["NSPrivacyAccessedAPITypes"]==[] else 1)' "$T/Kiln/Kiln/PrivacyInfo.xcprivacy" \
  && ok "privacy manifest parses: no tracking, nothing declared" || bad "privacy manifest does not parse"

# new-app must refuse, writing nothing.
refuses "new-app refuses a second run" "$T/Kiln" "$K/bin/new-app.sh" "$T/Kiln" FreeScoopDev/Kiln --local-only
fake "$T/Brine" Brine noscheme
refuses "new-app refuses a project with no shared scheme" "$T/Brine" "$K/bin/new-app.sh" "$T/Brine" FreeScoopDev/Brine --local-only
mkdir -p "$T/Nope/Nope.xcodeproj/xcshareddata/xcschemes"; touch "$T/Nope/Nope.xcodeproj/xcshareddata/xcschemes/Nope.xcscheme"
refuses "new-app refuses a project with no tests" "$T/Nope" "$K/bin/new-app.sh" "$T/Nope" FreeScoopDev/Nope --local-only
fake "$T/Bare" Bare; rmdir "$T/Bare/Bare"
refuses "new-app refuses a project with no app folder" "$T/Bare" "$K/bin/new-app.sh" "$T/Bare" FreeScoopDev/Bare --local-only

# Config validation (no network needed: these fail before any gh call).
mkdir -p "$T/cfg/.claude"
echo '{}' > "$T/cfg/.claude/app.json"
refuses "repo-check refuses a config with no github/requiredChecks" "$T/cfg" "$K/bin/repo-check.sh" "$T/cfg"
# repo-check's security standard, on GitHub's repo JSON as it comes back.
if out=$(python3 - "$K/lib" <<'PY' 2>&1
import sys; sys.path.insert(0, sys.argv[1])
from repo_settings import security_patch
on = {"status": "enabled"}; off = {"status": "disabled"}
p, b = security_patch({"visibility": "public", "security_and_analysis": {"secret_scanning": on, "secret_scanning_push_protection": on}})
assert (p, b) == ([], {}), (p, b)
p, b = security_patch({"visibility": "public", "security_and_analysis": {"secret_scanning": on, "secret_scanning_push_protection": off}})
assert len(p) == 1 and "push_protection" in p[0] and b == {"security_and_analysis": {"secret_scanning_push_protection": on}}, (p, b)
p, b = security_patch({"visibility": "public"})  # field missing: GitHub omits it without admin access
assert len(p) == 2 and set(b["security_and_analysis"]) == {"secret_scanning", "secret_scanning_push_protection"}, (p, b)
assert security_patch({"visibility": "private"}) == ([], {})
PY
); then ok "repo-check wants secret scanning and push protection on public repos only"; else bad "repo-check security standard: $out"; fi
refuses "app_config refuses missing required keys" "$T/cfg" python3 "$K/lib/app_config.py" "$T/cfg"
python3 - "$T/Kiln/.claude/app.json" "$T/cfg/.claude/app.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["requiredCheck"] = ["typo"]; json.dump(d, open(sys.argv[2], "w"))
PY
refuses "app_config refuses an unknown key" "$T/cfg" python3 "$K/lib/app_config.py" "$T/cfg"
for v in '"40"' -1 true; do
  python3 - "$T/Kiln/.claude/app.json" "$T/cfg/.claude/app.json" "$v" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["criticMinLines"] = json.loads(sys.argv[3]); json.dump(d, open(sys.argv[2], "w"))
PY
  refuses "app_config refuses criticMinLines $v" "$T/cfg" python3 "$K/lib/app_config.py" "$T/cfg"
done

# Critic verdict check (templates/app/scripts/critic_verdict.py), run as CI
# runs it: from the generated repo's root, against a base and head commit.
# Kiln's app.json has criticMinLines 40 and unit test target KilnTests.
CV_BASE=$(git -C "$T/Kiln" rev-parse HEAD)
cv() { # cv <label> <want exit> <file> <lines> <branch> [body]
  local label=$1 want=$2 file=$3 n=$4 branch=$5 body=${6:-} code=0 head out
  git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
  mkdir -p "$T/Kiln/$(dirname "$file")"; seq "$n" | sed 's/^/let x = /' > "$T/Kiln/$file"
  git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm cv
  head=$(git -C "$T/Kiln" rev-parse HEAD)
  out=$(cd "$T/Kiln" && PR_BODY=$body python3 scripts/critic_verdict.py "$CV_BASE" "$head" "$branch" 2>&1) || code=$?
  if [[ $code -eq $want ]]; then ok "critic verdict: $label"; else bad "critic verdict: $label (exit $code, wanted $want): $out"; fi
}
TEMPLATE_BODY=$(cat "$T/Kiln/.github/pull_request_template.md")
cv "small fix/ change needs no verdict" 0 Kiln/A.swift 40 fix/small
cv "41 lines of Swift is major" 1 Kiln/A.swift 41 fix/big
cv "Swift in the test target does not count" 0 KilnTests/ATests.swift 200 test/more
cv "a feat/ branch is major with one line" 1 Kiln/A.swift 1 feat/x "No verdict here."
cv "the template's hint text is not a verdict" 1 Kiln/A.swift 1 feat/x "$TEMPLATE_BODY"
FILLED_BODY=$(sed 's/^\*\*Critic verdict:\*\* /&APPROVE WITH FINDINGS /' <<<"$TEMPLATE_BODY")
[[ "$FILLED_BODY" != "$TEMPLATE_BODY" ]] || bad "the PR template has no '**Critic verdict:** ' line to fill"
cv "APPROVE WITH FINDINGS on the template's line passes" 0 Kiln/A.swift 99 feat/x "$FILLED_BODY"
cv "a verdict inside an HTML comment does not count" 1 Kiln/A.swift 99 feat/x $'<!--\nCritic verdict: APPROVE\n-->'
cv "BLOCK fails" 1 Kiln/A.swift 99 feat/x "**Critic verdict:** BLOCK"
cv "a verdict that is not one of the three fails" 1 Kiln/A.swift 99 feat/x "Critic verdict: looks fine"
cv "the last verdict line counts" 0 Kiln/A.swift 99 feat/x $'Critic verdict: BLOCK\nCritic verdict: **APPROVE**'
git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
python3 - "$T/Kiln/.claude/app.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); del d["criticMinLines"]; json.dump(d, open(sys.argv[1], "w"))
PY
cv "no criticMinLines in app.json is a config error" 2 Kiln/A.swift 1 fix/x
git -C "$T/Kiln" checkout -q -- .claude/app.json 2>/dev/null || true
git -C "$T/Kiln" checkout -q --detach "$CV_BASE"

# Verdict bound to a commit: base -> R (50 lines of Swift, the reviewed commit)
# -> H (an optional later change). cvs <label> <want exit> <want output
# pattern> <verdict suffix> <later file> <later lines> [criticPaths JSON]; "@R@"
# in the suffix is the reviewed commit's short sha, "@H@" the head's.
cvs() {
  local label=$1 want=$2 pat=$3 suffix=$4 file=$5 n=$6 paths=${7:-} code=0 r h out
  git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
  seq 50 | sed 's/^/let x = /' > "$T/Kiln/Kiln/A.swift"
  git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm reviewed
  r=$(git -C "$T/Kiln" rev-parse --short=9 HEAD)
  if [[ $n -gt 0 ]]; then
    mkdir -p "$T/Kiln/$(dirname "$file")"
    if [[ -n ${CVS_BIN:-} ]]; then printf '\0\1\2' > "$T/Kiln/$file"; else seq "$n" | sed 's/^/let y = /' > "$T/Kiln/$file"; fi
    git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm later
  fi
  h=$(git -C "$T/Kiln" rev-parse HEAD)
  [[ -z ${CVS_TAG:-} ]] || git -C "$T/Kiln" tag -f "$CVS_TAG" "$h" >/dev/null
  suffix=${suffix//@R@/$r}; suffix=${suffix//@H@/${h:0:9}}
  if [[ -n $paths ]]; then
    python3 - "$T/Kiln/.claude/app.json" "$paths" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["criticPaths"] = json.loads(sys.argv[2]); json.dump(d, open(sys.argv[1], "w"))
PY
  fi
  out=$(cd "$T/Kiln" && PR_BODY="**Critic verdict:** ${CVS_KIND:-APPROVE}$suffix" python3 scripts/critic_verdict.py "$CV_BASE" "$h" feat/x 2>&1) || code=$?
  git -C "$T/Kiln" checkout -q -- .claude/app.json 2>/dev/null || true
  if [[ $code -eq $want ]] && grep -qE -- "$pat" <<<"$out"; then ok "critic verdict: $label"; else bad "critic verdict: $label (exit $code, wanted $want, pattern '$pat'): $out"; fi
}
cvs "sha equal to head passes" 0 "is the head" " @ @R@" x 0
cvs "stale sha with counted Swift after it fails" 1 "predates 5 changed lines" " @ @R@" Kiln/B.swift 5
cvs "stale sha with only docs after it passes" 0 "no counted code" " @ @R@" docs/notes.md 99
cvs "stale sha with a criticPaths file changed after it fails" 1 "predates 3 changed lines" " @ @R@" Kiln/Store/Pay.txt 3 '["Kiln/Store/**"]'
cvs "stale sha with only test-target changes after it passes" 0 "no counted code" " @ @R@" KilnTests/BTests.swift 99
cvs "missing sha passes with a warning" 0 "::warning::The critic verdict is not tied" "" x 0
cvs "missing sha still passes when code changed" 0 "::warning::The critic verdict is not tied" "" Kiln/B.swift 5
CVS_KIND=BLOCK cvs "BLOCK @ the head sha still fails" 1 "is BLOCK" " @ @R@" x 0
cvs "sha in backticks passes" 0 "is the head" ' @ `@R@`' x 0
cvs "sha with a trailing period passes" 0 "is the head" ' @ @R@.' x 0
cvs "prose @ elsewhere in the verdict is not a sha (PlowR 193 style)" 0 "::warning::The critic verdict is not tied" ' WITH FINDINGS. Run 1 was BLOCK: removes a stray `@ViewBuilder` and an @ sign' x 0
cvs "an @ right after the kind with junk after it fails" 1 "7 to 40 hex" " @ zzz" x 0
CVS_TAG=deadbee1 cvs "a tag named like a hex prefix is not a sha" 1 "not a single commit" " @ deadbee1" x 0
CVS_BIN=1 cvs "stale sha with a binary criticPaths file after it fails" 1 "predates 1 changed lines" " @ @R@" Kiln/Store/b.bin 1 '["Kiln/Store/**"]'
cvs "unresolvable sha fails" 1 "not a single commit" " @ deadbeef0" x 0
cvs "a sha that is not hex fails" 1 "7 to 40 hex" " @ main" x 0
cvs "a too-short sha fails" 1 "7 to 40 hex" " @ abc12" x 0
# A sha on a commit that is not an ancestor of the head: build a side commit.
git -C "$T/Kiln" checkout -q --detach "$CV_BASE"; echo side > "$T/Kiln/side.txt"; git -C "$T/Kiln" add -A; git -C "$T/Kiln" commit -qm side
SIDE=$(git -C "$T/Kiln" rev-parse --short=9 HEAD)
cvs "non-ancestor sha fails" 1 "not an ancestor" " @ $SIDE" x 0
# criticPaths: a one-line change under a listed path is major with no feat/ branch.
cvp() { # cvp <label> <want exit> <pattern> <criticPaths JSON> <file> [body]
  local label=$1 want=$2 pat=$3 paths=$4 file=$5 body=${6:-} code=0 h out
  git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
  mkdir -p "$T/Kiln/$(dirname "$file")"; echo 'one line' > "$T/Kiln/$file"
  git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm cp
  h=$(git -C "$T/Kiln" rev-parse HEAD)
  python3 - "$T/Kiln/.claude/app.json" "$paths" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["criticPaths"] = json.loads(sys.argv[2]); json.dump(d, open(sys.argv[1], "w"))
PY
  out=$(cd "$T/Kiln" && PR_BODY=$body python3 scripts/critic_verdict.py "$CV_BASE" "$h" fix/tiny 2>&1) || code=$?
  git -C "$T/Kiln" checkout -q -- .claude/app.json 2>/dev/null || true
  if [[ $code -eq $want ]] && grep -qE -- "$pat" <<<"$out"; then ok "critic paths: $label"; else bad "critic paths: $label (exit $code, wanted $want, pattern '$pat'): $out"; fi
}
cvp "a tiny change under a critic path is major and needs a verdict" 1 "touches critic path Kiln/Store/\*\*" '["Kiln/Store/**"]' Kiln/Store/Pay.txt "No verdict."
cvp "the same change with a verdict passes" 0 "touches critic path" '["Kiln/Store/**"]' Kiln/Store/Pay.txt "**Critic verdict:** APPROVE"
cvp "a change outside the critic paths is not major" 0 "Not major" '["Kiln/Store/**"]' Kiln/Other/Pay.txt
cvp "an empty criticPaths changes nothing" 0 "Not major" '[]' Kiln/Store/Pay.txt
cvp "criticPaths of the wrong type is a config error" 2 "criticPaths must be" '"Kiln/Store"' Kiln/Store/Pay.txt
cvp "criticPaths with an empty string is a config error" 2 "criticPaths must be" '[""]' Kiln/Store/Pay.txt
cvp "an exclude pathspec in criticPaths is a config error" 2 "criticPaths must be" '["Kiln/Store", ":!Kiln/Store/README.md"]' Kiln/Store/Pay.txt
cvp "a magic pathspec in criticPaths is a config error" 2 "criticPaths must be" '[":(glob)Kiln/**"]' Kiln/Store/Pay.txt
cvp "several plain criticPaths: the matching one is named" 0 "touches critic path Kiln/Store" '["Kiln/Auth/**", "Kiln/Store"]' Kiln/Store/Pay.txt "**Critic verdict:** APPROVE"
cvp "a README outside the critic paths is not major" 0 "Not major" '["Kiln/Auth/**", "Kiln/Store"]' Kiln/README.md

# Merges after the review: main's lines are not the PR's. R (the reviewed
# commit) adds C.swift; main gains 100 Swift lines; the branch merges main.
cvmerge() { # cvmerge <label> <want exit> <pattern> <conflict: 0|1>
  local label=$1 want=$2 pat=$3 conflict=$4 code=0 r m h out
  git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
  seq 100 | sed 's/^/let m = /' > "$T/Kiln/Kiln/M.swift"; [[ $conflict == 1 ]] && echo 'let c = 1' > "$T/Kiln/Kiln/C.swift"
  git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm main-gains
  m=$(git -C "$T/Kiln" rev-parse HEAD)
  git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
  seq 50 | sed 's/^/let x = /' > "$T/Kiln/Kiln/A.swift"; [[ $conflict == 1 ]] && echo 'let c = 2' > "$T/Kiln/Kiln/C.swift"
  git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm reviewed
  r=$(git -C "$T/Kiln" rev-parse --short=9 HEAD)
  if git -C "$T/Kiln" merge -q --no-edit "$m" >/dev/null 2>&1; then :; else
    seq 7 | sed 's/^/let z = /' > "$T/Kiln/Kiln/C.swift"; git -C "$T/Kiln" add -A; git -C "$T/Kiln" commit -qm "merge main" >/dev/null
  fi
  h=$(git -C "$T/Kiln" rev-parse HEAD)
  out=$(cd "$T/Kiln" && PR_BODY="**Critic verdict:** APPROVE @ $r" python3 scripts/critic_verdict.py "$CV_BASE" "$h" feat/x 2>&1) || code=$?
  if [[ $code -eq $want ]] && grep -qE -- "$pat" <<<"$out"; then ok "critic verdict: $label"; else bad "critic verdict: $label (exit $code, wanted $want, pattern '$pat'): $out"; fi
}
cvmerge "a clean merge of main after the review adds nothing" 0 "no counted code" 0
cvmerge "a conflict resolution in counted Swift after the review counts" 1 "predates [0-9]+ changed lines" 1

# The gate reads the base's app.json too: a PR cannot loosen its own gate.
git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
python3 - "$T/Kiln/.claude/app.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["criticPaths"] = ["Kiln/Store"]; d["criticMinLines"] = 5; json.dump(d, open(sys.argv[1], "w"))
PY
git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm "base lists critic paths"
TBASE=$(git -C "$T/Kiln" rev-parse HEAD)
python3 - "$T/Kiln/.claude/app.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["criticPaths"] = []; d["criticMinLines"] = 9999; json.dump(d, open(sys.argv[1], "w"))
PY
mkdir -p "$T/Kiln/Kiln/Store"; echo one > "$T/Kiln/Kiln/Store/Pay.txt"; seq 20 | sed 's/^/let t = /' > "$T/Kiln/Kiln/T.swift"
git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm "head loosens the config"
out=$(cd "$T/Kiln" && PR_BODY="" python3 scripts/critic_verdict.py "$TBASE" "$(git -C "$T/Kiln" rev-parse HEAD)" fix/x 2>&1) && code=0 || code=$?
if [[ $code -eq 1 ]] && grep -q "touches critic path Kiln/Store" <<<"$out" && grep -q "(limit 5)" <<<"$out"; then ok "critic verdict: base config tamper (paths emptied, limit raised) is still major"; else bad "critic verdict: base config tamper (exit $code): $out"; fi
# A PR cannot exclude its own code by naming it a test target in the same commit.
git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
python3 - "$T/Kiln/.claude/app.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["uiTestTarget"] = "Kiln"; json.dump(d, open(sys.argv[1], "w"))
PY
seq 60 | sed 's/^/let b = /' > "$T/Kiln/Kiln/Big.swift"
git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm "head names the app a test target"
out=$(cd "$T/Kiln" && PR_BODY="" python3 scripts/critic_verdict.py "$CV_BASE" "$(git -C "$T/Kiln" rev-parse HEAD)" fix/x 2>&1) && code=0 || code=$?
if [[ $code -eq 1 ]] && grep -q "(limit 40)" <<<"$out"; then ok "critic verdict: a head-only test target does not exclude code from the gate"; else bad "critic verdict: head-only test target tamper (exit $code): $out"; fi

# A verdict more than 500 commits back is refused rather than walked.
git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
seq 50 | sed 's/^/let x = /' > "$T/Kiln/Kiln/A.swift"
git -C "$T/Kiln" add -A && git -C "$T/Kiln" commit -qm reviewed
LR=$(git -C "$T/Kiln" rev-parse HEAD)
python3 - "$LR" <<'PY' | git -C "$T/Kiln" fast-import --quiet
import sys
print("commit refs/heads/cvlong\ncommitter x <x@example.com> 0 +0000\ndata 1\nx\nfrom " + sys.argv[1])
for i in range(501):
    if i: print("commit refs/heads/cvlong\ncommitter x <x@example.com> 0 +0000\ndata 1\nx")
    print(f"M 100644 inline docs/n{i}.txt\ndata 1\nx")
PY
out=$(cd "$T/Kiln" && PR_BODY="**Critic verdict:** APPROVE @ ${LR:0:9}" python3 scripts/critic_verdict.py "$CV_BASE" "$(git -C "$T/Kiln" rev-parse cvlong)" feat/x 2>&1) && code=0 || code=$?
if [[ $code -eq 1 ]] && grep -q "more than 500 commits back" <<<"$out"; then ok "critic verdict: a verdict more than 500 commits back is refused"; else bad "critic verdict: 501-commit walk (exit $code): $out"; fi
git -C "$T/Kiln" checkout -q --detach "$CV_BASE"
for v in '"Kiln/Store"' '[""]' '[1]' '[":!x"]'; do
  python3 - "$T/Kiln/.claude/app.json" "$T/cfg/.claude/app.json" "$v" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["criticPaths"] = json.loads(sys.argv[3]); json.dump(d, open(sys.argv[2], "w"))
PY
  refuses "app_config refuses criticPaths $v" "$T/cfg" python3 "$K/lib/app_config.py" "$T/cfg"
done
python3 - "$T/Kiln/.claude/app.json" "$T/cfg/.claude/app.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["criticPaths"] = ["Kiln/Store/**"]; json.dump(d, open(sys.argv[2], "w"))
PY
python3 "$K/lib/app_config.py" "$T/cfg" >/dev/null && ok "app_config accepts criticPaths" || bad "app_config rejected a valid criticPaths"
python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["criticPaths"]==[] else 1)' "$K/templates/app/.claude/app.json" && ok "template app.json has an empty criticPaths" || bad "template app.json criticPaths is not []"

# Agents: each file must parse as an agent Claude Code will load, with its
# name matching the file (a mismatch or missing field loses the agent silently).
if out=$(python3 - "$K/agents" <<'PY'
import pathlib, sys
bad = []
files = sorted(pathlib.Path(sys.argv[1]).glob("*.md"))
if not files:
    bad.append("no agents found")
for f in files:
    text = f.read_text()
    if not text.startswith("---\n") or "\n---\n" not in text[4:]:
        bad.append(f"{f.name}: no frontmatter"); continue
    head, body = text[4:].split("\n---\n", 1)
    meta = dict(line.split(":", 1) for line in head.splitlines() if ":" in line and not line.startswith(" "))
    meta = {k.strip(): v.strip() for k, v in meta.items()}
    if meta.get("name") != f.stem:
        bad.append(f"{f.name}: name is {meta.get('name')!r}, should be {f.stem!r}")
    if not meta.get("description"):
        bad.append(f"{f.name}: no description")
    # tools, or (for an agent that needs a connector) disallowedTools: one must say what it may use.
    if not meta.get("tools") and not meta.get("disallowedTools"):
        bad.append(f"{f.name}: no tools or disallowedTools")
    if len(body.strip()) < 200:
        bad.append(f"{f.name}: body is nearly empty")
print("\n".join(bad)); sys.exit(1 if bad else 0)
PY
); then ok "agents: $(ls "$K"/agents/*.md | wc -l | tr -d ' ') files, each loadable"; else bad "agents: $out"; fi

# Session-start hook: silent when current, loud when behind, harmless elsewhere.
git init -q -b main "$T/hook-origin" 2>/dev/null || { git init -q "$T/hook-origin"; git -C "$T/hook-origin" checkout -q -b main; }
( cd "$T/hook-origin" && printf 'rules v1\n' > CLAUDE.md && git add CLAUDE.md && git commit -qm one )
git clone -q "$T/hook-origin" "$T/hook-joe"
out=$(printf '{"cwd":"%s","session_start_reason":"startup"}' "$T/hook-joe" | "$K/bin/session-start.sh")
[[ -z "$out" ]] && ok "session-start is silent when the checkout is current" || bad "session-start spoke when current: $out"
( cd "$T/hook-origin" && printf 'rules v2\n' > CLAUDE.md && git commit -qam two )
out=$(printf '{"cwd":"%s","session_start_reason":"startup"}' "$T/hook-joe" | "$K/bin/session-start.sh")
if grep -q '^STALE CHECKOUT: .* 1 commit(s) behind' <<<"$out" && grep -qx 'rules v2' <<<"$out"; then ok "session-start prints origin/main's CLAUDE.md when behind"
else bad "session-start missed a stale checkout: $out"; fi
( cd "$T/hook-origin" && printf 'rules v2\n' > CLAUDE.md && printf 'x\n' > other && git add other && git commit -qm three )
git -C "$T/hook-joe" -c advice.detachedHead=false pull -q --ff-only origin main 2>/dev/null; ( cd "$T/hook-joe" && git reset -q --hard HEAD~1 )
out=$(printf '{"cwd":"%s"}' "$T/hook-joe" | "$K/bin/session-start.sh")
if grep -q 'STALE CHECKOUT' <<<"$out" && grep -q 'matches origin/main' <<<"$out" && ! grep -q 'end of CLAUDE.md' <<<"$out"; then ok "session-start does not reprint an unchanged CLAUDE.md"
else bad "session-start on a behind checkout with the same CLAUDE.md: $out"; fi
out=$(printf '{"cwd":"%s"}' "$T" | "$K/bin/session-start.sh"); [[ -z "$out" ]] && ok "session-start is silent outside a repo" || bad "session-start spoke outside a repo: $out"
if printf 'not json' | "$K/bin/session-start.sh" >/dev/null; then ok "session-start exits 0 on bad input"; else bad "session-start failed on bad input"; fi

# Session-start deletes leftover test clones: shut down and over two hours
# old only, silently. A fake xcrun lists four devices and logs deletes.
H="$T/clone-home"; D="$H/Library/Developer/XCTestDevices"; mkdir -p "$T/fakebin" "$D"
for u in OLD NEW BOOTED SRC; do mkdir -p "$D/$u"; done
python3 -c 'import os, sys, time
t = time.time() - 3 * 3600
for u in ("OLD", "BOOTED", "SRC"): os.utime(os.path.join(sys.argv[1], u), (t, t))' "$D"
cat > "$T/fakebin/xcrun" <<FAKE
#!/usr/bin/env bash
if [[ "\$*" == "simctl --set testing list devices -j" ]]; then
  echo '{"devices":{"iOS-26-5":[{"udid":"OLD","name":"Clone 2 of iPhone 17","state":"Shutdown"},{"udid":"NEW","name":"Clone 2 of iPhone 17","state":"Shutdown"},{"udid":"BOOTED","name":"Clone 1 of iPhone 17","state":"Booted"},{"udid":"SRC","name":"iPhone 17","state":"Shutdown"}]}}'
elif [[ "\$1 \$2 \$3 \$4" == "simctl --set testing delete" ]]; then
  echo "\$5" >> "$T/deleted.log"
fi
FAKE
chmod +x "$T/fakebin/xcrun"
out=$(printf '{"cwd":"%s"}' "$T" | HOME="$H" PATH="$T/fakebin:$PATH" "$K/bin/session-start.sh")
if [[ -z "$out" && "$(cat "$T/deleted.log" 2>/dev/null)" == "OLD" ]]; then ok "session-start deletes only old, shut-down test clones, silently"
else bad "session-start clone clean-up: output '$out', deleted '$(cat "$T/deleted.log" 2>/dev/null | tr '\n' ' ')'"; fi

# Session-start empties the simulators' Dead folders of what is over two
# hours old, and nothing else, silently.
DD="$H/Library/Developer/CoreSimulator/Devices/SIM1/data/Library/Caches/com.apple.containermanagerd/Dead"
mkdir -p "$DD/temp.OLD/X/App.app" "$DD/temp.NEW/X/App.app" "$DD/keep"
python3 -c 'import os, sys, time
t = time.time() - 3 * 3600
for u in ("temp.OLD", "keep"): os.utime(os.path.join(sys.argv[1], u), (t, t))' "$DD"
out=$(printf '{"cwd":"%s"}' "$T" | HOME="$H" PATH="$T/fakebin:$PATH" "$K/bin/session-start.sh")
if [[ -z "$out" && ! -e "$DD/temp.OLD" && -d "$DD/temp.NEW" && -d "$DD/keep" ]]; then ok "session-start empties only old entries of the simulators' Dead folders, silently"
else bad "session-start Dead clean-up: output '$out', left: $(ls "$DD" | tr '\n' ' ')"; fi

# install-hooks: one entry, idempotent, nothing else touched.
printf '{"permissions":{"allow":["Read(x)"]}}\n' > "$T/settings.json"
CLAUDE_SETTINGS_FILE="$T/settings.json" TOOLKIT_HOME="$K" "$K/bin/install-hooks.sh" >/dev/null
CLAUDE_SETTINGS_FILE="$T/settings.json" TOOLKIT_HOME="$K" "$K/bin/install-hooks.sh" >/dev/null
if python3 - "$T/settings.json" "$K" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
cmds = [h["command"] for e in d["hooks"]["SessionStart"] for h in e["hooks"]]
assert cmds == [sys.argv[2] + "/bin/session-start.sh"], cmds
post = d["hooks"]["PostToolUse"]
assert [(e["matcher"], [h["command"] for h in e["hooks"]]) for e in post] == \
    [("Edit|Write", [sys.argv[2] + "/bin/lint-hook.sh"])], post
assert d["permissions"] == {"allow": ["Read(x)"]}, d
PY
then ok "install-hooks adds one SessionStart and one PostToolUse hook and keeps the rest"; else bad "install-hooks: wrong result in $T/settings.json"; fi
# A settings file from before the lint hook (SessionStart only) gains the lint hook, once.
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"%s/bin/session-start.sh","timeout":30}]}]}}\n' "$K" > "$T/settings-old.json"
CLAUDE_SETTINGS_FILE="$T/settings-old.json" TOOLKIT_HOME="$K" "$K/bin/install-hooks.sh" >/dev/null
CLAUDE_SETTINGS_FILE="$T/settings-old.json" TOOLKIT_HOME="$K" "$K/bin/install-hooks.sh" >/dev/null
if python3 - "$T/settings-old.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))["hooks"]
assert len(d["SessionStart"]) == 1 and len(d["PostToolUse"]) == 1, d
PY
then ok "install-hooks upgrades a SessionStart-only file without duplicating"; else bad "install-hooks upgrade: $(cat "$T/settings-old.json")"; fi

# lint-hook: a fake swiftlint records where and how it was called, so this
# runs on Linux. The hook must lint only .swift files in a repo with a
# .swiftlint.yml, from the repo root, with --force-exclude and never --fix,
# hand violations over as additionalContext, and exit 0 on every path.
mkdir -p "$T/fakebin" "$T/nolint"
cat > "$T/fakebin/swiftlint" <<'SH'
#!/usr/bin/env bash
printf '%s|%s\n' "$PWD" "$*" >> "$FAKE_SWIFTLINT_LOG"
[[ -n "${FAKE_SWIFTLINT_CRASH:-}" ]] && { echo "Fatal error: boom" >&2; exit 3; }
[[ -n "${FAKE_SWIFTLINT_CLEAN:-}" ]] && exit 0
echo "${@: -1}:3:9: error: Force Unwrapping Violation: Force unwrapping should be avoided (force_unwrapping)"
exit 2
SH
chmod +x "$T/fakebin/swiftlint"
mkdir -p "$T/Kiln/Kiln" && echo 'let a = b!' > "$T/Kiln/Kiln/Lint.swift" && echo 'x' > "$T/Kiln/notes.md"
git init -q "$T/nolint" && echo 'let a = b!' > "$T/nolint/A.swift" && mkdir -p "$T/outside" && echo 'let a = b!' > "$T/outside/A.swift"
export FAKE_SWIFTLINT_LOG="$T/swiftlint.log"
lh() { # lh <file> [env...]: runs the hook from $T with an Edit event for <file>; sets LH_OUT, LH_CODE
  local f=$1; shift; LH_CODE=0; : > "$FAKE_SWIFTLINT_LOG"
  LH_OUT=$(cd "$T" && printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"},"cwd":"%s"}' "$f" "$T" \
    | env PATH="$T/fakebin:$PATH" "$@" "$K/bin/lint-hook.sh" 2>&1) || LH_CODE=$?
}
lh "$T/Kiln/Kiln/Lint.swift"
if [[ $LH_CODE -eq 0 ]] && python3 - "$LH_OUT" <<'PY'
import json, sys
o = json.loads(sys.argv[1])["hookSpecificOutput"]
assert o["hookEventName"] == "PostToolUse", o
assert "Kiln/Lint.swift:3:9: error: Force Unwrapping Violation" in o["additionalContext"], o
assert "decision" not in json.loads(sys.argv[1])
PY
then ok "lint-hook hands a violation to Claude as context"; else bad "lint-hook on a violation (exit $LH_CODE): $LH_OUT"; fi
CALL=$(cat "$FAKE_SWIFTLINT_LOG")
if [[ "$CALL" == "$(cd "$T/Kiln" && pwd -P)|lint --quiet --force-exclude -- Kiln/Lint.swift" || "$CALL" == "$T/Kiln|lint --quiet --force-exclude -- Kiln/Lint.swift" ]]; then
  ok "lint-hook runs from the repo root, on the one file, with --force-exclude"
else bad "lint-hook called swiftlint as: $CALL"; fi
grep -q -- '--fix' "$FAKE_SWIFTLINT_LOG" && bad "lint-hook passed --fix" || true
quiet_hook() { # quiet_hook <label> <file> [env...]: exit 0, no output
  local label=$1; shift; lh "$@"
  if [[ $LH_CODE -eq 0 && -z "$LH_OUT" ]]; then ok "lint-hook: $label"; else bad "lint-hook: $label (exit $LH_CODE): $LH_OUT"; fi
}
quiet_hook "silent for a file that is not Swift" "$T/Kiln/notes.md"
[[ -s "$FAKE_SWIFTLINT_LOG" ]] && bad "lint-hook ran swiftlint on a non-Swift file"
quiet_hook "silent in a repo with no .swiftlint.yml" "$T/nolint/A.swift"
quiet_hook "silent outside a repo" "$T/outside/A.swift"
quiet_hook "silent for a clean file" "$T/Kiln/Kiln/Lint.swift" FAKE_SWIFTLINT_CLEAN=1
quiet_hook "exit 0 when swiftlint crashes" "$T/Kiln/Kiln/Lint.swift" FAKE_SWIFTLINT_CRASH=1
mkdir -p "$T/emptybin"; LH_CODE=0
LH_OUT=$(printf '{"tool_input":{"file_path":"%s"}}' "$T/Kiln/Kiln/Lint.swift" | env PATH="$T/emptybin:/usr/bin:/bin" "$K/bin/lint-hook.sh" 2>&1) || LH_CODE=$?
[[ $LH_CODE -eq 0 && -z "$LH_OUT" ]] && ok "lint-hook: exit 0 when swiftlint is not installed" || bad "lint-hook without swiftlint (exit $LH_CODE): $LH_OUT"
if printf 'not json' | "$K/bin/lint-hook.sh" >/dev/null 2>&1; then ok "lint-hook exits 0 on bad input"; else bad "lint-hook failed on bad input"; fi

# release-build-check: match, a build past the release, a build behind it, one off the line.
git init -q -b main "$T/rel-origin" 2>/dev/null || { git init -q "$T/rel-origin"; git -C "$T/rel-origin" checkout -q -b main; }
( cd "$T/rel-origin" && printf 'a\n' > f && git add f && git commit -qm "feature" )
FEATURE=$(git -C "$T/rel-origin" rev-parse HEAD)
( cd "$T/rel-origin" && printf 'r\n' > f && git commit -qam "Release 1.0 (#9)" )
REL=$(git -C "$T/rel-origin" rev-parse HEAD)
( cd "$T/rel-origin" && printf 'b\n' > f && git commit -qam "after the cut (#10)" )
LATER=$(git -C "$T/rel-origin" rev-parse HEAD)
# A branch cut BEFORE the release: neither commit is an ancestor of the other.
( cd "$T/rel-origin" && git checkout -q -b side "$FEATURE" && printf 's\n' > f && git commit -qam "side" && git checkout -q main )
SIDE=$(git -C "$T/rel-origin" rev-parse side)
git clone -q "$T/rel-origin" "$T/rel-joe"
if out=$("$K/bin/release-build-check.sh" "$T/rel-joe" "${REL:0:7}" --merge-commit "$REL") && grep -q '^OK:' <<<"$out"; then ok "release-build-check accepts the release commit (short sha)"; else bad "release-build-check rejected the release commit: $out"; fi
if out=$("$K/bin/release-build-check.sh" "$T/rel-joe" "$LATER" --merge-commit "$REL"); then bad "release-build-check accepted a build past the release"; else
  if grep -q '^MISMATCH' <<<"$out" && grep -q '1 commit(s) after' <<<"$out" && grep -q 'after the cut (#10)' <<<"$out"; then ok "release-build-check names the commits a later build carries"; else bad "release-build-check mismatch output: $out"; fi; fi
if out=$("$K/bin/release-build-check.sh" "$T/rel-joe" "$REL" --merge-commit "$LATER"); then bad "release-build-check accepted a build older than the release"; else
  grep -q 'OLDER' <<<"$out" && ok "release-build-check says when the build is older than the release" || bad "release-build-check older-build output: $out"; fi
git -C "$T/rel-joe" fetch -q origin side; if out=$("$K/bin/release-build-check.sh" "$T/rel-joe" "$SIDE" --merge-commit "$REL"); then bad "release-build-check accepted a build off the line"; else
  grep -q 'not on the release commit' <<<"$out" && ok "release-build-check says when the build is off the line" || bad "release-build-check off-line output: $out"; fi
code=0; "$K/bin/release-build-check.sh" "$T/rel-joe" "$REL" --bogus >/dev/null 2>&1 || code=$?; [[ $code -eq 2 ]] && ok "release-build-check refuses an unknown option" || bad "release-build-check unknown option exit $code"
# The lookup without --merge-commit, through a fake gh that runs the script's
# --jq on canned search results: the newest release PR by merge time, never
# the first listed, and a clear refusal (not "null") when there is none.
mkdir -p "$T/relbin"
cat > "$T/relbin/gh" <<'EOF'
#!/usr/bin/env bash
q=""; while [ $# -gt 0 ]; do [ "$1" = "--jq" ] && q="$2"; shift; done
jq -r "$q" "$FAKE_GH_PRS"
EOF
chmod +x "$T/relbin/gh"
printf '[{"headRefName":"chore/release-0.9","mergeCommit":{"oid":"%s"},"mergedAt":"2026-01-01T00:00:00Z","number":5},
{"headRefName":"chore/release-1.0","mergeCommit":{"oid":"%s"},"mergedAt":"2026-02-01T00:00:00Z","number":9},
{"headRefName":"fix/chore-release-notes","mergeCommit":{"oid":"%s"},"mergedAt":"2026-03-01T00:00:00Z","number":11}]\n' "$FEATURE" "$REL" "$LATER" > "$T/rel-prs.json"
if out=$(FAKE_GH_PRS="$T/rel-prs.json" PATH="$T/relbin:$PATH" "$K/bin/release-build-check.sh" "$T/rel-joe" "$REL") && grep -q '^OK:.*#9' <<<"$out"; then ok "release-build-check looks up the newest release PR"; else bad "release-build-check lookup: $out"; fi
# A release PR opened from a branch that is not chore/release-* (PlowR 1.7.0's
# #169 had head main-rs8k2l): found by its "Release " title, newer than the
# last chore/release-* PR, and a title that only starts with "Releases" is not one.
printf '[{"headRefName":"chore/release-1.6.1","mergeCommit":{"oid":"%s"},"mergedAt":"2026-10-11T01:14:17Z","number":156,"title":"Release 1.6.1"},
{"headRefName":"main-rs8k2l","mergeCommit":{"oid":"%s"},"mergedAt":"2026-10-11T18:19:45Z","number":169,"title":"Release 1.7.0"},
{"headRefName":"docs/releases-page","mergeCommit":{"oid":"%s"},"mergedAt":"2026-10-11T21:07:25Z","number":173,"title":"Releases page: new copy"}]\n' "$FEATURE" "$REL" "$LATER" > "$T/rel-title.json"
if out=$(FAKE_GH_PRS="$T/rel-title.json" PATH="$T/relbin:$PATH" "$K/bin/release-build-check.sh" "$T/rel-joe" "$REL") && grep -q '^OK:.*#169' <<<"$out"; then ok "release-build-check finds a release PR by its title when its branch is not chore/release-*"; else bad "release-build-check title lookup: $out"; fi
printf '[]\n' > "$T/rel-none.json"
code=0; out=$(FAKE_GH_PRS="$T/rel-none.json" PATH="$T/relbin:$PATH" "$K/bin/release-build-check.sh" "$T/rel-joe" "$REL" 2>&1) || code=$?
if [[ $code -eq 2 ]] && grep -q 'no merged PR whose branch starts with chore/release-' <<<"$out" && ! grep -q null <<<"$out"; then ok "release-build-check refuses clearly when no release PR is found"; else bad "release-build-check with no release PR (exit $code): $out"; fi

# cloudkit-schema-check: the fields a SwiftData model needs in CloudKit, and a
# schema export compared with them. The model mixes every case: an optional,
# an array, Data (with its large-value field), relationships both ways, and
# things that are not stored (@Transient, computed, static, a nested enum).
CK="$T/ck-app"; mkdir -p "$CK/App/Models" "$CK/AppTests"
cat > "$CK/App/Models/Trip.swift" <<'SWIFT'
import SwiftData
@Model
final class Trip {
    var id: UUID = UUID()
    var name: String = "" // a comment with a { brace
    var startDate: Date?
    var tags: [String] = []
    @Attribute(.externalStorage)
    var photo: Data?
    var rating: Int = 0
    var score: Double = 0
    var isFavorite: Bool = false
    @Relationship(deleteRule: .cascade,
                  inverse: \Stop.trip)
    var stops: [Stop]? = []
    @Transient var cached: String = ""
    var summary: String { "\(name) {" }
    static let kind = "trip"
    enum Mode: String { case a, b }
    init() {}
    func rename(to newName: String) { let n = newName; name = n }
}
SWIFT
cat > "$CK/App/Models/Stop.swift" <<'SWIFT'
import SwiftData
@Model final class Stop {
    var id: UUID = UUID()
    private(set) var title: String = ""
    var trip: Trip?
    init() {}
}
SWIFT
printf 'import SwiftData\n@Model final class OnlyInTests { var x: Int = 0\n init() {} }\n' > "$CK/AppTests/Fake.swift"
ck_record() { # ck_record <name> <field lines...>: one record type of an export
  local name=$1; shift
  printf '    RECORD TYPE %s (\n        "___createTime" TIMESTAMP,\n        "___createdBy"  REFERENCE,\n        "___etag"       STRING,\n        "___modTime"    TIMESTAMP,\n        "___modifiedBy" REFERENCE,\n        "___recordID"   REFERENCE QUERYABLE,\n' "$name"
  printf '%s\n' "$@"
  printf '        GRANT WRITE TO "_creator",\n        GRANT CREATE TO "_icloud",\n        GRANT READ TO "_world"\n    );\n\n'; }
TRIP=('        CD_entityName   STRING QUERYABLE SEARCHABLE SORTABLE,' '        CD_id           STRING QUERYABLE SEARCHABLE SORTABLE,'
      '        CD_isFavorite   INT64 QUERYABLE SORTABLE,' '        CD_name         STRING QUERYABLE SEARCHABLE SORTABLE,'
      '        CD_photo        BYTES,' '        CD_photo_ckAsset ASSET,' '        CD_rating       INT64 QUERYABLE SORTABLE,'
      '        CD_score        DOUBLE QUERYABLE SORTABLE,' '        CD_startDate    TIMESTAMP QUERYABLE SORTABLE,'
      '        CD_tags         BYTES QUERYABLE,')
STOP=('        CD_entityName   STRING QUERYABLE SEARCHABLE SORTABLE,' '        CD_id           STRING QUERYABLE SEARCHABLE SORTABLE,'
      '        "CD_title"      STRING QUERYABLE SEARCHABLE SORTABLE,' '        CD_trip         STRING QUERYABLE SEARCHABLE SORTABLE,')
{ printf 'DEFINE SCHEMA\n\n'; ck_record CD_Trip "${TRIP[@]}" '        CD_oldField     STRING,'; ck_record CD_Stop "${STOP[@]}"
  ck_record Users '        roles           LIST<INT64>,'; } > "$T/ck-full.ckdb"
{ printf 'DEFINE SCHEMA\n\n'
  ck_record CD_Trip "${TRIP[0]}" "${TRIP[1]}" "${TRIP[2]}" "${TRIP[3]}" "${TRIP[4]}" \
    '        CD_rating       STRING QUERYABLE SEARCHABLE SORTABLE,' "${TRIP[7]}" "${TRIP[9]}"; } > "$T/ck-gaps.ckdb"
out=$("$K/bin/cloudkit-schema-check.sh" "$CK" 2>&1) || true
if grep -q '^CD_Trip: 10 fields, 16 in CloudKit Console$' <<<"$out" && grep -q '^CD_Stop: 4 fields, 10 in CloudKit Console$' <<<"$out" \
   && grep -qE '^  CD_trip +String +to-one relationship$' <<<"$out" && grep -qE '^  CD_photo_ckAsset +Asset' <<<"$out" \
   && grep -qE '^  CD_startDate +Date/Time +optional$' <<<"$out" && grep -qE '^  CD_tags +Bytes$' <<<"$out" \
   && ! grep -qE 'CD_(stops|cached|summary|kind|Mode|OnlyInTests|rename|n)\b' <<<"$out"; then
  ok "cloudkit-schema-check lists the fields a model needs, and nothing that isn't stored"
else bad "cloudkit-schema-check model fields: $out"; fi
code=0; out=$("$K/bin/cloudkit-schema-check.sh" "$CK" "$T/ck-full.ckdb" 2>&1) || code=$?
if [[ $code -eq 0 ]] && grep -q '^OK: ck-full.ckdb has every field the models need (2 record types)' <<<"$out" \
   && grep -q 'CD_Trip: in the schema but not in the models.*CD_oldField' <<<"$out"; then
  ok "cloudkit-schema-check accepts a complete schema, and notes a field no model has"
else bad "cloudkit-schema-check complete schema (exit $code): $out"; fi
code=0; out=$("$K/bin/cloudkit-schema-check.sh" "$CK" "$T/ck-gaps.ckdb" 2>&1) || code=$?
if [[ $code -eq 1 ]] && grep -q 'CD_Stop: the whole record type' <<<"$out" \
   && grep -q "CD_Trip: CD_startDate (Date/Time): a record that sets it can't sync" <<<"$out" \
   && grep -q "CD_Trip: CD_photo_ckAsset (Asset): a large value can't sync" <<<"$out" \
   && grep -q 'CD_Trip: CD_rating is STRING in the schema, but the model needs INT64' <<<"$out" \
   && ! grep -q 'CD_score' <<<"$out"; then
  ok "cloudkit-schema-check names each missing record type, field and wrong type"
else bad "cloudkit-schema-check gaps (exit $code): $out"; fi
cp "$T/ck-full.ckdb" "$T/ck-nonopt.ckdb"; sed -i.bak '/CD_name /d' "$T/ck-nonopt.ckdb"
code=0; out=$("$K/bin/cloudkit-schema-check.sh" "$CK" "$T/ck-nonopt.ckdb" 2>&1) || code=$?
[[ $code -eq 1 ]] && grep -q "CD_Trip: CD_name (String): no record of this type can sync" <<<"$out" \
  && ok "cloudkit-schema-check says a missing always-set field stops every record" || bad "cloudkit-schema-check non-optional (exit $code): $out"
code=0; printf 'not a schema\n' > "$T/ck-bogus.ckdb"; "$K/bin/cloudkit-schema-check.sh" "$CK" "$T/ck-bogus.ckdb" >/dev/null 2>&1 || code=$?
code2=0; "$K/bin/cloudkit-schema-check.sh" >/dev/null 2>&1 || code2=$?
[[ $code -eq 2 && $code2 -eq 2 ]] && ok "cloudkit-schema-check refuses a file that isn't a schema, and no arguments" || bad "cloudkit-schema-check refusals: exit $code, $code2"
# Rarer ways to write a model, each of which an earlier parse got wrong without
# saying so: @SwiftData.Model, and @ Model with a space; a doc comment that
# mentions @Model; attributes, nonisolated or package between it and class;
# between two models, a one-line raw string that starts with three quotes and
# regex literals holding /*, an escaped delimiter, or spanning lines after
# trailing spaces; types inferred from Date.now and UUID().uuidString, and ones
# that can't be (Date().formatted() isn't a Date); two
# bindings on a line, also after a multi-line array or a range; a stored
# optional with didSet; nested parentheses in an attribute; Optional<T>; module
# prefixes; a backquoted name; types inferred from the default; package and
# private(set) with no space; a raw string with a quote and a parenthesis; one
# property in both #if branches; TimeInterval; a Codable value; an interpolation
# holding a quoted brace; and what isn't stored: @Attribute(.ephemeral), a
# getter, a computed property whose brace is on its own line, and a property in
# nested block comments.
CK2="$T/ck-app2"; mkdir -p "$CK2/App"
cat > "$CK2/App/Models.swift" <<'SWIFT'
import SwiftData
/** The @Model everything else hangs off. */
@ Model
@MainActor
final class Alpha {
    var a = 0, b: Int = 1
    var watched: String? { didSet { print("changed") } }
    @Attribute(.transformable(by: Box(rawValue: "")))
    var blob: Colour?
    var beta: Optional<Beta>
    var betas: Swift.Array<Beta> = []
    var `default`: Bool = false
    var id = UUID()
    var logo = Data()
    package var secret: String = ""
    private(set)var tight: Int = 0
    var pattern: String = #"a"(b"#
    var span: Range<Int> = 0..<5, count: Int = 0
#if DEBUG
    var mode: String = "debug"
#else
    var mode: String = "release"
#endif
    @Attribute(.ephemeral) var scratch: String = ""
    var getter: Int { get { a } }
    /* outer /* inner */ var hidden: Int = 0 */
    init() {}
}
let quote = #"""#
let trailingSlashes = #/\/*$/#
let escaped = #/a\/#\{/#
SWIFT
printf 'let multiLine = #/  \n  """\n/#\n' >> "$CK2/App/Models.swift"
cat >> "$CK2/App/Models.swift" <<'SWIFT'
@SwiftData.Model nonisolated package final class Beta {
    var alphas: [Alpha] = []
    var name = "x"
    var icon: Foundation.Data?
    var codes: [Int] = [
        1,
        2
    ], flag = true
    var elapsed: TimeInterval = 0
    var label: String = "\(String(describing: "}"))"
    var createdAt = Date.now
    var key = UUID().uuidString
    var status = Status.active
    var dayKey = Date().formatted(date: .numeric, time: .omitted)
    var summary: String
    {
        name
    }
    init() {}
}
SWIFT
out=$("$K/bin/cloudkit-schema-check.sh" "$CK2" 2>&1) || true
if grep -q '^CD_Alpha: 16 fields, 22 in CloudKit Console$' <<<"$out" && grep -q '^CD_Beta: 12 fields, 18 in CloudKit Console$' <<<"$out" \
   && grep -qE '^  CD_a +Int\(64\)$' <<<"$out" && grep -qE '^  CD_b +Int\(64\)$' <<<"$out" && grep -qE '^  CD_default +Int\(64\)$' <<<"$out" \
   && grep -qE '^  CD_watched +String +optional$' <<<"$out" && grep -qE '^  CD_blob +Bytes +optional, a Codable value: one field assumed, check by hand$' <<<"$out" \
   && grep -qE '^  CD_beta +String +to-one relationship$' <<<"$out" && grep -qE '^  CD_id +String$' <<<"$out" \
   && grep -qE '^  CD_logo_ckAsset +Asset' <<<"$out" && grep -qE '^  CD_name +String$' <<<"$out" \
   && grep -qE '^  CD_icon_ckAsset +Asset' <<<"$out" && grep -qE '^  CD_flag +Int\(64\)$' <<<"$out" \
   && grep -qE '^  CD_secret +String$' <<<"$out" && grep -qE '^  CD_tight +Int\(64\)$' <<<"$out" && grep -qE '^  CD_pattern +String$' <<<"$out" \
   && grep -qE '^  CD_span +Bytes +a Codable value' <<<"$out" && grep -qE '^  CD_count +Int\(64\)$' <<<"$out" \
   && [[ $(grep -cE '^  CD_mode +String$' <<<"$out") -eq 1 ]] && grep -qE '^  CD_elapsed +Double$' <<<"$out" \
   && grep -qE '^  CD_label +String$' <<<"$out" && grep -qE '^  CD_createdAt +Date/Time$' <<<"$out" && grep -qE '^  CD_key +String$' <<<"$out" \
   && grep -qE '^  CD_status +unknown +type not inferred, not checked$' <<<"$out" && grep -qE '^  CD_dayKey +unknown +type not inferred, not checked$' <<<"$out" \
   && grep -q '^Type not checked (none written, none inferred): CD_Beta.CD_dayKey, CD_Beta.CD_status$' <<<"$out" \
   && grep -q 'many-to-many between Alpha and Beta' <<<"$out" && ! grep -qE 'CD_(scratch|getter|betas|alphas|summary|hidden)\b' <<<"$out"; then
  ok "cloudkit-schema-check reads the rarer ways to write a model, and notes a many-to-many relationship"
else bad "cloudkit-schema-check rarer model forms: $out"; fi
# What it can't read stops the check (exit 2, naming where) rather than drop a
# model or a field and report OK: two models with one name and no typealias to
# choose, or typealiases in #if branches that choose differently; inheritance; an @Model on something else, a declaration it can't
# parse or doesn't know, one declared with two types in #if branches, and what
# a bare regex literal (/.../, which the check doesn't read) can do: brackets
# that don't balance, statements run together, and a model swallowed.
mkdir -p "$T/ck-dup/V1" "$T/ck-dup/V2" "$T/ck-sub" "$T/ck-struct" "$T/ck-tuple" "$T/ck-word" "$T/ck-leak" "$T/ck-merged" "$T/ck-angle" "$T/ck-twice" "$T/ck-swallow" "$T/ck-ifalias"
printf 'enum V1 {\n@Model final class Item { var a: Int = 0\n init() {} }\n}\n' > "$T/ck-dup/V1/Item.swift"
printf 'enum V2 {\n@Model final class Item { var a: Int = 0\n var b: String = ""\n init() {} }\n}\n' > "$T/ck-dup/V2/Item.swift"
printf '@Model final class Other { var z: Int = 0\n init() {} }\n' > "$T/ck-dup/Other.swift"
cp -R "$T/ck-dup/." "$T/ck-ifalias/"
printf '#if LEGACY_STORE\ntypealias Item = V1.Item\n#else\ntypealias Item = V2.Item\n#endif\n' > "$T/ck-ifalias/Current.swift"
printf '@Model class Base { var a: Int = 0\n init() {} }\n@Model final class Sub: Base { var b: Int = 0 }\n' > "$T/ck-sub/M.swift"
printf '@Model final class Ok { var a: Int = 0\n init() {} }\n@Model\nstruct NotAClass { var a = 0 }\n' > "$T/ck-struct/M.swift"
printf '@Model final class E {\n var (x, y): (Int, Int) = (0, 0)\n init() {} }\n' > "$T/ck-tuple/M.swift"
printf '@Model final class W {\n    mystery var a: Int = 0\n    init() {}\n}\n' > "$T/ck-word/M.swift"
printf '@Model final class G {\n    var lo = a<b, hi: Int = 0\n    init() {}\n}\n' > "$T/ck-angle/M.swift"
printf '@Model final class D {\n#if DEBUG\n    var m: Int = 0\n#else\n    var m: String = ""\n#endif\n    init() {}\n}\n' > "$T/ck-twice/M.swift"
cat > "$T/ck-swallow/M.swift" <<'SWIFT'
@Model final class A { var a: Int = 0
  init() {} }
let r = /"""/
@Model final class B { var b: Int = 0
  init() {} }
SWIFT
cat > "$T/ck-leak/U.swift" <<'SWIFT'
@Model final class U {
    let re = /\}/
    var after: Int = 0
    init() {}
}
SWIFT
cat > "$T/ck-merged/U2.swift" <<'SWIFT'
@Model final class U2 {
    let re = /\(/
    var after: Int = 0
    let close = /\)/
    init() {}
}
SWIFT
refused=""
for c in "ck-dup:@Model classes named Item (V1 in V1/Item.swift, V2 in V2/Item.swift)" "ck-sub:Sub inherits from the model Base" \
         "ck-struct:M.swift:3: an @Model this check can't read" "ck-tuple:E: can't read the declaration: var (x, y)" \
         "ck-word:W: can't read the declaration: mystery var a" "ck-leak:U.swift: its brackets don't balance" \
         "ck-merged:U2: can't read the declaration: let re" "ck-angle:G: can't read the declaration: var lo = a<b, hi" \
         "ck-twice:D: m is declared twice, with different types" \
         "ck-swallow:M.swift: @Model appears 2 times but 1 outside comments and strings" \
         "ck-ifalias:@Model classes named Item (V1 in V1/Item.swift, V2 in V2/Item.swift)"; do
  code=0; out=$("$K/bin/cloudkit-schema-check.sh" "$T/${c%%:*}" 2>&1) || code=$?
  [[ $code -eq 2 ]] && grep -qF "${c#*:}" <<<"$out" || refused+=" ${c%%:*} (exit $code: $out)"
done
[[ -z $refused ]] && ok "cloudkit-schema-check stops on Swift it can't read, duplicate model names and inheritance" \
  || bad "cloudkit-schema-check didn't stop on:$refused"
# Schema versions: a top-level typealias names the one in use, directly or
# through an alias of its schema; with none, the one at top level is current
# (a typealias inside a type is local to it and doesn't count).
mkdir -p "$T/ck-ver" "$T/ck-ver2" "$T/ck-ver3"; cp -R "$T/ck-dup/." "$T/ck-ver/"; cp -R "$T/ck-dup/." "$T/ck-ver2/"
printf 'typealias Item = V2.Item\n' > "$T/ck-ver/Current.swift"
printf 'typealias CurrentSchema = V2\ntypealias Item = CurrentSchema.Item\n' > "$T/ck-ver2/Current.swift"
printf '@Model final class Item { var a: Int = 0\n var b: String = ""\n init() {} }\n' > "$T/ck-ver3/Item.swift"
printf 'enum V1 {\n@Model final class Item { var a: Int = 0\n init() {} }\n}\nenum Plan {\n typealias Item = V1.Item\n}\n' > "$T/ck-ver3/V1.swift"
versions=""
for v in ck-ver ck-ver2 ck-ver3; do
  code=0; out=$("$K/bin/cloudkit-schema-check.sh" "$T/$v" 2>&1) || code=$?
  [[ $code -eq 0 ]] && grep -q '^CD_Item: 3 fields, 9 in CloudKit Console$' <<<"$out" && grep -qE '^  CD_b +String$' <<<"$out" || versions+=" $v (exit $code: $out)"
done
[[ -z $versions ]] && ok "cloudkit-schema-check takes the schema version in use: named by a top-level typealias, or the one at top level" \
  || bad "cloudkit-schema-check schema versions:$versions"
# The export side: an encrypted field, a relationship stored as a REFERENCE, an
# assumed type that differs (a note, not a failure), a record type no model
# has, and the CDMR record type many-to-many links use.
{ printf 'DEFINE SCHEMA\n\n'
  ck_record CD_Alpha '        CD_a            INT64 QUERYABLE SORTABLE,' '        CD_b            INT64 QUERYABLE SORTABLE,' \
    '        CD_beta         REFERENCE QUERYABLE,' '        CD_blob         STRING,' '        CD_count        INT64 QUERYABLE SORTABLE,' \
    '        CD_default      INT64 QUERYABLE SORTABLE,' '        CD_entityName   STRING QUERYABLE SEARCHABLE SORTABLE,' \
    '        CD_id           ENCRYPTED STRING,' '        CD_logo         BYTES,' '        CD_logo_ckAsset ASSET,' \
    '        CD_mode         STRING QUERYABLE SEARCHABLE SORTABLE,' '        CD_pattern      STRING QUERYABLE SEARCHABLE SORTABLE,' \
    '        CD_secret       STRING QUERYABLE SEARCHABLE SORTABLE,' '        CD_span         BYTES,' \
    '        CD_tight        INT64 QUERYABLE SORTABLE,' '        CD_watched      STRING QUERYABLE SEARCHABLE SORTABLE,'
  ck_record CD_Beta '        CD_codes        BYTES,' '        CD_createdAt    TIMESTAMP QUERYABLE SORTABLE,' '        CD_dayKey       STRING QUERYABLE SEARCHABLE SORTABLE,' \
    '        CD_elapsed      DOUBLE QUERYABLE SORTABLE,' \
    '        CD_entityName   STRING QUERYABLE SEARCHABLE SORTABLE,' '        CD_flag         INT64 QUERYABLE SORTABLE,' \
    '        CD_icon         BYTES,' '        CD_icon_ckAsset ASSET,' '        CD_key          STRING QUERYABLE SEARCHABLE SORTABLE,' \
    '        CD_label        STRING QUERYABLE SEARCHABLE SORTABLE,' '        CD_name         STRING QUERYABLE SEARCHABLE SORTABLE,' \
    '        CD_status       BYTES,'
  ck_record CD_Gone '        CD_entityName   STRING QUERYABLE SEARCHABLE SORTABLE,'
  ck_record CDMR '        CD_entityNames  STRING QUERYABLE,' '        CD_recordNames  STRING QUERYABLE,'; } > "$T/ck-app2.ckdb"
code=0; out=$("$K/bin/cloudkit-schema-check.sh" "$CK2" "$T/ck-app2.ckdb" 2>&1) || code=$?
if [[ $code -eq 0 ]] && grep -q '^OK: ck-app2.ckdb has every field the models need (2 record types)' <<<"$out" \
   && grep -q 'CD_Alpha: CD_blob is STRING in the schema; the check assumed BYTES' <<<"$out" \
   && grep -q 'CD_Gone: no model matches it' <<<"$out" && grep -q 'the schema has a CDMR record type' <<<"$out"; then
  ok "cloudkit-schema-check reads encrypted fields and REFERENCE relationships, and only notes an assumed type"
else bad "cloudkit-schema-check export forms (exit $code): $out"; fi

# test.sh's simulator lock: two local runs of one app must not overlap, and a
# lock left by a dead run is taken over. Fake xcrun and xcodebuild: the fake
# build logs its start and end and takes 2 s, so overlapping runs show.
TB="$T/testbin"; mkdir -p "$TB" "$T/locks"
cat > "$TB/xcrun" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  "simctl list devices available --json") echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-5":[{"udid":"SIM1","name":"iPhone 17","isAvailable":true}]}}' ;;
  *xcresulttool*) echo '{"passedTests":1,"failedTests":0,"skippedTests":0,"totalTestCount":1,"result":"Passed"}' ;;
esac
FAKE
cat > "$TB/xcodebuild" <<'FAKE'
#!/usr/bin/env bash
echo "start $(date +%s.%N) $PPID" >> "$FAKE_XCB_LOG"; sleep 2; echo "end $(date +%s.%N) $PPID" >> "$FAKE_XCB_LOG"
echo "Test case 'T.t()' passed on 'iPhone' (0.001 seconds)"; echo "** TEST SUCCEEDED **"
FAKE
chmod +x "$TB/xcrun" "$TB/xcodebuild"
export FAKE_XCB_LOG="$T/xcb.log"; : > "$FAKE_XCB_LOG"
trun() { env -u CI PATH="$TB:$PATH" TEST_LOCK_DIR="$T/locks" TEST_OUTPUT_DIR="$T/testout" "$K/bin/test.sh" "$T/Kiln" "$@"; }
trun > "$T/run1.out" 2>&1 & P1=$!
sleep 0.5
trun > "$T/run2.out" 2>&1 & P2=$!
c1=0; c2=0; wait $P1 || c1=$?; wait $P2 || c2=$?
if [[ $c1 -eq 0 && $c2 -eq 0 ]] && python3 - "$FAKE_XCB_LOG" <<'PY'
import sys
ev = [l.split() for l in open(sys.argv[1])]
assert len(ev) == 4, ev
spans = {}
for kind, t, pid in ev:
    spans.setdefault(pid, {})[kind] = float(t)
(a, b) = sorted(spans.values(), key=lambda s: s["start"])
assert b["start"] >= a["end"], f"runs overlapped: {spans}"
PY
then ok "test.sh: a second local run waits for the first (no overlap)"; else bad "test.sh lock (exits $c1 $c2): $(cat "$FAKE_XCB_LOG" "$T/run2.out")"; fi
grep -q '^Waiting: another Kiln test run has this simulator' "$T/run2.out" && ok "test.sh says why it is waiting" || bad "test.sh did not say it was waiting: $(cat "$T/run2.out")"
[[ -z "$(ls -A "$T/locks")" ]] && ok "test.sh releases its lock" || bad "test.sh left a lock: $(ls "$T/locks")"
mkdir "$T/locks/app-toolkit-test-kiln-SIM1.lock"; ( exit 0 ) & DEAD=$!; wait $DEAD; echo $DEAD > "$T/locks/app-toolkit-test-kiln-SIM1.lock/pid"
# Bounded: a run that never takes the lock over would wait forever.
trun > "$T/stale.out" 2>&1 & P3=$!; n=0
while kill -0 $P3 2>/dev/null && [[ $n -lt 30 ]]; do sleep 1; n=$((n + 1)); done
if kill -0 $P3 2>/dev/null; then pkill -P $P3 2>/dev/null; kill $P3 2>/dev/null; wait $P3 2>/dev/null || true; rm -rf -- "${T:?}/locks/app-toolkit-test-kiln-SIM1.lock"
  bad "test.sh still waiting on a dead run's lock after 30 s"
else code=0; wait $P3 || code=$?; out=$(cat "$T/stale.out")
  [[ $code -eq 0 ]] && grep -q 'Taking over a test lock left by a run that is gone' <<<"$out" && ok "test.sh takes over a dead run's lock" || bad "test.sh with a stale lock (exit $code): $out"; fi
code=0; out=$(CI=1 PATH="$TB:$PATH" TEST_LOCK_DIR="$T/locks" TEST_OUTPUT_DIR="$T/testout" "$K/bin/test.sh" "$T/Kiln" 2>&1) || code=$?
[[ $code -eq 0 && -z "$(ls -A "$T/locks")" ]] && ok "test.sh takes no lock on CI" || bad "test.sh on CI (exit $code): $out"

# bin/ship.sh, every stage with faked tools: its own file, since it builds a
# fixture app and fakes for godot, xcodebuild, xcrun, gh and asc.py.
for f in "$K"/lib/*.sh; do bash -n "$f" || bad "bash syntax: $f"; done
if bash "$K/tests/test_ship.sh"; then :; else bad "tests/test_ship.sh (its FAIL lines are above)"; fi
# bin/ship-status.sh: every flag, --offline, one app failing, read-only, no
# credential printed; a fake asc.py and temp repos.
if bash "$K/tests/test_ship_status.sh"; then :; else bad "tests/test_ship_status.sh (its FAIL lines are above)"; fi

echo
if [[ $FAILS -gt 0 ]]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "All checks passed."
