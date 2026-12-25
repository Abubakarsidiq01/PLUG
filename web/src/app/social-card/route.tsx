import { ImageResponse } from "next/og";
import { Wordmark } from "../_components/brand-art";
import tokens from "../../../../design/tokens.json";

export const dynamic = "force-static";

export function GET() {
  const { color } = tokens;
  return new ImageResponse(
    <div
      style={{
        display: "flex",
        width: "100%",
        height: "100%",
        background: color.brand.green,
        alignItems: "center",
        justifyContent: "center",
      }}
    >
      <div
        style={{
          display: "flex",
          padding: "56px 72px",
          background: color.paper,
          borderRadius: `${tokens.radius.sheet}px`,
          border: `1px solid ${color.rule[200]}`,
        }}
      >
        <Wordmark
          width={680}
          mark={color.brand.green}
          dot={color.brand.brass}
          ink={color.ink[900]}
        />
      </div>
    </div>,
    { width: 1200, height: 630 },
  );
}
