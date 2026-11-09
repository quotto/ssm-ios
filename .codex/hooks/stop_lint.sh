#!/bin/sh

input=$(cat)
retry=false
if printf '%s' "$input" | grep -Eq '"stop_hook_active"[[:space:]]*:[[:space:]]*true'; then
    retry=true
fi

stop_with_error() {
    if command -v jq >/dev/null 2>&1 && details=$(printf '%s\n' "$1" | tail -n 40 | jq -Rs .); then
        printf '{"continue":false,"stopReason":"SwiftLint check failed","systemMessage":%s}\n' "$details"
    else
        printf '{"continue":false,"stopReason":"SwiftLint check failed","systemMessage":"SwiftLintの検査が失敗しました。直前のLint出力を確認してください。"}\n'
    fi
    exit 0
}

fail() {
    if [ "$retry" = true ]; then
        stop_with_error "$1"
    fi
    printf '%s\n' "$1" >&2
    exit 2
}

cd "$(dirname "$0")/../.." || fail 'リポジトリのルートへ移動できませんでした。'
files=$(mktemp) || fail '差分一覧の一時ファイルを作成できませんでした。'
trap 'rm -f "$files"' 0

git diff --name-only --diff-filter=ACMR -z HEAD -- '*.swift' > "$files" || fail 'Git差分を取得できませんでした。'
git ls-files --others --exclude-standard -z -- '*.swift' >> "$files" || fail '未追跡ファイルを取得できませんでした。'
[ -s "$files" ] || exit 0

command -v swiftlint >/dev/null 2>&1 || fail 'SwiftLintが見つかりません。SwiftLintをインストールしてください。'

if output=$(xargs -0 swiftlint lint --strict --no-cache < "$files" 2>&1); then
    exit 0
fi

if [ "$retry" = true ]; then
    fail "$output"
fi

printf '%s\n' "$output" >&2
printf '\nSwiftLint違反を修正して再実行してください。再失敗時はフックが応答を停止します。\n' >&2
exit 2
