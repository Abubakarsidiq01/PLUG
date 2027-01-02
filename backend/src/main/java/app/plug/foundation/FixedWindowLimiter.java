package app.plug.foundation;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.util.HashMap;
import java.util.HexFormat;
import java.util.Map;
import javax.sql.DataSource;

// One counter shared by everything that has to bound a caller: request intake, one-time
// code requests and code verification attempts. Keeping a single implementation means the
// bucket cap that stops an attacker from growing the tracking table is written once and
// holds at every call site, rather than being remembered again each time a new limit is
// added. Each key carries its own window length, so callers with different windows can
// share one instance safely.
public final class FixedWindowLimiter {
    private final Map<String, Window> windows = new HashMap<>();
    private final int maximumKeys;
    private long lastSweep;
    private final DataSource database;
    // Set once at startup so every limiter shares counters across instances. Unit tests never
    // set it and keep the in-memory path. shortcut: static holder, replace with injection if
    // limiters become Spring beans.
    private static volatile DataSource sharedDatabase;

    static void useDatabase(DataSource dataSource) {
        sharedDatabase = dataSource;
    }

    // A limiter bound to one database regardless of the startup default (used by tests).
    public FixedWindowLimiter(DataSource dataSource) {
        this.maximumKeys = 1;
        this.database = dataSource;
    }

    public FixedWindowLimiter(int maximumKeys) {
        this.database = null;
        if (maximumKeys < 1) {
            throw new IllegalArgumentException("The tracking table must hold at least one key.");
        }
        this.maximumKeys = maximumKeys;
    }

    // Returns false when the caller is over the limit, or when the tracking table is full
    // and this key has no bucket yet. Refusing a new bucket is deliberate: under a flood of
    // unique keys, running out of memory would take the whole service down, and a refusal
    // only affects callers that are already indistinguishable from the flood.
    public boolean tryConsume(String key, int maximum, Duration window) {
        DataSource db = shared();
        if (db != null) {
            return sqlConsume(db, key, maximum, window);
        }
        return memoryConsume(key, maximum, window);
    }

    // The locks guard only the in-memory table: database calls wait on each other in the pool, not here.
    private synchronized boolean memoryConsume(String key, int maximum, Duration window) {
        long now = System.nanoTime();
        long windowNanos = window.toNanos();
        sweepExpired(now);
        Window current = windows.get(key);
        if (current != null && now - current.started >= current.windowNanos) {
            windows.remove(key);
            current = null;
        }
        if (current == null) {
            if (windows.size() >= maximumKeys) {
                sweepExpired(now, true);
            }
            if (windows.size() >= maximumKeys) {
                return false;
            }
            current = new Window(now, windowNanos);
            windows.put(key, current);
        }
        if (current.count >= maximum) {
            return false;
        }
        current.count++;
        return true;
    }

    // Whole seconds (rounded up, at least 1) left in this key's live window, for Retry-After.
    // With no live bucket (none yet, expired, or refused because the table is full) a retry
    // can only be sure of a fresh window after the full length.
    public long secondsUntilReset(String key, Duration window) {
        DataSource db = shared();
        if (db != null) {
            return sqlSecondsUntilReset(db, key, window);
        }
        return memorySecondsUntilReset(key, window);
    }

    private synchronized long memorySecondsUntilReset(String key, Duration window) {
        long now = System.nanoTime();
        Window current = windows.get(key);
        long left = current != null && now - current.started < current.windowNanos
                ? current.windowNanos - (now - current.started) : window.toNanos();
        return Math.max(1, (left + 999_999_999L) / 1_000_000_000L);
    }

    // Called when the thing being limited is finished with — a verified code, for example —
    // so a legitimate caller does not carry a spent budget into their next attempt.
    public void forget(String key) {
        DataSource db = shared();
        if (db != null) {
            sql(db, "DELETE FROM rate_windows WHERE key_hash = ?", key, null);
            return;
        }
        synchronized (this) {
            windows.remove(key);
        }
    }

    private DataSource shared() {
        return database != null ? database : sharedDatabase;
    }

    // One atomic upsert on the database clock. A fresh connection (not the caller's transaction)
    // keeps a rolled-back request from refunding its attempt. Over-limit calls still count.
    // shortcut: no key cap here; expired rows are deleted by the hourly cleanup.
    private static boolean sqlConsume(DataSource db, String key, int maximum, Duration window) {
        long millis = window.toMillis();
        return sql(db, """
                INSERT INTO rate_windows (key_hash, count, window_end)
                VALUES (?, 1, now() + (? * interval '1 millisecond'))
                ON CONFLICT (key_hash) DO UPDATE SET
                    count = CASE WHEN rate_windows.window_end <= now() THEN 1 ELSE rate_windows.count + 1 END,
                    window_end = CASE WHEN rate_windows.window_end <= now()
                        THEN now() + (? * interval '1 millisecond') ELSE rate_windows.window_end END
                RETURNING count""", key, statement -> {
            statement.setLong(2, millis);
            statement.setLong(3, millis);
        }) <= maximum;
    }

    private static long sqlSecondsUntilReset(DataSource db, String key, Duration window) {
        long left = sql(db, """
                SELECT COALESCE((SELECT CEIL(EXTRACT(EPOCH FROM (window_end - now())) * 1000)::bigint
                    FROM rate_windows WHERE key_hash = ? AND window_end > now()), ?)""", key,
                statement -> statement.setLong(2, window.toMillis()));
        return Math.max(1, (left + 999) / 1000);
    }

    private interface Binder {
        void bind(PreparedStatement statement) throws SQLException;
    }

    // Returns the first column of the first row, or 0 when the statement returns none.
    private static long sql(DataSource db, String text, String key, Binder binder) {
        try (Connection connection = db.getConnection(); PreparedStatement statement = connection.prepareStatement(text)) {
            statement.setString(1, hash(key));
            if (binder != null) {
                binder.bind(statement);
            }
            if (statement.execute()) {
                try (ResultSet rows = statement.getResultSet()) {
                    return rows.next() ? rows.getLong(1) : 0;
                }
            }
            return 0;
        } catch (SQLException error) {
            throw new IllegalStateException("The shared rate limiter could not reach the database.", error);
        }
    }

    private static String hash(String key) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(key.getBytes(StandardCharsets.UTF_8)));
        } catch (NoSuchAlgorithmException error) {
            throw new IllegalStateException(error);
        }
    }

    private void sweepExpired(long now) {
        sweepExpired(now, false);
    }

    private void sweepExpired(long now, boolean force) {
        if (!force && now - lastSweep < 1_000_000_000L) {
            return;
        }
        windows.entrySet().removeIf(entry -> now - entry.getValue().started >= entry.getValue().windowNanos);
        lastSweep = now;
    }

    private static final class Window {
        private final long started;
        private final long windowNanos;
        private int count;

        Window(long started, long windowNanos) {
            this.started = started;
            this.windowNanos = windowNanos;
        }
    }
}
