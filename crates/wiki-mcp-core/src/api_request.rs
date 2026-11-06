//! Инструмент `api_request`: запрос к произвольному пути Wiki API.
//!
//! Это запасной выход для операций, которых нет среди сгенерированных инструментов или
//! которые отключены наборами (`--toolsets` его не ограничивают). Границы безопасности
//! те же, что у остальных инструментов:
//!
//! - путь только относительный, `/v1/…`, и проходит `validate_relative_path`; query
//!   передаётся отдельно, заголовки задать нельзя, поэтому `Authorization`, `X-Org-Id`
//!   и `X-Cloud-Org-Id` не переопределяются, а запрос не уходит на другой хост;
//! - требуемый уровень доступа определяется сопоставлением с операциями ([`crate::routes`]),
//!   а без совпадения — по методу; выше `max_access` запрос отклоняется до отправки;
//! - тело — только JSON: операции с сырым телом из файла (загрузка части файла) вызываются
//!   своим инструментом; операции, которые возвращают файл, пока не поддерживаются.

use std::sync::Arc;

use rmcp::model::{JsonObject, Tool, ToolAnnotations};
use serde_json::{Value, json};
use wiki_api::executor::{ApiRequest, RequestBody, validate_relative_path};
use wiki_api::spec::{AccessLevel, BodyKind, HttpMethod, OperationDef, ResponseKind};

use crate::error::ToolError;
use crate::registry::{access_flag, access_name};
use crate::routes::{AccessDecision, default_access, required_access};

/// Имя инструмента.
pub const API_REQUEST_TOOL: &str = "api_request";

const ARGUMENTS: &[&str] = &["method", "path", "query", "body"];

const METHODS: [HttpMethod; 5] = [
    HttpMethod::Get,
    HttpMethod::Post,
    HttpMethod::Put,
    HttpMethod::Patch,
    HttpMethod::Delete,
];

/// Подготовленный запрос и самая точная совпавшая операция.
#[derive(Debug)]
pub struct PreparedRequest {
    pub request: ApiRequest,
    pub operation: Option<&'static OperationDef>,
    /// Уровень доступа, который нужен запросу.
    pub access: AccessLevel,
}

/// Описание инструмента; аннотации соответствуют максимальному уровню доступа сервера.
pub fn api_request_tool(max_access: AccessLevel) -> Tool {
    let schema = json!({
        "type": "object",
        "properties": {
            "method": {
                "type": "string",
                "enum": ["GET", "POST", "PUT", "PATCH", "DELETE"],
                "description": "HTTP method."
            },
            "path": {
                "type": "string",
                "description": "API path with the version, starting with `/v1/`, e.g. \
                    `/v1/pages/42/comments`. Full URLs, `?` and `#` are rejected: pass query \
                    parameters (such as `slug`) in `query`. Percent-encode special characters \
                    inside a segment."
            },
            "query": {
                "type": "object",
                "description": "Query parameters. Values may be strings, numbers, booleans or \
                    arrays of them; an array repeats the key (`key=a&key=b`).",
                "additionalProperties": {
                    "anyOf": [
                        {"type": ["string", "number", "boolean"]},
                        {"type": "array", "items": {"type": ["string", "number", "boolean"]}}
                    ]
                }
            },
            "body": {
                "description": "JSON request body (any JSON value), sent as application/json. \
                    Not allowed with GET."
            }
        },
        "required": ["method", "path"],
        "additionalProperties": false
    });
    let schema = match schema {
        Value::Object(map) => map,
        _ => JsonObject::new(),
    };

    let allowed = match max_access {
        AccessLevel::Read => {
            "This server is read-only, so only requests that read data are allowed (GET and \
             read-only operations such as POST /v1/search); others are refused with the flag \
             the user would need."
        }
        AccessLevel::Write => {
            "This server allows reading and changing data; deleting and changing access rights \
             need --allow-destructive."
        }
        AccessLevel::Destructive => {
            "This server allows reading, changing and deleting data; confirm destructive \
             requests with the user."
        }
    };
    let description = format!(
        "Send a request to any Yandex Wiki Public API path. Use it only when no dedicated tool \
         covers the operation (or its toolset is not enabled): dedicated tools validate \
         arguments and document the schema. Use `api_search` first to find the operation, its \
         dedicated tool and its reference page.\n\n\
         The path includes the API version (`/v1/...`). Headers cannot be set: the token and \
         the organization are added by the server. The body is JSON only: upload file parts \
         with the dedicated tool.\n\n\
         Access: a request that matches a known API operation needs that operation's access \
         level (for example, POST /v1/search is read-only and changing page access rights is \
         destructive); otherwise GET is read, POST/PUT/PATCH are write and DELETE is \
         destructive. {allowed} Toolsets do not restrict this tool."
    );

    let base = ToolAnnotations::with_title("Custom Wiki API request").open_world(true);
    let annotations = match max_access {
        AccessLevel::Read => base.read_only(true),
        AccessLevel::Write => base.read_only(false).destructive(false),
        AccessLevel::Destructive => base.read_only(false).destructive(true),
    };
    let mut tool = Tool::new(API_REQUEST_TOOL, description, Arc::new(schema));
    tool.title = Some("Custom Wiki API request".to_owned());
    tool.annotations = Some(annotations);
    tool
}

/// Проверяет аргументы и уровень доступа и собирает запрос.
pub fn prepare(args: &JsonObject, max_access: AccessLevel) -> Result<PreparedRequest, ToolError> {
    let present = |name: &str| args.get(name).is_some_and(|value| !value.is_null());
    reject_unknown(args)?;

    let method = parse_method(args.get("method"))?;
    let path = parse_path(args.get("path"))?;

    // Уровень доступа проверяется раньше всего остального.
    let decision = required_access(method, &path);
    check_access(method, &path, &decision, max_access)?;
    check_bodies(method, &path, &decision)?;

    if method == HttpMethod::Get && present("body") {
        return Err(ToolError::new(
            "GET requests cannot have a body; pass parameters in `query`",
        ));
    }
    let query = parse_query(args.get("query"))?;
    let body = match args.get("body").filter(|value| !value.is_null()) {
        Some(value) => RequestBody::Json(value.clone()),
        None => RequestBody::Empty,
    };

    Ok(PreparedRequest {
        operation: decision.operation(),
        access: decision.required,
        request: ApiRequest {
            method,
            path,
            query,
            body,
            save_to: None,
        },
    })
}

/// Операции с файлами — только через свои инструменты: тело `api_request` — JSON, а
/// двоичный ответ пришлось бы сохранять в файл.
fn check_bodies(
    method: HttpMethod,
    path: &str,
    decision: &AccessDecision,
) -> Result<(), ToolError> {
    if let Some(op) = decision
        .matches
        .iter()
        .map(|m| m.op)
        .find(|op| op.body == Some(BodyKind::Binary))
    {
        return Err(ToolError::new(format!(
            "{} {path} sends the content of a local file, which `api_request` cannot do; use \
             the `{}` tool",
            method.as_str(),
            op.tool_name
        )));
    }
    if let Some(op) = decision
        .matches
        .iter()
        .map(|m| m.op)
        .find(|op| op.response == ResponseKind::Binary)
    {
        return Err(ToolError::new(format!(
            "{} {path} returns a file (`{}`), and file downloads are not supported on this \
             server yet. Ask the user to download the file in Wiki",
            method.as_str(),
            op.tool_name
        )));
    }
    Ok(())
}

/// Уровень доступа запроса против уровня сервера.
fn check_access(
    method: HttpMethod,
    path: &str,
    decision: &AccessDecision,
    max_access: AccessLevel,
) -> Result<(), ToolError> {
    if max_access.allows(decision.required) {
        return Ok(());
    }
    let reason = match decision.strictest() {
        Some(op) => format!(
            "it matches the `{}` operation ({})",
            op.tool_name,
            op.summary.trim()
        ),
        None => format!(
            "{} requests to paths that match no known operation default to {} access",
            method.as_str(),
            access_name(default_access(method))
        ),
    };
    Err(ToolError::new(format!(
        "{} {path} needs {} access ({reason}), but the server runs with {} access. Ask the user \
         to restart the server with {} if this change is intended",
        method.as_str(),
        access_name(decision.required),
        access_name(max_access),
        access_flag(decision.required),
    )))
}

fn reject_unknown(args: &JsonObject) -> Result<(), ToolError> {
    let unknown: Vec<String> = args
        .keys()
        .filter(|key| !ARGUMENTS.contains(&key.as_str()))
        .map(|key| format!("`{key}`"))
        .collect();
    if unknown.is_empty() {
        return Ok(());
    }
    let allowed: Vec<String> = ARGUMENTS.iter().map(|name| format!("`{name}`")).collect();
    Err(ToolError::new(format!(
        "unknown argument(s) {}; allowed arguments: {} (headers cannot be set: the token and \
         the organization are added by the server)",
        unknown.join(", "),
        allowed.join(", ")
    )))
}

fn parse_method(value: Option<&Value>) -> Result<HttpMethod, ToolError> {
    let Some(value) = value.filter(|value| !value.is_null()) else {
        return Err(ToolError::new("missing required argument(s): `method`"));
    };
    let method = string_arg("method", value)?.trim();
    METHODS
        .into_iter()
        .find(|candidate| candidate.as_str().eq_ignore_ascii_case(method))
        .ok_or_else(|| {
            ToolError::new(format!(
                "argument `method` must be one of GET, POST, PUT, PATCH, DELETE; got `{method}`"
            ))
        })
}

fn parse_path(value: Option<&Value>) -> Result<String, ToolError> {
    let Some(value) = value.filter(|value| !value.is_null()) else {
        return Err(ToolError::new("missing required argument(s): `path`"));
    };
    let path = string_arg("path", value)?.trim();
    if path.contains("://") || path.starts_with("//") {
        return Err(ToolError::new(
            "argument `path` must be a path of the Wiki API, e.g. `/v1/pages/42`; full URLs \
             are not accepted (to read a page by its URL, pass its slug to `get_page`)",
        ));
    }
    if path.contains(['?', '#']) {
        return Err(ToolError::new(
            "argument `path` must not contain `?` or `#`; pass query parameters in `query`",
        ));
    }
    let versioned = wiki_api::path::API_VERSIONS.iter().any(|version| {
        path.strip_prefix('/')
            .and_then(|rest| rest.strip_prefix(version))
            .is_some_and(|rest| rest.starts_with('/'))
    });
    if !versioned {
        return Err(ToolError::new(
            "argument `path` must start with the API version `/v1/`, e.g. `/v1/pages/42`",
        ));
    }
    validate_relative_path(path).map_err(|_| {
        ToolError::new(
            "argument `path` is not a valid API path: name a resource after the version, use \
             only URL path characters (percent-encode others as %XX), and no empty, `.` or `..` \
             segments",
        )
    })?;
    Ok(path.to_owned())
}

fn parse_query(value: Option<&Value>) -> Result<Vec<(String, String)>, ToolError> {
    let map = match value {
        None | Some(Value::Null) => return Ok(Vec::new()),
        Some(Value::Object(map)) => map,
        Some(_) => {
            return Err(ToolError::new(
                "argument `query` must be an object of parameter names to values",
            ));
        }
    };
    let mut query = Vec::new();
    for (key, value) in map {
        if key.trim().is_empty() {
            return Err(ToolError::new(
                "argument `query` has an empty parameter name",
            ));
        }
        match value {
            Value::Null => {}
            Value::Array(items) => {
                for item in items {
                    query.push((key.clone(), query_scalar(key, item)?));
                }
            }
            other => query.push((key.clone(), query_scalar(key, other)?)),
        }
    }
    Ok(query)
}

fn query_scalar(key: &str, value: &Value) -> Result<String, ToolError> {
    match value {
        Value::String(s) => Ok(s.clone()),
        Value::Number(n) => Ok(n.to_string()),
        Value::Bool(b) => Ok(b.to_string()),
        _ => Err(ToolError::new(format!(
            "query parameter `{key}` must be a string, number, boolean or an array of them"
        ))),
    }
}

fn string_arg<'a>(name: &str, value: &'a Value) -> Result<&'a str, ToolError> {
    value
        .as_str()
        .ok_or_else(|| ToolError::new(format!("argument `{name}` must be a string")))
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    fn args(value: Value) -> JsonObject {
        match value {
            Value::Object(map) => map,
            other => panic!("не объект: {other}"),
        }
    }

    fn prep(value: Value, max_access: AccessLevel) -> Result<PreparedRequest, ToolError> {
        prepare(&args(value), max_access)
    }

    fn err(value: Value, max_access: AccessLevel) -> String {
        prep(value, max_access).unwrap_err().message().to_owned()
    }

    #[test]
    fn get_with_query() {
        let prepared = prep(
            json!({
                "method": "get",
                "path": "/v1/pages/descendants",
                "query": {"slug": "users/name", "page_size": 5, "include_self": true, "cursor": null}
            }),
            AccessLevel::Read,
        )
        .unwrap();
        assert_eq!(prepared.access, AccessLevel::Read);
        assert_eq!(
            prepared.operation.map(|op| op.tool_name),
            Some("list_page_descendants")
        );
        let request = prepared.request;
        assert_eq!(request.method, HttpMethod::Get);
        assert_eq!(request.path, "/v1/pages/descendants");
        let mut query = request.query.clone();
        query.sort();
        assert_eq!(
            query,
            vec![
                ("include_self".into(), "true".into()),
                ("page_size".into(), "5".into()),
                ("slug".into(), "users/name".into()),
            ]
        );
        assert!(matches!(request.body, RequestBody::Empty));
        assert!(request.save_to.is_none());

        let prepared = prep(
            json!({"method": "GET", "path": "/v1/pages", "query": {"ids": ["a", 2]}}),
            AccessLevel::Read,
        )
        .unwrap();
        assert_eq!(
            prepared.request.query,
            vec![("ids".into(), "a".into()), ("ids".into(), "2".into())]
        );
    }

    #[test]
    fn unknown_path_has_no_operation() {
        let prepared = prep(
            json!({"method": "GET", "path": "/v1/some/new/endpoint"}),
            AccessLevel::Read,
        )
        .unwrap();
        assert!(prepared.operation.is_none());
        assert_eq!(prepared.access, AccessLevel::Read);
    }

    #[test]
    fn validation_errors() {
        let read = AccessLevel::Read;
        assert!(err(json!({"path": "/v1/users/me"}), read).contains("`method`"));
        assert!(err(json!({"method": "GET"}), read).contains("`path`"));
        assert!(
            err(json!({"method": "HEAD", "path": "/v1/users/me"}), read).contains("must be one of")
        );
        assert!(
            err(json!({"method": 1, "path": "/v1/users/me"}), read).contains("must be a string")
        );
        for url in [
            "https://evil.example/v1/users/me",
            "//evil.example/v1/users/me",
            "/v1/http://evil.example",
            "https://wiki.yandex.ru/users/name/page",
        ] {
            assert!(
                err(json!({"method": "GET", "path": url}), read).contains("full URLs"),
                "{url}"
            );
        }
        assert!(
            err(json!({"method": "GET", "path": "/v1/pages?slug=x"}), read).contains("`query`")
        );
        assert!(err(json!({"method": "GET", "path": "/v1/pages#x"}), read).contains("`query`"));
        for path in [
            "v1/pages",
            "/pages",
            "/v2/pages",
            "/v1",
            "/v1x/pages",
            "users/name/page",
        ] {
            assert!(
                err(json!({"method": "GET", "path": path}), read).contains("API version"),
                "{path}"
            );
        }
        for path in [
            "/v1/pages/../users/me",
            "/v1/pages/%2e%2e/x",
            "/v1/a b",
            "/v1/",
            "/v1//pages",
        ] {
            assert!(
                err(json!({"method": "GET", "path": path}), read).contains("valid API path"),
                "{path}"
            );
        }

        let unknown = err(
            json!({"method": "GET", "path": "/v1/users/me", "headers": {"Authorization": "x"}}),
            read,
        );
        assert!(
            unknown.contains("unknown argument(s) `headers`"),
            "{unknown}"
        );
        assert!(unknown.contains("headers cannot be set"), "{unknown}");
        let unknown = err(
            json!({"method": "GET", "path": "/v1/users/me", "X-Org-Id": "1"}),
            read,
        );
        assert!(unknown.contains("`X-Org-Id`"), "{unknown}");

        assert!(
            err(
                json!({"method": "GET", "path": "/v1/users/me", "query": "a=1"}),
                read
            )
            .contains("must be an object")
        );
        assert!(
            err(
                json!({"method": "GET", "path": "/v1/users/me", "query": {"a": {"b": 1}}}),
                read
            )
            .contains("query parameter `a`")
        );
        assert!(
            err(
                json!({"method": "GET", "path": "/v1/users/me", "body": {}}),
                read
            )
            .contains("GET requests cannot have a body")
        );
    }

    #[test]
    fn read_only_server_refuses_writes_and_deletes() {
        let read = AccessLevel::Read;
        let message = err(
            json!({"method": "POST", "path": "/v1/pages", "body": {"slug": "x", "title": "T"}}),
            read,
        );
        assert!(message.contains("needs write access"), "{message}");
        assert!(message.contains("`create_page`"), "{message}");
        assert!(message.contains("read-only access"), "{message}");
        assert!(message.contains("--allow-write"), "{message}");

        let message = err(json!({"method": "DELETE", "path": "/v1/pages/42"}), read);
        assert!(message.contains("needs destructive access"), "{message}");
        assert!(message.contains("`delete_page`"), "{message}");
        assert!(message.contains("--allow-destructive"), "{message}");

        // Изменение прав доступа — уровень удаления даже с правом записи.
        let message = err(
            json!({"method": "POST", "path": "/v1/pages/42/access", "body": {}}),
            AccessLevel::Write,
        );
        assert!(message.contains("needs destructive access"), "{message}");
        assert!(message.contains("`create_page_access`"), "{message}");

        // Неизвестный путь — по методу.
        let message = err(json!({"method": "PATCH", "path": "/v1/unknown/1"}), read);
        assert!(message.contains("match no known operation"), "{message}");
        assert!(message.contains("--allow-write"), "{message}");
        let message = err(
            json!({"method": "DELETE", "path": "/v1/unknown/1"}),
            AccessLevel::Write,
        );
        assert!(message.contains("needs destructive access"), "{message}");

        // Поиск и проверка slug столбца через POST — чтение.
        for path in ["/v1/search", "/v1/grids/abc/columns/suggest"] {
            let prepared = prep(
                json!({"method": "POST", "path": path, "body": {"query": "x"}}),
                read,
            )
            .unwrap();
            assert_eq!(prepared.access, AccessLevel::Read, "{path}");
            assert!(matches!(prepared.request.body, RequestBody::Json(_)));
        }

        // С правами записи — можно, удаление — нет.
        assert!(
            prep(
                json!({"method": "POST", "path": "/v1/pages/42/comments", "body": {"body": "x"}}),
                AccessLevel::Write
            )
            .is_ok()
        );
        assert!(
            prep(
                json!({"method": "DELETE", "path": "/v1/pages/42/comments/5"}),
                AccessLevel::Destructive
            )
            .is_ok()
        );
    }

    #[test]
    fn file_operations_need_their_tools() {
        let message = err(
            json!({"method": "PUT", "path": "/v1/upload_sessions/s1/upload_part", "body": "x"}),
            AccessLevel::Write,
        );
        assert!(message.contains("`upload_file_part`"), "{message}");
        let message = err(
            json!({"method": "GET", "path": "/v1/pages/42/attachments/7/download"}),
            AccessLevel::Read,
        );
        assert!(message.contains("returns a file"), "{message}");
        assert!(message.contains("`download_attachment`"), "{message}");
        // Уровень доступа проверяется раньше: отказ называет флаг.
        let message = err(
            json!({"method": "PUT", "path": "/v1/upload_sessions/s1/upload_part"}),
            AccessLevel::Read,
        );
        assert!(message.contains("--allow-write"), "{message}");
    }

    #[test]
    fn tool_annotations_follow_max_access() {
        let read = api_request_tool(AccessLevel::Read);
        let a = read.annotations.as_ref().unwrap();
        assert_eq!(a.read_only_hint, Some(true));
        assert_eq!(a.destructive_hint, None);
        let write = api_request_tool(AccessLevel::Write);
        let a = write.annotations.as_ref().unwrap();
        assert_eq!(
            (a.read_only_hint, a.destructive_hint),
            (Some(false), Some(false))
        );
        let all = api_request_tool(AccessLevel::Destructive);
        let a = all.annotations.as_ref().unwrap();
        assert_eq!(
            (a.read_only_hint, a.destructive_hint),
            (Some(false), Some(true))
        );
        let description = read.description.unwrap_or_default();
        assert!(description.contains("api_search"));
        assert!(description.contains("Toolsets do not restrict"));
        assert!(description.contains("read-only"));
        assert_eq!(read.input_schema["additionalProperties"], false);
    }
}
