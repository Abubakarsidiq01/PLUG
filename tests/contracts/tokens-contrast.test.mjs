// Every text and control colour pair in design/tokens.json meets WCAG 2.x AA (manual §16.8:
// "Contrast passes AA, verified rather than assumed"). Runs with `pnpm test:contracts`.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const { color, iosDark, ios } = JSON.parse(readFileSync(new URL("../../design/tokens.json", import.meta.url), "utf8"));
const get = (path, palette = color) => path.split(".").reduce((node, key) => node[key], palette);

function luminance(hex) {
  const lin = (c) => (c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
  const [r, g, b] = [1, 3, 5].map((i) => lin(parseInt(hex.slice(i, i + 2), 16) / 255));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}
const ratio = (a, b, palette = color) => contrast(get(a, palette), get(b, palette));
const contrast = (a, b) => {
  const [hi, lo] = [luminance(a), luminance(b)].sort((x, y) => y - x);
  return (hi + 0.05) / (lo + 0.05);
};

const TEXT = [
  ["ink.900", "paper"], ["ink.900", "card"], ["ink.900", "sunk"], ["ink.600", "paper"], ["ink.600", "card"],
  ["ink.600", "sunk"], ["card", "ink.900"], ["card", "ink.950"],
  ["alert.600", "alert.50"], ["alert.600", "card"], ["alert.600", "paper"],
  // Espresso: forest green links on cream, cream text on green actions.
  ["brand.green", "paper"], ["brand.green", "card"], ["card", "brand.green"], ["paper", "brand.green"], ["card", "brand.greenPressed"],
  ...["confirmed", "recent", "estimated", "unknown"].flatMap((t) => [
    [`truth.${t}`, `truthSurface.${t}`], [`truth.${t}`, "card"], [`truth.${t}`, "paper"],
  ]),
];
const NON_TEXT = [
  ["rule.control", "card"], ["rule.control", "paper"],
  ["ink.400", "paper"], ["ink.400", "card"], ["brand.brass", "paper"],
];

// iOS replaces a few light values (ios.color); its green actions carry paper-coloured words.
const iosLight = { ...color, ...ios.color, rule: { ...color.rule, ...ios.color.rule } };
for (const [name, palette] of [["light", color], ["iOS light", iosLight], ["iOS dark", iosDark]]) {
  for (const [pairs, minimum] of [[TEXT, 4.5], [NON_TEXT, 3]]) {
    for (const [fg, bg] of pairs) {
      test(`${name} ${fg} on ${bg} is at least ${minimum}:1`, () => {
        const measured = ratio(fg, bg, palette);
        assert.ok(measured >= minimum, `${measured.toFixed(2)}:1`);
      });
    }
  }
}
test("dark ink.950 stays brighter than ink.900", () =>
  assert.ok(luminance(iosDark.ink[950]) > luminance(iosDark.ink[900])));
test("ink.950 stays darker than ink.900", () => assert.ok(luminance(get("ink.950")) < luminance(get("ink.900"))));
// ink.400 and brass are below 4.5:1 on cream, so they are non-text only and must not be in TEXT above.
for (const fg of ["ink.400", "brand.brass"]) {
  test(`${fg} is below 4.5:1 on paper and never used for text`, () => {
    assert.ok(ratio(fg, "paper") < 4.5, `${ratio(fg, "paper").toFixed(2)}:1`);
    assert.ok(!TEXT.some(([f]) => f === fg));
  });
}
test("the self-check matches the WCAG reference ratio", () => {
  color.__black = "#000000"; color.__white = "#FFFFFF";
  assert.equal(ratio("__black", "__white").toFixed(1), "21.0");
});

test("Web Espresso editorial styles resolve their design tokens without Signal pink", () => {
  const read = path => readFileSync(new URL("../../" + path, import.meta.url), "utf8");
  const globals = read("web/src/app/globals.css");
  const styles = [globals, read("design/generated/tokens.css")].join("\n");
  const defined = new Set([...styles.matchAll(/(--[\w-]+)\s*:/g)].map(match => match[1]));
  defined.add("--font-newsreader"); // next/font/local
  defined.add("--font-public-sans"); // next/font/local
  for (const [, name] of globals.matchAll(/var\((--[\w-]+)/g)) assert.ok(defined.has(name), name);
  assert.ok(!/--color-signal-|#FF2E8B|#B5064C/i.test(globals), "Signal pink must not be used in globals.css");
});
