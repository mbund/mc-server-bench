#!/usr/bin/env bash
# No one near while each server runs 122,880 ticks back to back, as /tick sprint does, over 32
# force loaded chunks of sugar cane farm with 128 cows on it, which stop strolling with no player
# near, as vanilla's do, but still tick, fall and collide. The player that watched the farm built
# waits a thousand blocks away, timing the warp by the game time the server sends it. Then a player
# joins to check every cane grew three tall. Paper keeps its animals active here, as it otherwise
# skips their movement with no player near. Folia, with no tick command, cannot.
# Usage: scenarios/warp.sh [server]...
source "$(dirname "$0")/common.sh"
measure --scenario=warp --terrain=flat
