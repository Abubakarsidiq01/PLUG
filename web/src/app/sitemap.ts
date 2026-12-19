import type { MetadataRoute } from "next";
import { absolute, publicPaths } from "../lib/public-metadata";

export default function sitemap(): MetadataRoute.Sitemap {
  return publicPaths.map(path => ({ url: absolute(path) }));
}
