# Pipeline warning replay

These silent, five-second H.264 clips use the synthetic pipeline from
`tools/live-tuning.html`. Both begin and end with the same two green
Running badges. Each amber warning lasts four frames at 4 FPS.

| Fixture | 1–2 seconds | 3–4 seconds |
| --- | --- | --- |
| `warnings-a.mp4` | Build assets (Cache miss) | Run tests (Retry) |
| `warnings-b.mp4` | Run tests (Retry) | Build assets (Cache miss) |

From `mac/`, run `swift test --filter ReplayTests.testWarningOrder`.
By default, AVFoundation decodes both files locally. The test checks every
frame’s timing and badge colors and compares the opening and closing images.

To include two model calls, set both `SEA_DIVE_REPLAY_URL` (API base URL)
and `SEA_DIVE_REPLAY_MODEL` in the test environment. Set `SEA_DIVE_REPLAY_KEY`
only if the server requires it. The test sends each video with the same
question, omitting filenames and expected answers. Both orders must match.

The source canvas measured 960 × 480. The background came from time 0.
The first row uses pixels 142–257 from the 2.25-second scene and the second
uses pixels 260–377 from 6.5 seconds. Each one-second phase starts with a
keyframe, with a final keyframe at 4.75 seconds for identical endpoints.
