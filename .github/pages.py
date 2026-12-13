"""Assembler les exports Web du catalogue public sans exécuter le contenu des archives."""
import hashlib
import html
import json
from pathlib import Path
import re
import subprocess
import tempfile
from zipfile import ZipFile

ROOT = Path("_site")
DOWNLOAD = "https://github.com/sinikebe/jeu-sans-nom/releases/download"
RUNTIME = ("index.wasm", "index.js", "index.audio.worklet.js", "index.audio.position.worklet.js")
FILES = ("index.pck", "index.icon.png", "index.apple-touch-icon.png", "index.png", "LICENCES.txt")


def install(source, destination):
    # Mutualiser le moteur de 38 Mo entre les versions issues du même modèle Godot.
    with ZipFile(source) as archive:
        if sum(item.file_size for item in archive.infolist()) > 512 * 1024**2:
            raise ValueError("Export Web trop volumineux")
        files = {name: archive.read(name) for name in RUNTIME + FILES}
        page = archive.read("index.html").decode()
    key = hashlib.sha256()
    for name in RUNTIME:
        key.update(hashlib.sha256(files[name]).digest())
    runtime = ROOT / key.hexdigest()
    if not runtime.exists():
        runtime.mkdir()
        for name in RUNTIME:
            (runtime / name).write_bytes(files[name])
    destination.mkdir()
    for name in FILES:
        (destination / name).write_bytes(files[name])
    # Godot doit charger le pack propre à ce build et le moteur partagé.
    prefix = "../" + runtime.name + "/index"
    if '"executable":"index"' not in page or 'src="index.js"' not in page:
        raise ValueError("Modèle HTML Godot incompatible")
    page = page.replace('"executable":"index"', f'"executable":"{prefix}","mainPack":"index.pck"')
    page = page.replace('"index.wasm"', f'"{prefix}.wasm"').replace('src="index.js"', f'src="{prefix}.js"')
    (destination / "index.html").write_text(page)


def download(tag, digest):
    if not re.fullmatch(r"jsn-[a-z0-9][a-z0-9._-]{0,62}-[0-9]+", tag):
        raise ValueError("Tag de build incorrect")
    with tempfile.TemporaryDirectory() as folder:
        source = Path(folder) / "web.zip"
        subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                        "--proto", "=https", "--retry", "3", "--max-time", "180",
                        "-o", source, f"{DOWNLOAD}/{tag}/web.zip"], check=True)
        if hashlib.sha256(source.read_bytes()).hexdigest() != digest:
            raise ValueError(f"Empreinte invalide pour {tag}")
        install(source, ROOT / tag)


def assemble(branches):
    ROOT.mkdir()
    options = []
    order = [name for name in ("main", "dev") if name in branches]
    order += sorted(branches.keys() - set(order))
    for branch in order:
        builds = [item for item in branches[branch] if item.get("web_sha256")]
        if not builds:
            continue
        name = html.escape(branch)
        options.append(f'<optgroup label="{name}">')
        for item in builds:
            tag = item["tag"]
            print("Installation", tag, flush=True)
            download(tag, item["web_sha256"])
            if not (ROOT / "icon.png").exists():
                (ROOT / "icon.png").write_bytes((ROOT / tag / "index.icon.png").read_bytes())
            version = html.escape(item["version_name"])
            label = f"{name} · {version} · build {int(item['content_version'])}"
            options.append(f'<option value="{tag}">{label}</option>')
        options.append("</optgroup>")
    if not options:
        raise ValueError("Aucune archive Web")
    template = Path(".github/index.html").read_text()
    (ROOT / "index.html").write_text(template.replace("<!-- builds -->", "\n".join(options)))


if __name__ == "__main__":
    assemble(json.loads(Path("catalog.json").read_text())["branches"])
