import type { MetadataRoute } from "next";
import { absolute, indexable } from "../lib/public-metadata";

export default function robots(): MetadataRoute.Robots {
  if (!indexable) return { rules: { userAgent: "*", disallow: "/" } };
  return {
    rules: { userAgent: "*", disallow: ["/admin", "/preview", "/staff", "/api/"] },
    sitemap: absolute("/sitemap.xml"),
  };
}
