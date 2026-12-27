package app.plug.request;

import app.plug.foundation.ApiException;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.List;
import org.junit.jupiter.api.Test;

class CustomSkillsTest {
    @Test
    void keywordsAreTheMeaningfulSingularWords() {
        assertEquals(List.of("crochet", "loc"), CustomSkills.keywords("Crochet Locs"));
        assertEquals(List.of("pottery"), CustomSkills.keywords("pottery classes"));
        assertEquals(List.of("crochet", "loc"), CustomSkills.keywords("I need someone to do crochet locs tomorrow under $80"));
        assertEquals(List.of("drone", "photography"), CustomSkills.keywords("drone photography"));
        assertEquals(List.of("chimney", "sweep"), CustomSkills.keywords("Chimney sweeping"));
        assertEquals(List.of("sweep", "chimney"), CustomSkills.keywords("Can someone sweep my chimney tomorrow?"));
        assertTrue(CustomSkills.keywords("I need help today please").isEmpty());
        assertEquals(CustomSkills.keywords("harp restringing"), CustomSkills.keywords("restring harp").reversed());
    }

    @Test
    void aModelLabelIsKeptOnlyWhenItNamesSomething() {
        assertEquals("Tile regrouting", CustomSkills.cleanLabel("  tile   regrouting "));
        for (String bad : List.of("ab", "x".repeat(41), "tiles\u0000", "<script>", "something", "stuff and things")) {
            assertEquals(null, CustomSkills.cleanLabel(bad), bad);
        }
    }

    @Test
    void tagIsStableAndFitsTheCategoryPattern() {
        assertEquals("custom_crochet_loc", CustomSkills.tag(CustomSkills.keywords("crochet locs")));
        assertEquals(CustomSkills.tag(CustomSkills.keywords("Crochet LOCS")), CustomSkills.tag(CustomSkills.keywords("crochet locs")));
        String longTag = CustomSkills.tag(CustomSkills.keywords("antique gramophone restoration and calibration specialist"));
        assertTrue(longTag.matches("custom_[a-z0-9_]{1,33}"), longTag);
    }

    @Test
    void lossyLabelsDoNotAliasOtherSkills() {
        String first = CustomSkills.tag(List.of("abcdefghijklmnopqrstuvwxyzabcdefg", "one"));
        String second = CustomSkills.tag(List.of("abcdefghijklmnopqrstuvwxyzabcdefg", "two"));
        assertNotEquals(first, second);
        String nonLatin = CustomSkills.tag(List.of("家具修复"));
        assertNotEquals(nonLatin, CustomSkills.tag(List.of("庭园设计")));
        assertEquals(nonLatin, CustomSkills.tag(List.of("家具修复")));
        for (String tag : List.of(first, second, nonLatin)) assertTrue(tag.matches("custom_[a-z0-9_]{1,33}"), tag);
    }

    @Test
    void everyListedSkillPhrasePassesTheRestrictedIntentPolicy() {
        var policy = new RestrictedIntentPolicy();
        List<String> refused = new ArrayList<>();
        for (var skill : SkillVocabulary.load().all()) {
            if (policy.refusal("I do " + skill.display().toLowerCase()).isPresent()) refused.add(skill.tag());
        }
        assertEquals(List.of(), refused);
    }

    @Test
    void genericSingleWordSkillsAreRejected() {
        var skills = new CustomSkills(null);
        var vocab = SkillVocabulary.load();
        for (String vague : List.of("cleaning", "repair", "painting", "delivery", "tutor")) {
            var error = org.junit.jupiter.api.Assertions.assertThrows(
                    app.plug.foundation.ApiException.class,
                    () -> skills.prepare(List.of(vague), vocab));
            assertEquals("validation_failed", error.code());
        }
    }
}
