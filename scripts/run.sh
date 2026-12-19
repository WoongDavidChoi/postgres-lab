#!/bin/bash
# 사용법: bash run.sh scenarios.txt > output.md
# "### 제목" 단위로 명령을 잘라 같은 셸에서 실행하고, 입력/출력/exit code를 마크다운으로 남긴다.
SRC=$(realpath "$1"); TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
awk -v d="$TMP" '/^## /{n++; f=sprintf("%s/%03d.sec",d,n); print > f; next}
 /^### /{n++; f=sprintf("%s/%03d.cmd",d,n); print > f; next} n{print > f}' "$SRC"
__main() {
  for __f in "$TMP"/*.{sec,cmd}; do echo "$__f"; done | sort > "$TMP.list"
  while read -r __f <&9; do
    if [[ $__f == *.sec ]]; then printf '\n'; cat "$__f"; continue; fi
    head -1 "$__f"; __c=$(tail -n +2 "$__f")
    printf '\n```bash\n%s\n```\n\n' "$__c"
    echo "$(date +%T) $(head -1 "$__f")" >&2
    eval "$__c" > "$TMP.out" 2>&1 < /dev/null; __rc=$?
    printf '```text\n'; cat "$TMP.out"; printf '\n```\n\n(exit code: %s)\n\n' "$__rc"
  done 9< "$TMP.list"; rm -f "$TMP.out" "$TMP.list"
}
__main > "$TMP.md"
# 실습용 비밀번호를 가린다
PW=$(cat /root/pg-handson/.pw 2>/dev/null)
if [[ -n $PW ]]; then sed "s/$PW/<PASSWORD>/g" "$TMP.md"; else cat "$TMP.md"; fi
rm -f "$TMP.md"
