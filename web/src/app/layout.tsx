import type { Metadata } from "next";
import localFont from "next/font/local";
import "./globals.css";
import { SiteFooter, SiteHeader } from "./_components/site-chrome";
import { WebVitalsReporter } from "./_components/web-vitals";

// Espresso editorial (design/tokens.json): Newsreader variable serif for display,
// Public Sans for body and controls. Bundled locally so builds need no font service.
const newsreader = localFont({
  variable: "--font-newsreader",
  display: "swap",
  src: [{ path: "./fonts/newsreader-variable.ttf", weight: "200 800", style: "normal" }],
});

const publicSans = localFont({
  variable: "--font-public-sans",
  display: "swap",
  src: [
    { path: "./fonts/public-sans-latin-400-normal.woff2", weight: "400", style: "normal" },
    { path: "./fonts/public-sans-latin-500-normal.woff2", weight: "500", style: "normal" },
    { path: "./fonts/public-sans-latin-600-normal.woff2", weight: "600", style: "normal" },
    { path: "./fonts/public-sans-latin-700-normal.woff2", weight: "700", style: "normal" },
  ],
});

// manual.docx §15.2 title pattern: "<Page> — PLUG".
export const metadata: Metadata = {
  title: { default: "PLUG", template: "%s — PLUG" },
  description:
    "Tell PLUG what you need, your budget and when. It shows who nearby can help, and labels anything it does not know as Unknown.",
};

export default function RootLayout({ children }: LayoutProps<"/">) {
  return (
    <html lang="en" className={`${newsreader.variable} ${publicSans.variable}`}>
      <body>
        <a href="#main" className="skip-link">Skip to content</a>
        <SiteHeader />
        <div id="main" className="site-main" tabIndex={-1}>
          {children}
        </div>
        <SiteFooter />
        <WebVitalsReporter />
      </body>
    </html>
  );
}
