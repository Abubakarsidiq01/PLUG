"use client";

import { useReportWebVitals } from "next/web-vitals";

export function WebVitalsReporter() {
  useReportWebVitals((metric) => {
    if (typeof performance !== "undefined" && typeof performance.mark === "function") {
      performance.mark(`plug.vital.${metric.name}`, {
        detail: { value: metric.value, rating: metric.rating, id: metric.id },
      });
    }
  });
  return null;
}
