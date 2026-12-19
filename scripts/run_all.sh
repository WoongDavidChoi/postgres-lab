#!/bin/bash
# 사용법: bash run_all.sh   (서버에서. 실습 환경을 정리한 뒤 모든 시나리오를 순서대로 실행한다)
cd /root/pg-handson && rm -f ALL_DONE
bash cleanup.sh > cleanup.log 2>&1
for p in 00_03 04_05 06_07 08_09 10_12; do
  bash run.sh scenarios_$p.txt > out_$p.md 2> run_$p.log
done
touch ALL_DONE
