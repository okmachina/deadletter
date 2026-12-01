//! Errors from the deadletter client layer.

use thiserror::Error;

#[derive(Debug, Error)]
pub enum Error {
    #[error("jmap: {0}")]
    Jmap(#[from] jmap_client::Error),

    #[error("http: {0}")]
    Http(#[from] reqwest::Error),

    #[error("json: {0}")]
    Json(#[from] serde_json::Error),

    #[error("unauthorized: check the address, password or token")]
    Unauthorized,

    #[error("the server answered HTTP {status}: {detail}")]
    HttpStatus { status: u16, detail: String },

    #[error("method {type_} failed: {description}")]
    Method { type_: String, description: String },

    #[error("not saved ({type_}): {description}")]
    NotSaved { type_: String, description: String },

    #[error("the server sent an unexpected response: {0}")]
    InvalidResponse(String),

    #[error("cannot calculate changes from the stored query state; refresh the list")]
    CannotCalculateChanges,

    #[error("the email no longer exists")]
    NotFound,
}

pub type Result<T> = std::result::Result<T, Error>;
