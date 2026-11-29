//! Supabase access-token validation. Only configured project keys are trusted.
use std::{
    sync::Arc,
    time::{Duration, Instant},
};

use axum::{
    Json,
    extract::{Request, State},
    http::{StatusCode, header},
    middleware::Next,
    response::{IntoResponse, Response},
};
use jsonwebtoken::{Algorithm, DecodingKey, Validation, decode, decode_header, jwk::JwkSet};
use serde::Deserialize;
use tokio::sync::RwLock;
use uuid::Uuid;

#[derive(Clone, Debug)]
pub struct AuthUser {
    pub id: Uuid,
    pub email: String,
}

#[derive(Debug, Deserialize, Clone)]
struct Claims {
    sub: String,
    email: String,
    role: String,
}

#[derive(Clone)]
pub struct AuthVerifier {
    issuer: String,
    audience: String,
    jwks_url: String,
    token_url: String,
    admin_users_url: String,
    service_role_key: Option<String>,
    publishable_key: Option<String>,
    client: reqwest::Client,
    cache: Arc<RwLock<Option<(Instant, JwkSet)>>>,
}

impl AuthVerifier {
    pub fn new(project_url: &str, audience: &str) -> anyhow::Result<Self> {
        let url = reqwest::Url::parse(project_url)?;
        anyhow::ensure!(
            url.scheme() == "https"
                && url.host_str().is_some()
                && url.username().is_empty()
                && url.password().is_none()
                && url.path() == "/"
                && url.query().is_none()
                && url.fragment().is_none(),
            "SUPABASE_URL must be an HTTPS project URL"
        );
        let issuer = format!("{}/auth/v1", project_url.trim_end_matches('/'));
        Ok(Self {
            token_url: format!("{issuer}/token"),
            admin_users_url: format!("{issuer}/admin/users"),
            service_role_key: std::env::var("SUPABASE_SERVICE_ROLE_KEY")
                .ok()
                .map(|v| v.trim().to_owned())
                .filter(|v| !v.is_empty()),
            publishable_key: std::env::var("SUPABASE_PUBLISHABLE_KEY")
                .ok()
                .filter(|key| !key.is_empty()),
            jwks_url: format!("{issuer}/.well-known/jwks.json"),
            issuer,
            audience: audience.to_owned(),
            client: reqwest::Client::builder()
                .timeout(Duration::from_secs(3))
                .redirect(reqwest::redirect::Policy::none())
                .build()?,
            cache: Arc::default(),
        })
    }

    pub async fn verify(&self, token: &str) -> anyhow::Result<AuthUser> {
        let header = decode_header(token)?;
        // Never allow symmetric keys, 'none', or algorithms selected by arbitrary URLs.
        anyhow::ensure!(
            matches!(header.alg, Algorithm::ES256 | Algorithm::RS256),
            "Unsupported signing algorithm"
        );
        let kid = header
            .kid
            .ok_or_else(|| anyhow::anyhow!("Missing signing key ID"))?;
        let mut cache = self.cache.write().await;
        // Rate-limit unknown-key refreshes: a forged kid must not trigger a
        // new outbound JWKS request on every incoming HTTP request.
        let refresh = cache.as_ref().is_none_or(|(at, keys)| {
            at.elapsed() >= Duration::from_secs(300)
                || (keys.find(&kid).is_none() && at.elapsed() >= Duration::from_secs(30))
        });
        if refresh {
            let keys = self
                .client
                .get(&self.jwks_url)
                .send()
                .await?
                .error_for_status()?
                .json::<JwkSet>()
                .await?;
            *cache = Some((Instant::now(), keys));
        }
        // Refresh once on unknown kids to support key rotation; still fail closed.
        let jwk = cache
            .as_ref()
            .unwrap()
            .1
            .find(&kid)
            .ok_or_else(|| anyhow::anyhow!("Unknown signing key"))?;
        if let Some(alg) = jwk.common.key_algorithm {
            anyhow::ensure!(
                matches!(
                    (alg, header.alg),
                    (jsonwebtoken::jwk::KeyAlgorithm::ES256, Algorithm::ES256)
                        | (jsonwebtoken::jwk::KeyAlgorithm::RS256, Algorithm::RS256)
                ),
                "Signing algorithm mismatch"
            );
        }
        let key = DecodingKey::from_jwk(jwk)?;
        let validation = self.validation(header.alg);
        let claims = decode::<Claims>(token, &key, &validation)?.claims;
        user_from_claims(claims)
    }

    fn validation(&self, algorithm: Algorithm) -> Validation {
        let mut validation = Validation::new(algorithm);
        validation.set_issuer(&[&self.issuer]);
        validation.set_audience(&[&self.audience]);
        validation.set_required_spec_claims(&["exp", "iss", "aud", "sub"]);
        validation.validate_nbf = true;
        validation.leeway = 0;
        validation
    }
}

fn user_from_claims(claims: Claims) -> anyhow::Result<AuthUser> {
    anyhow::ensure!(
        claims.role == "authenticated",
        "Not an authenticated user token"
    );
    let id = Uuid::parse_str(&claims.sub)?;
    anyhow::ensure!(!id.is_nil(), "Invalid user UUID");
    Ok(AuthUser {
        id,
        email: claims.email,
    })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UsernameCredentials {
    username: String,
    password: String,
}

/// Resolve only inside the backend. Supabase still verifies the password and
/// confirmation state; the app receives a session only for the matched UUID.
pub async fn login_with_username(
    State(state): State<crate::db::AppState>,
    axum::Extension(auth): axum::Extension<AuthVerifier>,
    Json(input): Json<UsernameCredentials>,
) -> crate::error::AppResult<Response> {
    use crate::error::AppError;
    let username = input.username.trim().to_ascii_lowercase();
    if !((3..=32).contains(&username.len())
        || (username.starts_with("user_") && username.len() == 37))
        || !username
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_')
        || input.password.is_empty()
    {
        return Err(AppError::InvalidCredentials);
    }
    let key = auth
        .publishable_key
        .as_deref()
        .ok_or(AppError::Unavailable)?;
    let account = sqlx::query_as::<_, (Uuid, String)>(
        "SELECT a.id, a.email FROM public.users p JOIN auth.users a ON a.id = p.id
         WHERE p.username = $1 AND a.email IS NOT NULL",
    )
    .bind(username)
    .fetch_optional(&state.pool)
    .await?;
    // Unknown handles take the same Auth path and return the same error.
    let email = account.as_ref().map_or_else(
        || format!("{}@invalid.example", Uuid::new_v4()),
        |(_, email)| email.clone(),
    );
    let response = auth
        .client
        .post(&auth.token_url)
        .query(&[("grant_type", "password")])
        .header("apikey", key)
        .json(&serde_json::json!({"email": email, "password": input.password}))
        .send()
        .await
        .map_err(|_| AppError::Unavailable)?;
    match response.status().as_u16() {
        200 => (),
        400 | 401 | 403 | 422 => return Err(AppError::InvalidCredentials),
        429 => return Err(AppError::TooManyAttempts),
        _ => return Err(AppError::Unavailable),
    }
    let session: serde_json::Value = response.json().await.map_err(|_| AppError::Unavailable)?;
    let expected_id = account.ok_or(AppError::InvalidCredentials)?.0.to_string();
    if session.pointer("/user/id").and_then(|id| id.as_str()) != Some(expected_id.as_str()) {
        return Err(AppError::InvalidCredentials);
    }
    Ok(([(header::CACHE_CONTROL, "no-store")], Json(session)).into_response())
}

/// Supabase Auth provisions the identity and the existing signup trigger
/// reserves its username in the same transaction.
pub async fn register_with_username(
    State(state): State<crate::db::AppState>,
    axum::Extension(auth): axum::Extension<AuthVerifier>,
    Json(input): Json<UsernameCredentials>,
) -> crate::error::AppResult<Response> {
    use crate::error::AppError;

    let username = input.username.trim().to_ascii_lowercase();
    crate::validation::validate_username(&username)?;
    if input.password.chars().count() < 8 || input.password.len() > 72 {
        return Err(AppError::bad_request(
            "Use a password of at least 8 characters and at most 72 bytes.",
        ));
    }
    let key = auth.service_role_key.as_deref().ok_or_else(|| {
        tracing::warn!("Username registration requires SUPABASE_SERVICE_ROLE_KEY");
        AppError::Unavailable
    })?;
    let response = auth
        .client
        .post(&auth.admin_users_url)
        .header("apikey", key)
        .bearer_auth(key)
        .json(&serde_json::json!({
            "email": format!("{}@accounts.supra.invalid", Uuid::new_v4()),
            "password": input.password,
            "email_confirm": true,
            "user_metadata": {"username": username},
        }))
        .send()
        .await
        .map_err(|_| AppError::Unavailable)?;
    match response.status().as_u16() {
        200 | 201 => {
            let account: serde_json::Value =
                response.json().await.map_err(|_| AppError::Unavailable)?;
            let id = account["id"]
                .as_str()
                .and_then(|id| Uuid::parse_str(id).ok())
                .ok_or(AppError::Unavailable)?;
            let code = issue_recovery_code(&state, id).await?;
            Ok((
                StatusCode::CREATED,
                [(header::CACHE_CONTROL, "no-store")],
                Json(serde_json::json!({"username": username, "recovery_code":code})),
            )
                .into_response())
        }
        429 => Err(AppError::TooManyAttempts),
        status => {
            // GoTrue wraps a duplicate handle from the signup trigger in a generic
            // error. Check the committed profile without exposing Auth responses.
            let taken: bool =
                sqlx::query_scalar("SELECT EXISTS(SELECT 1 FROM public.users WHERE username = $1)")
                    .bind(&username)
                    .fetch_one(&state.pool)
                    .await?;
            if taken {
                return Err(AppError::Conflict);
            }
            if let Ok(body) = response.json::<serde_json::Value>().await {
                if body["error_code"] == "weak_password" || body["code"] == "weak_password" {
                    return Err(AppError::bad_request("Choose a stronger password."));
                }
            }
            tracing::warn!(status, "Supabase Auth could not register a username");
            Err(AppError::Unavailable)
        }
    }
}

async fn issue_recovery_code(
    state: &crate::db::AppState,
    id: Uuid,
) -> crate::error::AppResult<String> {
    let code = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO supra_private.recovery_codes(user_id,digest) VALUES($1,sha256(convert_to($2,'UTF8'))) ON CONFLICT(user_id) DO UPDATE SET digest=excluded.digest")
        .bind(id).bind(&code).execute(&state.pool).await?;
    Ok(code)
}

pub async fn rotate_recovery_code(
    State(state): State<crate::db::AppState>,
    axum::Extension(user): axum::Extension<AuthUser>,
) -> crate::error::AppResult<Response> {
    let code = issue_recovery_code(&state, user.id).await?;
    Ok((
        [(header::CACHE_CONTROL, "no-store")],
        Json(serde_json::json!({"recovery_code":code})),
    )
        .into_response())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryRequest {
    username: String,
    recovery_code: String,
    password: String,
}

pub async fn recover_password(
    State(state): State<crate::db::AppState>,
    axum::Extension(auth): axum::Extension<AuthVerifier>,
    Json(input): Json<RecoveryRequest>,
) -> crate::error::AppResult<Json<serde_json::Value>> {
    use crate::error::AppError;
    if input.password.chars().count() < 8 || input.password.len() > 72 {
        return Err(AppError::bad_request(
            "Use a password of at least 8 characters and at most 72 bytes.",
        ));
    }
    let code =
        Uuid::parse_str(input.recovery_code.trim()).map_err(|_| AppError::InvalidCredentials)?;
    let key = auth
        .service_role_key
        .as_deref()
        .ok_or(AppError::Unavailable)?;
    let mut tx = state.pool.begin().await?;
    let id: Uuid = sqlx::query_scalar("DELETE FROM supra_private.recovery_codes c USING public.users u WHERE c.user_id=u.id AND u.username=$1 AND c.digest=sha256(convert_to($2,'UTF8')) RETURNING c.user_id")
        .bind(input.username.trim().to_ascii_lowercase()).bind(code.to_string()).fetch_optional(&mut *tx).await?.ok_or(AppError::InvalidCredentials)?;
    let response = auth
        .client
        .put(format!("{}/{}", auth.admin_users_url, id))
        .header("apikey", key)
        .bearer_auth(key)
        .json(&serde_json::json!({"password":input.password}))
        .send()
        .await
        .map_err(|_| AppError::Unavailable)?;
    match response.status().as_u16() {
        200 => {
            tx.commit().await?;
            Ok(Json(serde_json::json!({"reset":true})))
        }
        422 => Err(AppError::bad_request(
            "Choose a stronger, different password.",
        )),
        429 => Err(AppError::TooManyAttempts),
        _ => Err(AppError::Unavailable),
    }
}

pub async fn authenticate(
    State(verifier): State<AuthVerifier>,
    mut request: Request,
    next: Next,
) -> Response {
    let token = request
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|h| h.to_str().ok())
        .and_then(|h| h.strip_prefix("Bearer "))
        .filter(|s| !s.is_empty());
    let user = match token {
        Some(token) => {
            match tokio::time::timeout(Duration::from_secs(4), verifier.verify(token)).await {
                // This deadline also bounds waiting behind another JWKS refresh.
                Err(_) => return crate::error::AppError::Unavailable.into_response(),
                Ok(Err(error)) if error.downcast_ref::<reqwest::Error>().is_some() => {
                    return crate::error::AppError::Unavailable.into_response();
                }
                Ok(result) => result.ok(),
            }
        }
        None => None,
    };
    match user {
        Some(user) => {
            request.extensions_mut().insert(user);
            next.run(request).await
        }
        None => (
            StatusCode::UNAUTHORIZED,
            [(header::WWW_AUTHENTICATE, "Bearer")],
            Json(serde_json::json!({"error": "Invalid or missing access token", "code": "unauthorized"})),
        )
            .into_response(),
    }
}

pub fn require_self(user: &AuthUser, id: Uuid) -> crate::error::AppResult<()> {
    if user.id != id {
        return Err(crate::error::AppError::NotFound);
    }
    Ok(())
}

#[cfg(test)]
pub(crate) mod test_support {
    use super::*;
    use axum::{Router, routing::get};
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use jsonwebtoken::{EncodingKey, Header, encode};
    use ring::{
        rand::SystemRandom,
        signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair},
    };
    use serde_json::json;

    pub struct Fixture {
        pub verifier: AuthVerifier,
        signing_key: EncodingKey,
        server: tokio::task::JoinHandle<()>,
    }

    impl Fixture {
        pub async fn new() -> Self {
            let rng = SystemRandom::new();
            let private =
                EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng).unwrap();
            let pair =
                EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, private.as_ref(), &rng)
                    .unwrap();
            let public = pair.public_key().as_ref();
            let keys = json!({"keys": [{"kty": "EC", "crv": "P-256", "alg": "ES256", "kid": "test-key",
                "x": URL_SAFE_NO_PAD.encode(&public[1..33]), "y": URL_SAFE_NO_PAD.encode(&public[33..65])}]});
            let app = Router::new().route("/jwks", get(move || async move { Json(keys) }));
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
            let mut verifier =
                AuthVerifier::new("https://test.supabase.co", "authenticated").unwrap();
            verifier.jwks_url = format!("http://{address}/jwks");
            Self {
                verifier,
                signing_key: EncodingKey::from_ec_der(private.as_ref()),
                server,
            }
        }

        pub fn password_endpoint(&mut self, url: String) {
            self.verifier.token_url = url;
            self.verifier.publishable_key = Some("test-key".into());
        }

        pub fn admin_endpoint(&mut self, url: String) {
            self.verifier.admin_users_url = url;
            self.verifier.service_role_key = Some("test-admin-key".into());
        }

        pub fn token(&self, id: Uuid, email: &str) -> String {
            let mut header = Header::new(Algorithm::ES256);
            header.kid = Some("test-key".into());
            encode(
                &header,
                &json!({"iss": "https://test.supabase.co/auth/v1", "aud": "authenticated",
                "exp": chrono::Utc::now().timestamp() + 600, "sub": id, "email": email,
                "role": "authenticated"}),
                &self.signing_key,
            )
            .unwrap()
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            self.server.abort();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{Router, body::Body, routing::get};
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    use jsonwebtoken::{EncodingKey, Header, encode};
    use ring::{
        rand::SystemRandom,
        signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair},
    };
    use serde_json::{Value, json};
    use tower::ServiceExt;

    async fn fixture() -> (AuthVerifier, EncodingKey, tokio::task::JoinHandle<()>) {
        let rng = SystemRandom::new();
        let private = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &rng).unwrap();
        let pair =
            EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, private.as_ref(), &rng)
                .unwrap();
        let public = pair.public_key().as_ref();
        let jwks = json!({"keys": [{"kty": "EC", "crv": "P-256", "alg": "ES256", "use": "sig", "kid": "test-key",
            "x": URL_SAFE_NO_PAD.encode(&public[1..33]), "y": URL_SAFE_NO_PAD.encode(&public[33..65])}]});
        let app = Router::new().route("/jwks", get(move || async move { Json(jwks) }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let task = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let mut verifier = AuthVerifier::new("https://test.supabase.co", "authenticated").unwrap();
        verifier.jwks_url = format!("http://{address}/jwks");
        (verifier, EncodingKey::from_ec_der(private.as_ref()), task)
    }

    fn claims() -> Value {
        json!({"iss": "https://test.supabase.co/auth/v1", "aud": "authenticated",
            "exp": chrono::Utc::now().timestamp() + 600,
            "sub": "a1b2c3d4-0000-4000-8000-000000000001", "email": "test@example.com", "role": "authenticated"})
    }

    fn token(claims: &Value, key: &EncodingKey, kid: &str) -> String {
        let mut header = Header::new(Algorithm::ES256);
        header.kid = Some(kid.into());
        encode(&header, claims, key).unwrap()
    }

    #[tokio::test]
    async fn verifies_signature_and_required_claims_against_jwks() {
        let (verifier, key, server) = fixture().await;
        let valid = claims();
        assert_eq!(
            verifier
                .verify(&token(&valid, &key, "test-key"))
                .await
                .unwrap()
                .id
                .to_string(),
            valid["sub"].as_str().unwrap()
        );
        for (field, value) in [
            ("iss", json!("https://attacker.example/auth/v1")),
            ("aud", json!("other-audience")),
            ("exp", json!(chrono::Utc::now().timestamp() - 10)),
            ("sub", json!("not-a-uuid")),
            ("sub", json!(Uuid::nil().to_string())),
            ("role", json!("service_role")),
            ("nbf", json!(chrono::Utc::now().timestamp() + 600)),
        ] {
            let mut invalid = valid.clone();
            invalid[field] = value;
            assert!(
                verifier
                    .verify(&token(&invalid, &key, "test-key"))
                    .await
                    .is_err(),
                "accepted invalid {field}"
            );
        }
        for field in ["iss", "aud", "exp", "sub"] {
            let mut invalid = valid.clone();
            invalid.as_object_mut().unwrap().remove(field);
            assert!(
                verifier
                    .verify(&token(&invalid, &key, "test-key"))
                    .await
                    .is_err(),
                "accepted missing {field}"
            );
        }
        assert!(
            verifier
                .verify(&token(&valid, &key, "unknown-key"))
                .await
                .is_err()
        );
        let (_, attacker_key, attacker_server) = fixture().await;
        assert!(
            verifier
                .verify(&token(&valid, &attacker_key, "test-key"))
                .await
                .is_err()
        );
        let mut header = Header::new(Algorithm::HS256);
        header.kid = Some("test-key".into());
        let symmetric = encode(
            &header,
            &valid,
            &EncodingKey::from_secret(b"not-a-trusted-secret"),
        )
        .unwrap();
        assert!(verifier.verify(&symmetric).await.is_err());
        attacker_server.abort();
        server.abort();
    }

    #[tokio::test]
    async fn failed_jwks_network_is_unavailable_not_invalid_session() {
        let (mut verifier, key, server) = fixture().await;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let slow = Router::new().route(
            "/jwks",
            get(|| async {
                tokio::time::sleep(Duration::from_secs(60)).await;
                Json(json!({"keys": []}))
            }),
        );
        let slow_server = tokio::spawn(async move { axum::serve(listener, slow).await.unwrap() });
        verifier.jwks_url = format!("http://{address}/jwks");
        verifier.client = reqwest::Client::builder()
            .timeout(Duration::from_millis(30))
            .build()
            .unwrap();
        let app = Router::new()
            .route("/", get(|| async { "ok" }))
            .layer(axum::middleware::from_fn_with_state(verifier, authenticate));
        let req = Request::builder()
            .uri("/")
            .header(
                header::AUTHORIZATION,
                format!("Bearer {}", token(&claims(), &key, "test-key")),
            )
            .body(Body::empty())
            .unwrap();
        assert_eq!(
            app.oneshot(req).await.unwrap().status(),
            StatusCode::SERVICE_UNAVAILABLE
        );
        slow_server.abort();
        server.abort();
    }

    #[tokio::test]
    async fn middleware_rejects_missing_invalid_tokens_and_injects_verified_subject() {
        let (verifier, key, server) = fixture().await;
        let app = Router::new()
            .route(
                "/",
                get(
                    |axum::Extension(user): axum::Extension<AuthUser>| async move {
                        user.id.to_string()
                    },
                ),
            )
            .layer(axum::middleware::from_fn_with_state(verifier, authenticate));
        for value in [None, Some("Bearer invalid"), Some("Basic invalid")] {
            let mut request = Request::builder().uri("/");
            if let Some(value) = value {
                request = request.header(header::AUTHORIZATION, value);
            }
            assert_eq!(
                app.clone()
                    .oneshot(request.body(Body::empty()).unwrap())
                    .await
                    .unwrap()
                    .status(),
                StatusCode::UNAUTHORIZED
            );
        }
        let request = Request::builder()
            .uri("/")
            .header(
                header::AUTHORIZATION,
                format!("Bearer {}", token(&claims(), &key, "test-key")),
            )
            .body(Body::empty())
            .unwrap();
        assert_eq!(app.oneshot(request).await.unwrap().status(), StatusCode::OK);
        server.abort();
    }

    #[test]
    fn path_id_cannot_impersonate_another_user() {
        let user = AuthUser {
            id: Uuid::new_v4(),
            email: "a@example.com".into(),
        };
        assert!(require_self(&user, user.id).is_ok());
        assert!(require_self(&user, Uuid::new_v4()).is_err());
    }

    #[tokio::test]
    async fn api_rejects_unauthed_and_spoofed_user_paths_without_database() {
        let fixture = test_support::Fixture::new().await;
        let state = crate::db::AppState {
            pool: sqlx::postgres::PgPoolOptions::new()
                .connect_lazy("postgres://localhost/unused_test_database")
                .unwrap(),
        };
        let app = crate::routes::create_router(state, fixture.verifier.clone());
        let owner = Uuid::new_v4();
        let other = Uuid::new_v4();
        let bearer = format!("Bearer {}", fixture.token(owner, "owner@example.com"));
        for path in [
            "/api/users",
            "/api/trips",
            "/api/routes",
            "/api/predictions",
            "/api/notifications",
        ] {
            let req = Request::builder().uri(path).body(Body::empty()).unwrap();
            assert_eq!(
                app.clone().oneshot(req).await.unwrap().status(),
                StatusCode::UNAUTHORIZED
            );
        }
        for path in [
            format!("/api/users/{other}"),
            format!("/api/users/{other}/trips"),
            format!("/api/users/{other}/preferences"),
            format!("/api/users/{other}/notifications"),
            format!("/api/trips?user_id={other}"),
        ] {
            let req = Request::builder()
                .uri(&path)
                .header(header::AUTHORIZATION, &bearer)
                .body(Body::empty())
                .unwrap();
            assert_eq!(
                app.clone().oneshot(req).await.unwrap().status(),
                StatusCode::NOT_FOUND,
                "{path}"
            );
        }
    }
}
