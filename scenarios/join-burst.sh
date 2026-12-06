#!/usr/bin/env bash
# Three times a step, the last players leave and as many players join all at once, with no gap
# between them, on real terrain: one first, which also takes the server's own warming up, then
# bursts of 16 doubling to 512 and on until it breaks a limit. It times how long the last of each
# burst takes to be spawned, to get its first chunk and to hold its full view, the median of the
# three, and measures the server while they join. The warmup and window options do not apply to it.
# Usage: scenarios/join-burst.sh [server]...
source "$(dirname "$0")/common.sh"
measure --scenario=join-burst --terrain=real --players=1,16,32,64,128,256,512+ "${ramp[@]}"
