import { ImageResponse } from "next/og";
import { Wordmark } from "../_components/brand-art";
import tokens from "../../../../design/tokens.json";

export const dynamic = "force-static";

export function GET() {
  const { signal } = tokens.web;
  return new ImageResponse(
    <div style={{ display: "flex", width: "100%", height: "100%", background: signal[500],
      alignItems: "center", justifyContent: "center" }}>
      <div style={{ display: "flex", padding: "48px 64px", background: tokens.color.paper,
        border: "8px solid " + signal.ink, boxShadow: "18px 18px 0 " + signal.ink }}>
        <Wordmark width={810} ink={signal.ink} dot={signal[500]} />
      </div>
    </div>,
    { width: 1200, height: 630 },
  );
}
