# Newsreader & Public Sans (Espresso editorial)

The web site loads local `newsreader-variable.ttf` (copied from `design/fonts/newsreader/Newsreader[opsz,wght].ttf`,
SIL OFL 1.1; see `OFL-Newsreader.txt`) as `--font-newsreader` for display headings, and local Public Sans
Latin weights 400, 500, 600 and 700 (`@fontsource/public-sans@5.3.0`, SIL OFL 1.1; see `OFL-PublicSans.txt`)
as `--font-public-sans` for body text and controls.

# Bricolage Grotesque (legacy Signal font, kept on disk)

`bricolage-grotesque-variable.ttf` is the display face of the Signal visual system (ADR-015),
copied unchanged from the official Google Fonts repository,
`ofl/bricolagegrotesque/BricolageGrotesque[opsz,wdth,wght].ttf` (SHA-256
`413e7357809ddd12fd80a96a8a396de0e401638d4acd3cb3e37532f0472ac682`), renamed only so
`next/font/local` paths stay plain. Variable axes: opsz 12 to 96, wdth 75 to 100, wght 200 to
800. Licensed under the SIL Open Font License 1.1; see OFL-BricolageGrotesque.txt. The master
copy lives in `design/fonts/bricolage-grotesque/`. The web build loads a WOFF2 derivative with `next/font/local` as `--font-bricolage`. The Public Sans files above are no longer imported.

The site uses normal width throughout. The WOFF2 file fixes the width at 100 and preserves
optical size, weight and all 527 mapped characters. To regenerate from this directory
with FontTools and Brotli installed, run the following Python code.

```python
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

original = TTFont("bricolage-grotesque-variable.ttf")
web = instantiateVariableFont(original, {"wdth": 100})
web.flavor = "woff2"
web.save("bricolage-grotesque-variable.woff2")
assert TTFont("bricolage-grotesque-variable.woff2").getBestCmap() == original.getBestCmap()
```
