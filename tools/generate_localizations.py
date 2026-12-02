#!/usr/bin/env python3
"""Generate missing WQ Files .strings tables with offline neural MT models.

Argos Translate is used for languages in its official package index. Dedicated
Hugging Face Marian/Seq2Seq models cover Croatian, Serbian, Icelandic and Tamil.
Format placeholders and line breaks are protected before translation and checked
again before any file is written.
"""
from __future__ import annotations

import json
import re
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ENGLISH = ROOT / "en.lproj" / "Localizable.strings"
ARGOS_INDEX = "https://raw.githubusercontent.com/argosopentech/argospm-index/main/index.json"
LANGUAGES = (
    "nl", "sv", "da", "nb", "fi", "cs", "sk", "hu", "ro", "el", "he",
    "uk", "id", "ms", "hi", "bn", "ta", "ur", "fa", "bg", "hr", "sr",
    "sl", "et", "lv", "lt", "is", "ca", "fil",
)
ARGOS_CODES = {language: ("tl" if language == "fil" else language)
               for language in LANGUAGES
               if language not in {"hr", "sr", "is", "ta"}}
HF_MODELS = {
    "hr": ("Helsinki-NLP/opus-mt-tc-base-en-sh", ">>hrv<<"),
    "sr": ("Helsinki-NLP/opus-mt-tc-base-en-sh", ">>srp_Latn<<"),
    "is": ("HPLT/translate-en-is-v1.0-hplt_opus", None),
    "ta": ("udgamlabs/Paar-en-ta", None),
}
ENTRY = re.compile(r'^(("(?:\\.|[^"\\])*"))\s*=\s*("(?:\\.|[^"\\])*");$')
PLACEHOLDER = re.compile(
    r"%(?:\d+\$)?[-+ #0']*(?:\d+|\*)?(?:\.(?:\d+|\*))?"
    r"(?:hh|ll|[hljztLq])?[@diuoxXfFeEgGaAcCsSpn%]"
)
BIDI = re.compile("[\u202a-\u202e\u2066-\u2069]")
TOKEN = "ZXQWQPH{index}QXZ"
PRESERVE = {"WQ Files", "AirDrop", "SQLite", "XML", "JSON", "UUID", "UTF-8", "ISO 8601"}


def read_table(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line or line.startswith("/*"):
            continue
        match = ENTRY.match(line)
        if not match:
            raise ValueError(f"{path}:{number}: malformed .strings entry")
        key, value = json.loads(match.group(2)), json.loads(match.group(3))
        if key in result:
            raise ValueError(f"{path}:{number}: duplicate key {key!r}")
        result[key] = value
    return result


def protect(text: str) -> tuple[str, list[str]]:
    protected: list[str] = []
    def replace(match: re.Match[str]) -> str:
        protected.append(match.group(0))
        return TOKEN.format(index=len(protected) - 1)
    text = PLACEHOLDER.sub(replace, text)
    # Preserve explicit line structure; the translator must not collapse it.
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    text = text.replace("\n", " ZXQWQNEWLINEQXZ ")
    return text, protected


def restore(text: str, protected: list[str], key: str) -> str:
    text = re.sub(r"\s*ZXQWQNEWLINEQXZ\s*", "\n", text)
    for index, value in enumerate(protected):
        marker = TOKEN.format(index=index)
        if marker.lower() not in text.lower():
            raise ValueError(f"translator lost placeholder marker {index} in {key!r}")
        text = re.sub(re.escape(marker), lambda _m: value, text, flags=re.IGNORECASE)
    text = text.strip() if not key.startswith(" ") and not key.endswith(" ") else text
    if PLACEHOLDER.findall(key) != PLACEHOLDER.findall(text):
        raise ValueError(f"placeholder mismatch for {key!r}: {text!r}")
    if not text.strip() and key.strip():
        raise ValueError(f"empty translation for {key!r}")
    if BIDI.search(text):
        raise ValueError(f"unexpected bidi control in {key!r}")
    return text


def load_argos_translator(language: str):
    import argostranslate.package
    import argostranslate.translate

    with urllib.request.urlopen(ARGOS_INDEX, timeout=60) as response:
        packages = json.load(response)
    target = ARGOS_CODES[language]
    candidates = [p for p in packages if p["from_code"] == "en" and p["to_code"] == target]
    if not candidates:
        raise RuntimeError(f"No English -> {target} Argos package is published")
    package = sorted(candidates, key=lambda p: p.get("package_version", "0"))[-1]
    model_path = argostranslate.package.download_and_install_from_path if False else None
    package_path = argostranslate.package.download_package(
        next(p for p in argostranslate.package.get_available_packages()
             if p.from_code == "en" and p.to_code == target)
    )
    argostranslate.package.install_from_path(package_path)
    translator = argostranslate.translate.get_translation_from_codes("en", target)
    if translator is None:
        raise RuntimeError(f"Argos did not install English -> {target}")
    return translator


def load_hf_model(model_id: str):
    import torch
    from transformers import AutoModelForSeq2SeqLM, AutoTokenizer
    tokenizer = AutoTokenizer.from_pretrained(model_id)
    model = AutoModelForSeq2SeqLM.from_pretrained(model_id)
    model.eval()
    return tokenizer, model, torch


def translate_hf(values: list[str], model_id: str, prefix: str | None) -> list[str]:
    tokenizer, model, torch = load_hf_model(model_id)
    output: list[str] = []
    for start in range(0, len(values), 8):
        batch = values[start:start + 8]
        inputs_text = [(prefix + " " + value) if prefix else value for value in batch]
        inputs = tokenizer(inputs_text, return_tensors="pt", padding=True,
                           truncation=True, max_length=512)
        with torch.no_grad():
            generated = model.generate(**inputs, max_new_tokens=512, num_beams=2)
        output.extend(tokenizer.batch_decode(generated, skip_special_tokens=True))
    del model, tokenizer
    return output


def render_table(entries: dict[str, str]) -> str:
    lines = ["/* Generated from English with offline translation models; review recommended. */"]
    for key, value in entries.items():
        lines.append(f"{json.dumps(key, ensure_ascii=False)} = {json.dumps(value, ensure_ascii=False)};")
    return "\n".join(lines) + "\n"


def main() -> int:
    english = read_table(ENGLISH)
    if not english:
        raise RuntimeError("English localization table is empty")
    print(f"English source: {len(english)} entries", flush=True)

    for language in LANGUAGES:
        destination = ROOT / f"{language}.lproj" / "Localizable.strings"
        existing = read_table(destination) if destination.exists() else {}
        if set(existing) == set(english):
            print(f"SKIP {language}: already complete", flush=True)
            continue

        missing = [key for key in english if key not in existing]
        protected_inputs: list[str] = []
        placeholder_sets: list[list[str]] = []
        for key in missing:
            value = english[key]
            if value in PRESERVE or not re.search(r"[A-Za-z]", value):
                protected_inputs.append(value)
                placeholder_sets.append([])
                continue
            protected, markers = protect(value)
            protected_inputs.append(protected)
            placeholder_sets.append(markers)

        print(f"TRANSLATE {language}: {len(missing)} entries", flush=True)
        if language in HF_MODELS:
            model_id, prefix = HF_MODELS[language]
            translated = translate_hf(protected_inputs, model_id, prefix)
        else:
            translator = load_argos_translator(language)
            translated = []
            for index, value in enumerate(protected_inputs):
                source = english[missing[index]]
                if source in PRESERVE or not re.search(r"[A-Za-z]", source):
                    translated.append(value)
                else:
                    translated.append(translator.translate(value))
                if (index + 1) % 100 == 0:
                    print(f"  {language}: {index + 1}/{len(missing)}", flush=True)

        if len(translated) != len(missing):
            raise RuntimeError(f"{language}: translator returned the wrong number of entries")
        completed = dict(existing)
        for key, translated_value, markers in zip(missing, translated, placeholder_sets):
            source = english[key]
            if source in PRESERVE or not re.search(r"[A-Za-z]", source):
                completed[key] = source
            else:
                completed[key] = restore(translated_value, markers, key)

        if set(completed) != set(english):
            raise RuntimeError(f"{language}: generated key set does not match English")
        if completed.get("Delete", "Delete") == "Delete":
            raise RuntimeError(f"{language}: critical Delete term remained English")
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(render_table(completed), encoding="utf-8")
        print(f"COMPLETE {language}: {len(completed)} entries -> {destination}", flush=True)

    print("All requested localization tables generated.", flush=True)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"LOCALIZATION GENERATION FAILED: {error}", file=sys.stderr)
        raise
