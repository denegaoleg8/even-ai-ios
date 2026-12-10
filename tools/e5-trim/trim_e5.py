"""Trim multilingual-e5-small to a uk/en/de/pl vocabulary and convert it to an
int8 Core ML model plus the Swift tokenizer asset.

Usage (see README.md):
    python -I trim_e5.py --src <dir with the pinned HF files> --work <output dir>

Outputs in <work>:
    trimmed_hf/            trimmed PyTorch model + trimmed tokenizer.json (for evaluation)
    e5_trim_int8.mlpackage the Core ML model (iOS 18, int8 weights, pooled + L2 output)
    assets/                files copied into EvenAI/Resources/Assets.xcassets/*.dataset
    trim_manifest.json     parameters, counts, hashes, sizes
"""
from __future__ import annotations

import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # run with `python -I`

import numpy as np
import torch
from tokenizers import Tokenizer
from transformers import BertModel

import common


class PooledEncoder(torch.nn.Module):
    """E5 encoder with masked mean pooling and L2 normalisation in the graph,
    so the app reads one [1, 384] vector per text."""

    def __init__(self, model: BertModel):
        super().__init__()
        self.model = model

    def forward(self, input_ids, attention_mask):
        hidden = self.model(
            input_ids=input_ids,
            attention_mask=attention_mask,
            token_type_ids=torch.zeros_like(input_ids),
        ).last_hidden_state
        mask = attention_mask.unsqueeze(-1).to(hidden.dtype)
        pooled = (hidden * mask).sum(dim=1) / mask.sum(dim=1).clamp(min=1e-9)
        return torch.nn.functional.normalize(pooled, dim=-1)


def verify_sources(src: Path) -> None:
    for name, expected in common.SOURCE_SHA256.items():
        actual = common.sha256(src / name)
        if actual != expected:
            raise SystemExit(f"{name}: sha256 {actual} != pinned {expected}")


def trimmed_tokenizer_json(full: dict, keep: list[int]) -> dict:
    out = json.loads(json.dumps(full))
    out["model"]["vocab"] = [full["model"]["vocab"][i] for i in keep]
    out["model"]["unk_id"] = 3
    out["added_tokens"] = [t for t in full["added_tokens"] if t["id"] in common.SPECIAL_IDS]
    return out


def normalization_map(full_tokenizer: Tokenizer) -> dict[str, str]:
    """Single-code-point output of the XLM-R Precompiled normalizer wherever it
    differs from the input. The Swift tokenizer applies this table."""
    normalizer = full_tokenizer.normalizer
    table: dict[str, str] = {}
    for cp in range(0x110000):
        if 0xD800 <= cp <= 0xDFFF:
            continue
        ch = chr(cp)
        # The Replace(" {2,}") step never affects a single character.
        out = normalizer.normalize_str(ch)
        if out != ch:
            table[f"{cp:X}"] = out
    return table


def convert(model: BertModel, path: Path) -> None:
    import coremltools as ct
    import coremltools.optimize.coreml as cto

    encoder = PooledEncoder(model).eval()
    example = (torch.ones(1, 16, dtype=torch.long), torch.ones(1, 16, dtype=torch.long))
    traced = torch.jit.trace(encoder, example)
    seq = ct.RangeDim(lower_bound=1, upper_bound=common.MAX_TOKENS, default=16)
    mlmodel = ct.convert(
        traced,
        inputs=[
            ct.TensorType(name="input_ids", shape=(1, seq), dtype=np.int32),
            ct.TensorType(name="attention_mask", shape=(1, seq), dtype=np.int32),
        ],
        outputs=[ct.TensorType(name="embedding")],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.iOS18,
        compute_precision=ct.precision.FLOAT16,
    )
    config = cto.OptimizationConfig(
        global_config=cto.OpLinearQuantizerConfig(mode="linear_symmetric", granularity="per_channel")
    )
    quantized = cto.linear_quantize_weights(mlmodel, config=config)
    quantized.short_description = f"{common.MODEL_ID}@{common.MODEL_REVISION[:7]} trimmed {common.TRIM_VERSION}, int8"
    quantized.license = "MIT (intfloat/multilingual-e5-small)"
    quantized.save(str(path))


def dir_size(path: Path) -> int:
    return sum(p.stat().st_size for p in path.rglob("*") if p.is_file())


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", type=Path, required=True)
    ap.add_argument("--work", type=Path, required=True)
    args = ap.parse_args()
    src, work = args.src, args.work
    work.mkdir(parents=True, exist_ok=True)

    verify_sources(src)
    full_json = json.loads((src / "tokenizer.json").read_text())
    keep = common.selected_ids()

    hf_dir = work / "trimmed_hf"
    hf_dir.mkdir(exist_ok=True)
    trimmed_json = trimmed_tokenizer_json(full_json, keep)
    (hf_dir / "tokenizer.json").write_text(json.dumps(trimmed_json, ensure_ascii=False))

    model = BertModel.from_pretrained(str(src)).eval()
    old = model.embeddings.word_embeddings.weight.detach()
    new = torch.nn.Embedding.from_pretrained(old[torch.tensor(keep)].clone(), freeze=True, padding_idx=1)
    model.embeddings.word_embeddings = new
    model.config.vocab_size = len(keep)
    model.save_pretrained(str(hf_dir))

    mlpackage = work / "e5_trim_int8.mlpackage"
    if mlpackage.exists():
        shutil.rmtree(mlpackage)
    convert(model, mlpackage)

    # Swift assets: the three files of the .mlpackage (rebuilt into a package
    # on device and compiled there) and the tokenizer table.
    assets = work / "assets"
    if assets.exists():
        shutil.rmtree(assets)
    assets.mkdir()
    shutil.copy(mlpackage / "Manifest.json", assets / "Manifest.json")
    shutil.copy(mlpackage / "Data/com.apple.CoreML/model.mlmodel", assets / "model.mlmodel")
    shutil.copy(mlpackage / "Data/com.apple.CoreML/weights/weight.bin", assets / "weight.bin")
    vocab_asset = {
        "version": common.TRIM_VERSION,
        "unk_id": 3,
        "bos_id": 0,
        "eos_id": 2,
        "pad_id": 1,
        "max_tokens": common.MAX_TOKENS,
        "pieces": [p for p, _ in trimmed_json["model"]["vocab"]],
        "scores": [s for _, s in trimmed_json["model"]["vocab"]],
        "normalization": normalization_map(Tokenizer.from_file(str(src / "tokenizer.json"))),
    }
    (assets / "vocab.json").write_text(json.dumps(vocab_asset, ensure_ascii=False, separators=(",", ":")))

    compiled_dir = work / "compiled"
    if compiled_dir.exists():
        shutil.rmtree(compiled_dir)
    compiled_dir.mkdir()
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(mlpackage), str(compiled_dir)], check=True,
                   stdout=subprocess.DEVNULL)

    manifest = {
        "model_id": common.MODEL_ID,
        "model_revision": common.MODEL_REVISION,
        "license": "MIT",
        "source_sha256": common.SOURCE_SHA256,
        "trim_version": common.TRIM_VERSION,
        "parameters": {
            "selection": "build_selection.py — pieces used by the original tokenizer on uk / en+de+pl text, all single letters of those alphabets, digits/punctuation",
            "selection_stats": json.loads(common.SELECTED_IDS_FILE.read_text())["stats"],
            "special_ids": list(common.SPECIAL_IDS),
            "quantization": "linear_symmetric int8 per-channel, FLOAT16 compute",
            "minimum_deployment_target": "iOS18",
            "pooling": "masked mean + L2 in graph",
            "prefixes": {"query": "query: ", "memory": "query: (symmetric — better than passage: on both evaluation sets, see README)"},
        },
        "vocab_size": {"original": len(full_json["model"]["vocab"]), "trimmed": len(keep)},
        "sizes_bytes": {
            "mlpackage": dir_size(mlpackage),
            "mlmodelc": dir_size(compiled_dir),
            "weight.bin": (assets / "weight.bin").stat().st_size,
            "model.mlmodel": (assets / "model.mlmodel").stat().st_size,
            "vocab.json": (assets / "vocab.json").stat().st_size,
        },
        "asset_sha256": {p.name: common.sha256(p) for p in sorted(assets.iterdir())},
    }
    common.write_json(work / "trim_manifest.json", manifest)
    print(json.dumps({k: manifest[k] for k in ("vocab_size", "sizes_bytes")}, indent=1))


if __name__ == "__main__":
    main()
