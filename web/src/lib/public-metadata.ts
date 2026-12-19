import type { Metadata } from "next";

export const publicPaths = ["/", "/privacy", "/terms", "/support"] as const;
const site = new URL(process.env.NEXT_PUBLIC_SITE_URL || "http://localhost:3000");
const local = ["localhost", "127.0.0.1", "[::1]"].includes(site.hostname);
if ((site.protocol !== "https:" && !(local && site.protocol === "http:")) ||
    site.username || site.password || site.pathname !== "/" || site.search || site.hash) {
  throw new Error("NEXT_PUBLIC_SITE_URL must be an HTTPS origin or local development origin");
}
export const indexable = !local;
export const absolute = (path: string) => new URL(path, site).href;

export function publicMetadata(path: typeof publicPaths[number], page: { title: string | { absolute: string }; description: string }): Metadata {
  const title = typeof page.title === "string" ? page.title + " — PLUG" : page.title.absolute;
  const url = absolute(path);
  const image = { url: absolute("/social-card"), width: 1200, height: 630, alt: "PLUG" };
  return {
    ...page,
    alternates: { canonical: url },
    robots: indexable ? undefined : { index: false, follow: false },
    openGraph: { type: "website", siteName: "PLUG", url, title, description: page.description, images: [image] },
    twitter: { card: "summary_large_image", title, description: page.description, images: [image] },
  };
}
