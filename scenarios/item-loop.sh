#!/usr/bin/env bash
# One player stands in a loop of water over ice on flat terrain that carries items round and round,
# adding items to it while the server keeps up: 128, then doubling from 512 to 16384 and on until it
# breaks a limit. The player drops eight saddles into the water and picks them up as they come round,
# which times how fast the items flow on every server alike.
# Usage: scenarios/item-loop.sh [server]...
source "$(dirname "$0")/common.sh"
measure --scenario=item-loop --terrain=flat --items=128,512,1024,2048,4096,8192,16384+ "${ramp[@]}"
