package app.plug.foundation;

import org.apache.commons.logging.LogFactory;
import org.springframework.context.annotation.Lazy;
import org.springframework.core.env.Environment;
import org.springframework.core.env.Profiles;
import org.springframework.stereotype.Component;

@Component
@Lazy(false) // lazy initialisation must not skip this check; no bean depends on it
public class EnvironmentSafetyCheck {
    public EnvironmentSafetyCheck(Environment settings) {
        String name = settings.getRequiredProperty("plug.environment");
        if (!name.equals("local") && !name.equals("staging")) {
            throw new IllegalArgumentException("Use the agreed local or staging environment.");
        }
        if (name.equals("staging") && !settings.acceptsProfiles(Profiles.of("staging"))) {
            throw new IllegalArgumentException("Staging must activate the staging profile; changing the label is not enough.");
        }
        // PLUG_ENVIRONMENT overrides application-staging.yml, and a "local" label would switch off the checks below.
        if (!name.equals("staging") && settings.acceptsProfiles(Profiles.of("staging"))) {
            throw new IllegalArgumentException("The staging profile must run with plug.environment=staging. Unset PLUG_ENVIRONMENT.");
        }
        if (name.equals("staging")) refuseUnsafeFlags(settings);
        // At DEBUG these print request paths, bodies and raw headers. Spring Boot applies levels before refresh, so
        // this reads the effective level and catches child loggers, logging groups and a DEBUG root.
        for (String logger : new String[] {"org.springframework.web.servlet.DispatcherServlet",
                "org.springframework.web.servlet.mvc.method.annotation.RequestResponseBodyMethodProcessor",
                "org.springframework.web.servlet.mvc.method.annotation.HttpEntityMethodProcessor",
                "org.apache.coyote.http11.Http11InputBuffer"}) {
            if (name.equals("staging") && LogFactory.getLog(logger).isDebugEnabled()) {
                throw new IllegalArgumentException("Staging must not log " + logger + " at DEBUG or TRACE.");
            }
        }
    }

    // The deployed server only: local runs and tests may leave any of these off.
    private static void refuseUnsafeFlags(Environment settings) {
        boolean strangersMeet = on(settings, "plug.provider-inbox.enabled") || on(settings, "plug.neighbors.enabled")
                || on(settings, "plug.supplier-messaging.enabled");
        if (strangersMeet && !on(settings, "plug.account-safety.enabled")) {
            throw new IllegalArgumentException("Offers and chat need blocking and reporting. Set PLUG_ACCOUNT_SAFETY_ENABLED=true.");
        }
        if (!on(settings, "plug.requests-v2.enabled")) {
            throw new IllegalArgumentException("The old ask route accepts asks and saves nothing. Set PLUG_REQUESTS_V2_ENABLED=true.");
        }
        if (settings.getProperty("plug.requests-v2.anthropic-api-key", "").isBlank()) {
            throw new IllegalArgumentException("Asks need the AI safety check. Set ANTHROPIC_API_KEY.");
        }
        if (on(settings, "plug.demo-suppliers.enabled")) {
            throw new IllegalArgumentException("Demo suppliers must not be shown to real people. Set PLUG_DEMO_SUPPLIERS_ENABLED=false.");
        }
    }

    private static boolean on(Environment settings, String flag) {
        return settings.getProperty(flag, Boolean.class, false);
    }
}
