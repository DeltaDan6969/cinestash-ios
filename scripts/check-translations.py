#!/usr/bin/env python3
"""Lists text in the app that Shared/Localizable.xcstrings has no translation for.

Run after a build:  scripts/check-translations.py <DerivedData folder>
Only reports: untranslated text shows in English, so it never fails a build."""
import json, pathlib, sys

root = pathlib.Path(__file__).resolve().parent.parent
catalog = json.loads((root / "Shared/Localizable.xcstrings").read_text())["strings"]
languages = {"es", "fr", "de"}
used = set()
for path in pathlib.Path(sys.argv[1]).rglob("*.stringsdata"):
    if "SourcePackages" in path.parts: continue
    for entry in json.loads(path.read_text()).get("tables", {}).get("Localizable", []):
        used.add(entry["key"])

def done(entry):
    return entry.get("shouldTranslate") is False or languages <= entry.get("localizations", {}).keys()

missing = sorted(k for k in used if k.strip() and not done(catalog.get(k, {})))
for key in missing: print("UNTRANSLATED", json.dumps(key, ensure_ascii=False))
print(f"{len(used)} texts in the app, {len(missing)} untranslated, {len(set(catalog) - used)} translations not used by this build")
