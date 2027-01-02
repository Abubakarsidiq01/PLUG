package app.plug.identity;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import app.plug.foundation.ApiException;
import com.nimbusds.jose.JWSAlgorithm;
import com.nimbusds.jose.JWSHeader;
import com.nimbusds.jose.JWSSigner;
import com.nimbusds.jose.crypto.MACSigner;
import com.nimbusds.jose.crypto.RSASSASigner;
import com.nimbusds.jose.jwk.JWKSet;
import com.nimbusds.jose.jwk.RSAKey;
import com.nimbusds.jwt.JWTClaimsSet;
import com.nimbusds.jwt.PlainJWT;
import com.nimbusds.jwt.SignedJWT;
import com.sun.net.httpserver.HttpServer;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.interfaces.RSAPublicKey;
import java.time.Instant;
import java.util.Date;
import java.util.function.Consumer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;

// The production decoder, pointed at a key set this test serves. No database: only what makes a
// Google token believable, and how the server answers when it is not or cannot tell.
@ExtendWith(OutputCaptureExtension.class)
class GoogleIdentityVerifierTest {
    private static final String CLIENT = "server.apps.googleusercontent.com";
    private static final String APP = "ios.apps.googleusercontent.com";
    private static final String NONCE = "raw-device-nonce-0001";
    // sha256("raw-device-nonce-0001") in lower-case hexadecimal, the form the app sends to Google.
    private static final String HASHED = Secrets.sha256Hex(NONCE);
    private static final KeyPair GOOGLE = generateKey();
    private HttpServer keys;
    private GoogleIdentityVerifier verifier;

    @BeforeEach
    void serveKeys() throws Exception {
        byte[] set = new JWKSet(new RSAKey.Builder((RSAPublicKey) GOOGLE.getPublic()).keyID("k1").build())
                .toString().getBytes(StandardCharsets.UTF_8);
        keys = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        keys.createContext("/certs", exchange -> {
            exchange.getResponseHeaders().add("Content-Type", "application/json");
            exchange.sendResponseHeaders(200, set.length);
            exchange.getResponseBody().write(set);
            exchange.close();
        });
        keys.start();
        verifier = verifier("");
    }

    @AfterEach
    void stopKeys() {
        keys.stop(0);
    }

    private GoogleIdentityVerifier verifier(String authorizedParty) {
        return new GoogleIdentityVerifier(CLIENT, authorizedParty, null,
                GoogleIdentityVerifier.decoder("http://127.0.0.1:" + keys.getAddress().getPort() + "/certs"));
    }

    @Test
    void aGenuineTokenIsBelieved() throws Exception {
        assertThat(Secrets.sha256Hex("abc"))
                .isEqualTo("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        assertThat(verifier.verifyToken(signed(claims -> {}), NONCE).subject()).isEqualTo("subject-1");
    }

    @Test
    void forgedOrMisdirectedTokensAreRefused(CapturedOutput output) throws Exception {
        refused(new PlainJWT(claims(ignored -> {})).serialize());
        // The published RSA key used as an HMAC secret: works against a verifier that trusts the header's alg.
        refused(sign(JWSAlgorithm.HS256, new MACSigner(GOOGLE.getPublic().getEncoded()), ignored -> {}));
        refused(sign(JWSAlgorithm.RS512, new RSASSASigner(GOOGLE.getPrivate()), ignored -> {}));
        refused(sign(JWSAlgorithm.RS256, new RSASSASigner(generateKey().getPrivate()), ignored -> {}));
        refused(signed(claims -> claims.audience("another-app")));
        refused(signed(claims -> claims.issuer("https://issuer.invalid")));
        refused(signed(claims -> claims.expirationTime(Date.from(Instant.now().minusSeconds(120)))));
        refused(signed(claims -> claims.expirationTime(null)));
        refused(signed(claims -> claims.subject(null)));
        refused("not a token");
        assertThat(output.getAll()).contains("google_token_rejected reason=audience", "google_token_rejected reason=issuer",
                "google_token_rejected reason=expired", "google_token_rejected reason=invalid_token")
                .doesNotContain("subject-1", "eyJ", HASHED);
    }

    @Test
    void onlyTheHashedNonceTiesATokenToThisSignIn(CapturedOutput output) throws Exception {
        refused(signed(claims -> claims.claim("nonce", Secrets.sha256Hex("somebody-elses-nonce"))));
        refused(signed(claims -> claims.claim("nonce", null)));
        // The raw nonce in the token is what a reader of the token could copy. It is never accepted.
        refused(signed(claims -> claims.claim("nonce", NONCE)));
        assertThat(output.getAll()).contains("google_token_rejected reason=nonce").doesNotContain(NONCE);
    }

    @Test
    void theAuthorizedPartyIsCheckedOnlyWhenConfigured() throws Exception {
        String fromApp = signed(claims -> claims.claim("azp", APP));
        String fromElsewhere = signed(claims -> claims.claim("azp", "other.apps.googleusercontent.com"));
        assertThat(verifier.verifyToken(fromElsewhere, NONCE).subject()).isEqualTo("subject-1");
        verifier = verifier(APP);
        assertThat(verifier.verifyToken(fromApp, NONCE).subject()).isEqualTo("subject-1");
        refused(fromElsewhere);
        refused(signed(claims -> {}));
    }

    @Test
    void unreachableKeysAreAnOutageNotABadToken() throws Exception {
        String genuine = signed(claims -> {});
        keys.stop(0);
        assertThatThrownBy(() -> verifier.verifyToken(genuine, NONCE)).isInstanceOfSatisfying(ApiException.class,
                failure -> {
                    assertThat(failure.status()).isEqualTo(503);
                    assertThat(failure.code()).isEqualTo("dependency_unavailable");
                });
    }

    private void refused(String token) {
        assertThatThrownBy(() -> verifier.verifyToken(token, NONCE)).isInstanceOfSatisfying(ApiException.class,
                failure -> assertThat(failure.status()).isEqualTo(401));
    }

    private static JWTClaimsSet claims(Consumer<JWTClaimsSet.Builder> change) {
        var claims = new JWTClaimsSet.Builder().issuer("https://accounts.google.com").subject("subject-1")
                .audience(CLIENT).issueTime(new Date()).expirationTime(Date.from(Instant.now().plusSeconds(300)))
                .claim("nonce", HASHED);
        change.accept(claims);
        return claims.build();
    }

    private static String signed(Consumer<JWTClaimsSet.Builder> change) throws Exception {
        return sign(JWSAlgorithm.RS256, new RSASSASigner(GOOGLE.getPrivate()), change);
    }

    private static String sign(JWSAlgorithm algorithm, JWSSigner signer, Consumer<JWTClaimsSet.Builder> change) throws Exception {
        var token = new SignedJWT(new JWSHeader.Builder(algorithm).keyID("k1").build(), claims(change));
        token.sign(signer);
        return token.serialize();
    }

    private static KeyPair generateKey() {
        try {
            var generator = KeyPairGenerator.getInstance("RSA");
            generator.initialize(2048);
            return generator.generateKeyPair();
        } catch (Exception exception) {
            throw new IllegalStateException(exception);
        }
    }
}
