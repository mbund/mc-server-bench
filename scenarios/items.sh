#!/usr/bin/env bash
# One player stands at spawn on flat terrain among items lying on the ground around them, a third
# of a block apart in nine kinds, adding items while the server keeps up: a few hundred, then
# doubling from 1024 to 32768 and on until it breaks a limit, all within the 32 blocks each way Paper
# sends items to.
# Usage: scenarios/items.sh [server]...
source "$(dirname "$0")/common.sh"
measure --scenario=items --terrain=flat --items=256,1024,2048,4096,8192,16384,32768+ "${ramp[@]}"
