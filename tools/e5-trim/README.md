# E5 trimming — the on-device semantic model for Personal AI (F3)

Offline tooling only; nothing in this folder is compiled into the app. It
produces the four data assets in `EvenAI/Resources/Assets.xcassets/E5*.dataset`
and the fixtures appended to `EvenAITests/PersonalAI/Fixtures/E5Fixtures.swift`.

## Provenance

| | |
|---|---|
| Model | [`intfloat/multilingual-e5-small`](https://huggingface.co/intfloat/multilingual-e5-small) |
| Revision | `614241f622f53c4eeff9890bdc4f31cfecc418b3` |
| Licence | MIT (per the model card / Hugging Face licence metadata). **Before release: add the upstream MIT copyright notice to the app's acknowledgements** — the exact copyright line must be taken from the upstream repository; it is not reproduced here unverified. |
| Source files (sha256) | `model.safetensors` `1a55775f…c98477` · `tokenizer.json` `0b44a9d7…c4df4c39` · `config.json` `69137736…9abf959` (full values in `common.py`, verified by `trim_e5.py`) |
| Architecture | BERT, 12 layers, hidden 384, 117.5 M parameters, of which **96.0 M are the 250,002-piece multilingual vocabulary** |
| Toolchain | macOS 26.6.2 · Python 3.9.6 · torch 2.5.1 · transformers 4.45.2 · tokenizers 0.20.3 · coremltools 9.0 |

## What the trimming does

The size of the original model is almost entirely its ~100-language
vocabulary table. Only rows for pieces used in Ukrainian, English, German and
Polish are kept; the transformer itself is unchanged.

1. `build_selection.py` counts which original pieces the ORIGINAL tokenizer
   actually uses on real text: Ukrainian / English / German / Polish
   localisation strings shipped with macOS (`*.lproj/*.strings`,
   `*.loctable`) plus `/usr/share/dict/words`. Those texts are only counted
   locally — never stored or shipped. Kept: every Cyrillic piece used by
   Ukrainian (11,100; Russian-only letters ы э ъ ё excluded), every Latin
   piece used at least twice by en/de/pl (36,980), all single letters of the
   four alphabets, digits/punctuation (3,025), and the 4 special tokens
   at their original ids → **51,109 pieces**. The id list is committed
   (`selected_ids.json`), so the result is reproducible without the corpus.
2. `trim_e5.py` keeps those embedding rows (other weights untouched),
   converts to a Core ML ML Program for **iOS 18** with mean pooling + L2
   normalisation in the graph (output `embedding`, `[1, 384]`), and quantizes
   weights to **int8** (linear symmetric, per-channel; FLOAT16 compute). It
   also writes the trimmed tokenizer table (`vocab.json`: pieces, original
   unigram scores, and the Precompiled normalizer as a per-code-point table)
   and `trim_manifest.json` (parameters, counts, sizes, hashes).
3. `evaluate.py` compares full fp32 vs trimmed fp32 vs trimmed Core ML int8.
4. `make_fixtures.py` writes reference token ids and embeddings for the
   Swift tests.

Prefix: memories and questions are both embedded as `"query: " + text`
(symmetric). Measured better than `"passage: "` for memories on both sets
(2B TOP-1 0.50 → 0.62, MRR 0.685 → 0.746; F3 TOP-1 0.56 → 0.76).

## Results (`eval_results.json`)

| Set | Model | TOP-1 | TOP-3 | TOP-8 | MRR |
|---|---|---|---|---|---|
| 2B (26 q, uk/en/de/pl, coffee hard negatives) | full fp32 | 0.62 | 0.88 | 0.96 | 0.746 |
| | trimmed fp32 | 0.62 | 0.88 | 0.96 | 0.746 |
| | **trimmed Core ML int8 (shipped)** | **0.62** | **0.88** | **0.96** | **0.746** |
| F3 (25 q: height, experience, hometown, hobby, project × 5 phrasings/languages) | full fp32 | 0.72 | 0.80 | 0.92 | 0.790 |
| | trimmed fp32 | 0.76 | 0.80 | 0.92 | 0.805 |
| | **trimmed Core ML int8 (shipped)** | **0.76** | **0.80** | **0.92** | **0.808** |

Vector agreement with the full model: mean cosine 0.999; Core ML int8 vs
trimmed fp32: ≥ 0.9997. Tokenization identical to the full tokenizer on
97/105 evaluation texts. **Trimming did not reduce retrieval quality.**

Known model limitation (full model too): "Звідки я родом?" / "Where am I
from?" is not linked to "Моє рідне місто Полтава" (rank 4–16).

## Calibration of the relevance gate

E5 cosines are compressed (~0.72–0.91 for everything), so the app uses a
relative gate (`MemoryRetriever.semanticMatches`): with ≥ 6 vectors a record
is added if its z-score among all memories is ≥ **1.25**, at most **3**
records; below 6 vectors only the best match with cosine ≥ 0.5. Measured with
the shipped model:

| z ≥ | max | 2B found | F3 found | F3 added (avg) | unanswerable questions: added (avg) |
|---|---|---|---|---|---|
| 1.5 | 3 | 21/26 | 20/25 | 1.4 | 1.4 |
| **1.25** | **3** | **23/26** | **20/25** | **1.9** | **1.6** |
| 1.0 | 3 | 23/26 | 20/25 | 2.5 | 2.6 |
| 0.75 | 5 | 23/26 | 21/25 | 4.0 | 4.2 |

Additions are rendered in their own labelled section ("found by meaning …
may describe someone else …"), never as known facts.

## Sizes

| | bytes |
|---|---|
| `weight.bin` (int8) | 41,384,768 |
| `model.mlmodel` | 139,034 |
| `vocab.json` | 1,627,100 |
| **Release `EvenAI.app` growth (measured)** | **11,276 KB → 53,432 KB: +42,156 KB ≈ 43.2 MB** (zip: +38.2 MB) |

On first use the app writes the package to `Library/Caches` and compiles it
(≈ 41.5 MB more on device; purgeable, regenerated on demand, not backed up).

## Reproduce

```sh
PY=~/Library/Caches/EvenAI/model-work-e5-coreml-2bc/.venv/bin/python   # the versions above
SRC=<dir with the pinned source files>
WORK=<output dir>
$PY -I build_selection.py --src $SRC          # optional: re-derive selected_ids.json
$PY -I trim_e5.py --src $SRC --work $WORK     # model + assets + trim_manifest.json
$PY -I evaluate.py --src $SRC --work $WORK    # eval_results.json
$PY -I make_fixtures.py --work $WORK --out <file>   # Swift fixtures
# copy $WORK/assets/{Manifest.json,model.mlmodel,weight.bin,vocab.json}
# into the four E5*.dataset folders.
```
