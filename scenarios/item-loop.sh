#!/usr/bin/env bash
# One player stands at spawn on flat terrain beside a loop of water over ice that carries items round and
# round, adding items to it while the server keeps up: 128, then doubling from 512 to 16384 and on
# until it breaks a limit.
# Usage: scenarios/item-loop.sh [server]...
source "$(dirname "$0")/common.sh"
measure --scenario=item-loop --terrain=flat --items=128,512,1024,2048,4096,8192,16384+ "${ramp[@]}"
