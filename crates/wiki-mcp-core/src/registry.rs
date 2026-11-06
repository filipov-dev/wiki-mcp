//! Реестр MCP-инструментов сервера.
//!
//! Строится один раз при запуске из `wiki_api::spec::operations()` с учётом
//! [`ServerOptions`]: инструменты выше `max_access` и вне включённых наборов не регистрируются,
//! поэтому не видны в `tools/list` и не вызываются. Для незарегистрированных, но известных
//! инструментов [`ToolRegistry::unavailable_reason`] объясняет, какой флаг их включает.
//!
//! Операции с локальными файлами (сырое тело из файла — загрузка части файла, двоичный
//! ответ — скачивание вложений) пока не регистрируются: для них нужна политика доступа
//! к файлам.
//!
//! Схема аргументов инструмента — `input_schema` операции без изменений, описание —
//! [`OperationDef::tool_description`] и уровень доступа.
//!
//! Встроенные инструменты [`crate::API_REQUEST_TOOL`] и [`crate::API_SEARCH_TOOL`] регистрируются всегда:
//! первый сам проверяет уровень доступа каждого запроса, второй только читает таблицу операций.

use std::collections::HashMap;
use std::sync::Arc;

use rmcp::model::{JsonObject, Tool, ToolAnnotations};
use wiki_api::spec::{AccessLevel, HttpMethod, OperationDef, ParamType, ResponseKind, operations};

use crate::ServerOptions;
use crate::api_request::api_request_tool;
use crate::api_search::api_search_tool;
use crate::toolsets::effective_toolsets;

/// Что выполняет инструмент.
#[derive(Debug, Clone, Copy)]
pub enum ToolKind {
    /// Сгенерированная операция Wiki API.
    Operation(&'static OperationDef),
    /// Запрос к произвольному пути API ([`crate::API_REQUEST_TOOL`]).
    ApiRequest,
    /// Поиск по операциям API ([`crate::API_SEARCH_TOOL`]).
    ApiSearch,
}

/// Зарегистрированный инструмент: описание для `tools/list` и обработчик.
#[derive(Debug, Clone)]
pub struct RegisteredTool {
    pub tool: Tool,
    pub kind: ToolKind,
    /// Уровень доступа инструмента.
    pub access: AccessLevel,
}

/// Набор инструментов, доступных при заданных [`ServerOptions`].
#[derive(Debug, Clone)]
pub struct ToolRegistry {
    tools: Vec<RegisteredTool>,
    index: HashMap<String, usize>,
    /// Включённые наборы (slug).
    toolsets: Vec<String>,
    max_access: AccessLevel,
}

/// Работает ли инструмент операции с локальными файлами: сырое тело из файла или
/// сохранение двоичного ответа.
pub fn uses_local_files(op: &OperationDef) -> bool {
    op.response == ResponseKind::Binary
        || op
            .params
            .iter()
            .any(|param| param.value_type == ParamType::File)
}

impl ToolRegistry {
    /// Строит реестр. Ошибка — неизвестный набор инструментов или некорректная схема
    /// в сгенерированной таблице (последнее — ошибка генератора).
    pub fn new(options: &ServerOptions) -> Result<Self, String> {
        let selected = match &options.toolsets {
            Some(names) => Some(crate::toolsets::normalize_toolsets(names)?),
            None => None,
        };
        let mut registry = Self {
            tools: Vec::new(),
            index: HashMap::new(),
            toolsets: effective_toolsets(selected.as_deref()),
            max_access: options.max_access,
        };
        for op in operations() {
            if registry.operation_enabled(op) {
                let tool = operation_tool(op)?;
                registry.push(RegisteredTool {
                    tool,
                    kind: ToolKind::Operation(op),
                    access: op.access,
                })?;
            }
        }
        registry.push(RegisteredTool {
            tool: api_request_tool(options.max_access),
            kind: ToolKind::ApiRequest,
            access: options.max_access,
        })?;
        registry.push(RegisteredTool {
            tool: api_search_tool(),
            kind: ToolKind::ApiSearch,
            access: AccessLevel::Read,
        })?;
        Ok(registry)
    }

    fn operation_enabled(&self, op: &OperationDef) -> bool {
        self.max_access.allows(op.access)
            && self.toolset_enabled(op.toolset)
            && !uses_local_files(op)
    }

    /// Включён ли набор `slug`.
    pub fn toolset_enabled(&self, slug: &str) -> bool {
        self.toolsets.iter().any(|name| name == slug)
    }

    /// Включённые наборы (slug).
    pub fn enabled_toolsets(&self) -> &[String] {
        &self.toolsets
    }

    /// Максимальный уровень доступа сервера.
    pub fn max_access(&self) -> AccessLevel {
        self.max_access
    }

    fn push(&mut self, tool: RegisteredTool) -> Result<(), String> {
        let name = tool.tool.name.to_string();
        if self.index.contains_key(&name) {
            return Err(format!("duplicate tool name `{name}`"));
        }
        self.index.insert(name, self.tools.len());
        self.tools.push(tool);
        Ok(())
    }

    /// Зарегистрированные инструменты в порядке регистрации: операции по имени, затем
    /// встроенные.
    pub fn iter(&self) -> impl Iterator<Item = &RegisteredTool> {
        self.tools.iter()
    }

    /// Описания инструментов для `tools/list`.
    pub fn tools(&self) -> Vec<Tool> {
        self.tools.iter().map(|t| t.tool.clone()).collect()
    }

    pub fn len(&self) -> usize {
        self.tools.len()
    }

    pub fn is_empty(&self) -> bool {
        self.tools.is_empty()
    }

    pub fn get(&self, name: &str) -> Option<&RegisteredTool> {
        self.index.get(name).and_then(|&i| self.tools.get(i))
    }

    /// Почему известный инструмент не зарегистрирован; `None` — инструмент неизвестен или
    /// зарегистрирован.
    pub fn unavailable_reason(&self, name: &str) -> Option<String> {
        if self.get(name).is_some() {
            return None;
        }
        let op = wiki_api::spec::find(name)?;
        if uses_local_files(op) {
            return Some(format!(
                "tool `{name}` is not available on this server: it reads or writes a local \
                 file, and local files are not supported yet. Ask the user to upload or \
                 download the file in Wiki"
            ));
        }
        if !self.max_access.allows(op.access) {
            return Some(format!(
                "tool `{name}` is disabled: it {} data in Wiki and the server runs with {} \
                 access. Ask the user to restart the server with {} if this change is intended",
                access_verb(op.access),
                access_name(self.max_access),
                access_flag(op.access),
            ));
        }
        if !self.toolset_enabled(op.toolset) {
            return Some(format!(
                "tool `{name}` belongs to toolset `{}`, which is not enabled; ask the user to add \
                 it to --toolsets (enabled: {})",
                op.toolset,
                self.toolsets.join(", ")
            ));
        }
        None
    }
}

/// Описание MCP-инструмента для операции.
///
/// Схема — `input_schema` операции, описание — [`OperationDef::tool_description`]
/// (`summary`, `description`, ссылка на справочник) и уровень доступа.
pub fn operation_tool(op: &'static OperationDef) -> Result<Tool, String> {
    let schema: JsonObject = serde_json::from_str(op.input_schema)
        .map_err(|err| format!("{}: invalid input schema: {err}", op.tool_name))?;

    let mut description = op.tool_description();
    if !description.is_empty() {
        description.push_str("\n\n");
    }
    description.push_str("Access: ");
    description.push_str(match op.access {
        AccessLevel::Read => "read-only.",
        AccessLevel::Write => "write (creates or changes data).",
        AccessLevel::Destructive => {
            "destructive (deletes data, changes access rights or makes irreversible changes)."
        }
    });

    let summary = op.summary.trim();
    let mut tool = Tool::new(op.tool_name, description, Arc::new(schema));
    if !summary.is_empty() {
        tool.title = Some(summary.to_owned());
    }
    tool.annotations = Some(annotations(op));
    Ok(tool)
}

/// Аннотации по уровню доступа. `idempotentHint` имеет смысл только для изменяющих
/// инструментов: `PUT` и `DELETE` идемпотентны, `POST` и `PATCH` — нет (в Wiki `POST`
/// и создаёт, и меняет, и дописывает текст).
fn annotations(op: &OperationDef) -> ToolAnnotations {
    let summary = op.summary.trim();
    let base = if summary.is_empty() {
        ToolAnnotations::new()
    } else {
        ToolAnnotations::with_title(summary)
    }
    .open_world(true);
    let idempotent = matches!(op.method, HttpMethod::Put | HttpMethod::Delete);
    match op.access {
        AccessLevel::Read => base.read_only(true),
        AccessLevel::Write => base
            .read_only(false)
            .destructive(false)
            .idempotent(idempotent),
        AccessLevel::Destructive => base
            .read_only(false)
            .destructive(true)
            .idempotent(idempotent),
    }
}

fn access_verb(access: AccessLevel) -> &'static str {
    match access {
        AccessLevel::Read => "reads",
        AccessLevel::Write => "creates or changes",
        AccessLevel::Destructive => "deletes or irreversibly changes",
    }
}

/// Название уровня доступа для сообщений и инструкций.
pub fn access_name(access: AccessLevel) -> &'static str {
    match access {
        AccessLevel::Read => "read-only",
        AccessLevel::Write => "write",
        AccessLevel::Destructive => "destructive",
    }
}

/// Флаг сервера, который включает уровень доступа `access`.
pub fn access_flag(access: AccessLevel) -> &'static str {
    match access {
        AccessLevel::Read => "no extra flag",
        AccessLevel::Write => "--allow-write",
        AccessLevel::Destructive => "--allow-destructive",
    }
}

#[cfg(test)]
mod tests {
    use serde_json::Value;
    use wiki_api::spec::toolsets;

    use super::*;
    use crate::toolsets::default_toolsets;
    use crate::{API_REQUEST_TOOL, API_SEARCH_TOOL};

    fn options(max_access: AccessLevel, toolsets: Option<&[&str]>) -> ServerOptions {
        ServerOptions {
            max_access,
            toolsets: toolsets.map(|t| t.iter().map(|s| s.to_string()).collect()),
            ..ServerOptions::default()
        }
    }

    fn all() -> Option<&'static [&'static str]> {
        Some(&["all"])
    }

    /// Встроенные инструменты: `api_request` и `api_search`.
    const BUILTIN: usize = 2;

    /// Операции уровня и наборов, доступные этому реестру, и встроенные инструменты.
    fn expected(access: AccessLevel, toolsets: &[&str]) -> usize {
        operations()
            .iter()
            .filter(|op| {
                access.allows(op.access) && toolsets.contains(&op.toolset) && !uses_local_files(op)
            })
            .count()
            + BUILTIN
    }

    fn all_slugs() -> Vec<&'static str> {
        toolsets().iter().map(|t| t.slug).collect()
    }

    #[test]
    fn schemas_match_operations() {
        assert!(!operations().is_empty());
        for op in operations() {
            let tool = operation_tool(op).unwrap();
            assert_eq!(tool.name, op.tool_name);
            let expected: Value = serde_json::from_str(op.input_schema).unwrap();
            let actual = Value::Object((*tool.input_schema).clone());
            assert_eq!(actual, expected, "{}", op.tool_name);
            assert_eq!(actual["type"], "object", "{}", op.tool_name);
            assert_eq!(actual["additionalProperties"], false, "{}", op.tool_name);

            let description = tool.description.as_deref().unwrap();
            assert!(
                description.starts_with(&op.tool_description()),
                "{}",
                op.tool_name
            );
            assert!(description.contains("Access: "), "{}", op.tool_name);
            if let Some(url) = op.docs_url {
                assert!(description.contains(url), "{}", op.tool_name);
            }
            assert_eq!(
                tool.title.as_deref(),
                Some(op.summary.trim()),
                "{}",
                op.tool_name
            );
        }
    }

    #[test]
    fn annotations_follow_access_level() {
        for op in operations() {
            let tool = operation_tool(op).unwrap();
            let a = tool.annotations.as_ref().unwrap();
            assert_eq!(
                a.title.as_deref(),
                Some(op.summary.trim()),
                "{}",
                op.tool_name
            );
            assert_eq!(a.open_world_hint, Some(true));
            match op.access {
                AccessLevel::Read => {
                    assert_eq!(a.read_only_hint, Some(true), "{}", op.tool_name);
                    assert_eq!(a.destructive_hint, None, "{}", op.tool_name);
                }
                AccessLevel::Write | AccessLevel::Destructive => {
                    assert_eq!(a.read_only_hint, Some(false), "{}", op.tool_name);
                    assert_eq!(
                        a.destructive_hint,
                        Some(op.access == AccessLevel::Destructive),
                        "{}",
                        op.tool_name
                    );
                    assert_eq!(
                        a.idempotent_hint,
                        Some(matches!(op.method, HttpMethod::Put | HttpMethod::Delete)),
                        "{}",
                        op.tool_name
                    );
                }
            }
        }
    }

    #[test]
    fn access_filtering() {
        let slugs = all_slugs();
        let read = ToolRegistry::new(&options(AccessLevel::Read, all())).unwrap();
        assert_eq!(read.len(), expected(AccessLevel::Read, &slugs));
        assert!(read.iter().all(|t| t.access == AccessLevel::Read));
        assert!(read.get(API_REQUEST_TOOL).is_some());
        assert!(read.get(API_SEARCH_TOOL).is_some());
        assert!(read.get("get_page").is_some());
        assert!(read.get("search").is_some(), "чтение через POST");
        assert!(
            read.get("suggest_grid_column").is_some(),
            "чтение через POST"
        );
        assert!(read.get("create_page").is_none());
        assert!(read.get("delete_page").is_none());

        let write = ToolRegistry::new(&options(AccessLevel::Write, all())).unwrap();
        assert_eq!(write.len(), expected(AccessLevel::Write, &slugs));
        assert!(write.get("create_page").is_some());
        assert!(write.get("update_grid_cells").is_some());
        assert!(write.get("delete_page").is_none());
        // Изменение прав доступа — уровень удаления.
        assert!(write.get("create_page_access").is_none());

        let destructive = ToolRegistry::new(&options(AccessLevel::Destructive, all())).unwrap();
        assert_eq!(
            destructive.len(),
            expected(AccessLevel::Destructive, &slugs)
        );
        let delete = destructive.get("delete_page").unwrap();
        assert_eq!(delete.access, AccessLevel::Destructive);
        assert!(destructive.get("create_page_access").is_some());
        assert!(read.len() < write.len() && write.len() < destructive.len());
    }

    #[test]
    fn toolset_filtering() {
        let default = ToolRegistry::new(&options(AccessLevel::Destructive, None)).unwrap();
        assert_eq!(default.enabled_toolsets(), default_toolsets());
        assert_eq!(
            default.len(),
            expected(AccessLevel::Destructive, &default_toolsets())
        );
        // Наборы `access` и `extra` по умолчанию выключены.
        assert!(default.get("create_page_access").is_none());
        assert!(default.get("list_spaces").is_none());
        // Пустой список — тоже наборы по умолчанию.
        let empty = ToolRegistry::new(&options(AccessLevel::Destructive, Some(&[]))).unwrap();
        assert_eq!(empty.len(), default.len());

        let chosen =
            ToolRegistry::new(&options(AccessLevel::Read, Some(&["grids", " extra "]))).unwrap();
        assert!(!chosen.is_empty());
        assert!(chosen.iter().all(|t| match t.kind {
            ToolKind::Operation(op) => op.toolset == "grids" || op.toolset == "extra",
            ToolKind::ApiRequest | ToolKind::ApiSearch => true,
        }));
        // Встроенные инструменты не зависят от наборов.
        assert!(chosen.get(API_REQUEST_TOOL).is_some());
        assert!(chosen.get(API_SEARCH_TOOL).is_some());
        assert!(chosen.get("get_page").is_none());
        assert!(chosen.get("get_grid").is_some());
        assert!(chosen.get("list_spaces").is_some());

        let err = ToolRegistry::new(&options(AccessLevel::Read, Some(&["Таблицы"]))).unwrap_err();
        assert!(err.contains("unknown toolset `Таблицы`"), "{err}");
    }

    #[test]
    fn unavailable_reasons_name_the_flag() {
        let read = ToolRegistry::new(&options(AccessLevel::Read, None)).unwrap();
        let reason = read.unavailable_reason("create_page").unwrap();
        assert!(reason.contains("--allow-write"), "{reason}");
        let reason = read.unavailable_reason("delete_page").unwrap();
        assert!(reason.contains("--allow-destructive"), "{reason}");
        assert!(read.unavailable_reason("get_page").is_none());
        assert!(read.unavailable_reason("no_such_tool").is_none());

        let write = ToolRegistry::new(&options(AccessLevel::Write, None)).unwrap();
        let reason = write.unavailable_reason("delete_page").unwrap();
        assert!(reason.contains("--allow-destructive") && reason.contains("write access"));

        let destructive = ToolRegistry::new(&options(AccessLevel::Destructive, None)).unwrap();
        let reason = destructive
            .unavailable_reason("create_page_access")
            .unwrap();
        assert!(reason.contains("toolset `access`"), "{reason}");
        assert!(reason.contains("--toolsets"), "{reason}");
    }

    #[test]
    fn builtin_tools_follow_access_level() {
        for access in [
            AccessLevel::Read,
            AccessLevel::Write,
            AccessLevel::Destructive,
        ] {
            let registry = ToolRegistry::new(&options(access, None)).unwrap();
            let request = registry.get(API_REQUEST_TOOL).unwrap();
            assert_eq!(request.access, access);
            let a = request.tool.annotations.as_ref().unwrap();
            assert_eq!(a.read_only_hint, Some(access == AccessLevel::Read));
            let search = registry.get(API_SEARCH_TOOL).unwrap();
            assert_eq!(search.access, AccessLevel::Read);
        }
        // Имена встроенных инструментов не совпадают с операциями.
        for name in [API_REQUEST_TOOL, API_SEARCH_TOOL] {
            assert!(wiki_api::spec::find(name).is_none(), "{name}");
        }
    }

    #[test]
    fn file_tools_are_not_registered_yet() {
        let all = ToolRegistry::new(&options(AccessLevel::Destructive, all())).unwrap();
        let file_tools: Vec<&str> = operations()
            .iter()
            .filter(|op| uses_local_files(op))
            .map(|op| op.tool_name)
            .collect();
        for name in [
            "upload_file_part",
            "download_attachment",
            "download_attachment_by_url",
            "download_attachment_preview",
        ] {
            assert!(file_tools.contains(&name), "{name}");
        }
        for name in &file_tools {
            assert!(all.get(name).is_none(), "{name}");
            let reason = all.unavailable_reason(name).unwrap();
            assert!(reason.contains("local file"), "{reason}");
        }
    }
}
