#!/bin/bash
# PreToolUse hook (Bash): enforce this repo's JJ commit-discipline rules
# (CLAUDE.md's "JJ commit discipline" / "Squash/split safety" / "Non-
# interactive split" / "Parallel agent isolation" sections) as mechanism
# instead of prose a session has to remember.
#
# Reuses prod-safety-guard.sh's quote-aware segment splitting (see
# lib/segment-split.sh) so prose inside a quoted commit message never
# matches these rules — only a command actually being invoked does.
#
# Rules (see each block below for the CLAUDE.md section it encodes):
#   1. Subagent VCS ops (mutating jj/git/gh) — nonce-gated, subagent-only;
#      skipped when the guard daemon reports enforce mode with this guard
#      (the daemon owns the gate), so this copy is only the rollback twin.
#   2. `jj -R <path>` combined with a checkout-mutating verb, unless <path>
#      is the actual workspace root — hard block.
#   3. `jj workspace add` from inside a running session — hard block,
#      points at your workspace helper.
#   4. Bare `jj squash` (no --from/--into/-r/-i) — hard block.
#   5. `jj split` without -m/--message and without a JJ_EDITOR=/EDITOR=
#      prefix — hard block (the editor opens nano and fails non-interactively).
#   6. `jj describe`/`jj commit` with a single -m and no blank-line body —
#      hard block.
#   7. Conflict markers left in the diff about to be described/committed/
#      squashed — hard block (fail-open if jj itself errors/times out).
#   8. Rewriting a commit that already landed (`jj edit X`, `squash --into/
#      --from/-r X`, `describe [-r] X`, `rebase -r/-s X`, `abandon X` with X
#      in ::default@-) — hard block with the resolve-forward recipe
#      (2026-10-22 divergence storm; fail-open if jj errors or takes >2 s).
#   9. `jj commit`/`jj split` limited to paths that match no changed file —
#      jj only warns and still creates an empty commit, moving @ (2026-10-19:
#      `jj commit todo/ideas.md` in the shared checkout while the edit lived
#      in the session workspace). Hard block; fail-open if jj errors.

input=$(cat)
cmd=$(echo "$input" | jq -r '.tool_input.command // empty')
[ -z "$cmd" ] && exit 0
session_id=$(echo "$input" | jq -r '.session_id // empty')
agent_id=$(echo "$input" | jq -r '.agent_id // empty')
stdin_cwd=$(echo "$input" | jq -r '.cwd // empty')
JJ_CWD="${stdin_cwd:-$PWD}"

NONCE_DIR="${OVERRIDE_NONCE_DIR:-${RULE_TOOLKIT_STATE_DIR:+$RULE_TOOLKIT_STATE_DIR/override-nonces}}"
NONCE_DIR="${NONCE_DIR:-$HOME/.claude/state/override-nonces}"
# shellcheck source=lib/override-nonce.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/override-nonce.sh"
# shellcheck source=lib/segment-split.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/segment-split.sh"

_segments_raw=()
_segments_stripped=()
while IFS=$'\x01' read -r _raw _stripped; do
    _segments_raw+=("$_raw")
    _segments_stripped+=("$_stripped")
done < <(build_segments "$cmd")

# --- Rule 6 helper: describe/commit -m body check ------------------------
#
# Must run against the ORIGINAL, un-mangled $cmd (not a segment) because
# build_segments() replaces embedded newlines with spaces when it emits its
# RAW<SOH>STRIPPED lines (each segment is one stdout line) — exactly the
# information this rule needs to tell "title\n\nbody" from "title only".
# Scans top-level shlex tokens for "jj describe"/"jj commit" and inspects
# each -m value found. --help/-h anywhere in that invocation exempts it.
# Multiple -m flags always count as having a body (jj joins them with a
# blank line). A single -m counts as having a body only if its text splits
# into >=2 non-empty paragraphs on a blank line.
rule6_check() {
    CMD_FULL="$cmd" python3 - <<'PYEOF'
import os
import shlex
import sys

cmd = os.environ.get("CMD_FULL", "")
try:
    toks = shlex.split(cmd, posix=True)
except ValueError:
    sys.exit(0)

i = 0
n = len(toks)
while i < n:
    if toks[i] == "jj" and i + 1 < n and toks[i + 1] in ("describe", "commit"):
        j = i + 2
        messages = []
        has_help = False
        while j < n:
            t = toks[j]
            if t in ("--help", "-h"):
                has_help = True
                j += 1
                continue
            if t in ("-m", "--message"):
                if j + 1 < n:
                    messages.append(toks[j + 1])
                    j += 2
                    continue
                j += 1
                continue
            # Stop scanning this invocation at a shell-operator-looking
            # token (best-effort — segments already handled the real
            # operator splitting; this is just to avoid bleeding into an
            # unrelated later command when shlex flattens && etc).
            if t in ("&&", "||", ";", "|"):
                break
            j += 1
        if not has_help and messages:
            body_ok = False
            if len(messages) >= 2:
                body_ok = True
            else:
                paras = [p for p in messages[0].split("\n\n") if p.strip()]
                if len(paras) >= 2:
                    body_ok = True
            if not body_ok:
                print("BLOCK")
                sys.exit(0)
        i = j
        continue
    i += 1
print("OK")
PYEOF
}

result6=$(rule6_check)
if [ "$result6" = "BLOCK" ]; then
    echo "BLOCKED: Commit messages need a body: title, blank line, then why/impact/trade-offs. A single -m with no blank-line-separated second paragraph isn't enough — use multiple -m flags (jj joins them with a blank line) or a single -m whose text has a real body paragraph." >&2
    exit 2
fi

# --- Rule 2 helper: resolve the real workspace root for THIS cwd ---------
#
# Walk up from JJ_CWD to the nearest ancestor containing .jj.
find_workspace_root() {
    local dir="$1"
    dir="$(cd "$dir" 2>/dev/null && pwd)"
    [ -z "$dir" ] && return 1
    while [ "$dir" != "/" ]; do
        if [ -d "$dir/.jj" ]; then
            echo "$dir"
            return 0
        fi
        dir="$(dirname "$dir")"
    done
    return 1
}
WORKSPACE_ROOT=$(find_workspace_root "$JJ_CWD")

# --- Rule 7 helper: does the diff about to be committed contain jj
# conflict markers? Fails open (allow) on any jj error/timeout — this is a
# hygiene check, not a security boundary. ---------------------------------
rule7_has_conflict_markers() {
    local rev_flag=("$@")
    local out
    out=$(cd "$JJ_CWD" 2>/dev/null && timeout 5 jj diff --git "${rev_flag[@]}" --ignore-working-copy 2>/dev/null)
    local status=$?
    [ "$status" -ne 0 ] && return 1  # jj failed/timed out — fail open (no marker found)
    python3 - "$out" <<'PYEOF'
import sys

text = sys.argv[1]
for line in text.split("\n"):
    if not line.startswith("+") or line.startswith("+++ "):
        continue
    content = line[1:]
    if (
        content.startswith("<<<<<<< ")
        or content.startswith(">>>>>>> ")
        or content.startswith("%%%%%%%")
        or content.startswith("+++++++")
    ):
        print("CONFLICT")
        sys.exit(0)
print("CLEAN")
PYEOF
}

# --- Rule 8 helpers: which revisions does this segment rewrite, and has
# any of them landed? Targets come from shlex tokens of the stripped
# segment; the landed check fails open (allow) on any jj error/timeout. ---
rule8_targets() {
    SEG="$1" python3 - <<'PYEOF'
import os
import re
import shlex

try:
    toks = shlex.split(os.environ.get("SEG", ""), posix=True)
except ValueError:
    toks = []
# RAW segment: drop leading VAR=val prefixes and any redirect tokens (">/dev/null", "2>&1", "> f").
while toks and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", toks[0]):
    toks = toks[1:]
kept, skip = [], False
for t in toks:
    if skip:
        skip = False
    elif re.match(r"^(\d*|&)[<>]", t):
        skip = re.fullmatch(r"(\d*|&)[<>]{1,2}", t) is not None
    else:
        kept.append(t)
toks = kept
if not toks or toks[0] != "jj" or "--help" in toks or "-h" in toks:
    raise SystemExit(0)
GLOBAL_VALUE = {"-R", "--repository", "--at-op", "--at-operation", "--config", "--config-file", "--color"}
i = 1
while i < len(toks) and toks[i].startswith("-"):
    i += 2 if toks[i] in GLOBAL_VALUE else 1
if i >= len(toks):
    raise SystemExit(0)
verb, args = toks[i], toks[i + 1:]
# verb -> (flags whose value is a rewritten revision, other flags taking a value, positionals are revisions)
SPEC = {
    "edit": ({"-r"}, set(), True),
    "abandon": ({"-r", "--revisions"}, set(), True),
    "describe": ({"-r", "--revisions"}, {"-m", "--message", "--author"}, True),
    "squash": ({"--into", "--to", "-t", "--from", "-f", "-r", "--revision"},
               {"-m", "--message", "-d", "--destination", "-A", "--insert-after", "-B", "--insert-before"}, False),
    "rebase": ({"-r", "--revisions", "-s", "--source"},
               {"-b", "--branch", "-d", "--destination", "-o", "--onto", "-A", "--insert-after", "-B", "--insert-before"}, False),
}
if verb not in SPEC:
    raise SystemExit(0)
target_flags, value_flags, positional = SPEC[verb]
j = 0
while j < len(args):
    a = args[j]
    name, eq, val = a.partition("=")
    if a.startswith("--") and eq:
        if name in target_flags:
            print(val)
        j += 1
        continue
    if a in target_flags or a in value_flags:
        if a in target_flags and j + 1 < len(args):
            print(args[j + 1])
        j += 2
        continue
    if not a.startswith("-") and positional:
        print(a)
    j += 1
PYEOF
}

# Prints the first landed target's commit id; nothing when none landed or jj failed.
rule8_landed() {
    local t out
    for t in "$@"; do
        # A divergent change id makes the plain revset error; change_id() matches every copy.
        out=$(cd "$JJ_CWD" 2>/dev/null && { timeout 2 jj --ignore-working-copy log --no-graph --limit 1 \
            -r "($t) & ::default@- ~ root()" -T 'commit_id.short(12)' 2>/dev/null \
            || timeout 2 jj --ignore-working-copy log --no-graph --limit 1 \
            -r "change_id($t) & ::default@- ~ root()" -T 'commit_id.short(12)' 2>/dev/null; }) || continue
        [ -n "$out" ] && { echo "$t ($out)"; return 0; }
    done
    return 0
}

# --- Rule 9 helpers: path arguments of `jj commit`/`jj split` -------------
# Prints one path per line; prints nothing when the segment has no path args
# or names a revision/tool mode (-r, --from, -i, --tool) we do not resolve.
rule9_paths() {
    SEG="$1" python3 - <<'PYEOF'
import os
import shlex

try:
    toks = shlex.split(os.environ.get("SEG", ""), posix=True)
except ValueError:
    raise SystemExit(0)
while toks and "=" in toks[0] and not toks[0].startswith("-"):
    toks = toks[1:]
if not toks or toks[0] != "jj":
    raise SystemExit(0)
GLOBAL_VALUE = {"-R", "--repository", "--at-op", "--at-operation", "--config", "--config-file", "--color"}
i = 1
while i < len(toks) and toks[i].startswith("-"):
    i += 2 if toks[i] in GLOBAL_VALUE else 1
if i >= len(toks) or toks[i] not in ("commit", "split"):
    raise SystemExit(0)
args = toks[i + 1:]
if any(a in ("--help", "-h", "-i", "--interactive", "--tool", "-r", "--revision", "--from", "--into", "--to") or a.startswith(("--tool=", "--revision=")) for a in args):
    raise SystemExit(0)
VALUE = {"-m", "--message", "--author", "--editor", "-d", "--destination", "-o", "--onto", "-A", "--insert-after", "-B", "--insert-before"}
j = 0
paths = []
while j < len(args):
    a = args[j]
    if a in ("&&", "||", ";", "|"):
        break
    if a in VALUE:
        j += 2
        continue
    if a == "--":
        paths += args[j + 1:]
        break
    if not a.startswith("-"):
        paths.append(a)
    j += 1
print("\n".join(paths))
PYEOF
}

# Prints "NOMATCH" when none of the paths match a changed file in @ (fail-open otherwise).
rule9_nomatch() {
    local out
    out=$(cd "$JJ_CWD" 2>/dev/null && timeout 5 jj diff --name-only -- "$@" 2>/dev/null) || return 0
    [ -z "$out" ] && echo NOMATCH
    return 0
}

# --- Subagent VCS mutation regexes (Rule 1) -------------------------------
JJ_MUTATING_RE='^jj[[:space:]]+(describe|commit|new|edit|squash|split|rebase|abandon|restore|(bookmark[[:space:]]+(set|move|create|delete))|(git[[:space:]]+push)|(workspace[[:space:]]+(add|forget))|(op[[:space:]]+(restore|undo))|duplicate|backout|resolve)([[:space:]]|$)'
GIT_MUTATING_RE='^git[[:space:]]+(commit|push|reset|rebase|checkout|switch|merge|cherry-pick|am|stash|tag|clean|restore)([[:space:]]|$)'
GH_MUTATING_RE='^gh[[:space:]]+pr[[:space:]]+(create|merge|close|edit|comment|review)([[:space:]]|$)'

for _i in "${!_segments_stripped[@]}"; do
    seg="${_segments_stripped[$_i]}"
    seg_raw="${_segments_raw[$_i]}"
    [ -z "$seg" ] && continue

    # --- Rule 1: subagent VCS ops, only when agent_id is present ----------
    if [ -n "$agent_id" ]; then
        is_git_branch_mutating=0
        if echo "$seg" | grep -qE '^git[[:space:]]+branch[[:space:]]' && \
           echo "$seg" | grep -qE -- '(^|[[:space:]])(-[dDm]|--delete|--move)([[:space:]]|$)'; then
            is_git_branch_mutating=1
        fi
        if echo "$seg" | grep -qE "$JJ_MUTATING_RE" || \
           echo "$seg" | grep -qE "$GIT_MUTATING_RE" || \
           echo "$seg" | grep -qE "$GH_MUTATING_RE" || \
           [ "$is_git_branch_mutating" -eq 1 ]; then
            # Daemon owns the passkey-approvable gate; gate here only if it isn't enforcing (fail closed).
            if [ -z "${_daemon_enforcing:-}" ]; then
                _daemon_enforcing=0
                _health=$(curl -s -m 1 "${GUARD_DAEMON_HEALTH_URL:-http://127.0.0.1:4390/health}" 2>/dev/null)
                if [ -n "$_health" ] && echo "$_health" | jq -e '.mode == "enforce" and ((.guards // []) | map(.name) | index("jj-discipline-guard") != null)' >/dev/null 2>&1; then
                    _daemon_enforcing=1
                fi
            fi
            [ "$_daemon_enforcing" -eq 1 ] && continue
            override_nonce_gate "subagent VCS operation"
            continue
        fi
    fi

    # --- Rule 2: jj -R/--repository <path> + checkout-mutating verb -------
    if echo "$seg" | grep -qE '^jj[[:space:]]+(-R|--repository)[[:space:]]'; then
        rflag_path=$(echo "$seg" | sed -nE 's/^jj[[:space:]]+(-R|--repository)[[:space:]]+([^[:space:]]+).*/\2/p')
        if echo "$seg" | grep -qE '(^|[[:space:]])(new|edit|describe|squash|commit|abandon|restore)([[:space:]]|$)'; then
            target_real=""
            [ -n "$rflag_path" ] && target_real=$(realpath -m "$rflag_path" 2>/dev/null)
            if [ -z "$WORKSPACE_ROOT" ] || [ "$target_real" != "$WORKSPACE_ROOT" ]; then
                echo "BLOCKED: jj -R <path> does not scope which workspace's checkout new/edit/describe/squash/commit/abandon/restore mutate — it only sets the repo root for the CLI invocation. cd into the target workspace instead of using -R for a checkout-mutating command. (Read-only commands and 'jj -R x rebase' are fine with -R.)" >&2
                exit 2
            fi
        fi
    fi

    # --- Rule 3: jj workspace add from inside a running session -----------
    if echo "$seg" | grep -qE '^jj[[:space:]]+workspace[[:space:]]+add([[:space:]]|$)' && [ -n "${CLAUDE_SESSION_NAME:-}" ]; then
        echo "BLOCKED: jj workspace add from inside a running session is invisible to the launcher's lease tracking and gets reaped within ~2 minutes. Use your workspace helper instead (one that registers the workspace with whatever tracks leases)." >&2
        exit 2
    fi

    # --- Rule 4: bare jj squash (no --from/--into/-r/-i) -------------------
    if echo "$seg" | grep -qE '^jj[[:space:]]+squash([[:space:]]|$)'; then
        if ! echo "$seg" | grep -qE -- '(^|[[:space:]])(--from|--into|--to|-r|--revision|-i|--interactive)([[:space:]=]|$)'; then
            echo "BLOCKED: bare 'jj squash' squashes @ into its parent regardless of which files you meant to move, and silently merges the two commit descriptions. Use 'jj squash --from X --into Y' or 'jj squash -r X' instead." >&2
            exit 2
        fi
    fi

    # --- Rule 5: jj split without -m/--message and without JJ_EDITOR=/EDITOR= --
    if echo "$seg" | grep -qE '^jj[[:space:]]+split([[:space:]]|$)'; then
        has_message=0
        echo "$seg" | grep -qE -- '(^|[[:space:]])(-m|--message)([[:space:]=]|$)' && has_message=1
        has_editor_prefix=0
        echo "$seg_raw" | grep -qE '(^|[[:space:]])(JJ_EDITOR|EDITOR)=' && has_editor_prefix=1
        if [ "$has_message" -eq 0 ] && [ "$has_editor_prefix" -eq 0 ]; then
            echo "BLOCKED: 'jj split <files>' alone still opens \$EDITOR (nano) for the commit message and fails non-interactively. Use 'jj split <files> -m \"<message>\"', or 'JJ_EDITOR=true jj split <files>' followed by 'jj describe -r @- -m \"<message>\"' if the message isn't known yet." >&2
            exit 2
        fi
    fi

    # --- Rule 8: rewriting a commit that already landed -------------------
    if echo "$seg" | grep -qE '^jj[[:space:]].*(edit|abandon|describe|squash|rebase)([[:space:]]|$)'; then
        mapfile -t r8_targets < <(rule8_targets "$seg_raw")
        if [ ${#r8_targets[@]} -gt 0 ]; then
            landed=$(rule8_landed "${r8_targets[@]}")
            if [ -n "$landed" ]; then
                echo "BLOCKED: $landed has already landed (it is in ::default@-). Rewriting a landed commit (jj edit, squash --into/--from/-r, describe -r, rebase -r/-s, abandon) rebases every descendant, can run for minutes and races every other session: that is how the 2026-10-22 divergence storm forked 10,905 commits. Resolve forward instead: make the fix in @ and commit it as a new commit on top (jj describe @ -m \"<title>\" -m \"<why>\", then jj new). Only your own unlanded commits ('<id> ~ ::default@-') may be squashed into. See docs/agent-reference/jj-workspaces.md, 'Never rewrite a landed commit'." >&2
                exit 2
            fi
        fi
    fi

    # --- Rule 9: jj commit/split <path> where no path matches a change ----
    if echo "$seg" | grep -qE '^jj[[:space:]].*(commit|split)([[:space:]]|$)'; then
        mapfile -t r9_paths < <(rule9_paths "$seg_raw")
        if [ ${#r9_paths[@]} -gt 0 ] && [ "$(rule9_nomatch "${r9_paths[@]}")" = "NOMATCH" ]; then
            echo "BLOCKED: none of the given paths (${r9_paths[*]}) match a changed file in this workspace (${WORKSPACE_ROOT:-$JJ_CWD}). jj would only warn ('The given paths do not match any file'), still create an EMPTY described commit and move @ — in the shared checkout that silently rewrites other sessions' ancestry (2026-10-19). The edit most likely lives in another workspace: check 'jj workspace list' and your session workspace path, cd there, and re-run; or fix the path (it is resolved relative to the cwd)." >&2
            exit 2
        fi
    fi

    # --- Rule 7: conflict markers in the diff about to be finalized -------
    if echo "$seg" | grep -qE '^jj[[:space:]]+(describe|commit|squash)([[:space:]]|$)' && \
       ! echo "$seg" | grep -qE -- '(^|[[:space:]])(--help|-h)([[:space:]]|$)'; then
        rev_flag=()
        rev_val=$(echo "$seg" | sed -nE 's/.*[[:space:]](-r|--revision)[[:space:]]+([^[:space:]]+).*/\2/p')
        [ -n "$rev_val" ] && rev_flag=(-r "$rev_val")
        conflict_result=$(rule7_has_conflict_markers "${rev_flag[@]}")
        if [ "$conflict_result" = "CONFLICT" ]; then
            echo "BLOCKED: the diff you're about to describe/commit/squash still contains jj conflict markers (<<<<<<<, >>>>>>>, %%%%%%%, +++++++). Resolve the conflict first — see CLAUDE.md's 'Conflict detection and graceful exit' section." >&2
            exit 2
        fi
    fi
done

exit 0
