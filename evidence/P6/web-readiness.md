# Local public site review · December 19, 2026

The production build, lint, typecheck and 192 Playwright cases passed with retries off on 360, 768 and 1280 pixel viewports. Navigation coverage includes Escape and focus return, the logo, section anchors, the footer, help from a missing page and the mail link. No telephone link is published. Browser tests check the destination without sending email.

On the four public pages, fresh browser contexts saw no third-party HTTP requests, cookies, local or session storage entries, or images missing an alt attribute. Staff authentication is separate. No optional tracking is enabled and no consent banner was added. Reassess before adding scripts, pixels or analytics. This check does not inspect server logs or establish legal compliance.

## Homepage laboratory comparison

Lighthouse 12.8.2 ran against the loopback production build with headless Chrome, using the default mobile profile and desktop preset. One run per profile per version.

| Measure | Original mobile | WOFF2 mobile | Original desktop | WOFF2 desktop |
| --- | ---: | ---: | ---: | ---: |
| Performance | 91 | 97 | 100 | 100 |
| Largest contentful paint | 3.5 s | 2.6 s | 0.7 s | 0.6 s |
| Cumulative layout shift | 0 | 0 | 0 | 0 |
| Total blocking time | 10 ms | 10 ms | 0 ms | 0 ms |
| Transfer | 418 KiB | 287 KiB | 418 KiB | 287 KiB |

Accessibility and best practices scored 100 in all four runs. SEO scored 66 because the private build deliberately blocks indexing. The largest paint was the lead paragraph. The site loads local vector artwork and the variable font. The 122,060-byte WOFF2 derivative preserves all 527 mapped characters at the site's normal width. The social preview is a separate 1200 × 630 PNG of about 32 KiB. Lighthouse estimated 29 KiB of unused JavaScript on initial load. Review that estimate across the interactive routes before removing code.

These are cold lab observations. No real-user interaction latency or field percentile data was collected. Recheck the actual deployment, caching, public origin and crawl settings before release.
