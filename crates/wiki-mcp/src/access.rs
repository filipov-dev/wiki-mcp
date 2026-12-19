//! Группы прав агентов: содержимое группы — уровень доступа и наборы инструментов,
//! действует для агента как объединение по всем его группам, но в рамках одобренных прав
//! профиля (группа не может расширить то, что владелец одобрил профилю).
//!
//! Содержимое группы — одобренное значение `wiki-mcp.group/<имя>` (mcp-kit,
//! [`mcp_kit::access::groups`]); реестр имён — `groups.toml`. Связки `{agent, groups}` —
//! `wiki-mcp.agents` ([`mcp_kit::access::bindings`]); агент без связок получает ворота
//! `access_status` ([`mcp_kit::access::gate`], unix; на Windows опознания нет и ворота
//! не ставятся — действуют права профиля, как раньше).

use std::collections::BTreeSet;

use anyhow::{Context, anyhow};
use mcp_kit::access::groups::policy_store;
use serde::{Deserialize, Serialize};
use wiki_api::AccessLevel;

use crate::clients::EXE_STEM;

/// Права, которые группа выдаёт агенту: уровень доступа, включённые наборы
/// инструментов и исключённые пути файлов.
///
/// Тулсеты хранятся уже нормализованными (без `all`), [`GroupRights::all_toolsets`] —
/// явное «все наборы»: иначе сохранённая группа молча расползалась бы при добавлении
/// новых наборов в сервер. Пути — абсолютные; у агента скрыты пути, исключённые
/// хотя бы одной его группой, из уже одобренных путей профиля.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct GroupRights {
    /// Уровень доступа: `read`, `write` или `destructive` ([`AccessLevel::as_str`]).
    pub level: String,
    /// Все наборы инструментов, а не только перечисленные.
    #[serde(default)]
    pub all_toolsets: bool,
    /// Имена наборов (slug); пусто и без `all_toolsets` — поиск и API по требованию.
    #[serde(default)]
    pub toolsets: Vec<String>,
    /// Исключённые пути файлов (абсолютные): сужают `allow_path` профиля для агента.
    #[serde(default)]
    pub exclude_paths: Vec<String>,
}

impl GroupRights {
    /// Минимальные права: чтение и никакие наборы заранее (агент включает нужные сам,
    /// если в профиле разрешены наборы по требованию).
    pub fn minimal() -> Self {
        Self {
            level: AccessLevel::Read.as_str().to_owned(),
            all_toolsets: false,
            toolsets: Vec::new(),
            exclude_paths: Vec::new(),
        }
    }

    /// Уровень доступа группы; неизвестное имя — чтение (минимум).
    pub fn level(&self) -> AccessLevel {
        match self.level.as_str() {
            "write" => AccessLevel::Write,
            "destructive" => AccessLevel::Destructive,
            _ => AccessLevel::Read,
        }
    }

    /// Объединяет права групп: уровень — максимум, наборы и исключённые пути —
    /// объединение (путь скрыт, если его исключает любая группа агента). Неизвестные
    /// имена наборов и уровней не останавливают сервер: минимум с предупреждением.
    fn union(this: Option<Self>, other: Option<Self>) -> Self {
        match (this, other) {
            (Some(a), Some(b)) => {
                let wider = if a.level() >= b.level() { &a } else { &b };
                let mut toolsets: BTreeSet<String> = a.toolsets.iter().cloned().collect();
                toolsets.extend(b.toolsets.iter().cloned());
                let mut exclude_paths: BTreeSet<String> = a.exclude_paths.iter().cloned().collect();
                exclude_paths.extend(b.exclude_paths.iter().cloned());
                Self {
                    level: wider.level.to_owned(),
                    all_toolsets: a.all_toolsets || b.all_toolsets,
                    toolsets: toolsets.into_iter().collect(),
                    exclude_paths: exclude_paths.into_iter().collect(),
                }
            }
            (Some(a), None) | (None, Some(a)) => a,
            (None, None) => Self::minimal(),
        }
    }
}

/// Хранилище содержимого групп (`wiki-mcp.group`).
fn store() -> anyhow::Result<mcp_kit::approval::policy::KeyringPolicyStore> {
    policy_store(EXE_STEM)
}

/// Содержимое группы из хранилища; `None` — правил группы нет (группа пустая).
pub fn load_rights(name: &str) -> anyhow::Result<Option<GroupRights>> {
    let store = store()?;
    load_rights_with(&store, name)
}

/// [`load_rights`] из явного хранилища: для TUI с подменным хранилищем в тестах.
pub fn load_rights_with(
    store: &dyn mcp_kit::approval::policy::PolicyStore,
    name: &str,
) -> anyhow::Result<Option<GroupRights>> {
    let raw = store.load(name).map_err(|err| {
        anyhow!("cannot read the approved rights of group `{name}` from the system keychain: {err}")
    })?;
    let Some(raw) = raw else {
        return Ok(None);
    };
    serde_json::from_str(&raw)
        .map(Some)
        .with_context(|| format!("the approved rights of group `{name}` cannot be parsed"))
}

/// Реестр групп (`groups.toml`) в каталоге конфигурации.
pub fn group_registry() -> anyhow::Result<mcp_kit::access::groups::GroupRegistry> {
    Ok(mcp_kit::access::groups::GroupRegistry::in_dir(
        crate::profiles::config_dir()?,
    ))
}

/// Объединённые права групп `names` и предупреждения (пустая группа, неизвестные имена
/// наборов). Группа без содержимого ничего не добавляет — минимум, не ошибка.
pub fn effective(names: &[String]) -> anyhow::Result<(GroupRights, Vec<String>)> {
    let mut rights = GroupRights::minimal();
    let mut warnings = Vec::new();
    for name in names {
        match load_rights(name) {
            Ok(Some(group)) => {
                let unknown: Vec<&String> = group
                    .toolsets
                    .iter()
                    .filter(|toolset| !known_toolset(toolset))
                    .collect();
                if !unknown.is_empty() {
                    let list = unknown
                        .into_iter()
                        .map(String::as_str)
                        .collect::<Vec<_>>()
                        .join(", ");
                    warnings.push(format!(
                        "the group `{name}` lists unknown toolsets ({list}); they are ignored"
                    ));
                }
                rights = GroupRights::union(Some(rights), Some(group));
            }
            Ok(None) => warnings.push(format!(
                "the group `{name}` has no approved rights; it grants nothing until you save \
                 them in `wiki-mcp ui`"
            )),
            Err(err) => warnings.push(format!("{err:#}")),
        }
    }
    Ok((rights, warnings))
}

/// Есть ли такой набор инструментов (для проверки содержимого группы): пустое имя
/// `normalize_toolsets` просто пропускает, для группы оно неизвестное.
fn known_toolset(name: &str) -> bool {
    !name.trim().is_empty() && wiki_mcp_core::normalize_toolsets(&[name]).is_ok()
}

/// Реестр агентов в каталоге конфигурации.
pub fn agent_registry() -> anyhow::Result<mcp_kit::access::registry::AgentRegistry> {
    Ok(mcp_kit::access::registry::AgentRegistry::in_dir(
        crate::profiles::config_dir()?,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rights(level: &str, toolsets: &[&str]) -> GroupRights {
        GroupRights {
            level: level.to_owned(),
            all_toolsets: false,
            toolsets: toolsets.iter().map(|name| (*name).to_owned()).collect(),
            exclude_paths: Vec::new(),
        }
    }

    #[test]
    fn union_takes_max_level_and_all_toolsets() {
        let a = rights("read", &["pages"]);
        let b = rights("write", &["grids", "pages"]);
        let merged = GroupRights::union(Some(a), Some(b));
        assert_eq!(merged.level, "write");
        assert_eq!(merged.toolsets, ["grids", "pages"]);
        // «Все наборы» у любой группы — у объединения тоже.
        let mut all = rights("read", &[]);
        all.all_toolsets = true;
        assert!(GroupRights::union(Some(merged), Some(all)).all_toolsets);
        // Ни одной группы — минимум.
        assert_eq!(
            GroupRights::union(None, None),
            GroupRights {
                level: "read".into(),
                all_toolsets: false,
                toolsets: Vec::new(),
                exclude_paths: Vec::new(),
            }
        );
    }

    #[test]
    fn union_collects_exclusions_from_any_group() {
        let mut a = rights("destructive", &["pages"]);
        a.exclude_paths = vec!["/home/user/secret".into()];
        let mut b = rights("write", &["grids"]);
        b.exclude_paths = vec!["/home/user/private".into()];
        let merged = GroupRights::union(Some(a), Some(b));
        // Путь скрыт, если его исключает любая группа агента.
        assert_eq!(
            merged.exclude_paths,
            ["/home/user/private", "/home/user/secret"]
        );
        // Минимум ничего не исключает и не отменяет чужих исключений.
        assert_eq!(
            GroupRights::union(Some(merged), Some(GroupRights::minimal())).exclude_paths,
            ["/home/user/private", "/home/user/secret"]
        );
    }

    #[test]
    fn unknown_level_falls_back_to_read() {
        assert_eq!(rights("banana", &[]).level(), AccessLevel::Read);
        assert_eq!(rights("destructive", &[]).level(), AccessLevel::Destructive);
    }

    #[test]
    fn known_toolset_checks_names() {
        assert!(known_toolset("pages"));
        assert!(!known_toolset("banana"));
        assert!(!known_toolset(""));
    }
}
