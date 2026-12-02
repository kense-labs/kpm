"""Check the module dependency boundaries of the KPM process supervisor."""

from pathlib import Path
import re


SOURCE = Path(__file__).resolve().parent.parent / "src"
IMPORT = re.compile(r"^\s*import\s+([.\w]+)(?:\s+from\s+\"[^\"]+\")?\s*;", re.MULTILINE)
ALLOWED = {
    "domain": {"domain", "shared"},
    "shared": {"shared"},
    "application": {"application", "domain", "infrastructure", "shared"},
    "infrastructure": {"domain", "infrastructure", "shared"},
    "adapters": {"adapters", "application", "domain", "infrastructure", "shared"},
}


def check_boundaries():
    modules = {}
    for path in sorted(SOURCE.rglob("*.k")):
        name = path.relative_to(SOURCE)
        if name == Path("kpm_core.k"):
            continue
        if name.parts[0] not in ALLOWED:
            raise AssertionError(f"{name} is outside the defined layers")
        modules[name] = path.read_text(encoding="utf-8")
    edges = {path: set() for path in modules}
    external = {path: set() for path in modules}
    for path, body in modules.items():
        for name in IMPORT.findall(body):
            directory = path.parent if name.startswith(".") else Path()
            dependency = directory.joinpath(*name.lstrip(".").split(".")).with_suffix(".k")
            if dependency not in modules:
                external[path].add(name)
                continue
            if dependency.parts[0] not in ALLOWED[path.parts[0]]:
                raise AssertionError(f"{path} may not import {dependency}")
            edges[path].add(dependency)

    def dependencies(path, active, visited):
        if path in active:
            raise AssertionError(f"circular import through {path}")
        if path in visited:
            return
        visited.add(path)
        for dependency in edges[path]:
            dependencies(dependency, active | {path}, visited)

    domain = {path for path in modules if path.parts[0] == "domain"}
    if not domain:
        raise AssertionError("no domain modules found")
    for path in modules:
        closure = set()
        dependencies(path, set(), closure)
        if path in domain:
            for dependency in closure:
                if external[dependency] - {"std", "dictionary"}:
                    raise AssertionError(f"{path} reaches a non-domain dependency via {dependency}")
                if re.search(r"^\s*extern\b", modules[dependency], re.MULTILINE):
                    raise AssertionError(f"{path} reaches native code via {dependency}")


if __name__ == "__main__":
    check_boundaries()
    print("KPM module boundaries passed")
