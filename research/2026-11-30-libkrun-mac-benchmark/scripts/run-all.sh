#!/bin/bash
# run-all.sh STEP...: runs the study's steps in order, each writing under raw/. From scratch:
#   scripts/run-all.sh functional memory gap fork probe disk avf memory2
# Every timed block takes the shared measuring lock itself.
#
# Steps:
#   functional    measurements 1 and 3
#   memory        round 1 of the memory step: off, default, replace
#   gap           where an idle computer's memory goes (mem-gap.sh)
#   fork          measurement 2: 10 iterations of each way of forking
#   fork-source   the fork step's source and writer, booted to print how fast it writes; no fork
#   probe         3 boots: where the time to the first SSH command goes
#   disk          measurement 5: 6 rounds, 2 repetitions per boot
#   avf           round 1 of Apple's Virtualization framework, without and with the balloon
#   memory2       round 2 of off, default, replace
# The steps that resumed runs of this study after they were stopped (raw/run-all*.log says when):
#   memory-rest      round 1's touchdrop of replace and off, and its work scenario
#   memory-off-work  round 1's work scenario of off
#   fork-cont        the fork step from iteration 2 to 10
#   disk-rest        the disk step's rounds 2 to 6, each round under one hold of the lock
#   disk-rest2       rounds 3 to 6
#   avf-short        avf, touch and work scenarios only
#   memory2-work     memory2, work scenario only
cd "$(dirname "$0")/.." || exit 1
for step in "$@"; do
  echo "== $step $(date +%T) load $(sysctl -n vm.loadavg)"
  case "$step" in
    functional) bash scripts/functional.sh raw/functional > /dev/null 2>&1 ;;
    memory) bash scripts/memory.sh 1 raw/memory off default replace >> raw/memory-r1.log 2>&1 ;;
    memory-rest)
      SCEN=touchdrop bash scripts/memory.sh 1 raw/memory replace off >> raw/memory-r1.log 2>&1
      SCEN=work bash scripts/memory.sh 1 raw/memory off default replace >> raw/memory-r1.log 2>&1 ;;
    gap) bash scripts/mem-gap.sh raw/memory-gap > /dev/null 2>&1 ;;
    fork) python3 -I scripts/fork.py 10 raw/fork > raw/fork.log 2>&1 ;;
    fork-cont) python3 -I scripts/fork.py 11 raw/fork 2 >> raw/fork.log 2>&1 ;;
    fork-source) python3 -I scripts/fork.py 0 raw/fork-source > raw/fork-source.log 2>&1 ;;
    probe) python3 -I scripts/boot-probe.py 3 raw/boot-probe > raw/boot-probe.log 2>&1 ;;
    memory-off-work) SCEN=work bash scripts/memory.sh 1 raw/memory off >> raw/memory-r1.log 2>&1 ;;
    disk) bash scripts/disk.sh 6 2 raw/disk > raw/disk.log 2>&1 ;;
    disk-rest) DISK_LOCK=round ROUND0=1 bash scripts/disk.sh 5 2 raw/disk >> raw/disk.log 2>&1 ;;
    disk-rest2) DISK_LOCK=round ROUND0=2 bash scripts/disk.sh 4 2 raw/disk >> raw/disk.log 2>&1 ;;
    avf) bash scripts/memory.sh 1 raw/memory avf avfballoon > raw/memory-avf.log 2>&1 ;;
    memory2) ROUND0=1 bash scripts/memory.sh 1 raw/memory off default replace > raw/memory-r2.log 2>&1 ;;
    avf-short) SCEN="touch work" bash scripts/memory.sh 1 raw/memory avf avfballoon > raw/memory-avf.log 2>&1 ;;
    memory2-work) SCEN=work ROUND0=1 bash scripts/memory.sh 1 raw/memory off default replace > raw/memory-r2.log 2>&1 ;;
    *) echo "unknown step $step" ;;
  esac
  echo "== $step exit $? $(date +%T)"
done
