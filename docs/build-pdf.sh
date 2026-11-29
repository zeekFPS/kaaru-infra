#!/usr/bin/env bash
# Regenere docs/rapport.pdf depuis docs/rapport.md.
# Necessite pandoc, lualatex et les polices DejaVu (paquets texlive-xetex,
# fonts-dejavu). Le bloc de titre du markdown est retire : il vit dans les
# metadonnees pour ne pas s'afficher deux fois dans le PDF.
set -euo pipefail

cd "$(dirname "$0")"

python3 - <<'PY'
import pathlib

src = pathlib.Path("rapport.md").read_text(encoding="utf-8").splitlines(keepends=True)
body = src[4:]                       # titre, ligne projet, auteurs, depots
while body and body[0].strip() in ("", "---"):
    body.pop(0)
pathlib.Path(".pdf-body.md").write_text("".join(body), encoding="utf-8")
PY

cat > .header.tex <<'TEX'
\usepackage{etoolbox}
\usepackage{float}
\floatplacement{figure}{H}
\AtBeginEnvironment{longtable}{\small}
\setlength{\tabcolsep}{4pt}
\renewcommand{\arraystretch}{1.12}
TEX

trap 'rm -f .pdf-body.md .header.tex' EXIT

pandoc .pdf-body.md -o rapport.pdf \
  --pdf-engine=lualatex \
  -V lang=fr \
  -V mainfont="DejaVu Serif" \
  -V monofont="DejaVu Sans Mono" \
  -V geometry:margin=2cm \
  -V fontsize=10pt \
  -V colorlinks=true \
  --toc --toc-depth=2 \
  -H .header.tex \
  --metadata title="Kaaru — QR codes dynamiques sur Azure" \
  --metadata subtitle="Projet Cloud Computing — JUNIA ISEN, 5e annee" \
  --metadata author="Paul-Victor Delerue, Louis Thepkaisone, Quentin Larouziere" \
  --metadata date="29 novembre 2026"

echo "rapport.pdf regenere ($(pdfinfo rapport.pdf | awk '/^Pages/{print $2}') pages)"
