# ADR-016: glass and ambient light on iOS

- Status: Proposed. Accept by the owner's written yes.
- Amends ADR-015 and manual §16.1; supersedes the matching lines in `design/tokens.json` `_rules`. iOS only.

## Decision
1. Glass (system material with a caramel cream tint) is allowed on surfaces that float over a map, the drawn street or scrolling content: panels over a hero, navigation controls, the area button and the bottom bar. Never on forms, lists, long text, alerts, Unknown or web answers, and never on glass.
2. One soft single-hue ambient light (brass, upper right) is allowed, plus the matching white edge highlight on glass.
3. A code-drawn street and a still map of the coarse area are allowed as decorative heroes.

## Unchanged
No multi-hue or decorative gradients, gradient text, shadows, pill buttons, emoji in headings, kit defaults or fake proof. Truth labels, their colours and the unverified look of web answers do not change. Text on glass meets 4.5:1 over the worst backdrop, and every glass surface has a solid version for Reduce Transparency and Increase Contrast.
