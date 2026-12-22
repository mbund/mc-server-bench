#!/usr/bin/env bash
# One player stands at spawn on flat terrain beside a box of water that TNT is summoned in each
# second, 80 ticks from exploding, so four seconds of it is primed at once, exploding in the water
# without breaking anything, as in a cannon: a few a second, doubling while the server keeps up.
# Usage: scenarios/tnt-water.sh [server]...
source "$(dirname "$0")/common.sh"
measure --scenario=tnt-water --terrain=flat --tnt=4,8,16,32,64,128,256+ "${ramp[@]}"
