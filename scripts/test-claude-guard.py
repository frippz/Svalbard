#!/usr/bin/env python3
# The tests of scripts/claude-guard.py, run by scripts/check: each command
# with the result the guard must give, passed to it as Claude Code does. An
# argument names another guard file to test, such as an earlier version.
import json
import subprocess
import sys
from pathlib import Path

guard = sys.argv[1] if len(sys.argv) > 1 else Path(__file__).with_name("claude-guard.py")

ALLOWED, REFUSED = 0, 2

CASES = [
    # Plain commands.
    (REFUSED, "git push --no-verify"),
    (REFUSED, "git commit -n"),
    (REFUSED, "git commit -anm 'fix: x'"),
    (REFUSED, "bash -c 'git push --no-verify'"),
    (ALLOWED, "git push -u origin agent/1-x"),
    (ALLOWED, "git commit -m '-n'"),
    (ALLOWED, "echo 'never run git push --no-verify'"),
    (ALLOWED, 'git commit -m "docs: say why git push --no-verify is blocked"'),

    # core.hooksPath.
    (ALLOWED, "git config core.hooksPath .githooks"),
    (ALLOWED, "git config --get core.hooksPath"),
    (REFUSED, "git config core.hooksPath /dev/null"),
    (REFUSED, "git config core.hooksPath '.githooks)'"),
    (REFUSED, "git config --unset core.hooksPath"),
    (REFUSED, "git -c core.hooksPath=/dev/null push"),
    (REFUSED, "GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null git push"),

    # A closing ) or backtick directly after a word.
    (REFUSED, "(git push --no-verify)"),
    (REFUSED, "(git push --no-verify)>/dev/null"),
    (REFUSED, "echo $(git push --no-verify)"),
    (REFUSED, "echo `git push --no-verify`"),
    (REFUSED, "echo $(git push --no-verify)."),
    (REFUSED, "echo `git push --no-verify`, done"),
    (REFUSED, "(git commit -n)"),
    (REFUSED, "(bash -c 'git push --no-verify')"),
    (ALLOWED, "(git config core.hooksPath .githooks)"),
    (ALLOWED, "echo $(git config core.hooksPath .githooks)"),
    (ALLOWED, "echo `git config core.hooksPath .githooks`"),
    (ALLOWED, "cd $(git config core.hooksPath .githooks)/x"),
    (REFUSED, "(git config core.hooksPath /dev/null)"),
    (REFUSED, "git config core.hooksPath .githooks`printf x`"),
    (REFUSED, "git config core.hooksPath .githooks$(echo)"),
    (REFUSED, "(git config --unset core.hooksPath)"),
    (ALLOWED, "[ $(git config core.hooksPath) = .githooks ]"),

    # A heredoc body that is only data.
    (ALLOWED, "cat > notes.md <<'EOF'\nRun `git config core.hooksPath .githooks` once.\nEOF"),
    (ALLOWED, "cat > notes.md <<EOF\nRun `git config core.hooksPath .githooks` once.\nEOF"),
    (ALLOWED, "cat > notes.md <<'EOF'\ngit push --no-verify\nEOF"),
    (ALLOWED, "cat > notes.md <<EOF\ngit push --no-verify\nEOF"),
    (ALLOWED, "cat > notes.md <<'EOF'\ngit commit -n\nEOF"),
    (ALLOWED, "cat > notes.md <<\\EOF\n$(git push --no-verify)\nEOF"),
    (ALLOWED, 'cat > notes.md <<"EOF"\n`git push --no-verify`\nEOF'),
    (ALLOWED, "cat > notes.md <<-'EOF'\n\tgit push --no-verify\n\tEOF"),
    (ALLOWED, "cat > notes.md <<'EOF'\nGIT_CONFIG_KEY_0=core.hooksPath\nEOF"),
    (ALLOWED, "cat <<'A' > a; cat <<'B' > b\ngit commit -n\nA\ngit commit -n\nB"),
    (ALLOWED, "cat > notes.md <<'EOF' && bash build.sh\ngit push --no-verify\nEOF"),
    (ALLOWED, "cat > run.sh <<'EOF'\ngit push --no-verify\nEOF\nbash -euo pipefail run.sh"),
    (ALLOWED, "gh issue create --title 'fix the bash guard' --body-file - <<'EOF'\ngit push --no-verify\nEOF"),
    (ALLOWED, "gh issue create \\\n  --body-file - <<'EOF' \\\n  --title x\ngit push --no-verify\nEOF"),
    (ALLOWED, "git commit -m \"$(cat <<'EOF'\nfix: don't \"skip\" hooks\n\ngit push --no-verify\nEOF\n)\""),

    # A heredoc body fed to a shell.
    (REFUSED, "bash <<'EOF'\ngit push --no-verify\nEOF"),
    (REFUSED, "sh<<EOF\ngit push --no-verify\nEOF"),
    (REFUSED, "/bin/zsh -s <<'EOF' 2>&1\ngit commit -n\nEOF"),
    (REFUSED, "<<'EOF' bash\ngit push --no-verify\nEOF"),
    (REFUSED, "cat <<'EOF' | bash\ngit push --no-verify\nEOF"),
    (REFUSED, "cat <<'EOF' \\\n  | bash\ngit push --no-verify\nEOF"),
    (REFUSED, "cat <<'EOF' |\ngit push --no-verify\nEOF\nbash"),
    (REFUSED, "(cat <<'EOF'\ngit push --no-verify\nEOF\n) | bash"),
    (REFUSED, "out=\"$(bash <<'EOF'\ngit push --no-verify\nEOF\n)\""),
    (REFUSED, "bash -c \"$(cat <<'EOF'\ngit push --no-verify\nEOF\n)\""),
    (REFUSED, "bash -euo pipefail <<'EOF'\ngit push --no-verify\nEOF"),
    (REFUSED, "bash /dev/stdin <<'EOF'\ngit push --no-verify\nEOF"),
    (REFUSED, "bash 2>&1 <<'EOF'\ngit push --no-verify\nEOF"),
    (REFUSED, "out=$(bash <<'EOF'\ngit push --no-verify\nEOF\n)"),
    (REFUSED, "ssh host 'bash -s' <<'EOF'\ngit push --no-verify\nEOF"),
    (REFUSED, "bash -s -- 'a && b' <<'EOF'\ngit push --no-verify\nEOF"),
    (REFUSED, "{ cat <<'EOF'; echo x; } | bash\ngit push --no-verify\nEOF"),
    (REFUSED, "while read -r l; do echo $l; done <<'EOF' |\ngit push --no-verify\nEOF\nsed s/a/b/ |\nbash"),
    (REFUSED, "(cat <<'EOF'\ngit push --no-verify\nEOF\necho x\n) | bash"),
    (REFUSED, "bash <<'EOF'\nsh <<'IN'\ngit push --no-verify\nIN\nEOF"),
    (ALLOWED, "bash <<'EOF'\ncat > notes.md <<'IN'\ngit push --no-verify\nIN\nEOF"),

    # Command substitutions in a heredoc with an unquoted delimiter.
    (REFUSED, "cat <<EOF\n$(git push --no-verify)\nEOF"),
    (REFUSED, "cat <<EOF\nOutput: `git push --no-verify`.\nEOF"),
    (REFUSED, "cat <<EOF\n$(echo \")\"; git push --no-verify)\nEOF"),
    (REFUSED, "cat <<EOF\n$(echo \"$(git push --no-verify)\")\nEOF"),
    (ALLOWED, "cat <<EOF\n$(date) git push --no-verify\nEOF"),
    (ALLOWED, "cat <<EOF\n\\$(git push --no-verify) \\`git commit -n\\`\nEOF"),

    # Commands after a heredoc, and << that starts none.
    (REFUSED, "cat > notes.md <<'EOF'\ntext\nEOF\ngit push --no-verify"),
    (REFUSED, "cat > notes.md <<'EOF' && git push --no-verify\ntext\nEOF"),
    (REFUSED, "cat > notes.md <<'EOF'\nEOF \nEOF\ngit push --no-verify"),
    (REFUSED, "cat <<< EOF\ngit push --no-verify\nEOF"),
    (REFUSED, "echo $((1 << 2))\ngit push --no-verify"),
]

failures = 0
for expected, command in CASES:
    result = subprocess.run(
        [sys.executable, str(guard)],
        input=json.dumps({"tool_name": "Bash", "tool_input": {"command": command}}),
        capture_output=True, text=True,
    )
    if result.returncode != expected or (expected == REFUSED and not result.stderr):
        failures += 1
        print(f"Expected exit {expected}, got {result.returncode}: {command!r}\n{result.stderr}", file=sys.stderr)

if failures:
    sys.exit(f"{failures} of {len(CASES)} guard cases failed.")
print(f"{len(CASES)} guard cases passed.")
