import Link from "next/link";
import { SubmitButton } from "./_components/submit-button";
import { signOut } from "./actions";

// The staff console's own bar: its sections on the left, Sign out on the right. Shared by
// /admin and /admin/staff so the two pages read as one tool, not two stacked links.
export function ConsoleNav({ current }: { current: "inspector" | "staff" | "ratings" | "reports" | "providers" | "recovery" }) {
  const sections = [
    { key: "inspector", href: "/admin", label: "Classifier inspector" },
    { key: "providers", href: "/admin/providers", label: "Providers" },
    { key: "staff", href: "/admin/staff", label: "Staff" },
    ...(process.env.PLUG_ACCOUNT_SAFETY_ENABLED === "true" ? [{ key: "reports", href: "/admin/reports", label: "Reports" }] : []),
    ...(process.env.PLUG_REQUEST_RECOVERY_ENABLED === "true" ? [{ key: "recovery", href: "/admin/recovery", label: "Recovery" }] : []),
    ...(process.env.PLUG_RATINGS_ENABLED === "true" ? [{ key: "ratings", href: "/admin/ratings", label: "Ratings" }] : []),
  ] as const;
  return (
    <nav className="console-bar" aria-label="Staff console">
      <ul className="console-sections">
        {sections.map((section) => (
          <li key={section.key}>
            <Link href={section.href} prefetch={false} aria-current={section.key === current ? "page" : undefined}>
              {section.label}
            </Link>
          </li>
        ))}
      </ul>
      <form action={signOut}>
        <SubmitButton className="console-sign-out" pendingLabel="Signing out…">Sign out</SubmitButton>
      </form>
    </nav>
  );
}
