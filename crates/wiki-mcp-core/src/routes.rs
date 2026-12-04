//! Сопоставление произвольного запроса (`api_request`) с операциями спецификации.
//!
//! Уровень доступа `api_request` определяется не только HTTP-методом: если запрос совпадает
//! с известной операцией, действует её уровень `x-access-level`. В Wiki API `POST` означает
//! и чтение (`POST /v1/search`, проверка slug столбца `POST /v1/grids/{idx}/columns/suggest`),
//! и правку, а изменение прав доступа к странице через `POST` — уровень удаления.
//!
//! Правила сопоставления:
//!
//! - метод запроса должен совпадать с методом операции;
//! - сравнивается шаблон [`OperationDef::path`]; один завершающий `/` в пути запроса
//!   игнорируется;
//! - число сегментов совпадает; литеральный сегмент шаблона сравнивается без учёта регистра;
//! - `{param}` совпадает с одним непустым сегментом; литеральные префикс и суффикс вокруг
//!   параметра обязательны, а значение между ними не может быть пустым;
//! - сегмент запроса сравнивается и в исходном, и в percent-раскодированном виде
//!   (до нескольких раундов), чтобы `se%61rch` не обходил совпадение с `search`.
//!
//! Если совпало несколько операций (например, `/v1/pages/descendants` подходит и под
//! `/v1/pages/descendants`, и под `/v1/pages/{idx}`), требуется максимальный уровень доступа
//! среди них: решение не зависит от того, как маршрутизирует запрос сервер Wiki. Если не
//! совпало ничего — уровень по методу ([`default_access`]).
//!
//! Серверы API могут привести путь к другому виду до маршрутизации: Java-серверы отрезают
//! параметры сегмента после `;`, некоторые раскодируют `%2F` в `/`, обрезают пробелы и точки
//! в конце сегмента или отбрасывают расширение (`permissions.json`). Поэтому:
//!
//! - путь сопоставляется ещё и в нормализованном виде ([`normalized_aliases`]): сегменты
//!   полностью раскодированы и разделены по раскодированным `/`, без хвоста после `;`, без
//!   пробелов и точек по краям, в нижнем регистре и без расширения (`.json`); совпадения
//!   нормализованного пути добавляются к совпадениям исходного, и требуется максимальный
//!   уровень среди всех;
//! - путь, который не совпал ни с одной операцией, но в раскодированном виде содержит `/`,
//!   `\`, `%`, `;` или пробельный символ либо сегмент которого кончается на `.` или пробел,
//!   отклоняется ([`UnclearPath`]): уровень такого запроса по методу ненадёжен.

use std::borrow::Cow;

use percent_encoding::percent_decode_str;
use wiki_api::spec::{AccessLevel, HttpMethod, OperationDef, operations};

/// Сколько раундов percent-раскодирования проверять (как в `validate_relative_path`).
const MAX_DECODE_ROUNDS: usize = 3;

/// Операция, с которой совпал запрос.
#[derive(Debug, Clone, Copy)]
pub struct RouteMatch {
    pub op: &'static OperationDef,
    /// Число литеральных символов шаблона, совпавших с запросом: чем больше, тем точнее.
    pub specificity: usize,
}

/// Уровень доступа запроса к пути, которого нет в спецификации: `GET` — чтение, `DELETE` —
/// удаление, остальные методы — запись.
pub fn default_access(method: HttpMethod) -> AccessLevel {
    match method {
        HttpMethod::Get => AccessLevel::Read,
        HttpMethod::Delete => AccessLevel::Destructive,
        HttpMethod::Post | HttpMethod::Put | HttpMethod::Patch => AccessLevel::Write,
    }
}

/// Все операции с методом `method`, шаблон которых совпадает с `path` или с его
/// нормализованным видом ([`normalized_aliases`]).
///
/// Порядок: сначала совпадения исходного пути, самые точные первыми (больше литеральных
/// символов), затем по имени; за ними — операции, которые совпали только с нормализованным
/// видом, в том же порядке.
pub fn match_operations(method: HttpMethod, path: &str) -> Vec<RouteMatch> {
    let mut matches = path_matches(method, path);
    for alias in normalized_aliases(path) {
        for found in path_matches(method, &alias) {
            if !matches.iter().any(|known| std::ptr::eq(known.op, found.op)) {
                matches.push(found);
            }
        }
    }
    matches
}

/// Операции с методом `method`, шаблон которых совпадает с `path` как есть.
fn path_matches(method: HttpMethod, path: &str) -> Vec<RouteMatch> {
    let segments = request_segments(path);
    let mut matches: Vec<RouteMatch> = operations()
        .iter()
        .filter(|op| op.method == method)
        .filter_map(|op| {
            template_specificity(op.path, &segments)
                .map(|specificity| RouteMatch { op, specificity })
        })
        .collect();
    matches.sort_by(|a, b| {
        b.specificity
            .cmp(&a.specificity)
            .then_with(|| a.op.tool_name.cmp(b.op.tool_name))
    });
    matches
}

/// Решение о доступе для запроса `api_request`.
#[derive(Debug, Clone)]
pub struct AccessDecision {
    /// Требуемый уровень доступа.
    pub required: AccessLevel,
    /// Совпавшие операции, самые точные первыми; пусто — уровень взят по методу.
    pub matches: Vec<RouteMatch>,
}

impl AccessDecision {
    /// Самая точная совпавшая операция.
    pub fn operation(&self) -> Option<&'static OperationDef> {
        self.matches.first().map(|m| m.op)
    }

    /// Совпала ли операция с именем инструмента `tool_name`.
    pub fn matches_tool(&self, tool_name: &str) -> bool {
        self.matches.iter().any(|m| m.op.tool_name == tool_name)
    }

    /// Операция, на которой требуемый уровень достигается (самая точная из таких).
    pub fn strictest(&self) -> Option<&'static OperationDef> {
        self.matches
            .iter()
            .find(|m| m.op.access == self.required)
            .map(|m| m.op)
    }
}

/// Путь `api_request`, уровень которого нельзя определить: он не совпал ни с одной операцией,
/// а сервер API может привести его сегмент к пути известной операции.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnclearPath {
    /// Сегмент пути в том виде, в каком он пришёл в запросе.
    pub segment: String,
}

/// Какой уровень доступа нужен запросу `method path`.
///
/// Ошибка — путь не совпал ни с одной операцией и содержит сегмент, который сервер API может
/// нормализовать ([`UnclearPath`]); такой запрос не отправляется ни при каком методе.
pub fn required_access(method: HttpMethod, path: &str) -> Result<AccessDecision, UnclearPath> {
    let matches = match_operations(method, path);
    if matches.is_empty()
        && let Some(segment) = request_segments(path)
            .into_iter()
            .find(|segment| segment_is_unclear(segment))
    {
        return Err(UnclearPath {
            segment: segment.to_owned(),
        });
    }
    let required = matches
        .iter()
        .map(|m| m.op.access)
        .max()
        .unwrap_or_else(|| default_access(method));
    Ok(AccessDecision { required, matches })
}

/// Может ли сервер API привести сегмент к другому виду: раскодированный сегмент содержит
/// `/`, `\`, `%`, `;` или пробельный символ, либо сегмент кончается на `.` или пробел.
fn segment_is_unclear(segment: &str) -> bool {
    let variants = decoded_variants(segment);
    variants.iter().any(|value| value.ends_with(['.', ' ']))
        || variants.iter().skip(1).any(|value| {
            value.contains(['/', '\\', '%', ';']) || value.chars().any(char::is_whitespace)
        })
}

/// Нормализованные варианты пути, отличные от исходного (см. описание модуля).
///
/// Каждый сегмент полностью раскодирован (до [`MAX_DECODE_ROUNDS`] раундов) и разделён
/// по раскодированным `/` и `\` (сервер, который раскодирует `%2F` до маршрутизации, увидит
/// там несколько сегментов); каждая часть обрезана по первой `;`, без пробельных символов
/// по краям и точек в конце, в нижнем регистре (Unicode), пустые части отброшены. Второй вариант — ещё и сегменты без
/// расширения (`.json`): так маршрутизирует суффиксы старый Spring.
fn normalized_aliases(path: &str) -> Vec<String> {
    let mut segments = Vec::new();
    for segment in request_segments(path) {
        let variants = decoded_variants(segment);
        // Пустой сегмент (`//`) отклоняет проверка пути; вариантов для него не строим.
        let Some(decoded) = variants.last().filter(|_| !segment.is_empty()) else {
            return Vec::new();
        };
        for part in decoded.split(['/', '\\']) {
            let head = part.split(';').next().unwrap_or_default();
            let canonical = head.trim().trim_end_matches('.').trim_end();
            if !canonical.is_empty() {
                // Полное приведение регистра Unicode: знак кельвина `K` (U+212A) даёт `k`.
                segments.push(canonical.to_lowercase());
            }
        }
    }
    let mut aliases = Vec::new();
    let mut push = |segments: &[String]| {
        let alias = format!("/{}", segments.join("/"));
        if !alias.eq_ignore_ascii_case(path) && !aliases.contains(&alias) {
            aliases.push(alias);
        }
    };
    if segments.is_empty() {
        return aliases;
    }
    push(&segments);
    let stems: Vec<String> = segments
        .iter()
        .map(|segment| without_extension(segment).to_owned())
        .collect();
    push(&stems);
    aliases
}

/// Сегмент без расширения: `permissions.json` → `permissions`. Расширение — латинские
/// буквы и цифры после последней точки; сегмент без него не меняется.
fn without_extension(segment: &str) -> &str {
    match segment.rsplit_once('.') {
        Some((stem, extension))
            if !stem.is_empty()
                && !extension.is_empty()
                && extension.chars().all(|c| c.is_ascii_alphanumeric()) =>
        {
            stem
        }
        _ => segment,
    }
}

/// Сегменты пути без ведущего и одного завершающего `/`.
fn request_segments(path: &str) -> Vec<&str> {
    let trimmed = path.strip_prefix('/').unwrap_or(path);
    let trimmed = trimmed.strip_suffix('/').unwrap_or(trimmed);
    if trimmed.is_empty() {
        return Vec::new();
    }
    trimmed.split('/').collect()
}

/// Точность совпадения шаблона с сегментами запроса; `None` — не совпадает.
fn template_specificity(template: &str, segments: &[&str]) -> Option<usize> {
    let template_segments = request_segments(template);
    if template_segments.len() != segments.len() || segments.is_empty() {
        return None;
    }
    template_segments
        .iter()
        .zip(segments)
        .map(|(pattern, segment)| segment_specificity(pattern, segment))
        .sum()
}

/// Совпадение одного сегмента шаблона: литерал или `префикс{param}суффикс`.
fn segment_specificity(pattern: &str, segment: &str) -> Option<usize> {
    if segment.is_empty() {
        return None;
    }
    let variants = decoded_variants(segment);
    let Some((prefix, rest)) = pattern.split_once('{') else {
        return variants
            .iter()
            .any(|value| value.eq_ignore_ascii_case(pattern))
            .then_some(pattern.len());
    };
    // В шаблонах спецификации не больше одного параметра на сегмент (проверяется тестом).
    let suffix = rest.split_once('}').map_or("", |(_, suffix)| suffix);
    variants
        .iter()
        .any(|value| {
            value.len() > prefix.len() + suffix.len()
                && starts_with_ignore_case(value, prefix)
                && ends_with_ignore_case(value, suffix)
        })
        .then_some(prefix.len() + suffix.len())
}

/// Исходный сегмент и его percent-раскодированные варианты.
fn decoded_variants(segment: &str) -> Vec<Cow<'_, str>> {
    let mut variants = vec![Cow::Borrowed(segment)];
    for _ in 0..MAX_DECODE_ROUNDS {
        let Some(last) = variants.last() else { break };
        let decoded = percent_decode_str(last).decode_utf8_lossy().into_owned();
        if decoded == **last {
            break;
        }
        variants.push(Cow::Owned(decoded));
    }
    variants
}

fn starts_with_ignore_case(value: &str, prefix: &str) -> bool {
    value
        .get(..prefix.len())
        .is_some_and(|head| head.eq_ignore_ascii_case(prefix))
}

fn ends_with_ignore_case(value: &str, suffix: &str) -> bool {
    value
        .len()
        .checked_sub(suffix.len())
        .and_then(|start| value.get(start..))
        .is_some_and(|tail| tail.eq_ignore_ascii_case(suffix))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Решение для пути, который должен проходить проверку нормализации.
    fn decide(method: HttpMethod, path: &str) -> AccessDecision {
        required_access(method, path).unwrap()
    }

    fn names(method: HttpMethod, path: &str) -> Vec<&'static str> {
        match_operations(method, path)
            .iter()
            .map(|m| m.op.tool_name)
            .collect()
    }

    fn first(method: HttpMethod, path: &str) -> Option<&'static str> {
        decide(method, path).operation().map(|op| op.tool_name)
    }

    fn access(method: HttpMethod, path: &str) -> AccessLevel {
        decide(method, path).required
    }

    /// Шаблон операции с подставленными значениями параметров.
    fn concrete(template: &str) -> String {
        let mut out = String::new();
        let mut rest = template;
        while let Some((head, tail)) = rest.split_once('{') {
            out.push_str(head);
            out.push_str("X1");
            rest = tail.split_once('}').map_or("", |(_, after)| after);
        }
        out.push_str(rest);
        out
    }

    #[test]
    fn templates_have_one_param_per_segment_and_a_version() {
        for op in operations() {
            let segments = request_segments(op.path);
            assert!(
                wiki_api::path::API_VERSIONS.contains(&segments[0]),
                "{}: {}",
                op.tool_name,
                op.path
            );
            for segment in segments {
                assert!(
                    segment.matches('{').count() <= 1,
                    "{}: {}",
                    op.tool_name,
                    op.path
                );
            }
        }
    }

    #[test]
    fn every_operation_matches_its_own_template() {
        for op in operations() {
            let path = concrete(op.path);
            let decision = decide(op.method, &path);
            assert!(
                decision.matches_tool(op.tool_name),
                "{} не совпала с {path}",
                op.tool_name
            );
            assert!(decision.required >= op.access, "{}", op.tool_name);
        }
    }

    #[test]
    fn read_only_posts_stay_read_only() {
        // Поиск и проверка slug столбца через POST не должны совпадать с изменяющими
        // операциями: иначе в режиме чтения `api_request` отказал бы в них.
        let read_posts: Vec<_> = operations()
            .iter()
            .filter(|op| op.method == HttpMethod::Post && op.access == AccessLevel::Read)
            .collect();
        let names_of: Vec<&str> = read_posts.iter().map(|op| op.tool_name).collect();
        assert!(names_of.contains(&"search"), "{names_of:?}");
        assert!(names_of.contains(&"suggest_grid_column"), "{names_of:?}");
        for op in read_posts {
            let path = concrete(op.path);
            assert_eq!(
                access(HttpMethod::Post, &path),
                AccessLevel::Read,
                "{}: {path} {:?}",
                op.tool_name,
                names(HttpMethod::Post, &path)
            );
        }
    }

    #[test]
    fn literal_segments_win_over_parameters() {
        assert_eq!(first(HttpMethod::Post, "/v1/search"), Some("search"));
        assert_eq!(
            first(HttpMethod::Get, "/v1/pages/descendants"),
            Some("list_page_descendants")
        );
        assert_eq!(
            first(HttpMethod::Get, "/v1/pages/42"),
            Some("get_page_by_id")
        );
        assert_eq!(first(HttpMethod::Post, "/v1/pages/move"), Some("move_page"));
        assert_eq!(
            first(HttpMethod::Post, "/v1/grids/abc/rows/move"),
            Some("move_grid_rows")
        );
        assert_eq!(
            first(HttpMethod::Get, "/v1/pages/42/attachments/7/download"),
            Some("download_attachment")
        );
    }

    #[test]
    fn unknown_paths_and_methods() {
        assert!(names(HttpMethod::Get, "/v1/no/such/endpoint").is_empty());
        assert!(names(HttpMethod::Get, "/").is_empty());
        assert!(names(HttpMethod::Get, "").is_empty());
        // Путь операции, но другой метод: совпадения нет.
        assert!(names(HttpMethod::Put, "/v1/search").is_empty());
        // Другая версия API — не та операция.
        assert!(names(HttpMethod::Post, "/v2/search").is_empty());
    }

    #[test]
    fn trailing_slash_case_and_encoding() {
        assert_eq!(first(HttpMethod::Post, "/v1/search/"), Some("search"));
        assert_eq!(first(HttpMethod::Post, "/V1/Search"), Some("search"));
        assert_eq!(first(HttpMethod::Post, "/v1/se%61rch"), Some("search"));
        assert_eq!(first(HttpMethod::Post, "/v1/se%2561rch"), Some("search"));
        assert_eq!(
            first(HttpMethod::Delete, "/v1/pages/4%2532"),
            Some("delete_page")
        );
        // Только один завершающий `/`.
        assert_eq!(first(HttpMethod::Get, "/v1/users/me//"), None);
        assert_eq!(
            first(HttpMethod::Get, "/v1/users/me/"),
            Some("get_current_user")
        );
    }

    #[test]
    fn normalized_paths_keep_the_level_of_the_operation() {
        // Сервер API может отрезать `;`-хвост, раскодировать `%2F`, обрезать пробелы и точки
        // или расширение: уровень берётся и у операции нормализованного пути.
        for path in [
            "/v1/pages/1/access%20",
            "/v1/pages/1/access%2E",
            "/v1/pages/1/access.json",
            "/v1/pages/1.json/access",
            "/v1/pages/1/access/2.json",
            "/v1/pages/1%2Faccess",
            "/v1/pages/1%252Faccess",
            "/v1/pages/1%5Caccess",
            "/v1/pages/1%2F%20access%3Bx",
        ] {
            match required_access(HttpMethod::Post, path) {
                Ok(decision) => assert_eq!(
                    decision.required,
                    AccessLevel::Destructive,
                    "{path}: {:?}",
                    names(HttpMethod::Post, path)
                ),
                Err(unclear) => panic!("{path}: {unclear:?}"),
            }
        }
        assert_eq!(
            normalized_aliases("/v1/pages/1/access%3Bx%20.json"),
            vec!["/v1/pages/1/access".to_owned()]
        );
        assert!(normalized_aliases("/v1/pages/1/access").is_empty());
    }

    #[test]
    fn unclear_paths_without_operation_are_rejected() {
        for method in [HttpMethod::Get, HttpMethod::Post, HttpMethod::Delete] {
            for (path, segment) in [
                ("/v1/no/such%2Fthing", "such%2Fthing"),
                ("/v1/no/such%5Cthing", "such%5Cthing"),
                ("/v1/no/such%253Bthing", "such%253Bthing"),
                ("/v1/no/such%2525", "such%2525"),
                ("/v1/no/such%20", "such%20"),
                ("/v1/no/such%09x", "such%09x"),
                ("/v1/no/such.", "such."),
            ] {
                assert_eq!(
                    required_access(method, path).map(|decision| decision.required),
                    Err(UnclearPath {
                        segment: segment.to_owned()
                    }),
                    "{method:?} {path}"
                );
            }
        }
        // Обычный неизвестный путь оценивается по методу.
        assert!(required_access(HttpMethod::Post, "/v1/no/such.thing").is_ok());
        assert!(required_access(HttpMethod::Get, "/v1/no/such%41").is_ok());
    }

    #[test]
    fn access_comes_from_operation_then_method() {
        assert_eq!(access(HttpMethod::Post, "/v1/pages"), AccessLevel::Write);
        assert_eq!(access(HttpMethod::Post, "/v1/search"), AccessLevel::Read);
        assert_eq!(
            access(HttpMethod::Post, "/v1/grids/abc/columns/suggest"),
            AccessLevel::Read
        );
        assert_eq!(
            access(HttpMethod::Delete, "/v1/pages/42"),
            AccessLevel::Destructive
        );
        // Права доступа меняются через POST, но это уровень удаления.
        assert_eq!(
            access(HttpMethod::Post, "/v1/pages/42/access/7"),
            AccessLevel::Destructive
        );
        assert_eq!(
            access(HttpMethod::Post, "/v1/pages/42/append-content"),
            AccessLevel::Write
        );
        // Неизвестные пути — по методу.
        for (method, expected) in [
            (HttpMethod::Get, AccessLevel::Read),
            (HttpMethod::Post, AccessLevel::Write),
            (HttpMethod::Put, AccessLevel::Write),
            (HttpMethod::Patch, AccessLevel::Write),
            (HttpMethod::Delete, AccessLevel::Destructive),
        ] {
            assert_eq!(access(method, "/v1/unknown/thing"), expected, "{method:?}");
            assert_eq!(default_access(method), expected);
        }
    }

    #[test]
    fn ambiguous_paths_need_the_strictest_level() {
        // `/v1/pages/{idx}` и литеральные пути на том же месте: решает максимальный уровень.
        let decision = decide(HttpMethod::Post, "/v1/pages/move");
        assert!(decision.matches_tool("move_page"));
        assert!(decision.matches_tool("update_page"));
        assert_eq!(decision.required, AccessLevel::Write);

        let decision = decide(HttpMethod::Delete, "/v1/pages/42");
        assert_eq!(
            decision.strictest().map(|op| op.tool_name),
            Some("delete_page")
        );
        assert!(decide(HttpMethod::Get, "/v1/unknown").strictest().is_none());
    }
}
