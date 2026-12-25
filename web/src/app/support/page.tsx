import { publicMetadata } from "../../lib/public-metadata";
import type { Metadata } from "next";
import { LegalPage } from "../_components/legal-page";
import { CONTACT_EMAIL } from "../_components/site-chrome";
import legal from "../../content/legal-starter.json";

export const metadata: Metadata = publicMetadata("/support", {
  title: "Support",
  description: "Get in touch with PLUG about the private test, your account, privacy, or a security concern.",
});

// §15.2: Support's one primary action is "Contact support". It opens a real
// mailto: to the operator's confirmed inbox; there is no form or ticket system.
export default function Support() {
  return (
    <LegalPage
      title="Support"
      updated="Dated September 30, 2026."
      sections={legal.support.sections}
      action={<a href={`mailto:${CONTACT_EMAIL}`} className="button button-primary">Contact support</a>}
    >
      <section id="join" className="join-note" aria-labelledby="join-h">
        <h2 id="join-h" className="title2">Joining the private test</h2>
        <p>
          PLUG is in an invite-only test on iPhone — there’s no sign-up form or waitlist.
          If you’d like to take part, whether you’re looking for local help or offering a service,
          use the Contact support button above. Reaching out doesn’t guarantee an invite.
        </p>
      </section>
    </LegalPage>
  );
}
