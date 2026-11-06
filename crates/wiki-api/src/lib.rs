//! Клиент Yandex Wiki Public API.
//!
//! Операции описаны в объединённой OpenAPI-спецификации `spec/wiki.openapi.json`:
//! снимок официальной спецификации Wiki API (`spec/wiki.upstream.json`) и
//! файл-дополнение `spec/overlay.json`, объединённые скриптом
//! `spec/build_openapi.py`.
//!
//! - [`executor`] — выполнение HTTP-запросов к API.
//! - [`path`] — проверка и сборка относительных путей API.
//! - [`org`] — организация Wiki и заголовок, в котором передаётся её ID.
//! - [`token`] — обёртка токена, которая не попадает в логи и `Debug`.

pub mod executor;
pub mod org;
pub mod path;
pub mod token;

pub use executor::{DEFAULT_BASE_URL, HttpMethod};
pub use org::{OrgKind, Organization};
pub use token::ApiToken;

/// Объединённая OpenAPI-спецификация Wiki API в виде JSON.
pub const OPENAPI_JSON: &str = include_str!("../spec/wiki.openapi.json");
