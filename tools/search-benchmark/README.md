# Native search benchmark

This is a repeatable product regression corpus for the macOS search implementation. It exercises the same Core ML, LiteRT, Vision, WhisperKit, AVFoundation decoders and rankers as the app. It uses public photos and generated clips in an isolated directory. It never reads the installed clipboard database, installed preferences or licensed customer data.

Run from the repository with a verified Python 3.14+ interpreter, Xcode and ffmpeg on macOS. Choose scratch and model cache directories outside the checkout and outside the installed app profile. The first all-model run needs about 5.8 GB of hash-pinned weights plus build/runtime headroom.

```sh
/opt/homebrew/bin/python3.14 tools/search-benchmark/run.py \
  --work-dir /absolute/path/to/a-new-run \
  --models-root /absolute/path/to/isolated-models \
  --download-models
```

Omit `--download-models` for a local-only repeat once the weights are ready. The small public fixture images are fetched if absent and verified by SHA-256. Use `--reuse-media /absolute/path/to/prior-run` to verify and reuse a prior report's frozen inputs, or `--prepare-only` to stage new files. Synthesized voices and encodes can differ across OS and ffmpeg versions. Compare the fixture checksums before comparing scores. `--cells text,openvision` runs a subset. Other groups are `exact`, `gemma`, and `speech`.

| Coverage | Cases |
| --- | --- |
| Text | Exact text and link matching. Hashing and all downloaded text models across Neural, Smart and Tag. Both OpenOgma vector widths. The Tag cases use the Developer and Finance baskets. Unicode, short-text distractors, paraphrases and explicit negatives. |
| Pictures | OpenVision and EmbeddingGemma 2 text-to-picture retrieval. Cat photos without OCR, same-scene lookalikes, unrelated queries, one indexed picture and a transformed reference image where supported. A fresh process restores OpenVision, indexes existing photos and reruns the same visible search. |
| Audio and video | EmbeddingGemma 2 on AVFoundation PCM windows and extracted frames, including public cat and dog sounds. Timestamp checks, track scope, negative queries and All search fusion. |
| Speech | Whisper Small, Large v3 and Large v3 Turbo on synthetic English WAVs and a video audio track. Word error rates, timestamp validation, and semantic ranking of the actual decoded passages. |
| Text inside files | Real Vision OCR and TXT, RTF and PDF extraction followed by app Exact matching. |

Read `report.json` for top-1/3/5 hit counts, Recall@5 (fraction of all labelled matches returned), MRR, nonempty responses to absent concepts, indexing/query latency, winning timestamps and word error rate. A measured cell can have poor quality. Missing model files and invalid inferences are errors, and the runner returns nonzero when required cells fail to execute. The rows give per-query rankings so changes can be compared against the same corpus.

The cat query is a required top-three hit for both image models. The corpus checks common clipboard tasks and regressions. Its small labelled image set, generated video scenes and synthetic English speech limit the scope of any accuracy claim. Photo provenance and exact digests are in [fixtures.json](fixtures.json). Upstream sample photos are downloaded for evaluation and are separate from the source tree.
