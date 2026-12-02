# Test fixtures made outside the engine

All three are 4 s, 160x96, 30 fps H.264 (clean 1/30 s spacing, first frame at 0) + mono AAC 48 kHz with one flash and one
10 ms 1 kHz beep every 0.5 s (first at 0.25 s), written by ffmpeg once, offline, as the oracle (never from product code or
tests). AVAssetWriter cannot write an AAC track without an explicit edit list, hence ffmpeg. Common inputs (v.mp4, a.m4a):

```
ffmpeg -y -f lavfi -i "color=c=0x3c3c3c:s=160x96:r=30:d=4,drawbox=x=0:y=0:w=iw:h=ih:t=fill:color=white:enable='lt(mod(t-0.25\,0.5)\,0.0667)*gte(t\,0.25)'" \
  -c:v libx264 -preset veryfast -tune zerolatency -pix_fmt yuv420p -bf 0 -g 30 \
  -x264-params "colorprim=bt709:transfer=bt709:colormatrix=bt709" -video_track_timescale 600 v.mp4
ffmpeg -y -f lavfi -i "aevalsrc='0.8*sin(2*PI*1000*t)*lt(mod(t-0.25\,0.5)\,0.01)*gte(t\,0.25)':s=48000:d=4:c=mono" -c:a aac -b:a 64k a.m4a
```

- `aac-no-editlist.mp4` — no `elst` on the audio track:
  `ffmpeg -y -i v.mp4 -i a.m4a -map 0:v -map 1:a -c copy -use_editlist 0 -avoid_negative_ts disabled -movflags +faststart aac-no-editlist.mp4`
- `aac-zero-editlist.mp4` — an audio edit list that starts at media time 0:
  `ffmpeg -y -i aac-no-editlist.mp4 -c copy -use_editlist 1 -avoid_negative_ts disabled aac-zero-editlist.mp4`
- `aac-fragmented.mp4` — fragmented MP4, the shape in which AVFoundation hands the first AAC packets over as one buffer with a
  2112-sample `TrimDurationAtStart` flagged non-authoritative (the real failure measured on an L-SMASH-made file):
  `ffmpeg -y -i aac-no-editlist.mp4 -c copy -f mp4 -movflags +dash -avoid_negative_ts disabled aac-fragmented.mp4`

Used by `R1aAudioPrimingTests` and `R1aRemuxAudioTests`.
