# jj-discipline-guard

PreToolUse hook that blocks unsafe Jujutsu (jj) commands from AI sessions: subagent history rewrites, bare squash, split without a message, workspace add inside a session, bodiless commit messages.

A guard that blocks, never rewrites: it refuses the unsafe form of a jj command and prints the fix, and the agent re-issues the safe form. Fails closed on a parse it cannot trust.

Blocks (exit 2): a subagent running a mutating jj verb; `jj -R <path>` with a checkout-mutating verb outside the real workspace; `jj workspace add` from inside a session; bare `jj squash`; `jj split` without `-m`; commit messages with no body.

Needs `bash`, `jq`, `python3`, `jj`. Config: `RULE_TOOLKIT_STATE_DIR` for nonce records (default `${XDG_STATE_HOME:-~/.local/state}/rule-toolkit`). A blocked-but-legitimate command mints an override nonce the owner approves.

## Install

```
/plugin marketplace add Noah-Silvera/jj-discipline-guard
/plugin install jj-discipline-guard@jj-discipline-guard
```

Part of the rule-enforcement toolkit for Claude Code (fail closed, block and never rewrite, ratchet baselines, report a bypass instead of using it). MIT licensed.
