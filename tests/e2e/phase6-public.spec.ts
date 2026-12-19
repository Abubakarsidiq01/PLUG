import { test, expect } from "@playwright/test";

test("public links resolve and search metadata lists only public pages", async ({ page, request }) => {
  const paths = ["/", "/privacy", "/terms", "/support"];
  const sitemap = await request.get("/sitemap.xml");
  expect(sitemap.ok()).toBeTruthy();
  const urls = [...(await sitemap.text()).matchAll(/<loc>([^<]+)<\/loc>/g)].map(match => match[1]);
  const origin = new URL(urls[0]).origin;
  expect(urls).toEqual(paths.map(path => origin + path));
  const local = ["localhost", "127.0.0.1", "[::1]"].includes(new URL(origin).hostname);
  const rules = await (await request.get("/robots.txt")).text();
  if (local) expect(rules).toMatch(/^Disallow: \/$/m);
  else {
    expect(rules).toContain("Sitemap: " + origin + "/sitemap.xml");
    for (const prefix of ["/admin", "/staff", "/preview"]) expect(rules).toContain("Disallow: " + prefix);
  }
  const links = new Set<string>();
  for (const path of paths) {
    expect((await page.goto(path))?.status()).toBe(200);
    await expect(page.locator('link[rel="canonical"]')).toHaveAttribute("href", origin + path);
    await expect(page.locator('meta[property="og:url"]')).toHaveAttribute("content", origin + path);
    await expect(page.locator('meta[property="og:image"]')).toHaveAttribute("content", origin + "/social-card");
    await expect(page.locator('meta[property="og:title"]')).toHaveAttribute("content", await page.title());
    if (local) await expect(page.locator('meta[name="robots"]')).toHaveAttribute("content", /noindex/);
    expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
    for (const href of await page.locator("a[href]").evaluateAll(nodes => nodes.map(a => (a as HTMLAnchorElement).href))) {
      const url = new URL(href);
      if (url.origin === new URL(page.url()).origin) links.add(url.pathname + url.hash);
      else expect(href).toMatch(/^mailto:[^@]+@[^@]+$/);
    }
  }
  for (const link of links) {
    await page.goto("about:blank");
    expect([200, 304], link).toContain((await page.goto(link))?.status());
    expect(new URL(page.url()).pathname).toBe(link.split("#")[0]);
    if (link.includes("#")) expect(await page.evaluate(() => Boolean(document.getElementById(location.hash.slice(1)))), link).toBe(true);
  }
  const card = await request.get("/social-card");
  expect(card.headers()["content-type"]).toContain("image/png");
  const bytes = await card.body();
  expect([bytes.readUInt32BE(16), bytes.readUInt32BE(20)]).toEqual([1200, 630]);
  for (const path of ["/admin/login", "/staff/accept"]) {
    await page.goto(path);
    const policies = await page.locator('meta[name="robots"]').evaluateAll(tags => tags.map(tag => tag.getAttribute("content")));
    expect(policies.length).toBeGreaterThan(0);
    for (const policy of policies) expect(policy).toMatch(/noindex/);
    await expect(page.locator('link[rel="canonical"],meta[property="og:url"]')).toHaveCount(0);
  }
});

test("missing pages offer working help and home paths", async ({ page }) => {
  const missing = "/missing-public-page-check";
  expect((await page.goto(missing))?.status()).toBe(404);
  const main = page.getByRole("main");
  await expect(main.getByRole("heading", { name: "Page not found" })).toBeVisible();
  await expect(page.locator('meta[name="robots"][content*="noindex"]').first()).toBeAttached();
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
  await main.getByRole("link", { name: "Get support" }).click();
  await expect(page).toHaveURL(/\/support$/);
  await page.getByRole("banner").getByRole("link", { name: "PLUG home" }).click();
  await expect(page).toHaveURL(/\/$/);
  await page.goto(missing);
  await main.getByRole("link", { name: "Back to home" }).click();
  await expect(page).toHaveURL(/\/$/);
});

test("main navigation supports keyboard dismissal and reaches support", async ({ page }) => {
  await page.goto("/");
  const nav = page.getByRole("navigation", { name: "Main" });
  const menu = nav.getByRole("button", { name: "Menu" });
  if ((page.viewportSize()?.width ?? 0) < 768) {
    await menu.click();
    await expect(menu).toHaveAttribute("aria-expanded", "true");
    await expect(nav.getByRole("link", { name: "How it works" })).toBeFocused();
    await page.keyboard.press("Escape");
    await expect(menu).toHaveAttribute("aria-expanded", "false");
    await expect(menu).toBeFocused();
    await menu.press("Enter");
  }
  await nav.getByRole("link", { name: "Support", exact: true }).click();
  await expect(page).toHaveURL(/\/support$/);
  await expect(page.getByRole("heading", { name: "Support", exact: true })).toBeVisible();
});

test("public pages load without third-party requests or tracking storage", async ({ page, context, baseURL }) => {
  test.skip(!process.env.CI && !process.env.PLUG_WEB_URL, "Production build only. Next dev tools use browser storage.");
  const origin = new URL(baseURL!).origin;
  const external = new Set<string>();
  context.on("request", request => {
    const url = new URL(request.url());
    if (["https:", "http:"].includes(url.protocol) && url.origin !== origin) external.add(url.origin);
  });
  for (const path of ["/", "/privacy", "/terms", "/support"]) {
    await page.goto(path);
    await page.evaluate(() => document.fonts.ready.then(() => undefined));
    expect(await page.evaluate(() => [localStorage.length, sessionStorage.length])).toEqual([0, 0]);
    expect(await page.locator("img:not([alt])").count()).toBe(0);
  }
  expect([...external]).toEqual([]);
  expect((await context.cookies()).map(cookie => cookie.name)).toEqual([]);
});
