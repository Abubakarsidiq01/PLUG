package app.plug.identity;

import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.nio.file.Files;
import java.nio.file.Path;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.springframework.beans.factory.support.DefaultListableBeanFactory;

class ReappliedDeletionsTest {
    @Test void refusesToRunWhenNothingCanEndLiveWork(@TempDir Path folder) throws Exception {
        var list = Files.writeString(folder.resolve("list"), "usr_a,2026-12-01T00:00:00Z\n");
        var none = new DefaultListableBeanFactory().getBeanProvider(LiveWork.class);
        var deletions = new ReappliedDeletions(null, null, none, null, "", -1, -1);
        assertThatThrownBy(() -> deletions.apply(list, 1, 0)).hasMessageContaining("Requests are switched off");
    }
}
