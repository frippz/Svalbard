#!/usr/bin/env python3
# Claude Code PreToolUse hook for Bash: blocks Git commands that skip the
# repository's Git hooks (--no-verify or an abbreviation of it, -n on git
# commit, or pointing core.hooksPath elsewhere through -c, --config-env,
# GIT_CONFIG_* or git config), so AGENTS.md#git-workflow stays enforced.
# Configured in .claude/settings.json. Python because the repo has no Node,
# and macOS ships python3 with the Xcode command line tools. Its cases are in
# scripts/test-claude-guard.py.
import json
import re
import sys

command = (json.load(sys.stdin).get("tool_input") or {}).get("command") or ""

TOKEN = re.compile(
    r"""(&&|\|\||[;|&\n])|(?:'[^']*'|"(?:\\.|[^"\\])*"|[^\s;&|'"])+"""
)
QUOTED = re.compile(r"""'([^']*)'|"((?:\\.|[^"\\])*)\"""")
# The end of a subshell or substitution stuck to a word, outside quotes, with
# any redirection stuck to it in turn.
CLOSER = re.compile(r"""[)`]+(?:\d*[<>][^'"]*)?$""")
# A heredoc operator and its delimiter, but not a <<< here-string.
HEREDOC = re.compile(r"""(?<!<)<<(?!<)(-?)[ \t]*((?:'[^']*'|"[^"]*"|\\.|[^\s;&|<>()'"`\\])+)""")
SUBSTITUTION = re.compile(r"\\.|`((?:\\.|[^`\\])*)`|\$\(", re.S)
PAREN = re.compile(r"""\\.|'[^']*'|"(?:\\.|[^"\\])*"|([()])""", re.S)


class Word(str):
    """A word without its quotes; `bare` also leaves out a closer stuck to it."""

    def __new__(cls, raw):
        word = super().__new__(cls, unquote(raw))
        word.bare = unquote(CLOSER.sub("", raw))
        return word


def unquote(word):
    def strip(match):
        single, double = match.group(1), match.group(2)
        return single if single is not None else re.sub(r"\\(.)", r"\1", double)

    return QUOTED.sub(strip, word)


def simple_commands(text):
    """Splits a command into simple commands of words, with shell quotes removed."""
    commands = [[]]
    for match in TOKEN.finditer(text):
        if match.group(1):
            commands.append([])
        else:
            commands[-1].append(Word(match.group(0)))
    return commands


def substitutions(text):
    """The commands in $(...) and backticks, where no other quoting applies."""
    found = []
    for match in SUBSTITUTION.finditer(text):
        if match.group(1) is not None:
            found.append(match.group(1))
        elif match.group(0) == "$(":
            depth, end = 1, len(text)
            for paren in PAREN.finditer(text, match.end()):
                depth += {"(": 1, ")": -1}.get(paren.group(1), 0)
                if depth == 0:
                    end = paren.start()
                    break
            found.append(text[match.end():end])
    return found


def feeds_shell(before, after, following):
    """Whether the pipeline around a heredoc operator runs a shell.

    `before` and `after` are the operator's line on either side of it, and
    `following` is the line after the body, where the pipeline may go on.
    """
    parts = [re.split(r"&&|\|\||;", before)[-1], re.split(r"&&|\|\||;", after)[0]]
    if after.rstrip().endswith("|") or following.lstrip().startswith((")", "}")):
        parts.append(re.split(r"&&|\|\||;", following)[0])
    return any(
        is_shell(word.bare)
        for part in parts
        # A quote that opens a substitution closes after the body, not here.
        for words in simple_commands(re.sub(r"[<>]", " ", part.replace('"$(', " $(")))
        for word in words
    )


def split_heredocs(text):
    """The text without its heredoc bodies, and what a shell runs from them.

    Reads lines, not quotes, so that it also finds the heredoc in
    "$(cat <<'EOF' ...)". A << without a closing line is no heredoc, such as
    a shift in $((1 << 2)), and its text stays.
    """
    lines = text.split("\n")
    kept, run = [], []
    i = 0
    while i < len(lines):
        line = lines[i]
        kept.append(line)
        i += 1
        # The body starts after the continued lines.
        while line.endswith("\\") and i < len(lines):
            kept.append(lines[i])
            line = line[:-1] + lines[i]
            i += 1
        bodies = []
        for match in HEREDOC.finditer(line):
            tabs, word = match.groups()
            delimiter = re.sub(r"\\(.)", r"\1", unquote(word))
            end = next(
                (j for j in range(i, len(lines))
                 if (lines[j].lstrip("\t") if tabs else lines[j]) == delimiter),
                None,
            )
            if end is not None:
                bodies.append((match, "\n".join(lines[i:end])))
                i = end + 1
        following = lines[i] if i < len(lines) else ""
        for match, body in bodies:
            if feeds_shell(line[:match.start()], line[match.end():], following):
                run.append(body)
            if not re.search(r"""['"\\]""", match.group(2)):
                run += substitutions(body)
    return "\n".join(kept), run


# Global git options that take the next word as their value.
GIT_VALUE_OPTIONS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env"}
# git commit options that take the next word, or the rest of a short
# option cluster, as their value.
COMMIT_SHORT_VALUE_OPTIONS = "mFCcSt"
COMMIT_LONG_VALUE_OPTIONS = {
    "--message", "--file", "--reuse-message", "--reedit-message", "--template",
    "--author", "--date", "--fixup", "--squash", "--trailer",
}


def program(word):
    """A command word with any subshell or substitution opener removed."""
    return word.lstrip("($`{")


def is_shell(word):
    return bool(re.search(r"(^|/)(ba|z)?sh$", program(word)))


def is_no_verify(arg):
    """--no-verify, or an abbreviation of it that git still accepts."""
    return len(arg.bare) >= len("--no-ver") and "--no-verify".startswith(arg.bare)


def sets_hooks_path(option, value):
    """A global option that overrides core.hooksPath for one command."""
    if option == "-c" or option == "--config-env":
        return bool(re.match(r"core\.hookspath=", value, re.I))
    return bool(re.match(r"(-c|--config-env=)core\.hookspath=", option, re.I))


def changes_hooks_path(args):
    """`git config` pointing core.hooksPath anywhere but .githooks, or unsetting it."""
    key = next((i for i, a in enumerate(args) if a.bare.lower() == "core.hookspath"), None)
    if key is None:
        return False
    if any(a in ("--unset", "--unset-all", "unset") for a in args[:key]):
        return True
    if any(a in ("--get", "--get-all", "get") for a in args[:key]):
        return False
    if args[key] != args[key].bare:  # The command ends at the key: a read.
        return False
    rest = [a for a in args[key + 1:] if not a.startswith("-")]
    return bool(rest) and rest[0].bare != ".githooks"


def skips_hooks(words):
    start = next((i for i, w in enumerate(words) if re.search(r"(^|/)git$", program(w))), -1)
    if start == -1:
        return shell_command_skips_hooks(words)

    index = start + 1
    while index < len(words) and words[index].startswith("-"):
        option = words[index]
        nxt = words[index + 1] if index + 1 < len(words) else ""
        if sets_hooks_path(option, nxt):
            return True
        if option in GIT_VALUE_OPTIONS:
            index += 1
        index += 1
    subcommand = words[index] if index < len(words) else None
    args = words[index + 1:]
    if subcommand == "config":
        return changes_hooks_path(args)
    if subcommand != "commit":
        return any(map(is_no_verify, args))

    i = 0
    while i < len(args):
        arg = args[i]
        if arg == "--":
            return False
        if is_no_verify(arg):
            return True
        if arg in COMMIT_LONG_VALUE_OPTIONS:
            i += 1
        elif re.match(r"-[^-]", arg):
            flags = arg[1:]
            for position, flag in enumerate(flags):
                if flag == "n":
                    return True
                if flag in COMMIT_SHORT_VALUE_OPTIONS:
                    if position == len(flags) - 1:
                        i += 1
                    break
        i += 1
    return False


def shell_command_skips_hooks(words):
    """Checks the script of `sh -c`, `bash -lc`, `zsh -c` and the like."""
    if not words or not is_shell(words[0]):
        return False
    flag = next((i for i, w in enumerate(words) if re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", w)), None)
    if flag is None or flag + 1 >= len(words):
        return False
    return script_skips_hooks(words[flag + 1])


# Environment configuration git reads for every command, set inline or exported.
ENV_HOOKS_PATH = re.compile(
    r"""GIT_CONFIG_(?:KEY_\d+|PARAMETERS)=['"]*\S*core\.hookspath""", re.I
)


def script_skips_hooks(text):
    """Checks a script's commands, with those that run from its heredocs."""
    text, run = split_heredocs(text)
    return (
        bool(ENV_HOOKS_PATH.search(text))
        or any(map(skips_hooks, simple_commands(text)))
        or any(map(script_skips_hooks, run))
    )


if script_skips_hooks(command):
    print(
        "Blocked: this Git command skips the repository's Git hooks (--no-verify, "
        "-n on git commit, or a core.hooksPath change), which enforce "
        "AGENTS.md#git-workflow. Run it without that option.",
        file=sys.stderr,
    )
    sys.exit(2)
