"""Compare retrieval quality: full E5 (reference) vs trimmed (PyTorch fp32) vs
trimmed Core ML int8 (the shipped artifact, run on the Mac CPU).

Usage:
    python -I evaluate.py --src <pinned HF dir> --work <trim_e5.py output dir>

Writes <work>/eval_results.json and prints a summary.
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # run with `python -I`

import numpy as np
import torch
from tokenizers import Tokenizer
from transformers import BertModel

import common
import eval_corpus as C

# Memories are embedded with the same "query: " prefix as questions (symmetric
# retrieval): it ranks better than "passage: " on both sets (README, §Prefix).
MEMORY_PREFIX = "query: "


class TorchEmbedder:
    def __init__(self, model_dir: Path, tokenizer_file: Path):
        self.model = BertModel.from_pretrained(str(model_dir)).eval()
        self.tok = Tokenizer.from_file(str(tokenizer_file))

    def ids(self, text: str) -> list[int]:
        return self.tok.encode(text).ids[: common.MAX_TOKENS]

    def __call__(self, texts: list[str]) -> np.ndarray:
        out = []
        with torch.no_grad():
            for t in texts:
                ids = torch.tensor([self.ids(t)])
                mask = torch.ones_like(ids)
                h = self.model(input_ids=ids, attention_mask=mask, token_type_ids=torch.zeros_like(ids)).last_hidden_state
                out.append(common.mean_pool_l2(h.numpy(), mask.numpy())[0])
        return np.stack(out)


class CoreMLEmbedder:
    def __init__(self, mlpackage: Path, tokenizer: Tokenizer):
        import coremltools as ct
        self.model = ct.models.MLModel(str(mlpackage), compute_units=ct.ComputeUnit.CPU_ONLY)
        self.tok = tokenizer

    def __call__(self, texts: list[str]) -> np.ndarray:
        out = []
        for t in texts:
            ids = np.array([self.tok.encode(t).ids[: common.MAX_TOKENS]], dtype=np.int32)
            r = self.model.predict({"input_ids": ids, "attention_mask": np.ones_like(ids)})
            v = np.asarray(r["embedding"], dtype=np.float32).reshape(-1)
            out.append(v / np.linalg.norm(v))
        return np.stack(out)


def rank_metrics(mem: np.ndarray, qs: np.ndarray, targets: list[int]) -> dict:
    sims = qs @ mem.T
    ranks, z_target, z_best_other = [], [], []
    for i, t in enumerate(targets):
        order = np.argsort(-sims[i])
        ranks.append(int(np.where(order == t)[0][0]) + 1)
        z = (sims[i] - sims[i].mean()) / (sims[i].std() + 1e-9)
        z_target.append(float(z[t]))
        z_best_other.append(float(np.max(np.delete(z, t))))
    r = np.array(ranks)
    return {
        "top1": float((r == 1).mean()), "top3": float((r <= 3).mean()), "top5": float((r <= 5).mean()),
        "top8": float((r <= 8).mean()), "mrr": float((1 / r).mean()), "ranks": ranks,
        "z_target": z_target, "z_best_other": z_best_other,
    }


def negatives_z(mem: np.ndarray, qs: np.ndarray) -> list[float]:
    sims = qs @ mem.T
    return [float(np.max((s - s.mean()) / (s.std() + 1e-9))) for s in sims]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", type=Path, required=True)
    ap.add_argument("--work", type=Path, required=True)
    args = ap.parse_args()

    full = TorchEmbedder(args.src, args.src / "tokenizer.json")
    trimmed = TorchEmbedder(args.work / "trimmed_hf", args.work / "trimmed_hf" / "tokenizer.json")
    coreml = CoreMLEmbedder(args.work / "e5_trim_int8.mlpackage", trimmed.tok)
    embedders = {"full_fp32": full, "trimmed_fp32": trimmed, "trimmed_coreml_int8": coreml}

    sets = {
        "2B": (C.SET_2B_MEMORIES, [q for q, _ in C.SET_2B_QUERIES], [t for _, t in C.SET_2B_QUERIES]),
        "F3": (C.SET_F3_MEMORIES, [q for q, _ in C.SET_F3_QUERIES], [t for _, t in C.SET_F3_QUERIES]),
    }
    results: dict = {"sets": {}, "agreement": {}}
    vectors: dict = {}
    for name, (mems, queries, targets) in sets.items():
        results["sets"][name] = {}
        for ename, emb in embedders.items():
            m = emb([MEMORY_PREFIX + x for x in mems])
            q = emb(["query: " + x for x in queries])
            vectors[(name, ename)] = (m, q)
            results["sets"][name][ename] = rank_metrics(m, q, targets)
    for ename, emb in embedders.items():
        neg = emb(["query: " + x for x in C.SET_F3_NEGATIVES])
        results["sets"]["F3"][ename]["negatives_max_z"] = negatives_z(vectors[("F3", ename)][0], neg)

    # Vector agreement with the full reference, and Core ML vs trimmed fp32.
    for name in sets:
        fm, fq = vectors[(name, "full_fp32")]
        for ename in ("trimmed_fp32", "trimmed_coreml_int8"):
            m, q = vectors[(name, ename)]
            cos = np.concatenate([(fm * m).sum(1), (fq * q).sum(1)])
            results["agreement"][f"{name}:{ename}_vs_full"] = {"mean": float(cos.mean()), "min": float(cos.min())}
        tm, tq = vectors[(name, "trimmed_fp32")]
        cm, cq = vectors[(name, "trimmed_coreml_int8")]
        cos = np.concatenate([(tm * cm).sum(1), (tq * cq).sum(1)])
        results["agreement"][f"{name}:coreml_int8_vs_trimmed_fp32"] = {"mean": float(cos.mean()), "min": float(cos.min())}

    # Tokenization identity (trimmed vs full) on every evaluated text.
    texts = [*C.SET_2B_MEMORIES, *[q for q, _ in C.SET_2B_QUERIES], *C.SET_F3_MEMORIES,
             *[q for q, _ in C.SET_F3_QUERIES], *C.SET_F3_NEGATIVES]
    same = sum(full.tok.encode(t).tokens == trimmed.tok.encode(t).tokens for t in texts)
    results["tokenization_identical"] = {"same": same, "total": len(texts)}

    common.write_json(args.work / "eval_results.json", results)
    for name in sets:
        for ename, r in results["sets"][name].items():
            print(f"{name:3} {ename:22} top1={r['top1']:.2f} top3={r['top3']:.2f} top5={r['top5']:.2f} "
                  f"top8={r['top8']:.2f} mrr={r['mrr']:.3f} ranks={r['ranks']}")
    for ename in embedders:
        r = results["sets"]["F3"][ename]
        print(f"F3 {ename:22} z_target min={min(r['z_target']):.2f}  z_best_other max={max(r['z_best_other']):.2f}  "
              f"negatives max_z={[round(v, 2) for v in r['negatives_max_z']]}")
    print(json.dumps(results["agreement"], indent=1))
    print("tokenization identical:", results["tokenization_identical"])


if __name__ == "__main__":
    main()
