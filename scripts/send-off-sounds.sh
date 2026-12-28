#!/bin/bash
# Derive the send-off's four sounds (docs/design/postmark.md) from the
# CC0 recordings in media-sources/send-off. Needs ffmpeg and macOS's
# afconvert. Commit the masters and the derived files together.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
masters="$root/media-sources/send-off"
out="$root/apps/macos/Sweetbriar/Composer/Postmark"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# derive NAME MASTER START LENGTH GAIN_DB HIGHPASS_HZ
#
# Each sound is a short, quiet cue: cut to the gesture it accompanies,
# faded at both ends so it never clicks, and mono at 44.1 kHz, which is
# what System Sound Services plays without converting.
derive() {
    local name=$1 master=$2 start=$3 length=$4 gain=$5 highpass=$6
    local fade_out
    fade_out=$(awk -v seconds="$length" 'BEGIN { printf "%.3f", seconds - 0.03 }')
    ffmpeg -v error -y -ss "$start" -t "$length" -i "$masters/$master" \
        -af "highpass=f=$highpass,volume=${gain}dB,afade=t=in:d=0.003,afade=t=out:st=$fade_out:d=0.03" \
        -ac 1 -ar 44100 -c:a pcm_s16le "$work/$name.wav"
    afconvert -f caff -d LEI16@44100 -c 1 "$work/$name.wav" "$out/send-off-$name.caf"
}

derive fold bookFlip3.ogg 0.025 0.200 -3 120
derive strike bookPlace3.ogg 0.005 0.230 -11 40
derive unfold bookFlip2.ogg 0 0.400 0 120
# The swish of cloth, thinned until it is paper.
derive depart cloth2.ogg 0.050 0.340 -3 350
