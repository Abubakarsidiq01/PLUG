package app.plug.foundation;

import static org.junit.jupiter.api.Assertions.assertDoesNotThrow;
import static org.junit.jupiter.api.Assertions.assertThrows;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.function.Executable;
import org.springframework.boot.logging.LogLevel;
import org.springframework.boot.logging.LoggingSystem;
import org.springframework.mock.env.MockEnvironment;

class EnvironmentSafetyCheckTest {
    private static final String DISPATCHER = "org.springframework.web.servlet.DispatcherServlet";

    private static MockEnvironment environment(String name) {
        var settings = new MockEnvironment().withProperty("plug.environment", name);
        if (name.equals("staging")) {
            settings.setActiveProfiles("staging");
            settings.setProperty("plug.requests-v2.enabled", "true");
            settings.setProperty("plug.requests-v2.anthropic-api-key", "not-a-real-key");
        }
        return settings;
    }

    // Drives the real effective level, then restores the configured one.
    private void withDebug(String logger, Executable check) throws Throwable {
        var logging = LoggingSystem.get(getClass().getClassLoader());
        var configuration = logging.getLoggerConfiguration(logger); // null when nothing has created the logger yet
        var previous = configuration == null ? null : configuration.getConfiguredLevel();
        logging.setLogLevel(logger, LogLevel.DEBUG);
        try {
            check.execute();
        } finally {
            logging.setLogLevel(logger, previous);
        }
    }

    @Test void stagingRefusesTheDispatcherServletAtDebug() throws Throwable {
        withDebug(DISPATCHER, () -> assertThrows(IllegalArgumentException.class,
                () -> new EnvironmentSafetyCheck(environment("staging"))));
    }

    @Test void stagingRefusesAChildBodyLoggerAtDebug() throws Throwable {
        withDebug("org.springframework.web.servlet.mvc.method.annotation.RequestResponseBodyMethodProcessor",
                () -> assertThrows(IllegalArgumentException.class,
                        () -> new EnvironmentSafetyCheck(environment("staging"))));
    }

    @Test void stagingRefusesTheTomcatRequestBufferAtDebug() throws Throwable {
        // Stands in for a DEBUG root, which this logger inherits.
        withDebug("org.apache.coyote.http11.Http11InputBuffer", () -> assertThrows(IllegalArgumentException.class,
                () -> new EnvironmentSafetyCheck(environment("staging"))));
    }

    @Test void stagingStartsWithTheDefaultLevels() {
        assertDoesNotThrow(() -> new EnvironmentSafetyCheck(environment("staging")));
    }

    @Test void localMayRaiseTheDispatcherServlet() throws Throwable {
        withDebug(DISPATCHER, () -> assertDoesNotThrow(() -> new EnvironmentSafetyCheck(environment("local"))));
    }

    // PLUG_ENVIRONMENT overrides application-staging.yml, so the label alone could switch these checks off.
    @Test void theStagingProfileRefusesAnyOtherEnvironmentLabel() {
        var settings = environment("local");
        settings.setActiveProfiles("staging");
        assertThrows(IllegalArgumentException.class, () -> new EnvironmentSafetyCheck(settings));
    }

    @Test void stagingNeedsSafetyAnAiKeyAndNoDemoSuppliers() {
        String[][] unsafe = {{"PLUG_ACCOUNT_SAFETY_ENABLED", "plug.provider-inbox.enabled"},
            {"PLUG_ACCOUNT_SAFETY_ENABLED", "plug.neighbors.enabled"}, {"PLUG_ACCOUNT_SAFETY_ENABLED", "plug.supplier-messaging.enabled"},
            {"PLUG_DEMO_SUPPLIERS_ENABLED", "plug.demo-suppliers.enabled"}};
        for (String[] flag : unsafe) {
            var staging = environment("staging");
            staging.setProperty(flag[1], "true");
            var refused = assertThrows(IllegalArgumentException.class, () -> new EnvironmentSafetyCheck(staging));
            org.junit.jupiter.api.Assertions.assertTrue(refused.getMessage().contains(flag[0]), flag[1]);
            var local = environment("local");
            local.setProperty(flag[1], "true");
            assertDoesNotThrow(() -> new EnvironmentSafetyCheck(local));
        }
        var safe = environment("staging");
        for (String[] flag : unsafe) safe.setProperty(flag[1], "true");
        safe.setProperty("plug.demo-suppliers.enabled", "false");
        safe.setProperty("plug.account-safety.enabled", "true");
        assertDoesNotThrow(() -> new EnvironmentSafetyCheck(safe));
        for (String[] missing : new String[][] {{"ANTHROPIC_API_KEY", "plug.requests-v2.anthropic-api-key", ""},
            {"PLUG_REQUESTS_V2_ENABLED", "plug.requests-v2.enabled", "false"}}) {
            var staging = environment("staging");
            staging.setProperty(missing[1], missing[2]);
            var refused = assertThrows(IllegalArgumentException.class, () -> new EnvironmentSafetyCheck(staging));
            org.junit.jupiter.api.Assertions.assertTrue(refused.getMessage().contains(missing[0]), missing[1]);
        }
    }
}
