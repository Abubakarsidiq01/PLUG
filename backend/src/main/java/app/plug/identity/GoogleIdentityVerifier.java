package app.plug.identity;

import app.plug.foundation.ApiException;
import app.plug.foundation.ExternalCall;
import io.micrometer.observation.ObservationRegistry;
import java.time.Instant;
import java.util.Set;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.client.SimpleClientHttpRequestFactory;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.oauth2.jose.jws.SignatureAlgorithm;
import org.springframework.security.oauth2.jwt.BadJwtException;
import org.springframework.security.oauth2.jwt.Jwt;
import org.springframework.security.oauth2.jwt.JwtDecoder;
import org.springframework.security.oauth2.jwt.JwtException;
import org.springframework.security.oauth2.jwt.JwtValidationException;
import org.springframework.security.oauth2.jwt.NimbusJwtDecoder;
import org.springframework.web.client.RestTemplate;

final class GoogleIdentityVerifier {
    static final String KEYS = "https://www.googleapis.com/oauth2/v3/certs";
    private static final Logger log = LoggerFactory.getLogger(GoogleIdentityVerifier.class);

    record GoogleIdentity(String subject, Instant expiresAt) {}

    @Autowired private ObservationRegistry observations = ObservationRegistry.NOOP;
    private final String clientId;
    private final String authorizedParty;
    private final JdbcTemplate jdbc;
    private final JwtDecoder decoder;

    // authorizedParty is the iOS client ID expected in azp. Blank skips that check.
    GoogleIdentityVerifier(String clientId, String authorizedParty, JdbcTemplate jdbc, JwtDecoder decoder) {
        this.clientId = clientId;
        this.authorizedParty = authorizedParty;
        this.jdbc = jdbc;
        this.decoder = decoder;
    }

    static JwtDecoder decoder(String keySetUri) {
        var http = new SimpleClientHttpRequestFactory();
        http.setConnectTimeout(3000);
        http.setReadTimeout(5000);
        return NimbusJwtDecoder.withJwkSetUri(keySetUri).restOperations(new RestTemplate(http))
                .jwsAlgorithm(SignatureAlgorithm.RS256).build();
    }

    // Commits the use before the caller decides anything, so a sign-in refused later has still spent its token.
    GoogleIdentity verify(String identityToken, String rawNonce) {
        GoogleIdentity verified = verifyToken(identityToken, rawNonce);
        claimSingleUse(verified.subject(), rawNonce, verified.expiresAt());
        return verified;
    }

    GoogleIdentity verifyToken(String identityToken, String rawNonce) {
        if (clientId.isBlank()) {
            throw unavailable();
        }
        Jwt token;
        try (var call = ExternalCall.start(observations, ExternalCall.Operation.GOOGLE_AUTH)) {
            token = decoder.decode(identityToken);
            call.success();
        } catch (BadJwtException invalid) {
            throw refused(invalid instanceof JwtValidationException ? "expired" : "invalid_token");
        } catch (JwtException noKeys) {
            // Google's keys could not be fetched or read. That says nothing about the token.
            log.warn("google_keys_unavailable");
            throw unavailable();
        }
        String issuer = token.getClaimAsString("iss");
        if (issuer == null || !Set.of("accounts.google.com", "https://accounts.google.com").contains(issuer)) {
            throw refused("issuer");
        }
        if (token.getAudience() == null || !token.getAudience().contains(clientId)) {
            throw refused("audience");
        }
        if (!authorizedParty.isBlank() && !authorizedParty.equals(token.getClaimAsString("azp"))) {
            throw refused("authorized_party");
        }
        Instant expires = token.getExpiresAt();
        if (expires == null || !expires.isAfter(Instant.now())) {
            throw refused("expired");
        }
        String presented = token.getClaimAsString("nonce");
        if (presented == null || !Secrets.matches(presented, Secrets.sha256Hex(rawNonce))) {
            throw refused("nonce");
        }
        String subject = token.getSubject();
        if (subject == null || subject.isBlank()) {
            throw refused("subject");
        }
        return new GoogleIdentity(subject, expires);
    }

    // Keyed by what was verified, never by the token's text: one signature can be spelled several ways.
    // Only the verified stable subject identifies the account; email never links accounts.
    private void claimSingleUse(String subject, String rawNonce, Instant expires) {
        jdbc.update("DELETE FROM google_token_uses WHERE ctid IN (SELECT ctid FROM google_token_uses WHERE expires_at < now() LIMIT 100)");
        int claimed = jdbc.update("INSERT INTO google_token_uses (token_hash, expires_at) VALUES (?, ?)"
                + " ON CONFLICT DO NOTHING", Secrets.hashToken(subject + ":" + rawNonce), java.sql.Timestamp.from(expires));
        if (claimed != 1) {
            throw refused("replayed");
        }
    }

    // The category goes to the log only. No part of the token goes anywhere.
    private static ApiException refused(String reason) {
        log.warn("google_token_rejected reason={}", reason);
        return ApiException.unauthenticated("That Google sign-in could not be verified. Try again.");
    }

    private static ApiException unavailable() {
        return ApiException.dependencyUnavailable("Google sign-in is not available yet. Choose another method.", 60);
    }
}
