#!/usr/bin/env python3
"""Gera os arquivos de marca do BifrostRemote a partir de branding/source/.

    python3 remote-client/branding/generate.py

Escreve branding/files/<caminho no RustDesk>, que prepare-source.sh copia por cima
da fonte do RustDesk. Rode de novo e faça commit sempre que as imagens de
branding/source/ mudarem. Requer Pillow.

- app-icon.png (quadrado, ao menos 256 px): ícones do executável, instalador,
  atalhos, barra de tarefas e bandeja.
- app-logo.png (símbolo + nome em branco, fundo transparente): logotipo da tela
  inicial no tema escuro; no tema claro o nome branco vira azul-marinho.
"""
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent
SOURCE = ROOT / "source"
FILES = ROOT / "files"
NAVY = (13, 40, 73)  # fundo do ícone da BC2C
ICO_SIZES = [(16, 16), (20, 20), (24, 24), (32, 32), (40, 40), (48, 48), (64, 64), (128, 128), (256, 256)]


def save_png(image: Image.Image, relative: str) -> None:
    target = FILES / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    image.save(target, "PNG", optimize=True)


def save_ico(image: Image.Image, relative: str) -> None:
    target = FILES / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    image.save(target, "ICO", sizes=ICO_SIZES)


def resized(image: Image.Image, size: int) -> Image.Image:
    return image.resize((size, size), Image.Resampling.LANCZOS)


def recolor_white(image: Image.Image, color: tuple[int, int, int]) -> Image.Image:
    """Troca pixels quase brancos (o nome "BC2C") pela cor dada, preservando a transparência."""
    out = image.copy()
    pixels = out.load()
    for y in range(out.height):
        for x in range(out.width):
            r, g, b, a = pixels[x, y]
            if a and min(r, g, b) >= 200:
                pixels[x, y] = (*color, a)
    return out


def fit_canvas(image: Image.Image, width: int, height: int, margin: int = 0) -> Image.Image:
    """Centraliza a imagem numa tela transparente do tamanho dado, sem distorcer."""
    content = image.copy()
    content.thumbnail((width - 2 * margin, height - 2 * margin), Image.Resampling.LANCZOS)
    canvas = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    canvas.paste(content, ((width - content.width) // 2, (height - content.height) // 2), content)
    return canvas


def main() -> None:
    icon = Image.open(SOURCE / "app-icon.png").convert("RGBA")
    logo = Image.open(SOURCE / "app-logo.png").convert("RGBA")
    logo = logo.crop(logo.getbbox())

    # Ícones do executável Flutter, do instalador/recursos Rust e da bandeja.
    for relative in ("flutter/windows/runner/resources/app_icon.ico", "res/icon.ico", "res/tray-icon.ico"):
        save_ico(icon, relative)
    save_png(resized(icon, 1024), "res/icon.png")
    for size, name in ((32, "32x32.png"), (64, "64x64.png"), (128, "128x128.png"), (256, "128x128@2x.png")):
        save_png(resized(icon, size), f"res/{name}")

    # O app usa assets/icon.png no título da janela e na bandeja (data\\flutter_assets\\assets\\icon.png).
    save_png(resized(icon, 256), "flutter/assets/icon.png")

    # Tela inicial: até 300 x 60 px; o dobro para telas de alta densidade.
    save_png(fit_canvas(logo, 600, 120), "flutter/assets/logo_dark.png")
    save_png(fit_canvas(recolor_white(logo, NAVY), 600, 120), "flutter/assets/logo_light.png")

    # Rótulo da janela de extração do instalador (96 x 32, fundo claro).
    save_png(fit_canvas(recolor_white(logo, NAVY), 96, 32, margin=2), "libs/portable/src/res/label.png")

    for path in sorted(FILES.rglob("*")):
        if path.is_file():
            print(path.relative_to(FILES))


if __name__ == "__main__":
    main()
