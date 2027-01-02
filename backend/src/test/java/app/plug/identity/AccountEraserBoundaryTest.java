package app.plug.identity;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import org.junit.jupiter.api.Test;

/// Locked history has one reader. A route, admin page or job that names the table fails here.
class AccountEraserBoundaryTest {
    @Test void onlyTheEraserNamesTheLockedTable() throws IOException {
        try (var files = Files.walk(Path.of("src/main"))) {
            var named = files.filter(Files::isRegularFile).filter(file -> {
                try { return Files.readString(file, java.nio.charset.StandardCharsets.ISO_8859_1).contains("locked_history"); }
                catch (IOException failure) { throw new UncheckedIOException(failure); }
            }).map(file -> file.getFileName().toString()).sorted().toList();
            assertEquals(List.of("AccountEraser.java", "V44__account_erasure.sql"), named);
        }
    }
}
