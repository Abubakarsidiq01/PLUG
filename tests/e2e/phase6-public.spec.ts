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
