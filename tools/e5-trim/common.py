"""Shared helpers for the E5 vocabulary-trimming pipeline (offline tooling only).

Nothing here runs in the app. See README.md for provenance and the exact
command sequence.
"""
from __future__ import annotations

import hashlib
import json
from pathlib import Path

import numpy as np

# --- Source model (pinned) --------------------------------------------------
MODEL_ID = "intfloat/multilingual-e5-small"
MODEL_REVISION = "614241f622f53c4eeff9890bdc4f31cfecc418b3"
SOURCE_SHA256 = {
    "model.safetensors": "1a55775f53449dac10a2bcbc312469fac40b96d53198c407081a831f81c98477",
    "tokenizer.json": "0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39",
    "config.json": "69137736cab8b8903a07fe8afaafdda25aac55415a12a55d1bffa9f581abf959",
}

# --- Trimming parameters (the whole reduction is defined here) --------------
# Ukrainian/shared Cyrillic: every piece made only of these letters (the
# Russian-only letters ы э ъ ё are excluded — Ukrainian never uses them).
LATIN = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ") | set("äöüÄÖÜß") | set("ąćęłńóśźżĄĆĘŁŃÓŚŹŻ")
RUSSIAN_ONLY = set("ыэъёЫЭЪЁ")
CYRILLIC = (set(chr(c) for c in range(0x410, 0x450)) | set("ҐґЄєІіЇї")) - RUSSIAN_ONLY
OTHER = set("0123456789") | set(".,!?;:'\"-–—()[]{}/%&@#+*=<>…«»„“”’ʼ`~^|_$€₴") | {"▁"}
SPECIAL_IDS = (0, 1, 2, 3)          # <s> <pad> </s> <unk> — kept at the same ids
TRIM_VERSION = "e5s-uk-en-de-pl-v1"
# Which pieces are kept is decided by build_selection.py (real usage in the
# four languages) and committed as selected_ids.json.
SELECTED_IDS_FILE = Path(__file__).resolve().parent / "selected_ids.json"

MAX_TOKENS = 512


def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def piece_class(piece: str) -> str | None:
    if not all(c in LATIN | CYRILLIC | OTHER for c in piece):
        return None
    if any(c in CYRILLIC for c in piece):
        return "cyrillic"
    if any(c in LATIN for c in piece):
        return "latin"
    return "other"


def selected_ids() -> list[int]:
    """Original token ids kept, in output order (specials first, then by id)."""
    data = json.loads(SELECTED_IDS_FILE.read_text())
    if data["trim_version"] != TRIM_VERSION:
        raise SystemExit(f"selected_ids.json is for {data['trim_version']}, expected {TRIM_VERSION}")
    ids = data["ids"]
    assert ids[: len(SPECIAL_IDS)] == list(SPECIAL_IDS)
    return ids


def mean_pool_l2(hidden: np.ndarray, mask: np.ndarray) -> np.ndarray:
    m = mask[..., None].astype(np.float32)
    v = (hidden * m).sum(axis=1) / np.clip(m.sum(axis=1), 1e-9, None)
    return v / np.linalg.norm(v, axis=1, keepdims=True)


def write_json(path: Path, obj) -> None:
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=1))
