#!/usr/bin/env python3
"""Checks that every text the user sees can be translated, and is (docs/architecture-next.md, languages).

    python3 -I scripts/check-localization.py [--derived DIR ...] [--missing] [--write]

The English in the code is the key, in plain ASCII; what follows "||" in it only tells apart two uses of the same
words that other languages translate differently, and is not shown. English has a text of its own in the catalogs
where it is typeset (curly quotes, an ellipsis) or counts. Two kinds of literals are looked up in Translations/:
  L("...")          in the app and the packages (DMCore/LocalText.swift), and t("...") in the screens of Windows and
                    Linux (Desktop/App); found by reading the code.
  Text("...") etc.  SwiftUI's own and String(localized:); only the compiler knows which literals these are.
                    It lists them in *.stringsdata while building (SWIFT_EMIT_LOC_STRINGS, on in project.yml).
                    --derived names the DerivedData folders to read them from; build both editions first.
                    Without it only the first kind is checked.

Errors: a sentence in the app's code that is neither; a text without a translation in every language of the
catalog, or without all its plural forms; a translation nothing uses; one with other placeholders than the
original; a text of a built-in plug-in that its locales/<language>.json lack in one of the app's languages, or of
a sample plug-in in one it has (zh-Hant at least).
--missing prints what is not translated yet as JSON, by language. --write puts new texts into the catalogs,
without a translation.
"""
import argparse, collections, glob, json, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CATALOGS = {"App": "Translations/App/Localizable.xcstrings", "Widgets": "Translations/Widgets/Localizable.xcstrings"}
INFO = "Translations/App/InfoPlist.xcstrings"
SOURCE = "en"
# The forms of a counted text each language needs besides "other".
PLURALS = {"en": ["one"], "de": ["one"], "es": ["one"], "fr": ["one"], "it": ["one"], "pt-BR": ["one"], "ru": ["one", "few", "many"]}
WORDS = re.compile(r"[A-Za-z]")
# Words with a space between them that begin like a sentence: in the app's own code most likely shown to someone.
SENTENCE = re.compile(r"^[A-Z][a-z']+ [A-Za-z]")
# Code before a literal that is for developers, not shown.
FOR_DEVELOPERS = re.compile(r"(log|logger|note|print|fatalError|precondition|preconditionFailure|assertionFailure|assert|report|Logger|debug|info|error|warning|reason:|forKey:|named:|systemName:|verbatim:)\(?\s*(\w+: )?$")
NAMES = {"Indium Download Manager", "Swift System"}
PLACEHOLDER = re.compile(r"%(?:(\d+)\$)?(@|lld|%)")


class Literal:
    """A string literal, with the ones inside its interpolations counted separately."""
    def __init__(self, text, start, hashes):
        self.text, self.start, self.hashes, self.parts, self.end = text, start, hashes, [], start

    @property
    def line(self): return self.text.count("\n", 0, self.start) + 1

    @property
    def column(self): return len(self.text[self.text.rfind("\n", 0, self.start) + 1:self.start].encode()) + 1

    @property
    def words(self): return "".join(t for kind, t in self.parts if kind == "text")

    @property
    def looked_up(self): return self.text[:self.start].endswith("L(") and not re.search(r"[\w.]L\($", self.text[:self.start])

    @property
    def key(self):
        arguments = any(kind == "code" for kind, _ in self.parts)
        out = ""
        for kind, t in self.parts:
            if kind == "code":
                out += "%lld" if t.startswith("count: ") else "%@"
            else:
                t = re.sub(r'\\(n|t|"|\\|\'|u\{([0-9A-Fa-f]+)\})', lambda m: chr(int(m[2], 16)) if m[2] else {"n": "\n", "t": "\t"}.get(m[1], m[1]), t)
                out += t.replace("%", "%%") if arguments else t
        return out


def literals(s):
    """Every Swift string literal in `s`."""
    out, n = [], len(s)

    def code(i, nested):
        level = 0
        while i < n:
            if s.startswith("//", i):
                j = s.find("\n", i)
                i = n if j < 0 else j
                continue
            if s.startswith("/*", i):
                depth, i = 1, i + 2
                while i < n and depth:
                    if s.startswith("/*", i): depth, i = depth + 1, i + 2
                    elif s.startswith("*/", i): depth, i = depth - 1, i + 2
                    else: i += 1
                continue
            m = re.compile(r'#*"').match(s, i)
            if m:
                i = literal(i, len(m.group()) - 1)
                continue
            if s[i] == "(": level += 1
            elif s[i] == ")":
                if level == 0 and nested: return i + 1
                level -= 1
            i += 1
        return i

    def literal(i, hashes):
        found = Literal(s, i, hashes)
        out.append(found)
        i += hashes
        quote = '"""' if s.startswith('"""', i) else '"'
        i += len(quote)
        end, escape, text = quote + "#" * hashes, "\\" + "#" * hashes, ""
        while i < n and not s.startswith(end, i):
            if s.startswith(escape + "(", i):
                a = i + len(escape) + 1
                i = code(a, True)
                found.parts += [("text", text), ("code", s[a:i - 1])]
                text = ""
            elif s.startswith(escape, i):
                text, i = text + s[i:i + len(escape) + 1], i + len(escape) + 1
            else:
                text, i = text + s[i], i + 1
        found.parts.append(("text", text))
        found.end = i + len(end)
        return found.end

    code(0, False)
    return out


def sources():
    for root in ("App", "Widgets", "Packages", "Desktop"):
        for path in sorted(glob.glob(os.path.join(ROOT, root, "**/*.swift"), recursive=True)):
            path = os.path.relpath(path, ROOT)
            if not re.search(r"/(\.build|Tests|checkouts)/", path): yield path


def kotlin():
    """The texts the screens of the other systems ask for: t("...")."""
    for path in sorted(glob.glob(os.path.join(ROOT, "Desktop/App/src/main/**/*.kt"), recursive=True) + glob.glob(os.path.join(ROOT, "Windows/starter/*.c"))):
        text = open(path, encoding="utf-8").read()
        for found in re.finditer(r'\bt\("((?:[^"\\]|\\.)*)"', text):
            yield f"{os.path.relpath(path, ROOT)}:{text.count(chr(10), 0, found.start()) + 1}", json.loads(f'"{found[1]}"')


def from_compiler(folders):
    """{path: {(line, column): key}} of the literals SwiftUI looks up itself."""
    out = collections.defaultdict(dict)
    for folder in folders:
        files = glob.glob(os.path.join(folder, "Build/Intermediates.noindex/**/*.stringsdata"), recursive=True)
        if not files: sys.exit(f"{folder}: no *.stringsdata; build first")
        for file in files:
            data = json.load(open(file))
            path = os.path.relpath(data["source"], ROOT)
            for entries in data.get("tables", {}).values():
                for e in entries: out[path][(e["location"]["startingLine"], e["location"]["startingColumn"])] = e["key"]
    return out


def values(localization):
    """The texts of one language: one, or one for each plural form."""
    if "stringUnit" in localization: return [localization["stringUnit"]["value"]]
    return [v["stringUnit"]["value"] for v in localization["variations"]["plural"].values()]


def placeholders(text):
    out, n = {}, 0
    for position, kind in PLACEHOLDER.findall(text):
        if kind == "%": continue
        n += 1
        out[int(position) if position else n] = kind
    return out


def plugin_texts(manifest):
    """{where in locales/*.json: text} of a plugin.json."""
    out = {(k,): manifest[k] for k in ("name", "summary", "description") if k in manifest}
    for area in ("operation", "engine", "runtime"):
        area = manifest.get(area) or {}
        for page in area.get("pages") or []: out[("pages", page["id"])] = page.get("title", "")
        browser = area.get("browser") or {}
        if "title" in browser: out[("browser", "title")] = browser["title"]
        for button in browser.get("toolbar") or []: out[("browser", "toolbar", button["id"])] = button.get("title", "")
        for item in ((area.get("permissions") or {}).get("web") or {}).get("linkMenu") or []:
            if isinstance(item, dict): out[("linkMenu", item["id"])] = item.get("title", "")
    for group in ("settings", "newTask", "taskOptions", "taskInfo"):
        for field in manifest.get(group) or []:
            for k in ("title", "description"):
                if k in field: out[(group, field["name"], k)] = field[k]
            for option in field.get("options") or []: out[(group, field["name"], "options", str(option["value"]))] = option.get("label", "")
    for account in manifest.get("accounts") or []: out[("accounts", account["id"])] = account.get("title", "")
    return {k: v for k, v in out.items() if v}


def program_texts(folder):
    """The texts a plug-in's programs and pages look up (t('...') and T('...')), and all their code."""
    asked, code = set(), ""
    for file in glob.glob(os.path.join(folder, "**/*"), recursive=True):
        if file.endswith((".js", ".html", ".go", ".rs")) and "/locales/" not in file and "/test/" not in file:
            text = open(file, encoding="utf-8").read()
            code += text
            for m in re.finditer(r"""(?<![\w.])[tT]\((?:'((?:[^'\\]|\\.)*)'|"((?:[^"\\]|\\.)*)")""", text):
                asked.add(re.sub(r"\\(.)", r"\1", m[1] or m[2] or ""))
    return asked - {""}, re.sub(r"\\(['\"])", r"\1", code)


def check_plugins(languages):
    for file in sorted(glob.glob(os.path.join(ROOT, "App/*Plugins/*/plugin.json")) + glob.glob(os.path.join(ROOT, "Samples/*/plugin.json"))):
        name, folder, manifest = os.path.relpath(file, ROOT), os.path.dirname(file), json.load(open(file, encoding="utf-8"))
        if manifest.get("language") != SOURCE: yield f"{name}: written in {manifest.get('language')}, not {SOURCE}"
        translated = dict(manifest.get("locales", {}))
        for path in glob.glob(os.path.join(folder, "locales", "*.json")): translated[os.path.basename(path)[:-5]] = json.load(open(path, encoding="utf-8"))
        def text(language, where):
            value = translated.get(language, {})
            for step in where: value = value.get(step, {})
            return value or None
        asked, code = program_texts(folder)
        # A single word may be a name, the same everywhere (Kad): then no language has it.
        texts = [where for where, text_ in plugin_texts(manifest).items() if " " in text_ or any(text(l, where) for l in translated)]
        texts += [("texts", key) for key in sorted(asked | {k for l in translated.values() for k in l.get("texts", {})})]
        for language in sorted(set(languages if name.startswith("App/") else ["zh-Hant"]) | set(translated)):
            for where in texts:
                value = text(language, where)
                if not value: yield f"{name}: no {language}: {'.'.join(where)}"
                elif where[0] == "texts" and sorted(re.findall(r"\{\d\}|%[a-z]", value)) != sorted(re.findall(r"\{\d\}|%[a-z]", where[1])): yield f"{name}: {language} has other placeholders: {where[1]}"
        for key in sorted({k for l in translated.values() for k in l.get("texts", {})}):
            if key not in code: yield f"{name}: nothing uses {key[:60]!r}"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--derived", action="append", default=[])
    parser.add_argument("--missing", action="store_true")
    parser.add_argument("--write", action="store_true")
    options = parser.parse_args()
    compiled = from_compiler(options.derived)
    problems, used = [], {name: collections.defaultdict(list) for name in CATALOGS}
    for path in sources():
        text = open(os.path.join(ROOT, path), encoding="utf-8").read()
        catalog, places = used["Widgets" if path.startswith("Widgets/") else "App"], dict(compiled.get(path, {}))
        for l in literals(text):
            theirs = places.pop((l.line, l.column), None)
            if l.looked_up: catalog[l.key].append(f"{path}:{l.line}")
            elif theirs is not None: catalog[theirs].append(f"{path}:{l.line}")
            elif options.derived and path.startswith(("App/", "Widgets/")) and SENTENCE.search(l.words) and not l.hashes \
                    and not FOR_DEVELOPERS.search(text[:l.start]) and l.words not in NAMES:
                problems.append(f"{path}:{l.line}: not looked up: {l.words[:60]}")
        # The app's two editions, or an edit since the build.
        for (line, _), key in places.items(): problems.append(f"{path}:{line}: the build is older than the code: {key[:40]}")
    for where, key in kotlin(): used["App"][key].append(where)
    missing = collections.defaultdict(dict)
    app_languages = set()
    for name, file in CATALOGS.items():
        file = os.path.join(ROOT, file)
        catalog = json.load(open(file, encoding="utf-8"))
        strings = catalog["strings"]
        app_languages |= {l for s in strings.values() for l in s.get("localizations", {})} - {SOURCE}
        for key, where in sorted(used[name].items()):
            # Symbols are the same in every language; so are names, which the catalog marks.
            if key not in strings and not WORDS.search(PLACEHOLDER.sub("", key)): continue
            entry = strings.get(key, {})
            if entry.get("shouldTranslate") is False: continue
            has, shown = entry.get("localizations", {}), key.split("||")[0]
            if not key.isascii(): problems.append(f"{where[0]}: a key has to be plain ASCII: {key[:60]!r}")
            if SOURCE not in has and ("||" in key or re.search(r"""['"]|\.\.\.""", key)): problems.append(f"{where[0]}: English needs its typeset text in the catalog: {key[:60]!r}")
            for language in sorted(app_languages | {SOURCE} & set(has)):
                if language not in has:
                    missing[language].setdefault(name, {})[key] = where
                    if not options.missing: problems.append(f"{where[0]}: no {language}: {key[:60]!r}")
                    continue
                forms = has[language].get("variations", {}).get("plural")
                if "plural" in has.get(SOURCE, {}).get("variations", {}) and set(PLURALS.get(language, [])) - set(forms or {}):
                    problems.append(f"{where[0]}: {language} lacks plural forms: {key[:60]!r}")
                for value in values(has[language]):
                    asked, given = placeholders(key), placeholders(value)
                    if any(asked.get(n) != kind for n, kind in given.items()) or (len(given) < len(asked) and not forms):
                        problems.append(f"{where[0]}: {language} has other placeholders: {key[:60]!r}")
                    if value.count("%%") != key.count("%%"): problems.append(f"{where[0]}: {language} has another percent sign: {key[:60]!r}")
            if options.write: strings.setdefault(key, {"extractionState": "manual"})
        if options.derived:
            for key in sorted(set(strings) - set(used[name])): problems.append(f"{CATALOGS[name]}: nothing uses {key[:60]!r}")
        if options.write:
            catalog["strings"] = dict(sorted(strings.items()))
            json.dump(catalog, open(file, "w", encoding="utf-8"), ensure_ascii=False, indent=2, separators=(",", " : "))
    # What iOS itself shows (project.yml has the English).
    for key, entry in json.load(open(os.path.join(ROOT, INFO), encoding="utf-8"))["strings"].items():
        for language in sorted((app_languages | {SOURCE}) - set(entry["localizations"])): problems.append(f"{INFO}: no {language}: {key}")
    # What iOS is told the app has.
    listed = set(re.findall(r"CFBundleLocalizations: \[(.*?)\]", open(os.path.join(ROOT, "project.yml"), encoding="utf-8").read()))
    if listed != {", ".join([SOURCE])} and any(set(l.split(", ")) != app_languages | {SOURCE} for l in listed):
        problems.append(f"project.yml: CFBundleLocalizations differs from the catalogs: {', '.join(sorted(app_languages))}")
    problems += check_plugins(sorted(app_languages))
    if options.missing:
        json.dump(missing, sys.stdout, ensure_ascii=False, indent=1)
        return 0
    for problem in problems: print(problem)
    counts = ", ".join(f"{name}: {len(keys)}" for name, keys in used.items())
    print(f"{len(problems)} problems ({counts} texts)")
    return 1 if problems else 0


sys.exit(main())
