"""Choose which of the 250,002 XLM-R vocabulary pieces the trimmed model keeps.

Selection = every piece the ORIGINAL tokenizer actually uses on real text in
the four target languages, plus every single character of those alphabets
(so nothing falls back to <unk>), plus digits/punctuation:

* Ukrainian usage: Ukrainian localisation strings shipped with macOS
  (`uk.lproj/*.strings`, `*.loctable`).
* English / German / Polish usage: the same for `en`/`de`/`pl`, plus the
  English word list `/usr/share/dict/words`.

The texts are only counted locally; they are never stored in the repository
or shipped. The resulting id list (`selected_ids.json`) IS committed, so the
trimmed model is reproducible on any machine without re-running this step.

Usage:
    python -I build_selection.py --src <pinned HF dir> --work <work dir>
"""
from __future__ import annotations

import argparse
import glob
import json
import plistlib
import re
import sys
from collections import Counter
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))  # run with `python -I`

from tokenizers import Tokenizer

import common

ROOTS = ["/System/Applications", "/System/Library/CoreServices", "/System/Library/PrivateFrameworks",
         "/System/Library/Frameworks", "/Applications"]
LPROJ = {"uk": ["uk.lproj"], "en": ["en.lproj", "English.lproj", "Base.lproj"],
         "de": ["de.lproj", "German.lproj"], "pl": ["pl.lproj"]}
LOCTABLE_KEYS = {"uk": ("uk", "Ukrainian", "uk_UA"), "en": ("en", "English"),
                 "de": ("de", "German"), "pl": ("pl", "Polish")}
WORD = re.compile(r"[^\W\d_]+")
# A Latin piece must be used at least this often (word-frequency weighted) on
# en/de/pl text — drops pieces that only occur inside one rare dictionary
# word. Ukrainian pieces have no threshold: Ukrainian is the priority language.
MIN_LATIN_USAGE = 2


def strings_file(path: str) -> list[str]:
    try:
        data = open(path, "rb").read()
    except OSError:
        return []
    try:
        obj = plistlib.loads(data)
        if isinstance(obj, dict):
            return [v for v in obj.values() if isinstance(v, str)]
    except Exception:
        pass
    for enc in ("utf-16", "utf-8"):
        try:
            return re.findall(r'=\s*"((?:[^"\\]|\\.)*)"\s*;', data.decode(enc))
        except UnicodeDecodeError:
            continue
    return []


def collect_corpus() -> dict[str, list[str]]:
    corpus: dict[str, list[str]] = {lang: [] for lang in LPROJ}
    for root in ROOTS:
        for lang, dirs in LPROJ.items():
            for d in dirs:
                for p in glob.glob(f"{root}/**/{d}/*.strings", recursive=True):
                    corpus[lang] += strings_file(p)
        for p in glob.glob(f"{root}/**/*.loctable", recursive=True):
            try:
                obj = plistlib.load(open(p, "rb"))
            except Exception:
                continue
            for lang, keys in LOCTABLE_KEYS.items():
                for key in keys:
                    table = obj.get(key)
                    if isinstance(table, dict):
                        corpus[lang] += [v for v in table.values() if isinstance(v, str)]
    return corpus


def usage(tok: Tokenizer, texts: list[str], extra_words: list[str] = ()) -> Counter:
    words: Counter = Counter()
    for s in set(texts):
        for w in WORD.findall(s):
            words[w] += 1
    for w in extra_words:
        words[w] += 1
    counts: Counter = Counter()
    items = list(words.items())
    for (_, c), enc in zip(items, tok.encode_batch([w for w, _ in items])):
        for i in enc.ids:
            counts[i] += c
    return counts


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", type=Path, required=True)
    ap.add_argument("--out", type=Path, default=Path(__file__).resolve().parent / "selected_ids.json")
    args = ap.parse_args()

    full_json = json.loads((args.src / "tokenizer.json").read_text())
    vocab = full_json["model"]["vocab"]
    tok = Tokenizer.from_str(json.dumps(full_json))
    corpus = collect_corpus()
    english_words = Path("/usr/share/dict/words").read_text(encoding="utf-8", errors="ignore").split()
    uk = usage(tok, corpus["uk"])
    latin = usage(tok, corpus["en"] + corpus["de"] + corpus["pl"], english_words)

    cls = [common.piece_class(p) if i not in common.SPECIAL_IDS else None for i, (p, _) in enumerate(vocab)]
    singles = {i for i, (p, _) in enumerate(vocab)
               if cls[i] in ("cyrillic", "latin") and len(p.replace("▁", "")) <= 1}
    keep = set(common.SPECIAL_IDS) | singles
    keep |= {i for i in range(len(vocab)) if cls[i] == "other"}
    keep |= {i for i in range(len(vocab)) if cls[i] == "cyrillic" and uk[i] > 0}
    keep |= {i for i in range(len(vocab)) if cls[i] == "latin" and latin[i] >= MIN_LATIN_USAGE}
    ids = list(common.SPECIAL_IDS) + sorted(keep - set(common.SPECIAL_IDS))

    stats = {
        "corpus_strings": {k: len(v) for k, v in corpus.items()},
        "english_dictionary_words": len(english_words),
        "min_latin_usage": MIN_LATIN_USAGE,
        "kept": {
            "total": len(ids),
            "cyrillic_used_by_ukrainian": sum(1 for i in ids if cls[i] == "cyrillic"),
            "latin_used_by_en_de_pl": sum(1 for i in ids if cls[i] == "latin"),
            "digits_punctuation": sum(1 for i in ids if cls[i] == "other"),
        },
    }
    args.out.write_text(json.dumps({"trim_version": common.TRIM_VERSION, "stats": stats, "ids": ids}))
    print(json.dumps(stats, indent=1))


if __name__ == "__main__":
    main()
