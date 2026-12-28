package app.plug.neighbor;

import app.plug.request.ReservationController;
import java.util.regex.Pattern;

/// Contact details in neighbor text (reply notes now, messages in 0.15.0). Input must already be
/// NFKC-normalized. Phone numbers, emails and links use the offer-note check; this adds handles.
public final class ContactFilter {
    /// "@jo_smith" or "@ jo_smith". With a space the handle needs 3 characters, so "@ 5" passes.
    private static final Pattern AT_HANDLE = Pattern.compile(
            "(?<![\\p{L}\\p{Nd}])@(?:[\\p{L}\\p{Nd}_.]{2,}|\\s+[\\p{L}\\p{Nd}_.]{3,})");
    /// "ig: jo_smith", "Snapchat @jo". Platform names that are also ordinary words or letters
    /// ("wa", "x", "tt") only count when the handle has a digit, "_" or ".", so "the x: axis" passes.
    private static final Pattern PLATFORM = Pattern.compile("(?iu)(?<![\\p{L}\\p{Nd}])(?:"
            + "(?:ig|insta|instagram|snap|snapchat|tiktok|twitter|telegram|tg|whatsapp|fb|facebook)\\s*[:@]\\s*@?[\\p{L}\\p{Nd}_.]{2,}"
            + "|(?:wa|x|tt)\\s*[:@]\\s*@?[\\p{L}\\p{Nd}_.]*[\\p{Nd}_.][\\p{L}\\p{Nd}_.]*)");

    private ContactFilter() {}

    public static boolean hasContactDetails(String nfkcText) {
        return ReservationController.CONTACT.matcher(nfkcText).find() || AT_HANDLE.matcher(nfkcText).find()
                || PLATFORM.matcher(nfkcText).find();
    }
}
