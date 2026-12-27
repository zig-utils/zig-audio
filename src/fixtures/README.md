These synthetic stereo test tones contain 0.31 seconds of 440 Hz and 660 Hz at 48 kHz.
They were generated once with FFmpeg 9.0.2. The test suite reads the files directly.

```sh
for pair in flac:flac mp3:libmp3lame opus:libopus webm:libopus ogg:vorbis aac:aac m4a:aac alac.m4a:alac pcm.mov:pcm_s16le; do
  ffmpeg -f lavfi -i 'aevalsrc=0.25*sin(440*2*PI*t)|0.125*sin(660*2*PI*t):s=48000:d=0.31' -c:a ${pair#*:} -strict experimental tone.${pair%%:*}
done
```

The fragmented fixture contains the original AAC packets in several movie fragments.

```sh
ffmpeg -i tone.m4a -map 0:a -c:a copy -movflags +empty_moov+default_base_moof -frag_duration 70000 tone.fragmented.m4a
```

The predict-16 and predict-24 ALAC fixtures use 4801 frames at 16 kHz mono
and 48 kHz stereo respectively. For zero-based frame i and channel c, write
zero if i % 511 < 144, otherwise (i * (i + 17 + c * 12) % 65521 - 32760)
times 1 or 243 respectively. Pack signed little-endian 16 or 24 bit PCM
and encode with FFmpeg 9.0.2 using -c:a alac. The Zig test computes the
expected samples directly from these integers.
