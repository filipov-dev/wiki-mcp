//! Клиент Yandex Wiki Public API.
//!
//! Операции описаны в официальной OpenAPI-спецификации Wiki API, снимок которой
//! лежит в `spec/wiki.upstream.json`. Генератор операций, исполнитель запросов и
//! хранилище токенов появятся в этом крейте.
//!
//! - [`org`] — организация Wiki и заголовок, в котором передаётся её ID.
//! - [`token`] — обёртка токена, которая не попадает в логи и `Debug`.

pub mod org;
pub mod token;

pub use org::{OrgKind, Organization};
pub use token::ApiToken;

/// Официальная OpenAPI-спецификация Wiki API (снимок) в виде JSON.
pub const UPSTREAM_OPENAPI_JSON: &str = include_str!("../spec/wiki.upstream.json");
