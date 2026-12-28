package app.plug.neighbor;

import static org.assertj.core.api.Assertions.assertThat;

import java.text.Normalizer;
import java.util.List;
import org.junit.jupiter.api.Test;

/// Contract 0.15.0 message filter (R5): the reply-note filter plus spelled-out numbers and numbers split over sends.
class ContactFilterTest {
    static boolean refused(String raw) {
        return ContactFilter.hasContactDetails(Normalizer.normalize(raw, Normalizer.Form.NFKC));
    }

    @Test
    void refusesNumbersInEveryDisguise() {
        assertThat(refused("call ５５５１２３４５６７")).isTrue(); // fullwidth
        assertThat(refused("call ٥٥٥١٢٣٤٥٦٧")).isTrue(); // Arabic-Indic
        assertThat(refused("5 5 5-1 2 3-4 5 6 7")).isTrue();
        assertThat(refused("five five five one two three four")).isTrue();
        assertThat(refused("Five 5 five, one-2-three four")).isTrue();
        assertThat(refused("text me at jo.smith@mail.com")).isTrue();
        assertThat(refused("ig: jo_smith")).isTrue();
    }

    @Test
    void ordinaryTextPasses() {
        for (String text : List.of("see you at 5 by the gate", "Thanks for helping. Could you come by around 3?",
                "Yes, 3 works. I will bring my tools.", "one or two hours, maybe three", "someone gone at nine",
                "I have 2 ladders and 1 drill"))
            assertThat(refused(text)).as(text).isFalse();
    }

    @Test
    void aNumberSplitOverThreeSendsIsRefused() {
        assertThat(ContactFilter.hasContactDetails(List.of("555", "123"), "4567")).isTrue();
        assertThat(ContactFilter.hasContactDetails(List.of("five five", "five one"), "two three four")).isTrue();
        assertThat(ContactFilter.hasContactDetails(List.of("see you at 5", "by the gate"), "ok see you then")).isFalse();
    }

    @Test
    void joinersAreAllowedOnlyBetweenEmoji() {
        String man = "\uD83D\uDC68";
        String woman = "\uD83D\uDC69";
        String girl = "\uD83D\uDC67";
        String wrench = "\uD83D\uDD27";
        String joiner = "\u200D";
        for (String text : List.of(man + joiner + woman + joiner + girl, woman + joiner + wrench,
                woman + "\uD83C\uDFFD" + joiner + wrench, // skin tone
                "\u2764\uFE0F" + joiner + "\uD83D\uDD25")) // heart on fire
            assertThat(NeighborAskController.hidden(text)).as(escaped(text)).isFalse();
        for (String text : List.of("5" + joiner + "5", woman + joiner + "5", "5\uFE0F\u20E3" + joiner + woman,
                "a" + joiner + "b", woman + joiner + joiner + wrench, joiner + woman, woman + joiner, "a\u200Bb", "a\u2028b"))
            assertThat(NeighborAskController.hidden(text)).as(escaped(text)).isTrue();
    }

    /// Hidden characters would not show in a failure message.
    static String escaped(String text) {
        return text.codePoints().mapToObj(c -> "U+" + Integer.toHexString(c)).toList().toString();
    }
}
