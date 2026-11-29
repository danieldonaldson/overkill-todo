//! Validated JSON extractor with validator support.

use axum::{
    Json,
    extract::{FromRequest, Request, rejection::JsonRejection},
};
use serde::de::DeserializeOwned;
use validator::{Validate, ValidationErrors};

use crate::error::AppError;

pub struct ValidatedJson<T>(pub T);

impl<T, S> FromRequest<S> for ValidatedJson<T>
where
    T: DeserializeOwned + Validate,
    S: Send + Sync,
{
    type Rejection = AppError;

    async fn from_request(req: Request, state: &S) -> Result<Self, Self::Rejection> {
        // The logs below name what failed, never the input: serde's messages
        // quote the offending value and validator puts each field's value in
        // its error params, which could be a password, email or code.
        let Json(value) = Json::<T>::from_request(req, state).await.map_err(|e| {
            tracing::warn!(kind = rejection_kind(&e), "rejected JSON body");
            AppError::Validation(format!("Invalid JSON body: {e}"))
        })?;

        value.validate().map_err(|e| {
            tracing::warn!(fields = %failed_fields(&e), "validation failed");
            AppError::Validation(e.to_string())
        })?;

        Ok(Self(value))
    }
}

/// A fixed label for why the body was rejected.
const fn rejection_kind(rejection: &JsonRejection) -> &'static str {
    match rejection {
        JsonRejection::JsonDataError(_) => "data",
        JsonRejection::JsonSyntaxError(_) => "syntax",
        JsonRejection::MissingJsonContentType(_) => "content_type",
        JsonRejection::BytesRejection(_) => "body",
        _ => "other",
    }
}

/// `field:code` for each failed field, or just `field` for a nested struct or
/// list. Never includes the values.
fn failed_fields(errors: &ValidationErrors) -> String {
    let mut out: Vec<String> = errors
        .errors()
        .iter()
        .flat_map(|(field, kind)| match kind {
            validator::ValidationErrorsKind::Field(errs) => errs
                .iter()
                .map(|err| format!("{field}:{}", err.code))
                .collect::<Vec<_>>(),
            _ => vec![field.to_string()],
        })
        .collect();
    out.sort_unstable();
    out.join(",")
}

#[cfg(test)]
mod tests {
    use std::io::Write;
    use std::sync::{Arc, Mutex};

    use axum::body::Body;
    use axum::http::header::CONTENT_TYPE;
    use serde::Deserialize;

    use super::*;

    #[derive(Deserialize, Validate)]
    struct Payload {
        #[validate(length(min = 20))]
        secret: String,
        #[validate(email)]
        email: String,
        #[serde(default)]
        #[expect(dead_code, reason = "only here to be deserialised from a wrong type")]
        count: u32,
    }

    #[derive(Clone, Default)]
    struct Captured(Arc<Mutex<Vec<u8>>>);

    impl Write for Captured {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    /// Runs the extractor on `body` and returns everything it logged.
    async fn logs_for(body: &'static str) -> String {
        let captured = Captured::default();
        let writer = captured.clone();
        let sub = tracing_subscriber::fmt()
            .with_writer(move || writer.clone())
            .with_ansi(false)
            .finish();
        let guard = tracing::subscriber::set_default(sub);
        let req = Request::builder()
            .header(CONTENT_TYPE, "application/json")
            .body(Body::from(body))
            .unwrap();
        assert!(
            ValidatedJson::<Payload>::from_request(req, &())
                .await
                .is_err()
        );
        drop(guard);
        let bytes = captured.0.lock().unwrap().clone();
        String::from_utf8(bytes).unwrap()
    }

    #[tokio::test]
    async fn failed_validation_logs_fields_not_values() {
        let logs = logs_for(r#"{"secret":"hunter2-pw","email":"not-an-email-xyz"}"#).await;
        assert!(logs.contains("secret:length"), "{logs}");
        assert!(logs.contains("email:email"), "{logs}");
        assert!(!logs.contains("hunter2-pw"), "{logs}");
        assert!(!logs.contains("not-an-email-xyz"), "{logs}");
    }

    #[tokio::test]
    async fn malformed_body_logs_kind_not_values() {
        let logs = logs_for(r#"{"secret":"s","email":"e","count":"leaky-value-xyz"}"#).await;
        assert!(logs.contains("kind=\"data\""), "{logs}");
        assert!(!logs.contains("leaky-value-xyz"), "{logs}");
    }
}
