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

QUOTES = r"""\$'(?:\\.|[^'\\])*'|'[^']*'|"(?:\\.|[^"\\])*"|\\."""
WORD = rf"""(?:{QUOTES}|[^\s;&|<>'"\\])+"""
REDIRECTION = rf"\d*(?:&>>?|<<<|<<-?|<>|>>|>\||[<>]&?)[ \t]*(?:{WORD})?"
TOKEN = re.compile(rf"({REDIRECTION})|(&&|\|\||[;|&\n])|{WORD}")
QUOTED = re.compile(
    r"""\$'((?:\\.|[^'\\])*)'|'([^']*)'|"((?:\\.|[^"\\])*)"|\\(.)""", re.S
)
# A word up to the ), outside quotes, that closes a subshell.
UNCLOSED = re.compile(rf"""(?:{QUOTES}|[^'")\\])*""")
# A heredoc operator and its delimiter, but not a <<< here-string.
HEREDOC = re.compile(r"""(?<!<)<<(?!<)(-?)[ \t]*((?:'[^']*'|"[^"]*"|\\.|[^\s;&|<>()'"`\\])+)""")
# What matters when looking for substitutions: escapes and continued lines,
# simple ${...}, '...' and $'...', a # and the rest of its line, backticks, the
# openers of substitutions, and the characters that change the nesting.
SYNTAX = re.compile(
    r"""\\.|\$\{[^}'"`$]*\}|\$'(?:\\.|[^'\\])*'|'[^']*'|\#[^\n]*"""
    r"""|`((?:\\.|[^`\\])*)`|[$<>]\(|["()]""",
    re.S,
)
# A shell that may read commands from a heredoc, so not one that only runs a
# script file, such as `bash -x build.sh`. It ignores quotes, for `ssh host
# 'bash -s'`, so prose ending in "bash" also counts; that errs towards checking.
SHELL_READER = re.compile(
    r"""(?<![\w.-])(?:ba|z)?sh(?![\w./=-])
    (?!
        (?: SPACE (?: [-+](?!\w*[cs])\w*[oO] SPACE \w+ | -(?!\w*[csoO])\w+ | --\w[\w-]* ) )*
        SPACE ["']?(?!/dev/|\d*[<>])[\w.~/$]
    )""".replace("SPACE", r"(?:[ \t]|\\\n)+"),
    re.X,
)


class Word(str):
    """A word without its quotes; `bare` also ends before a closing )."""

    def __new__(cls, raw):
        word = super().__new__(cls, unquote(raw))
        word.bare = unquote(UNCLOSED.match(raw).group(0))
        return word


def unquote(word):
    def strip(match):
        ansi, single, double, escaped = match.groups()
        if ansi is not None:
            return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m[1], m[1]), ansi, flags=re.S)
        if double is not None:
            return re.sub(r"\\(.)", r"\1", double)
        return single if single is not None else escaped

    return QUOTED.sub(strip, word)


def simple_commands(text):
    """Splits a command into simple commands of words, with shell quotes and
    redirections removed."""
    commands = [[]]
    for match in TOKEN.finditer(text):
        redirection, separator = match.groups()
        # \; separates too, so that each -exec of a find is checked by itself.
        if separator or match.group(0) == r"\;":
            commands.append([])
        elif not redirection:
            commands[-1].append(Word(match.group(0)))
    return commands


def split_substitutions(text, start=0, heredoc=False):
    """The text with its continued lines joined and each substitution replaced
    by $_, the scripts in those substitutions, and where it ends: at the ) that
    closes it, when `start` is not 0. Text after a # stays, without
    unpaired quotes, and its substitutions are not taken out.

    The body of an unquoted heredoc has substitutions, but no quotes or comments.
    """
    kept, scripts = [], []
    quoted = heredoc
    depth = 0
    position = start
    while match := SYNTAX.search(text, position):
        kept.append(text[position:match.start()])
        # A comment starts only where a word does.
        before = next(filter(None, reversed(kept)), " ")
        in_word = before[0] == "\\" or before[-1] not in " \t\n;&|()"
        position = match.end()
        found = match.group(0)
        if match.group(1) is not None:
            escapes = r'\\([`$\\"])' if quoted and not heredoc else r"\\([`$\\])"
            scripts.append(re.sub(escapes, r"\1", match.group(1)))
            found = "$_"
        elif found == "$(" or (found in ("<(", ">(") and not quoted):
            position = split_substitutions(text, match.end())[2]
            scripts.append(text[match.end():position])
            position += 1
            found = "$_"
        elif found == "\\\n":
            found = ""
        elif (quoted and found[0] in "$'#") or (in_word and found[0] == "#"):
            # Plain text: look again after it.
            position = match.start() + 1
            found = found[0]
        elif found[0] == "#":
            # Text that only looks like a comment, as in ${x:-"${y%% #*}"}, may
            # have flags after it, so it stays; but the apostrophe in a real one
            # would pair up with a quote on a later line, so unpaired quotes go.
            found = re.sub(rf"""({QUOTES})|['"]""", lambda m: m[1] or "", found)
        elif found == '"':
            quoted = heredoc or not quoted
        elif found == "(" and not quoted:
            depth += 1
        elif found == ")" and not quoted:
            if start and not depth:
                return "".join(kept), scripts, match.start()
            depth -= 1
        kept.append(found)
    return "".join(kept) + text[position:], scripts, len(text)


def split_heredocs(text):
    """The text without its heredoc bodies, and the scripts run from them.

    Reads lines, not quotes, so that it also finds the heredoc in
    "$(cat <<'EOF' ...)". A << without a closing line is no heredoc, such as
    a shift in $((1 << 2)), and its text stays.
    """
    lines = text.split("\n")
    kept, bodies = [], []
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
        for match in HEREDOC.finditer(line):
            tabs, word = match.groups()
            delimiter = re.sub(r"\\(.)", r"\1", unquote(word))
            end = next(
                (j for j in range(i, len(lines))
                 if (lines[j].lstrip("\t") if tabs else lines[j]) == delimiter),
                None,
            )
            if end is not None:
                bodies.append((word, "\n".join(lines[i:end])))
                i = end + 1
    kept = "\n".join(kept)
    fed_to_shell = SHELL_READER.search(kept)
    scripts = []
    for word, body in bodies:
        if fed_to_shell:
            scripts.append(body)
        if not re.search(r"""['"\\]""", word):
            scripts += split_substitutions(body, heredoc=True)[1]
    return kept, scripts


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
    """A command word with any subshell opener removed, and any substitution
    opener, since split_substitutions leaves those after a # in place."""
    return word.lstrip("($`{")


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
    if rest and rest[0] == ")" and not rest[0].bare:  # The end of a subshell.
        return False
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
        end = args.index("--") if "--" in args else len(args)
        return any(map(is_no_verify, args[:end]))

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
    """Checks the script of `sh -c`, `bash -lc`, `zsh -c`, `eval` and the like."""
    if words and program(words[0]) == "eval":
        return script_skips_hooks(" ".join(words[1:]))
    if not words or not re.search(r"(^|/)(ba|z)?sh$", program(words[0])):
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
    """Checks a script's commands, with those that run from its heredocs and
    substitutions."""
    text, scripts = split_heredocs(text)
    text, substituted, _ = split_substitutions(text)
    scripts += substituted
    return (
        bool(ENV_HOOKS_PATH.search(text))
        or any(map(skips_hooks, simple_commands(text)))
        or any(map(script_skips_hooks, scripts))
    )


if script_skips_hooks(command):
    print(
        "Blocked: this Git command skips the repository's Git hooks (--no-verify, "
        "-n on git commit, or a core.hooksPath change), which enforce "
        "AGENTS.md#git-workflow. Run it without that option.",
        file=sys.stderr,
    )
    sys.exit(2)
