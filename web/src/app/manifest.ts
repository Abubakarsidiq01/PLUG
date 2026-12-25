import type { MetadataRoute } from "next";
import tokens from "../../../design/tokens.json";

// Icons come from design/generate-brand.mjs; colours come from design/tokens.json.
export default function manifest(): MetadataRoute.Manifest {
  return {
    name: "PLUG",
    short_name: "PLUG",
    description: "Ask for a service. Ask about a place.",
    start_url: "/",
    display: "browser",
    background_color: tokens.color.paper,
    theme_color: tokens.color.paper,
    icons: [
      { src: "/icon-192.png", sizes: "192x192", type: "image/png" },
      { src: "/icon-512.png", sizes: "512x512", type: "image/png" },
    ],
  };
}
