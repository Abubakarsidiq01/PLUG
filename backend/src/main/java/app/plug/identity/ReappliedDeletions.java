package app.plug.identity;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.time.format.DateTimeParseException;
import java.util.ArrayList;
import java.util.List;
import java.util.regex.Pattern;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.SmartInitializingSingleton;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.boot.SpringApplication;
import org.springframework.context.ApplicationContext;
import org.springframework.jdbc.core.JdbcTemplate;

/// After a restore, closes again the accounts that were deleted after the backup was made, then exits.
/// Off unless PLUG_REAPPLY_DELETIONS names a file with one "user id,deletion time" a line, with its
/// line count and the number of legal holds beside it (docs/runbooks/database-restore.md).
/// The work is done before the server opens its port or starts a job, so a deleted account is never live.
/// The ids are never logged, not even inside an error.
public class ReappliedDeletions implements SmartInitializingSingleton, ApplicationRunner {
    private static final Logger log = LoggerFactory.getLogger(ReappliedDeletions.class);
    private static final Pattern USER_ID = Pattern.compile("usr_[A-Za-z0-9-]{1,60}");

    private final AccountEraser eraser;
    private final JdbcTemplate jdbc;
    private final ObjectProvider<LiveWork> liveWork;
    private final ApplicationContext context;
    private final String file;
    private final int count;
    private final int holds;

    ReappliedDeletions(AccountEraser eraser, JdbcTemplate jdbc, ObjectProvider<LiveWork> liveWork, ApplicationContext context,
            String file, int count, int holds) {
        this.eraser = eraser;
        this.jdbc = jdbc;
        this.liveWork = liveWork;
        this.context = context;
        this.file = file;
        this.count = count;
        this.holds = holds;
    }

    @Override public void afterSingletonsInstantiated() {
        if (!file.isBlank()) apply(Path.of(file), count, holds);
    }

    @Override public void run(ApplicationArguments arguments) {
        if (file.isBlank()) return;
        log.warn("deletions_reapplied_exiting unset PLUG_REAPPLY_DELETIONS to start normally");
        System.exit(SpringApplication.exit(context));
    }

    /// Reads and checks the whole file before the first change. Running it again changes nothing.
    public int apply(Path list, int expected, int expectedHolds) {
        List<String> lines;
        try { lines = Files.readAllLines(list).stream().map(String::strip).toList(); }
        catch (IOException unreadable) { throw new IllegalStateException("The deletion list cannot be read. Nothing was changed."); }
        if (lines.isEmpty()) throw new IllegalStateException("The deletion list is empty. Nothing was changed.");
        var ids = new ArrayList<String>();
        var dates = new ArrayList<Instant>();
        for (int line = 0; line < lines.size(); line++) {
            String[] parts = lines.get(line).split(",", -1);
            try {
                if (parts.length != 2 || !USER_ID.matcher(parts[0]).matches()) throw new DateTimeParseException("", "", 0);
                ids.add(parts[0]);
                dates.add(Instant.parse(parts[1]));
            } catch (DateTimeParseException wrong) {
                throw new IllegalStateException("Line " + (line + 1)
                        + " of the deletion list is not a user id, a comma and a time. Nothing was changed.");
            }
        }
        check(ids, expected, expectedHolds);
        int closed = 0;
        for (int line = 0; line < ids.size(); line++) {
            try { if (eraser.closeAgain(ids.get(line), dates.get(line))) closed++; }
            catch (RuntimeException failure) {
                throw new IllegalStateException("Line " + (line + 1) + " of the deletion list failed with "
                        + failure.getClass().getSimpleName() + ". " + closed + " accounts were closed. Run it again.");
            }
        }
        log.warn("deletions_reapplied listed={} closed={}", ids.size(), closed);
        return closed;
    }

    /// Nothing can undo a deletion, so a wrong list, a forgotten hold or half a configuration stops here.
    private void check(List<String> ids, int expected, int expectedHolds) {
        if (ids.size() != expected) throw new IllegalStateException("The deletion list has " + ids.size()
                + " lines and PLUG_REAPPLY_DELETIONS_COUNT is " + expected + ". Nothing was changed.");
        if (liveWork.getIfAvailable() == null) throw new IllegalStateException(
                "Requests are switched off, so open bookings would stay open. Nothing was changed.");
        int held = jdbc.queryForObject("SELECT count(*) FROM account_holds WHERE released_at IS NULL", Integer.class);
        if (held != expectedHolds) throw new IllegalStateException("The database has " + held
                + " legal holds and PLUG_REAPPLY_DELETIONS_HOLDS is " + expectedHolds + ". Nothing was changed.");
        String active = "SELECT count(*) FROM users WHERE status='active' AND account_type<>'staff'";
        int closing = jdbc.queryForObject(active + " AND id=ANY(?)", Integer.class, (Object) ids.toArray(String[]::new));
        if (closing * 2 > jdbc.queryForObject(active, Integer.class))
            throw new IllegalStateException("The deletion list would close more than half of the active accounts. Nothing was changed.");
    }
}
