#!/usr/bin/env bash
# Runs a scenario on Lightning Rod alone with several builds of it, each unpacked from
# builds/<name>.tar.gz, in turn on this machine: three rounds, each starting with another build, so
# none always runs first. Each run's results and logs go to runs/compare/<scenario>-<number>-<name>.
# Usage: scenarios/compare-builds.sh <scenario> <build> <build> <build>
set -euo pipefail
cd "$(dirname "$0")/.."
scenario=$1
shift
builds=("$@")
number=0
mkdir -p runs/compare
for round in "${!builds[@]}"; do
  for place in "${!builds[@]}"; do
    name=${builds[(round + place) % ${#builds[@]}]}
    number=$((number + 1))
    rm -rf servers/build/lightning-rod servers/build/world-import servers/build/worlds/flat/lightning-rod* runs/standard
    tar -xzf "builds/$name.tar.gz" -C servers/build
    # A build reads only a world its own importer made.
    ./setup.sh import-flat
    MC_SERVER_BENCH_BUILT=1 "scenarios/$scenario.sh" --terrain=flat --repeat="$number" lightning-rod
    mv runs/standard "runs/compare/$scenario-$number-$name"
  done
done
