#!/usr/bin/env bash
# One player stands at spawn on flat terrain beside a box holding a cube of TNT blocks, filled again
# and lit every ten seconds, each explosion breaking and lighting the blocks around it: cubes of 4
# to 16 on a side, then larger while the server keeps up. Its window starts as a cube is lit, and
# its 20 seconds hold two whole chains.
# Usage: scenarios/tnt-chain.sh [server]...
source "$(dirname "$0")/common.sh"
measure --scenario=tnt-chain --terrain=flat --tnt=64,216,512,1000,2197,4096+ "${ramp[@]}"
