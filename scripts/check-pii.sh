#!/usr/bin/env bash
# check-pii.sh BASE HEAD — fail if a commit in BASE..HEAD adds a restricted
# token, in a file, a file name or the commit message. Only added lines count,
# so files that already contain one can still be edited. Hits are reported by
# commit and file, never by content: CI logs are public.
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 BASE HEAD" >&2
  exit 2
fi
cd "$(git rev-parse --show-toplevel)"

list=.github/pii-patterns.txt
private="$HOME/.shell/pii-patterns.txt" # local runs only; CI does not have it
if [ ! -s "$list" ]; then
  echo "FAIL — $list is missing or empty"
  exit 1
fi
files=("$list")
if [ -f "$private" ]; then
  files+=("$private")
fi
pat=$({ grep -hvE '^(#|$)' "${files[@]}" || true; } | paste -sd'|' -)
# A malformed pattern makes grep exit 2, which must not read as "no match".
rc=0
echo "" | grep -qE "$pat" || rc=$?
if [ -z "$pat" ] || [ "$rc" -ne 1 ]; then
  echo "FAIL — invalid pattern list"
  exit 1
fi

# added_lines: a -U0 patch on stdin becomes "file<TAB>added line" rows, plus
# one row per file so its name is checked too.
added_lines() {
  awk '
    /^diff --git / { body = 0 }
    /^@@ /         { body = 1; next }
    !body && /^\+\+\+ / { f = substr($0, 5); sub(/^b\//, "", f); print f "\t"; next }
    body && /^\+/  { print f "\t" substr($0, 2) }
  '
}

# hit_files: the names of the files with a restricted row.
hit_files() {
  { grep -aE "$pat" || true; } | cut -f1 | sort -u
}

diff_flags=(-p -U0 --no-color --no-ext-diff --no-renames)
base=$(git merge-base "$1" "$2")
commits=$(git rev-list "$base..$2")
hits=""

for c in $commits; do
  short=$(git rev-parse --short "$c")
  msg=$(git log -1 --format=%B "$c")
  if grep -qE "$pat" <<<"$msg"; then
    hits+="  $short: commit message"$'\n'
  fi
  found=$(git -c core.quotepath=off diff-tree --root -r --no-commit-id "${diff_flags[@]}" "$c" -- . ":(exclude)$list" | added_lines | hit_files)
  if [ -n "$found" ]; then
    hits+=$(sed "s/^/  $short: /" <<<"$found")$'\n'
  fi
done

# diff-tree prints nothing for a merge commit; the net diff covers an edit made
# while resolving one.
found=$(git -c core.quotepath=off diff "${diff_flags[@]}" "$base" "$2" -- . ":(exclude)$list" | added_lines | hit_files)
if [ -n "$found" ]; then
  hits+=$(sed "s/^/  net diff: /" <<<"$found")$'\n'
fi

if [ -n "$hits" ]; then
  echo "FAIL — restricted tokens added in:"
  printf '%s' "$hits"
  echo "Rewrite the commit; removing the text in a later one leaves it in history."
  exit 1
fi
echo "check-pii: OK ($(git rev-list --count "$base..$2") commit(s))"
