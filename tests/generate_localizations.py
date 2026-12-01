#!/usr/bin/env python3
"""Generate complete .lproj tables from en.lproj using Google Translate's web endpoint.

This is an automated first-pass localization generator. It preserves .strings keys,
printf placeholders, WQ Files branding, and the Info.plist location disclosure.
Review native-language phrasing before a public release.
"""
from __future__ import annotations

import concurrent.futures
import json
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
EXISTING_INFO_LANGUAGES = {
    "ar": "ar", "de": "de", "es": "es", "it": "it", "ja": "ja",
    "ko": "ko", "pl": "pl", "pt-BR": "pt", "ru": "ru", "th": "th",
    "tr": "tr", "vi": "vi", "zh-Hans": "zh-CN",
}
LANGUAGES = {
    "fr": "fr", "nl": "nl", "sv": "sv", "da": "da", "nb": "no",
    "fi": "fi", "cs": "cs", "sk": "sk", "hu": "hu", "ro": "ro",
    "el": "el", "he": "iw", "uk": "uk", "id": "id", "ms": "ms",
    "hi": "hi", "bn": "bn", "ta": "ta", "ur": "ur", "fa": "fa",
    "bg": "bg", "hr": "hr", "sr": "sr", "sl": "sl", "et": "et",
    "lv": "lv", "lt": "lt", "is": "is", "ca": "ca", "fil": "tl",
}
ENTRY = re.compile(r'^("(?:\\.|[^"\\])*")\s*=\s*("(?:\\.|[^"\\])*");$')
PLACEHOLDER = re.compile(r'%(?:\d+\$)?[-+ #0\']*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|ll|[hljztLq])?[@diuoxXfFeEgGaAcCsSpn%]')
TOKEN = re.compile(r'WQPH[0-9]+TOKEN')

def parse_strings(path: Path) -> list[tuple[str, str]]:
    result = []
    for line_no, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line or line.startswith("/*"):
            continue
        match = ENTRY.match(line)
        if not match:
            raise RuntimeError(f"{path}:{line_no}: unsupported .strings syntax")
        result.append((json.loads(match.group(1)), json.loads(match.group(2))))
    return result

def quote(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)

def protect(text: str) -> tuple[str, dict[str, str], list[str]]:
    replacements: dict[str, str] = {}
    ordered: list[str] = []
    def sub(match):
        token = f"WQPH{len(replacements)}TOKEN"
        replacements[token] = match.group(0)
        ordered.append(token)
        return token
    text = PLACEHOLDER.sub(sub, text)
    for literal in ("WQ Files", "LiveContainer"):
        if literal in text:
            token = f"WQPH{len(replacements)}TOKEN"
            replacements[token] = literal
            text = text.replace(literal, token)
    text = text.replace("\n", " WQPHNEWLINETOKEN ")
    return text, replacements, ordered

def unprotect(text: str, replacements: dict[str, str]) -> str:
    text = text.replace("WQPHNEWLINETOKEN", "\n")
    for token, value in replacements.items():
        text = text.replace(token, value)
    return text.strip()

def request_translation(text: str, target: str) -> str:
    query = urllib.parse.urlencode({
        "client": "gtx", "sl": "en", "tl": target, "dt": "t", "q": text,
    })
    url = "https://translate.googleapis.com/translate_a/single?" + query
    req = urllib.request.Request(url, headers={
        "User-Agent": "Mozilla/5.0 WQFiles-localization/1.0",
        "Referer": "https://translate.google.com/",
    })
    # Keep the unauthenticated web endpoint below its burst limit. A 429 is
    # retried using Retry-After when supplied, otherwise with a 60s cooldown.
    for attempt in range(8):
        time.sleep(1.0)
        try:
            with urllib.request.urlopen(req, timeout=45) as response:
                payload = json.loads(response.read().decode("utf-8"))
            return "".join(part[0] for part in (payload[0] or []) if part and part[0])
        except urllib.error.HTTPError as error:
            if error.code != 429 and error.code < 500:
                raise
            retry_after = error.headers.get("Retry-After")
            delay = max(60.0, float(retry_after)) if retry_after else min(60.0, 5.0 * (2 ** attempt))
            print(f"translation endpoint returned HTTP {error.code}; waiting {delay:.0f}s", flush=True)
            time.sleep(delay)
    raise RuntimeError("translation endpoint remained rate-limited after retries")

def translate_batch(items: list[str], target: str) -> list[str]:
    protected = [protect(item) for item in items]
    texts = [x[0] for x in protected]
    markers = [f"QZXWQSEP{i:03d}XQZ" for i in range(len(texts))]
    combined = " ".join(marker + " " + value for marker, value in zip(markers, texts))
    translated = request_translation(combined, target)
    if all(marker in translated for marker in markers):
        pieces = []
        for i, marker in enumerate(markers):
            start = translated.index(marker) + len(marker)
            end = translated.index(markers[i + 1], start) if i + 1 < len(markers) else len(translated)
            pieces.append(translated[start:end].strip())
        output = [unprotect(piece, protected[i][1]) for i, piece in enumerate(pieces)]
        if all(output):
            return output
    # Some language pairs rewrite separator tokens. Retry each string separately
    # rather than risking a shifted/misaligned translation table.
    output = []
    for text, (_, replacements, _) in zip(texts, protected):
        translated_one = request_translation(text, target)
        output.append(unprotect(translated_one, replacements))
        time.sleep(0.08)
    return output

def chunks(items: list[str], limit: int = 2600):
    batch, size = [], 0
    for item in items:
        cost = len(item) + 24
        if batch and size + cost > limit:
            yield batch
            batch, size = [], 0
        batch.append(item)
        size += cost
    if batch:
        yield batch

def translate_table(source: list[tuple[str, str]], target: str) -> list[tuple[str, str]]:
    keys = [key for key, _ in source]
    values = [value for _, value in source]
    batches = list(chunks(values))
    translated_batches: list[list[str] | None] = [None] * len(batches)
    def work(index_batch):
        index, batch = index_batch
        for attempt in range(5):
            try:
                return index, translate_batch(batch, target)
            except Exception:
                if attempt == 4:
                    raise
                time.sleep(2 ** attempt)
        raise AssertionError("unreachable")
    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
        for index, translated in pool.map(work, enumerate(batches)):
            translated_batches[index] = translated
    translated = [value for batch in translated_batches for value in (batch or [])]
    if len(translated) != len(source) or any(not value.strip() for value in translated):
        raise RuntimeError(f"{target}: translation count/empty-value mismatch")
    for (key, original), value in zip(source, translated):
        if PLACEHOLDER.findall(original) != PLACEHOLDER.findall(value):
            raise RuntimeError(f"{target}: placeholder mismatch in {key!r}: {original!r} -> {value!r}")
    return list(zip(keys, translated))

def write_table(path: Path, entries: list[tuple[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    lines = ["/* Automatically generated from en.lproj. Review before release. */"]
    lines.extend(f"{quote(key)} = {quote(value)};" for key, value in entries)
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")

def main() -> int:
    source_path = ROOT / "en.lproj/Localizable.strings"
    source = parse_strings(source_path)
    if len(source) < 1000:
        raise RuntimeError(f"Unexpectedly small English table: {len(source)}")
    info_text = "WQ Files uses one location fix when it opens to choose a language for your country. Location is not tracked in the background."
    for locale, target in LANGUAGES.items():
        print(f"[{locale}] translating {len(source)} strings", flush=True)
        entries = translate_table(source, target)
        write_table(ROOT / f"{locale}.lproj/Localizable.strings", entries)
        info = translate_batch([info_text], target)[0]
        write_table(ROOT / f"{locale}.lproj/InfoPlist.strings", [
            ("NSLocationWhenInUseUsageDescription", info)
        ])
        print(f"[{locale}] wrote {len(entries)} strings + InfoPlist.strings", flush=True)
    # The new locale tables above also need translated permission prompts in
    # every pre-existing language, including the English identity table.
    for locale, target in EXISTING_INFO_LANGUAGES.items():
        translated_info = translate_batch([info_text], target)[0]
        write_table(ROOT / f"{locale}.lproj/InfoPlist.strings", [
            ("NSLocationWhenInUseUsageDescription", translated_info)
        ])
        print(f"[{locale}] wrote InfoPlist.strings", flush=True)
    write_table(ROOT / "en.lproj/InfoPlist.strings", [
        ("NSLocationWhenInUseUsageDescription", info_text)
    ])
    return 0

if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"localization generation failed: {error}", file=sys.stderr)
        raise
