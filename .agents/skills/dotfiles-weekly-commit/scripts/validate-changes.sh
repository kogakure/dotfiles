#!/bin/bash
#
# Validate the uncommitted changes in a git repository after `just update` /
# `just backup`, comparing the working tree against HEAD.
#
# Usage: validate-changes.sh <repo-path>
#
# Reports, per changed or untracked file:
#   DUP     a line in a list-shaped file occurs more often than in HEAD
#   JSON    a .json file that parsed in HEAD no longer parses
#   SIZE    a new or changed file over 5 MB
#   SECRET  an added line that looks like a credential, or that matches
#           $DOTFILES_IDENTITY_PATTERN (optional, set by the user; a fixed
#           string such as part of a personal address) in a public repo
#   DELETE  more than 30 files deleted under one directory (first two levels)
#
# A submodule (e.g. ~/.dotfiles/private) is treated as private: SECRET hits are
# printed as NOTE and do not fail the run, since holding them is its job.
#
# Exit 0 when nothing blocking was found, 1 otherwise, 2 on usage errors.
# Written for bash 3.2 (macOS /bin/bash): no associative arrays, no mapfile.

set -uo pipefail

repo=${1:-}
if [ -z "$repo" ] || ! git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then
    echo "usage: validate-changes.sh <git-repo-path>" >&2
    exit 2
fi
cd "$repo" || exit 2

have() { command -v "$1" >/dev/null 2>&1; }

private=0
[ -n "$(git rev-parse --show-superproject-working-tree 2>/dev/null)" ] && private=1

identity=${DOTFILES_IDENTITY_PATTERN:-}
max_bytes=$((5 * 1024 * 1024))
delete_threshold=30
blocking=0

report() { # level kind file message
    printf '%-6s %-6s %s — %s\n' "$1" "$2" "$3" "$4"
    [ "$1" = "FAIL" ] && blocking=1
    return 0
}

tmp_old=$(mktemp "${TMPDIR:-/tmp}/vc-old.XXXXXX") || exit 2
tmp_new=$(mktemp "${TMPDIR:-/tmp}/vc-new.XXXXXX") || exit 2
trap 'rm -f "$tmp_old" "$tmp_new"' EXIT

# Line-oriented files where a repeated line is a defect rather than syntax.
# Code, Markdown and JSON repeat lines legitimately (`fi`, `}`), so they are
# not checked for duplicates.
is_list_file() {
    case "$1" in
        homebrew/* | packages/* | .doctor-baseline | .lint-baseline) return 0 ;;
        bin/lib/*.manifest | shell/*.spec | config/fish/fish_plugins) return 0 ;;
        .gitignore | */.gitignore | config/git/ignore | zsh_plugins.txt) return 0 ;;
        *.toml | *BACKUP_INFO.txt) return 0 ;;
    esac
    return 1
}

# Meaningful lines only: trimmed, non-blank, not a comment, not a lone TOML
# table header (`[tools]` legitimately appears once per table).
significant_lines() {
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' |
        grep -v -e '^$' -e '^#' -e '^//' -e '^\[[^]=]*\]$' || true
}

# Lines whose count rose compared with HEAD. A duplicate that was already
# there is old news; a new one means a script appended instead of rewriting.
check_duplicates() { # file in-head(0|1)
    local f=$1 line old_n new_n
    if [ "$2" -eq 1 ]; then
        git show "HEAD:$f" 2>/dev/null | significant_lines | sort | uniq -c >"$tmp_old"
    else
        : >"$tmp_old"
    fi
    significant_lines <"$f" | sort | uniq -c | awk '$1 > 1' >"$tmp_new"
    while read -r new_n line; do
        old_n=$(awk -v l="$line" '{ c = $1; sub(/^[[:space:]]*[0-9]+[[:space:]]/, ""); if ($0 == l) { print c; exit } }' "$tmp_old")
        old_n=${old_n:-0}
        if [ "$new_n" -gt "$old_n" ]; then
            report FAIL DUP "$f" "'$line' now ${new_n}x (was ${old_n}x)"
        fi
    done <"$tmp_new"
}

check_json() {
    local f=$1
    have jq || return 0
    jq empty "$f" >/dev/null 2>&1 && return 0
    # Only a regression if HEAD's copy parsed: JSONC files never do.
    if git show "HEAD:$f" 2>/dev/null | jq empty >/dev/null 2>&1; then
        report FAIL JSON "$f" "parsed in HEAD, does not parse now"
    fi
}

check_size() {
    local f=$1 bytes
    bytes=$(wc -c <"$f" | tr -d ' ')
    if [ "$bytes" -gt "$max_bytes" ]; then
        report FAIL SIZE "$f" "$((bytes / 1024 / 1024)) MB — should this be committed?"
    fi
}

secret_re='(gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|sk-ant-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9]{32,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|lin_api_[A-Za-z0-9]{20,}|AIza[0-9A-Za-z_-]{35}|-----BEGIN [A-Z ]*PRIVATE KEY-----)'

check_secrets() { # file in-head(0|1)
    local f=$1 added hits
    if [ "$2" -eq 1 ]; then
        added=$(git diff -U0 HEAD -- "$f" 2>/dev/null | grep '^+' | grep -v '^+++' || true)
    else
        added=$(cat "$f" 2>/dev/null || true)
    fi
    [ -n "$added" ] || return 0
    hits=$(printf '%s\n' "$added" | grep -Eo "$secret_re" | cut -c1-12 | sort -u | head -3 | tr '\n' ' ' || true)
    if [ -n "$hits" ]; then
        if [ "$private" -eq 1 ]; then
            report NOTE SECRET "$f" "credential-like string in a private file: ${hits}…"
        else
            report FAIL SECRET "$f" "credential-like string in a PUBLIC file: ${hits}…"
        fi
    fi
    if [ "$private" -eq 0 ] && [ -n "$identity" ] &&
        printf '%s\n' "$added" | grep -qiF -- "$identity"; then
        report FAIL SECRET "$f" "matches DOTFILES_IDENTITY_PATTERN in a PUBLIC file — identity belongs in private/"
    fi
}

# Paths are read NUL-separated: without -z git quotes any path holding
# non-ASCII or special characters ("caf\303\251.json"), the quoted name does
# not exist on disk, and the file would be skipped unchecked.
checked=0
while IFS= read -r -d '' f; do
    [ -n "$f" ] || continue
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then
        # Deleted files exist in HEAD and are counted below; anything else
        # that cannot be found was not checked, which must not pass silently.
        git cat-file -e "HEAD:$f" 2>/dev/null && continue
        report FAIL PATH "$f" "listed as changed but not found on disk — not checked"
        continue
    fi
    [ -L "$f" ] && continue
    [ -d "$f" ] && continue # a submodule pointer; validated in its own run
    checked=$((checked + 1))
    in_head=1
    git cat-file -e "HEAD:$f" 2>/dev/null || in_head=0

    check_size "$f"
    case "$f" in
        *.json) check_json "$f" ;;
    esac
    grep -Iq . "$f" 2>/dev/null || continue # text files only from here on
    is_list_file "$f" && check_duplicates "$f" "$in_head"
    check_secrets "$f" "$in_head"
done < <(
    git diff --name-only -z HEAD --
    git ls-files -z --others --exclude-standard
)

# Mass deletions, grouped by the first two path components.
deleted=$(git -c core.quotePath=false diff --name-only --diff-filter=D HEAD -- |
    awk -F/ '{ print (NF > 2 ? $1 "/" $2 : $1) }' | sort | uniq -c |
    awk -v t="$delete_threshold" '$1 > t')
if [ -n "$deleted" ]; then
    while read -r n dir; do
        report FAIL DELETE "$dir" "$n files deleted — mirror churn, or a lost backup?"
    done <<EOF
$deleted
EOF
fi

ndel=$(git diff --name-only --diff-filter=D HEAD -- | wc -l | tr -d ' ')
mode=public
[ "$private" -eq 1 ] && mode=private
echo "checked $checked changed/untracked file(s), $ndel deletion(s) in $(pwd) [$mode]"
if [ "$blocking" -eq 1 ]; then
    echo "result: BLOCKING findings above — fix or explain before committing"
    exit 1
fi
echo "result: ok"
exit 0
