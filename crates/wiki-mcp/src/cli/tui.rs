//! `wiki-mcp ui` — TUI профилей ([`mcp_kit::tui`]): профили и их настройки, права и
//! одобрение на macOS, регистрации в Claude Code и Codex, пользователь токена в Wiki и
//! инструменты с вызовом.
//!
//! Настройки сервера через stdio меняются только здесь. В этом модуле — сервисная часть
//! ([`WikiAdapter`]): чтение и запись `profiles.toml`, проверка настроек как при запуске
//! ([`local_options`]), состояние токена (без самого токена), организация и источник
//! IAM-токенов, пользователь токена по `GET /v1/users/me`, сборка сервера и повторная
//! регистрация. Сервер для инструментов собирается так же, как `serve` через stdio, с
//! наборами [`ProfileConfig::console_toolsets`].

use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::anyhow;
use clap::Args;
use mcp_kit::access::bindings::{self, Binding};
use mcp_kit::access::groups::{self, GroupRegistry};
use mcp_kit::access::registry::AgentRegistry;
use mcp_kit::approval::policy::PolicyStore;
use mcp_kit::approval::{self, ApprovalStore, Presence};
use mcp_kit::call::Session;
use mcp_kit::exe::registration_path;
use mcp_kit::registrations::{self, Registration, ServerIdentity};
use mcp_kit::removed;
use mcp_kit::settings::{ProfileConfig, SettingsSpec, ToolsetChoice};
use mcp_kit::tui::{self, Field, GroupRow, GroupTab, ProfileView, ServiceAdapter};
use rmcp::model::{CallToolResult, ContentBlock, JsonObject, Tool};
use serde_json::{Value, json};
use wiki_api::auth::{
    AuthError, KEYRING_SERVICE, KeyringStore, TokenStore, service_account_key_account,
};
use wiki_mcp_core::{available_toolsets, normalize_toolsets};

use crate::cli::serve::{Setup, local_options};
use crate::clients::claude::{self, SystemRunner};
use crate::clients::{EXE_STEM, IDENTITY, Scope, ServerSpec, codex};
use crate::profiles::{IamSourceKind, ProfileRepo, ProfileSettings};
use crate::ui::CaptureUi;
use crate::verify::{ME_PATH, current_user};

const UI_HELP: &str = "\
Tabs of the selected profile:
  1 Profile   the account, the state of the token (never the token), the access and whether
              it is approved
  2 Settings  access, directories for local files, toolsets, custom tools files, request
              timeout, response limit and logs of the server
  3 Groups    named groups of agent rights: the access level, the toolsets and the
              excluded file paths each group grants
  4 Agents    the MCP clients that connected to the profile and the groups they may use;
              binding changes reach the running server without a restart.
              Registrations in Claude Code and Codex are shown below and can be repaired
  5 Account   the organization, the source of the token and the user of the token in Wiki
  6 Tools     the tools the profile gives the agent

Settings: the right arrow moves to the rows, Enter or Space changes a row, x removes or resets \
it, r, w and d set the access level, a adds a directory, t adds a custom tools file, * turns on \
all toolsets and 0 the default ones, u undoes the changes, s saves them. The settings take \
effect after the MCP client restarts. On macOS, saving more access than was approved asks for \
Touch ID or the macOS password; access that is not approved does not take effect.

Groups: [ and ] switch the selected group, Enter cycles the level or opens the toolsets for \
editing, n creates a group, D deletes it and s saves its contents. Agents bound to a group \
use its rights (the rights of all their groups are combined and are capped by the approved \
access of the profile); an empty or unsaved group grants nothing.

Agents: Enter or Space opens the group checkboxes of the selected agent, Space toggles a \
group, s saves (new agents ask for Touch ID or your password on macOS), x removes the entry \
from the list, g reloads it. The change takes effect when the MCP client restarts. [ and ] \
select a registration in the block below and f registers it again as \
`wiki-mcp serve --profile <profile>`.

The HTTP server is not shown here: its settings are in the file of `serve --http-config`.";

#[derive(Debug, Clone, Args)]
#[command(after_help = UI_HELP)]
pub struct UiArgs {}

pub async fn run(_args: UiArgs) -> anyhow::Result<()> {
    let approvals = approval::platform_store(EXE_STEM);
    let adapter = WikiAdapter {
        repo: ProfileRepo::open_default()?,
        tokens: &KeyringStore,
        approvals: approvals.as_deref(),
        exe: registration_path()
            .map_err(|err| anyhow!("cannot determine the path of wiki-mcp: {err}"))?,
        codex_home: codex::default_codex_home().ok(),
    };
    tui::run(&adapter).await.map_err(|err| anyhow!(err))
}

/// Сервисная часть TUI для Yandex Wiki.
pub struct WikiAdapter<'a> {
    pub repo: ProfileRepo,
    pub tokens: &'a dyn TokenStore,
    /// Одобренные права (macOS) для сервера инструментов; `None` — платформа без одобрения.
    pub approvals: Option<&'a dyn ApprovalStore>,
    /// Путь к бинарнику для повторной регистрации.
    pub exe: PathBuf,
    /// `$CODEX_HOME`; `None` — не определить (тогда Codex не регистрируется заново).
    pub codex_home: Option<PathBuf>,
}

impl WikiAdapter<'_> {
    fn settings_of(&self, profile: &str) -> Result<ProfileSettings, String> {
        self.repo
            .get_or_default(profile)
            .map_err(|err| format!("{err:#}"))
    }

    /// Сервер как у `serve`, но с наборами для консоли.
    fn setup(&self, profile: &str) -> Result<Setup, String> {
        let settings = self.settings_of(profile)?.for_console();
        Setup::load(profile, &settings, &self.repo, self.tokens, self.approvals)
            .map_err(|err| format!("{err:#}"))
    }

    async fn session(&self, profile: &str) -> Result<Session, String> {
        let server = self
            .setup(profile)?
            .server()
            .map_err(|err| format!("{err:#}"))?;
        Session::start(server).await.map_err(|err| err.to_string())
    }

    /// Откуда профиль берёт токен; значение токена и ключа не показывается.
    fn token_source(&self, name: &str, settings: &ProfileSettings) -> String {
        match settings.refreshing_source() {
            None => match self.tokens.contains(name) {
                Ok(true) => format!(
                    "{} stored in the system keychain (service `{KEYRING_SERVICE}`)",
                    settings.token_type.label()
                ),
                Ok(false) => {
                    format!("missing: run `wiki-mcp auth login --profile {name}`")
                }
                Err(err) => format!("cannot check the keychain: {err}"),
            },
            Some(IamSourceKind::Yc) => match settings.yc_command() {
                Ok(command) => format!(
                    "IAM tokens from `{}` when needed, kept in memory only",
                    command.display()
                ),
                Err(err) => format!("invalid yc settings: {err:#}"),
            },
            Some(_) => match self.tokens.get_service_account_key(name) {
                Ok(key) => format!(
                    "IAM tokens for service account key `{}` of `{}` (key in the system \
                     keychain, account `{}`), kept in memory only",
                    key.id(),
                    key.service_account_id(),
                    service_account_key_account(name)
                ),
                Err(err) => format!("service account key: {err}"),
            },
        }
    }

    fn profile_fields(&self, name: &str, settings: &ProfileSettings) -> Vec<Field> {
        vec![
            Field::new("Token", self.token_source(name, settings)),
            Field::new(
                "Type",
                format!(
                    "{} (Authorization: {})",
                    settings.token_type.label(),
                    settings.token_type.auth_scheme()
                ),
            ),
            Field::new("Organization", organization(settings)),
            Field::new(
                "OAuth app",
                settings
                    .client_id
                    .as_deref()
                    .map_or_else(|| "-".to_owned(), |id| format!("ClientID {id}")),
            ),
            Field::new(
                "Connected to",
                settings.client.clone().unwrap_or_else(|| "-".into()),
            ),
        ]
    }
}

impl ServiceAdapter for WikiAdapter<'_> {
    fn bin(&self) -> &str {
        EXE_STEM
    }

    fn service_name(&self) -> &str {
        "Yandex Wiki"
    }

    fn identity(&self) -> ServerIdentity<'_> {
        IDENTITY
    }

    fn load_profiles(&self) -> Result<Vec<ProfileView>, String> {
        let profiles = self.repo.list().map_err(|err| format!("{err:#}"))?;
        Ok(profiles
            .iter()
            .map(|(name, settings)| ProfileView {
                name: name.clone(),
                config: settings.config(),
                fields: self.profile_fields(name, settings),
            })
            .collect())
    }

    fn settings(&self) -> SettingsSpec {
        SettingsSpec {
            toolsets: available_toolsets()
                .into_iter()
                .map(|toolset| ToolsetChoice {
                    slug: toolset.slug.to_owned(),
                    description: toolset.description.to_owned(),
                    default: toolset.default,
                })
                .collect(),
            dynamic_toolsets: true,
            grants: Vec::new(),
        }
    }

    fn check_config(&self, config: &ProfileConfig) -> Result<(), String> {
        local_options(config, &self.repo)
            .map(|_| ())
            .map_err(|err| format!("{err:#}"))
    }

    fn save_config(&self, profile: &str, config: &ProfileConfig) -> Result<(), String> {
        let mut settings = self.settings_of(profile)?;
        settings.set_config(config);
        self.repo
            .upsert(profile, settings)
            .map_err(|err| format!("{err:#}"))
    }

    async fn check_account(&self, profile: &str) -> Result<Vec<Field>, String> {
        let settings = self.settings_of(profile)?;
        let mut fields = vec![
            Field::new("Organization", organization(&settings)),
            Field::new("Token", self.token_source(profile, &settings)),
        ];
        let user = match self.session(profile).await {
            Ok(session) => {
                let arguments = object(json!({ "method": "GET", "path": ME_PATH }));
                let user = match session.call("api_request", arguments).await {
                    Ok(result) => user_fields(&result),
                    Err(err) => vec![Field::new("User", format!("failed: {err}"))],
                };
                session.close().await;
                user
            }
            Err(err) => vec![Field::new("User", format!("not checked: {err}"))],
        };
        fields.extend(user);
        fields.push(Field::new(
            "Token rights",
            "Wiki does not report them: the permissions of the OAuth application (wiki:read, \
             wiki:write) or of the Yandex Cloud account and the user's rights to pages limit \
             what the token can do",
        ));
        Ok(fields)
    }

    async fn tools(&self, profile: &str) -> Result<Vec<Tool>, String> {
        let session = self.session(profile).await?;
        let tools = session.tools().await.map_err(|err| err.to_string());
        session.close().await;
        tools
    }

    async fn call_tool(
        &self,
        profile: &str,
        tool: &str,
        arguments: JsonObject,
    ) -> Result<CallToolResult, String> {
        let session = self.session(profile).await?;
        let result = session
            .call(tool, arguments)
            .await
            .map_err(|err| err.to_string());
        session.close().await;
        result
    }

    async fn group_choices(
        &self,
        profile: &str,
        _name: &str,
        key: &str,
    ) -> Result<Vec<String>, String> {
        if key != "exclude paths" {
            return Err("not supported".into());
        }
        let allow: Vec<String> = self
            .settings_of(profile)?
            .allow_path
            .iter()
            .map(|path| path.display().to_string())
            .collect();
        // Пустой allow_path — от корня Вики: список всё равно живой.
        let roots: Vec<String> = if allow.is_empty() {
            vec![String::new()]
        } else {
            allow
        };
        let session = self.session(profile).await?;
        let result = page_paths(&session, &roots).await;
        session.close().await;
        result
    }

    fn reregister(&self, registration: &Registration) -> Result<String, String> {
        reregister(
            registration,
            &self.exe,
            self.codex_home.as_deref(),
            std::env::current_dir().ok().as_deref(),
        )
    }

    fn rename_profile(&self, old: &str, new: &str) -> Result<String, String> {
        rename_profile(self, old, new)
    }

    fn delete_profile(&self, name: &str) -> Result<String, String> {
        delete_profile(self, name)
    }

    fn agents(&self, profile: &str) -> Result<Vec<bindings::AgentEntry>, String> {
        let registry = crate::access::agent_registry().map_err(|err| format!("{err:#}"))?;
        let store = agents_store()?;
        agents_for(&registry, &store, profile)
    }

    fn save_agent_groups(
        &self,
        profile: &str,
        agent: &str,
        groups: &[String],
    ) -> Result<(), String> {
        let group_registry = crate::access::group_registry().map_err(|err| format!("{err:#}"))?;
        let store = agents_store()?;
        let presence = approval::platform_presence();
        save_agent_groups_with(
            &store,
            &group_registry,
            presence.as_deref(),
            profile,
            agent,
            groups,
        )
    }

    fn forget_agent(&self, key: &str) -> Result<bool, String> {
        let registry = crate::access::agent_registry().map_err(|err| format!("{err:#}"))?;
        forget_agent_with(&registry, key)
    }

    fn groups(&self) -> Result<Vec<GroupTab>, String> {
        let registry = crate::access::group_registry().map_err(|err| format!("{err:#}"))?;
        let rights = groups_store()?;
        let agents = agents_store()?;
        groups_for(&registry, &rights, &agents, &self.repo)
    }

    fn add_group(&self, name: &str) -> Result<(), String> {
        let registry = crate::access::group_registry().map_err(|err| format!("{err:#}"))?;
        registry
            .add(name, unix_now())
            .map(|_| ())
            .map_err(|err| format!("{err:#}"))
    }

    fn delete_group(&self, name: &str) -> Result<(), String> {
        let registry = crate::access::group_registry().map_err(|err| format!("{err:#}"))?;
        let rights = groups_store()?;
        let agents = agents_store()?;
        delete_group_with(&registry, &rights, &agents, &self.repo, name)
    }

    fn load_group(&self, _profile: &str, name: &str) -> Result<Vec<GroupRow>, String> {
        let rights = groups_store()?;
        load_group_with(&rights, name)
    }

    fn save_group(&self, name: &str, values: &[(String, String)]) -> Result<(), String> {
        let rights = groups_store()?;
        save_group_with(&rights, name, values)
    }
}

/// Переименование профиля: настройки, токен и ключ сервисного аккаунта, одобренные
/// права, связки агентов и записи в MCP-клиентах этой регистрации. При сбое старый
/// профиль остаётся как был; повтор безопасен.
fn rename_profile(adapter: &WikiAdapter<'_>, old: &str, new: &str) -> Result<String, String> {
    if old == new {
        return Err("the name did not change".into());
    }
    crate::profiles::validate_profile_name(new).map_err(|err| err.to_string())?;
    let settings = match adapter.repo.get(old).map_err(|err| format!("{err:#}"))? {
        Some(settings) => settings,
        None => return Err(format!("profile `{old}` is not in profiles.toml")),
    };
    if adapter
        .repo
        .get(new)
        .map_err(|err| format!("{err:#}"))?
        .is_some()
    {
        return Err(format!("profile `{new}` already exists"));
    }

    // 1. Настройки под новым именем (в `profiles.toml` пока оба).
    adapter
        .repo
        .upsert(new, settings)
        .map_err(|err| format!("{err:#}"))?;

    // 2. Токен и ключ сервисного аккаунта.
    match adapter.tokens.get(old) {
        Ok(token) => adapter
            .tokens
            .set(new, &token)
            .map_err(|err| format!("{err}"))?,
        Err(wiki_api::auth::AuthError::NotFound { .. }) => {}
        Err(err) => return Err(err.to_string()),
    }
    match adapter.tokens.get_service_account_key(old) {
        Ok(key) => adapter
            .tokens
            .set_service_account_key(new, &key)
            .map_err(|err| err.to_string())?,
        Err(wiki_api::auth::AuthError::KeyNotFound { .. }) => {}
        Err(err) => return Err(err.to_string()),
    }

    // 3. Одобренные права (macOS): копия, затем удаление старого одобрения.
    if let Some(store) = adapter.approvals
        && let Some(access) = store.load(old).map_err(|err| err.to_string())?
    {
        store.save(new, &access).map_err(|err| err.to_string())?;
        store.remove(old).map_err(|err| err.to_string())?;
    }

    // 4. Связки агентов (`wiki-mcp.agents`): перезапись без одобрения — состав уже
    //    одобрен под старым именем, меняется только ключ.
    let bindings_store =
        bindings::forget_store(crate::clients::EXE_STEM).map_err(|err| format!("{err:#}"))?;
    let bound =
        bindings::load_bindings_with(&bindings_store, old).map_err(|err| format!("{err:#}"))?;
    if !bound.is_empty() {
        bindings::rewrite_bindings_raw(&bindings_store, new, &bound)
            .map_err(|err| format!("{err:#}"))?;
        bindings_store.remove(old).map_err(|err| err.to_string())?;
    }

    // 5. `profiles.toml`: старая запись удаляется последней.
    adapter.repo.remove(old).map_err(|err| format!("{err:#}"))?;

    // 6. Регистрации в клиентах: та же команда, но с новым профилем. Записи, которые
    //    нельзя обновить без потерь, перечисляются в ответе.
    let cwd = std::env::current_dir().ok();
    let found = registrations::find(
        &registrations::ConfigPaths::discover(cwd.as_deref()),
        &adapter.identity(),
    );
    let mut updated = 0usize;
    let mut manual = Vec::new();
    for registration in &found.registrations {
        if registration.serve.profile != old || !registration.is_stdio_serve() {
            continue;
        }
        let mut renamed = registration.clone();
        renamed.serve.profile = new.to_owned();
        match reregister(
            &renamed,
            &adapter.exe,
            adapter.codex_home.as_deref(),
            cwd.as_deref(),
        ) {
            Ok(_) => updated += 1,
            Err(err) => manual.push(format!("`{}`: {err}", registration.name)),
        }
    }
    let mut note = String::new();
    if updated > 0 {
        note.push_str(&format!("; {updated} registration(s) now run the new name"));
    }
    if !manual.is_empty() {
        note.push_str(&format!("; change by hand: {}", manual.join("; ")));
    }
    Ok(note)
}

/// Удаление профиля: одобренные права, токен и ключ сервисного аккаунта, связки
/// агентов (`wiki-mcp.agents`), запись `profiles.toml`. Одобрения удаляются первыми
/// ([`approval::forget_with`]): сбой не оставляет профиль без прав с живыми секретами,
/// повтор безопасен. Регистрации в клиентах не трогаются: записи, всё ещё указывающие
/// на профиль, перечисляются в ответе.
fn delete_profile(adapter: &WikiAdapter<'_>, name: &str) -> Result<String, String> {
    let bindings_store =
        bindings::forget_store(crate::clients::EXE_STEM).map_err(|err| format!("{err:#}"))?;
    delete_profile_with(adapter, &bindings_store, name)
}

/// [`delete_profile`] с явным хранилищем связок: для тестов с подменным хранилищем.
fn delete_profile_with(
    adapter: &WikiAdapter<'_>,
    bindings_store: &dyn PolicyStore,
    name: &str,
) -> Result<String, String> {
    let settings = match adapter.repo.get(name).map_err(|err| format!("{err:#}"))? {
        Some(settings) => settings,
        None => return Err(format!("profile `{name}` is not in profiles.toml")),
    };
    let source = settings.refreshing_source();
    mcp_kit::approval::forget_with(adapter.approvals, name, || {
        delete_secrets(&*adapter.tokens, name, source)?;
        bindings_store
            .remove(name)
            .map_err(|err| anyhow!("agent bindings of profile `{name}`: {err:#}"))?;
        adapter
            .repo
            .remove(name)
            .map_err(|err| anyhow!("{err:#}"))?;
        Ok::<(), anyhow::Error>(())
    })
    .map_err(|err| format!("{err:#}"))?;

    // Регистрации в клиентах: только перечисляем, конфиги агента не правим.
    let cwd = std::env::current_dir().ok();
    let found = registrations::find(
        &registrations::ConfigPaths::discover(cwd.as_deref()),
        &adapter.identity(),
    );
    let still: Vec<&str> = found
        .registrations
        .iter()
        .filter(|registration| registration.serve.profile == name)
        .map(|registration| registration.name.as_str())
        .collect();
    if still.is_empty() {
        Ok(String::new())
    } else {
        Ok(format!(
            "; remove the registration(s) {} in the client(s) by hand",
            still.join(", ")
        ))
    }
}

/// Секреты профиля: токен и ключ сервисного аккаунта. Отсутствие — не ошибка
/// (повтор после сбоя и профили без секретов); недоступность хранилища — ошибка,
/// кроме источников, которые его не используют (как в `logout`).
fn delete_secrets(
    store: &dyn TokenStore,
    profile: &str,
    source: Option<IamSourceKind>,
) -> anyhow::Result<()> {
    match store.delete(profile) {
        Ok(()) | Err(AuthError::NotFound { .. }) => {}
        Err(AuthError::Unavailable(_)) if source == Some(IamSourceKind::Yc) => {}
        Err(err) => return Err(err.into()),
    }
    match store.delete_service_account_key(profile) {
        Ok(()) | Err(AuthError::KeyNotFound { .. }) => {}
        Err(AuthError::Unavailable(_)) if source != Some(IamSourceKind::ServiceAccountKey) => {}
        Err(err) => return Err(err.into()),
    }
    Ok(())
}

/// Организация профиля для показа.
fn organization(settings: &ProfileSettings) -> String {
    settings.org.as_ref().map_or_else(
        || "not set: run `wiki-mcp auth login` with --org-id or --cloud-org-id".to_owned(),
        ToString::to_string,
    )
}

/// Текущее unix-время в секундах: для записей реестров агентов и групп.
fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |span| span.as_secs())
}

/// Хранилище связок агентов (`wiki-mcp.agents`).
fn agents_store() -> Result<mcp_kit::approval::policy::KeyringPolicyStore, String> {
    bindings::forget_store(EXE_STEM).map_err(|err| format!("{err:#}"))
}

/// Хранилище содержимого групп (`wiki-mcp.group`).
fn groups_store() -> Result<mcp_kit::approval::policy::KeyringPolicyStore, String> {
    groups::policy_store(EXE_STEM).map_err(|err| format!("{err:#}"))
}

/// Агенты профиля: записи `agents.toml` плюс связанные без записи, с их группами.
fn agents_for(
    registry: &AgentRegistry,
    store: &dyn PolicyStore,
    profile: &str,
) -> Result<Vec<bindings::AgentEntry>, String> {
    bindings::entries(registry, store, profile).map_err(|err| format!("{err:#}"))
}

/// Связки агента `agent` на профиле: связки остальных агентов остаются как были, выбран-
/// ный получает новый набор групп (пустой набор снимает связку). Группы из связки появ-
/// ляются в реестре `groups.toml`; расширение прав просит подтверждение владельца
/// (`presence`) уже в [`bindings::save_bindings_with`].
fn save_agent_groups_with(
    store: &dyn PolicyStore,
    group_registry: &GroupRegistry,
    presence: Option<&dyn Presence>,
    profile: &str,
    agent: &str,
    groups: &[String],
) -> Result<(), String> {
    for group in groups {
        group_registry
            .add(group, unix_now())
            .map_err(|err| format!("{err:#}"))?;
    }
    let current = bindings::load_bindings_with(store, profile).map_err(|err| format!("{err:#}"))?;
    let mut bindings: Vec<Binding> = current;
    bindings.retain(|binding| binding.agent != agent);
    if !groups.is_empty() {
        bindings.push(Binding {
            agent: agent.to_owned(),
            groups: groups.to_vec(),
        });
    }
    bindings::save_bindings_with(store, EXE_STEM, presence, profile, bindings)
        .map_err(|err| format!("{err:#}"))
}

/// Удаляет запись агента из `agents.toml`; `false` — записи не было.
fn forget_agent_with(registry: &AgentRegistry, key: &str) -> Result<bool, String> {
    registry.forget(key).map_err(|err| format!("{err:#}"))
}

/// Группы для вкладки Groups: реестр (`groups.toml`) плюс группы из связок всех
/// профилей — видно всё, что существует. Отсортированы по имени; для каждой — признак
/// «содержимое сохранено» (по `rights_store`) и «есть связка» (по `agents_store`).
fn groups_for(
    registry: &GroupRegistry,
    rights_store: &dyn PolicyStore,
    agents_store: &dyn PolicyStore,
    repo: &ProfileRepo,
) -> Result<Vec<GroupTab>, String> {
    let mut names: BTreeSet<String> = registry
        .list()
        .map_err(|err| format!("{err:#}"))?
        .into_keys()
        .collect();
    let mut bound: Vec<Vec<Binding>> = Vec::new();
    for profile in repo.list().map_err(|err| format!("{err:#}"))?.into_keys() {
        let profile_bindings = bindings::load_bindings_with(agents_store, &profile)
            .map_err(|err| format!("{err:#}"))?;
        names.extend(
            profile_bindings
                .iter()
                .flat_map(|binding| binding.groups.iter().cloned()),
        );
        bound.push(profile_bindings);
    }
    let mut tabs = Vec::new();
    for name in names {
        let saved = crate::access::load_rights_with(rights_store, &name)
            .map_err(|err| format!("{err:#}"))?
            .is_some();
        let referenced = bound.iter().any(|bindings| {
            bindings
                .iter()
                .any(|binding| binding.groups.contains(&name))
        });
        tabs.push(GroupTab {
            name,
            saved,
            referenced,
        });
    }
    Ok(tabs)
}

/// Удаляет группу из реестра вместе с содержимым из хранилища. Группа, на которую
/// ссылается связка какого-то профиля, удаляться не должна: сначала отвяжите агентов.
fn delete_group_with(
    registry: &GroupRegistry,
    rights_store: &dyn PolicyStore,
    agents_store: &dyn PolicyStore,
    repo: &ProfileRepo,
    name: &str,
) -> Result<(), String> {
    for profile in repo.list().map_err(|err| format!("{err:#}"))?.into_keys() {
        let profile_bindings = bindings::load_bindings_with(agents_store, &profile)
            .map_err(|err| format!("{err:#}"))?;
        if profile_bindings
            .iter()
            .any(|binding| binding.groups.iter().any(|group| group == name))
        {
            return Err(format!(
                "the group `{name}` is bound to agents on profile `{profile}`: unbind it first"
            ));
        }
    }
    registry.forget(name).map_err(|err| format!("{err:#}"))?;
    // Содержимое удаляется и без записи в реестре: ключи хранилища не перечисляются.
    rights_store.remove(name).map_err(|err| err.to_string())
}

/// Содержимое группы для вкладки Groups: уровень доступа (цикл), наборы инструментов
/// (чеклист) и исключённые пути (живой список страниц, `dynamic`). Группа без
/// сохранённых прав показывает минимальные.
fn load_group_with(rights_store: &dyn PolicyStore, name: &str) -> Result<Vec<GroupRow>, String> {
    let rights = crate::access::load_rights_with(rights_store, name)
        .map_err(|err| format!("{err:#}"))?
        .unwrap_or_else(crate::access::GroupRights::minimal);
    let mut toolset_choices = vec!["all".to_owned()];
    toolset_choices.extend(
        wiki_mcp_core::available_toolsets()
            .into_iter()
            .map(|toolset| toolset.slug.to_owned()),
    );
    Ok(vec![
        GroupRow {
            key: "level".into(),
            value: rights.level,
            choices: ["read", "write", "destructive"]
                .into_iter()
                .map(String::from)
                .collect(),
            multi: false,
            dynamic: false,
        },
        GroupRow {
            key: "toolsets".into(),
            value: if rights.all_toolsets {
                "all".into()
            } else {
                rights.toolsets.join(",")
            },
            choices: toolset_choices,
            multi: true,
            dynamic: false,
        },
        GroupRow {
            key: "exclude paths".into(),
            value: rights.exclude_paths.join(","),
            // Живой список: дерево страниц запрашивается при Enter (page_paths).
            choices: vec![],
            multi: true,
            dynamic: true,
        },
    ])
}

/// Сохраняет содержимое группы: уровень, наборы инструментов и исключённые пути
/// из строк вкладки.
///
/// Запись идёт напрямую в хранилище ([`PolicyStore::save`]) без запроса владельцу:
/// содержимое группы сохраняет владелец в своём TUI — это его руки, presence не нужен.
/// Сверху права всё равно ограничены: при запуске сервера содержимое групп пересекается
/// с одобренными правами профиля, группа не может их расширить.
fn save_group_with(
    rights_store: &dyn PolicyStore,
    name: &str,
    values: &[(String, String)],
) -> Result<(), String> {
    groups::validate_group_name(name).map_err(|err| format!("{err:#}"))?;
    let mut level = None;
    let mut toolsets = String::new();
    let mut exclude_paths = String::new();
    for (key, value) in values {
        match key.as_str() {
            "level" => level = Some(value.clone()),
            "toolsets" => toolsets = value.clone(),
            "exclude paths" => exclude_paths = value.clone(),
            _ => {}
        }
    }
    let level = level.ok_or_else(|| format!("the group `{name}` has no level row"))?;
    if !matches!(level.as_str(), "read" | "write" | "destructive") {
        return Err(format!(
            "unknown level `{level}` for the group `{name}`: expected read, write or destructive"
        ));
    }
    let (all_toolsets, toolsets) = if toolsets.trim() == "all" {
        (true, Vec::new())
    } else {
        let names: Vec<&str> = toolsets.split(',').collect();
        let toolsets =
            normalize_toolsets(&names).map_err(|err| format!("the group `{name}`: {err}"))?;
        (false, toolsets)
    };
    let mut paths = Vec::new();
    for path in exclude_paths.split(',') {
        let path = path.trim();
        if path.is_empty() {
            continue;
        }
        // Путь страницы — слаг относительно корня Вики (`homepage/infrastructure/vpn`):
        // абсолютные пути и `..` в нём не имеют смысла.
        if path.starts_with('/') || path.split('/').any(|part| part == "..") {
            return Err(format!(
                "the group `{name}`: excluded path `{path}` must be a page slug relative to \
                 the wiki root (no leading `/`, no `..`)"
            ));
        }
        paths.push(path.to_owned());
    }
    paths.sort();
    paths.dedup();
    let rights = crate::access::GroupRights {
        level,
        all_toolsets,
        toolsets,
        exclude_paths: paths,
    };
    let raw = serde_json::to_string(&rights).map_err(|err| err.to_string())?;
    rights_store.save(name, &raw).map_err(|err| err.to_string())
}

/// Живые пути страниц для чеклиста `exclude paths`: потомки каждого корня
/// (`allow_path`; пустой корень — от корня Вики), выдача по курсорам до конца.
/// Повторы убираются, порядок алфавитный — чеклист стабилен между запросами.
async fn page_paths(session: &Session, roots: &[String]) -> Result<Vec<String>, String> {
    let mut seen = BTreeSet::new();
    for slug in roots {
        let mut cursor: Option<String> = None;
        let mut pages = 0;
        loop {
            pages += 1;
            if pages > 50 {
                return Err("too many pages of results: narrow `allow_path`".into());
            }
            let mut arguments = json!({ "slug": slug, "page_size": 100 });
            if let Some(cursor) = &cursor {
                arguments["cursor"] = json!(cursor.as_str());
            }
            let result = session
                .call("list_page_descendants", object(arguments))
                .await
                .map_err(|err| err.to_string())?;
            let (paths, next) = paths_from_result(&result)?;
            seen.extend(paths);
            match next {
                Some(next) => cursor = Some(next),
                None => break,
            }
        }
    }
    Ok(seen.into_iter().collect())
}

/// Пути страниц и курсор следующей выдачи из ответа `list_page_descendants`;
/// ошибка инструмента — первой строкой текста.
fn paths_from_result(result: &CallToolResult) -> Result<(Vec<String>, Option<String>), String> {
    let text = result
        .content
        .iter()
        .find_map(|content| match content {
            ContentBlock::Text(text) => Some(text.text.clone()),
            _ => None,
        })
        .unwrap_or_default();
    if result.is_error == Some(true) {
        let first = text.lines().next().unwrap_or("error");
        let first: String = first.chars().take(160).collect();
        return Err(first);
    }
    let body: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
    let paths = body
        .get("results")
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(|item| item.get("slug").and_then(Value::as_str))
                .map(String::from)
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    Ok((paths, cursor_of(&body)))
}

/// `next_cursor` ответа, если он есть и не null.
fn cursor_of(body: &Value) -> Option<String> {
    body.get("next_cursor")
        .and_then(Value::as_str)
        .map(String::from)
}

/// Пользователь токена и его организация по ответу `GET /v1/users/me`; ошибка — первой
/// строкой.
fn user_fields(result: &CallToolResult) -> Vec<Field> {
    let text = result
        .content
        .iter()
        .find_map(|content| match content {
            ContentBlock::Text(text) => Some(text.text.clone()),
            _ => None,
        })
        .unwrap_or_default();
    if result.is_error == Some(true) {
        let first = text.lines().next().unwrap_or("error");
        let first: String = first.chars().take(160).collect();
        return vec![Field::new("User", format!("failed: {first}"))];
    }
    let body: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
    match current_user(&body) {
        Some(user) => {
            let mut fields = vec![Field::new("User", user.login)];
            if let Some(org) = user.org {
                fields.push(Field::new("Wiki org", org));
            }
            fields
        }
        None => vec![Field::new(
            "User",
            "the token works, but Wiki returned no login",
        )],
    }
}

fn object(value: Value) -> JsonObject {
    match value {
        Value::Object(map) => map,
        _ => JsonObject::new(),
    }
}

/// Регистрирует запись заново: `serve --profile <профиль>` и путь к текущему бинарнику; имя,
/// область и окружение остаются. Если так записать нельзя, ошибка говорит, что сделать
/// руками. Удалённые флаги записи перечисляются: профиль мог не содержать этих настроек.
fn reregister(
    registration: &Registration,
    exe: &Path,
    codex_home: Option<&Path>,
    cwd: Option<&Path>,
) -> Result<String, String> {
    let name = &registration.name;
    if !registration.is_stdio_serve() {
        return Err(format!(
            "`{name}` does not run `wiki-mcp serve` over stdio; change it by hand"
        ));
    }
    // Аргументы новой записи — [`Registration::repaired_args`].
    let spec = ServerSpec::new(name, exe, &registration.serve.profile)
        .map_err(|err| format!("{err:#}"))?;
    let removed = if registration.serve.removed.is_empty() {
        String::new()
    } else {
        format!(
            ". Removed options: {}. Check them on tab 2 (Settings): the profile may not have \
             these settings",
            removed::describe(&registration.serve.removed)
        )
    };
    let by_hand = |reason: &str| {
        format!(
            "`{name}` {reason}; change its command there by hand to `{}`{removed}",
            spec.display()
        )
    };

    let mut ui = CaptureUi::default();
    let done = match registration.client {
        registrations::Client::ClaudeCode => {
            let scope = match &registration.scope {
                registrations::Scope::User => Scope::User,
                registrations::Scope::Project(dir) if Some(dir.as_path()) == cwd => Scope::Project,
                other => return Err(by_hand(&format!("is registered for {other}"))),
            };
            // `claude mcp` заменяет запись целиком, а значения переменных программа не читает
            // и в аргументы не передаёт.
            if !registration.env_names.is_empty() {
                return Err(by_hand(&format!(
                    "has environment variables ({}) that a new registration would lose",
                    registration.env_names.join(", ")
                )));
            }
            claude::register(&mut SystemRunner, &mut ui, scope, &spec, true)
        }
        registrations::Client::Codex => {
            let home = codex_home.ok_or("cannot determine $CODEX_HOME")?;
            codex::register(&mut ui, home, &spec, true)
        }
    }
    .map_err(|err| format!("{err:#}"))?;
    if !done {
        return Err(ui
            .lines
            .last()
            .cloned()
            .unwrap_or_else(|| "not changed".into()));
    }
    Ok(format!(
        "{} now runs `{}` as `{name}`; restart the client to pick it up{removed}",
        registration.client.display_name(),
        spec.display(),
    ))
}

#[cfg(test)]
mod tests {
    use mcp_kit::access::agent::Identity;
    use mcp_kit::approval::testing::{FakePresence, MemoryPolicyStore};
    use mcp_kit::settings::Limits;
    use mcp_kit::{AccessLevel, ProfileAccess};
    use wiki_api::auth::MemoryStore;
    use wiki_api::{ApiToken, OrgKind, Organization};
    use wiremock::matchers::{header, method, path};
    use wiremock::{Mock, MockServer, ResponseTemplate};

    use super::*;
    use crate::clients::TEST_EXE;
    use crate::profiles::DEFAULT_PROFILE;

    #[test]
    fn agent_groups_are_saved_as_bindings_and_added_to_the_registry() {
        let dir = tempfile::tempdir().unwrap();
        let agents = MemoryPolicyStore::default();
        let groups = GroupRegistry::in_dir(dir.path().join("groups"));

        // Первая связка — расширение: владелец подтверждает, группа входит в реестр.
        let allow = FakePresence::new(true);
        save_agent_groups_with(
            &agents,
            &groups,
            Some(&allow),
            "work",
            "claude",
            &["default".to_owned()],
        )
        .unwrap();
        assert_eq!(allow.asked.get(), 1);
        assert!(
            allow
                .reason
                .borrow()
                .contains("for wiki-mcp profile \"work\""),
            "{}",
            allow.reason.borrow()
        );
        assert_eq!(
            bindings::load_bindings_with(&agents, "work").unwrap(),
            [Binding {
                agent: "claude".into(),
                groups: vec!["default".into()],
            }]
        );
        assert!(groups.contains("default").unwrap());

        // Связки остальных агентов остаются, набор выбранного заменяется целиком.
        save_agent_groups_with(
            &agents,
            &groups,
            None,
            "work",
            "codex",
            &["default".to_owned()],
        )
        .unwrap();
        save_agent_groups_with(
            &agents,
            &groups,
            None,
            "work",
            "claude",
            &["default".to_owned(), "news".to_owned()],
        )
        .unwrap();
        assert!(groups.contains("news").unwrap());
        assert_eq!(
            bindings::load_bindings_with(&agents, "work").unwrap(),
            [
                Binding {
                    agent: "claude".into(),
                    groups: vec!["default".into(), "news".into()],
                },
                Binding {
                    agent: "codex".into(),
                    groups: vec!["default".into()],
                },
            ]
        );

        // Пустой набор снимает связку (сужение — без запроса).
        save_agent_groups_with(&agents, &groups, None, "work", "claude", &[]).unwrap();
        let bindings = bindings::load_bindings_with(&agents, "work").unwrap();
        assert!(bindings.iter().all(|binding| binding.agent != "claude"));
    }

    #[test]
    fn agents_list_merges_the_registry_and_the_bindings() {
        let dir = tempfile::tempdir().unwrap();
        let agents = MemoryPolicyStore::default();
        let registry = AgentRegistry::in_dir(dir.path().join("agents"));
        let groups = GroupRegistry::in_dir(dir.path().join("groups"));
        registry
            .record(
                &Identity {
                    key: "codex".into(),
                    exe: None,
                    known: true,
                    chain: Vec::new(),
                },
                5,
            )
            .unwrap();
        save_agent_groups_with(
            &agents,
            &groups,
            None,
            "work",
            "claude",
            &["default".to_owned()],
        )
        .unwrap();

        let entries = agents_for(&registry, &agents, "work").unwrap();
        let claude = entries.iter().find(|entry| entry.key == "claude").unwrap();
        assert_eq!(claude.groups, ["default"]);
        // Связанный без записи появился в списке.
        assert_eq!(claude.record.last_seen, 0);
        let codex = entries.iter().find(|entry| entry.key == "codex").unwrap();
        assert_eq!(codex.record.last_seen, 5);
        assert!(codex.groups.is_empty());
    }

    #[test]
    fn groups_list_marks_saved_and_referenced() {
        let dir = tempfile::tempdir().unwrap();
        let rights = MemoryPolicyStore::default();
        let agents = MemoryPolicyStore::default();
        let groups = GroupRegistry::in_dir(dir.path().join("groups"));
        let repo = ProfileRepo::in_dir(dir.path().join("config"));
        repo.upsert("work", ProfileSettings::default()).unwrap();

        groups.add("news", 1).unwrap();
        save_agent_groups_with(
            &agents,
            &groups,
            None,
            "work",
            "claude",
            &["news".to_owned()],
        )
        .unwrap();
        // `default` из связок прежних версий виден без записи в реестре.
        save_agent_groups_with(
            &agents,
            &groups,
            None,
            "work",
            "codex",
            &["default".to_owned(), "news".to_owned()],
        )
        .unwrap();
        save_group_with(
            &rights,
            "news",
            &[
                ("level".to_owned(), "write".to_owned()),
                ("toolsets".to_owned(), "pages".to_owned()),
            ],
        )
        .unwrap();

        let tabs = groups_for(&groups, &rights, &agents, &repo).unwrap();
        assert_eq!(
            tabs,
            [
                GroupTab {
                    name: "default".into(),
                    saved: false,
                    referenced: true,
                },
                GroupTab {
                    name: "news".into(),
                    saved: true,
                    referenced: true,
                },
            ]
        );
    }

    #[test]
    fn group_contents_round_trip_through_the_rows() {
        let rights = MemoryPolicyStore::default();
        let slug_servers = "homepage/infrastructure/servers".to_owned();
        let slug_vpn = "homepage/infrastructure/vpn".to_owned();

        // Группа без содержимого показывает минимальные строки; toolsets —
        // мультивыбор по статическим значениям, пути — живой список.
        let rows = load_group_with(&rights, "news").unwrap();
        assert_eq!(rows[0].key, "level");
        assert_eq!(rows[0].value, "read");
        assert_eq!(rows[0].choices, ["read", "write", "destructive"]);
        assert_eq!(rows[1].key, "toolsets");
        assert_eq!(rows[1].value, "");
        assert!(rows[1].multi);
        assert_eq!(rows[1].choices[0], "all");
        assert!(rows[1].choices.contains(&"pages".to_owned()));
        assert_eq!(rows[2].key, "exclude paths");
        assert_eq!(rows[2].value, "");
        assert!(rows[2].multi);
        // Пути живые: варианты запрашиваются у источника при `Enter` (page_paths),
        // статических choices у строки нет.
        assert!(rows[2].dynamic);
        assert!(rows[2].choices.is_empty());
        assert!(!rows[0].dynamic);
        assert!(!rows[1].dynamic);

        // Уровень и «все наборы».
        save_group_with(
            &rights,
            "news",
            &[
                ("level".to_owned(), "write".to_owned()),
                ("toolsets".to_owned(), "all".to_owned()),
            ],
        )
        .unwrap();
        let rows = load_group_with(&rights, "news").unwrap();
        assert_eq!(rows[0].value, "write");
        assert_eq!(rows[1].value, "all");
        let saved = crate::access::load_rights_with(&rights, "news")
            .unwrap()
            .unwrap();
        assert!(saved.all_toolsets);

        // Перечисленные наборы: пробелы по краям отбрасываются, повторы убираются.
        save_group_with(
            &rights,
            "news",
            &[
                ("level".to_owned(), "destructive".to_owned()),
                ("toolsets".to_owned(), " pages, grids, pages ".to_owned()),
            ],
        )
        .unwrap();
        let rows = load_group_with(&rights, "news").unwrap();
        assert_eq!(rows[1].value, "pages,grids");

        // Исключённые пути — слаги страниц: пробелы по краям отбрасываются,
        // повтор убирается, порядок сортируется.
        save_group_with(
            &rights,
            "news",
            &[
                ("level".to_owned(), "destructive".to_owned()),
                ("toolsets".to_owned(), "pages,grids".to_owned()),
                (
                    "exclude paths".to_owned(),
                    format!(" {}, {} ", slug_servers, slug_vpn),
                ),
            ],
        )
        .unwrap();
        let saved = crate::access::load_rights_with(&rights, "news")
            .unwrap()
            .unwrap();
        // sort в save_group_with: алфавитный порядок.
        assert_eq!(
            saved.exclude_paths,
            [slug_servers.clone(), slug_vpn.clone()]
        );
        let rows = load_group_with(&rights, "news").unwrap();
        // Значение строки — отсортированный список (sort в save_group_with).
        assert_eq!(rows[2].value, format!("{},{}", slug_servers, slug_vpn));

        // Слаги относительны: сохраняются. `..` и ведущий `/` отклоняются.
        assert!(
            save_group_with(
                &rights,
                "news",
                &[
                    ("level".to_owned(), "read".to_owned()),
                    (
                        "exclude paths".to_owned(),
                        "homepage/infrastructure/vpn/routes".to_owned()
                    ),
                ],
            )
            .is_ok()
        );
        assert!(
            save_group_with(
                &rights,
                "news",
                &[
                    ("level".to_owned(), "read".to_owned()),
                    ("exclude paths".to_owned(), "../parent".to_owned())
                ],
            )
            .is_err()
        );
        assert!(
            save_group_with(
                &rights,
                "news",
                &[
                    ("level".to_owned(), "read".to_owned()),
                    ("exclude paths".to_owned(), "/absolute".to_owned())
                ],
            )
            .is_err()
        );
        assert!(rows[2].multi);
        // Пути живые: варианты запрашиваются у источника при `Enter` (page_paths),
        // статических choices у строки нет.
        assert!(rows[2].dynamic);
        assert!(rows[2].choices.is_empty());
        assert!(!rows[0].dynamic);
        assert!(!rows[1].dynamic);

        // Уровень и «все наборы».
        save_group_with(
            &rights,
            "news",
            &[
                ("level".to_owned(), "write".to_owned()),
                ("toolsets".to_owned(), "all".to_owned()),
            ],
        )
        .unwrap();
        let rows = load_group_with(&rights, "news").unwrap();
        assert_eq!(rows[0].value, "write");
        assert_eq!(rows[1].value, "all");
        let saved = crate::access::load_rights_with(&rights, "news")
            .unwrap()
            .unwrap();
        assert!(saved.all_toolsets);

        // Неверные значения не сохраняются.
        assert!(
            save_group_with(
                &rights,
                "news",
                &[("level".to_owned(), "banana".to_owned())]
            )
            .is_err()
        );
        assert!(
            save_group_with(
                &rights,
                "news",
                &[
                    ("level".to_owned(), "read".to_owned()),
                    ("toolsets".to_owned(), "banana".to_owned()),
                ],
            )
            .is_err()
        );
        // Строка уровня обязательна и имя группы проверяется.
        assert!(
            save_group_with(
                &rights,
                "news",
                &[("toolsets".to_owned(), "pages".to_owned())]
            )
            .is_err()
        );
        assert!(
            save_group_with(&rights, "a b", &[("level".to_owned(), "read".to_owned())]).is_err()
        );

        // Слаг-проверки выше перезаписали группу: возвращаем рабочее состояние.
        save_group_with(
            &rights,
            "news",
            &[
                ("level".to_owned(), "destructive".to_owned()),
                ("toolsets".to_owned(), "pages,grids".to_owned()),
            ],
        )
        .unwrap();
        let saved = crate::access::load_rights_with(&rights, "news")
            .unwrap()
            .unwrap();
        assert_eq!(saved.level(), wiki_api::AccessLevel::Destructive);
        assert_eq!(saved.toolsets, ["pages", "grids"]);
    }

    #[test]
    fn a_bound_group_cannot_be_deleted() {
        let dir = tempfile::tempdir().unwrap();
        let rights = MemoryPolicyStore::default();
        let agents = MemoryPolicyStore::default();
        let groups = GroupRegistry::in_dir(dir.path().join("groups"));
        let repo = ProfileRepo::in_dir(dir.path().join("config"));
        repo.upsert("work", ProfileSettings::default()).unwrap();

        groups.add("news", 1).unwrap();
        save_group_with(&rights, "news", &[("level".to_owned(), "write".to_owned())]).unwrap();
        save_agent_groups_with(
            &agents,
            &groups,
            None,
            "work",
            "claude",
            &["news".to_owned()],
        )
        .unwrap();

        let err = delete_group_with(&groups, &rights, &agents, &repo, "news").unwrap_err();
        assert!(err.contains("bound to agents"), "{err}");
        // Реестр и содержимое на месте.
        assert!(groups.contains("news").unwrap());
        assert!(
            crate::access::load_rights_with(&rights, "news")
                .unwrap()
                .is_some()
        );

        // После отвязки удаление проходит: реестр и содержимое пусты.
        save_agent_groups_with(&agents, &groups, None, "work", "claude", &[]).unwrap();
        delete_group_with(&groups, &rights, &agents, &repo, "news").unwrap();
        assert!(!groups.contains("news").unwrap());
        assert!(
            crate::access::load_rights_with(&rights, "news")
                .unwrap()
                .is_none()
        );
    }

    #[test]
    fn delete_profile_removes_secrets_bindings_and_the_record() {
        let dir = tempfile::tempdir().unwrap();
        let tokens = MemoryStore::new();
        tokens.set("work", &ApiToken::new("ui-test-token")).unwrap();
        let adapter = adapter(dir.path(), &tokens);
        adapter.repo.upsert("work", work_settings()).unwrap();

        // Связка агента на удаляемом профиле — снимается вместе с профилем.
        let groups = GroupRegistry::in_dir(dir.path().join("groups"));
        groups.add("news", 1).unwrap();
        let agents = MemoryPolicyStore::default();
        save_agent_groups_with(
            &agents,
            &groups,
            None,
            "work",
            "claude",
            &["news".to_owned()],
        )
        .unwrap();

        let note = delete_profile_with(&adapter, &agents, "work").unwrap();
        assert!(
            matches!(
                tokens.get("work"),
                Err(wiki_api::auth::AuthError::NotFound { .. })
            ),
            "the token must be deleted"
        );
        assert!(
            mcp_kit::access::bindings::load_bindings_with(&agents, "work")
                .unwrap()
                .is_empty()
        );
        assert!(adapter.repo.get("work").unwrap().is_none());
        // Примечание зависит от конфигураций клиентов машины — только тип.
        let _: String = note;

        // Профиль без секретов удаляется тоже (повтор и пустой профиль безопасны).
        adapter
            .repo
            .upsert("empty", ProfileSettings::default())
            .unwrap();
        delete_profile_with(&adapter, &agents, "empty").unwrap();

        // Несуществующий профиль — ошибка.
        let err = delete_profile_with(&adapter, &agents, "nope").unwrap_err();
        assert!(err.contains("not in profiles.toml"), "{err}");
    }

    fn adapter<'a>(dir: &Path, tokens: &'a MemoryStore) -> WikiAdapter<'a> {
        WikiAdapter {
            repo: ProfileRepo::in_dir(dir.join("config")),
            tokens,
            approvals: None,
            exe: PathBuf::from(TEST_EXE),
            codex_home: Some(dir.join("codex")),
        }
    }

    fn work_settings() -> ProfileSettings {
        ProfileSettings {
            client_id: Some("0123456789abcdef0123456789abcdef".into()),
            allow_write: true,
            org: Some(Organization::new(OrgKind::Yandex360, "12345").unwrap()),
            ..ProfileSettings::default()
        }
    }

    #[test]
    fn shows_profiles_without_the_token_and_saves_settings() {
        let dir = tempfile::tempdir().unwrap();
        let tokens = MemoryStore::new();
        tokens.set("work", &ApiToken::new("ui-test-token")).unwrap();
        let adapter = adapter(dir.path(), &tokens);
        adapter.repo.upsert("work", work_settings()).unwrap();
        adapter
            .repo
            .upsert("empty", ProfileSettings::default())
            .unwrap();
        let mut yc = ProfileSettings {
            yc_profile: Some("fed".into()),
            org: Some(Organization::new(OrgKind::Cloud, "cloud-org").unwrap()),
            ..ProfileSettings::default()
        };
        yc.use_iam_source(IamSourceKind::Yc);
        adapter.repo.upsert("cloud", yc).unwrap();

        let profiles = adapter.load_profiles().unwrap();
        assert_eq!(profiles.len(), 3);
        let work = profiles.iter().find(|p| p.name == "work").unwrap();
        assert_eq!(work.config.access.level, AccessLevel::Write);
        let text = format!("{:?}", work.fields);
        assert!(
            text.contains("OAuth token stored in the system keychain"),
            "{text}"
        );
        assert!(text.contains("Yandex 360 `12345` (X-Org-Id)"), "{text}");
        assert!(text.contains("ClientID 0123456789abcdef"), "{text}");
        assert!(!text.contains("ui-test-token"), "{text}");
        let empty = profiles.iter().find(|p| p.name == "empty").unwrap();
        let text = format!("{:?}", empty.fields);
        assert!(text.contains("auth login --profile empty"), "{text}");
        assert!(text.contains("Organization"), "{text}");
        let cloud = profiles.iter().find(|p| p.name == "cloud").unwrap();
        let text = format!("{:?}", cloud.fields);
        assert!(
            text.contains("IAM tokens from `yc iam create-token --profile fed`"),
            "{text}"
        );

        let config = ProfileConfig {
            access: ProfileAccess::new(
                AccessLevel::Destructive,
                vec![dir.path().canonicalize().unwrap()],
            ),
            toolsets: vec!["grids".into()],
            dynamic_toolsets: true,
            tools_file: vec![dir.path().join("team.toml")],
            limits: Limits {
                timeout: Some(5),
                max_response_bytes: Some(1000),
                log_level: Some("debug".into()),
            },
        };
        adapter.save_config("work", &config).unwrap();
        let saved = adapter.repo.get("work").unwrap().unwrap();
        assert_eq!(saved.config(), config);
        // Учётная запись профиля не тронута.
        assert_eq!(saved.client_id, work_settings().client_id);
        assert_eq!(saved.org, work_settings().org);
    }

    /// Проверка до сохранения та же, что при запуске, и не требует ни профиля, ни токена.
    #[test]
    fn settings_are_checked_like_at_startup() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        let tokens = MemoryStore::new();
        let adapter = adapter(&root, &tokens);
        let tool = |name: &str| {
            format!("[[tools]]\nname = \"{name}\"\ndescription = \"d\"\noperation = \"get_page\"\n")
        };
        let team = root.join("team.toml");
        std::fs::write(&team, tool("team_page")).unwrap();
        let config = ProfileConfig {
            access: ProfileAccess::new(AccessLevel::Write, vec![root.clone()]),
            toolsets: vec!["all".into()],
            tools_file: vec![team.clone()],
            ..ProfileConfig::default()
        };
        adapter.check_config(&config).unwrap();

        let error = |config: &ProfileConfig| adapter.check_config(config).unwrap_err();
        let err = error(&ProfileConfig {
            toolsets: vec!["repos".into()],
            ..config.clone()
        });
        assert!(err.contains("unknown toolset `repos`"), "{err}");
        let err = error(&ProfileConfig {
            limits: Limits {
                log_level: Some("wiki=loud".into()),
                ..Limits::default()
            },
            ..config.clone()
        });
        assert!(err.contains("`log_level`"), "{err}");
        error(&ProfileConfig {
            access: ProfileAccess::new(AccessLevel::Read, vec![root.join("missing")]),
            ..config.clone()
        });
        // Имена проверяются вместе с `tools.toml` пользователя.
        std::fs::create_dir_all(root.join("config")).unwrap();
        std::fs::write(root.join("config/tools.toml"), tool("team_page")).unwrap();
        let err = error(&config);
        assert!(err.contains("defined more than once"), "{err}");
        std::fs::remove_file(&team).unwrap();
        let err = error(&config);
        assert!(err.contains("cannot read"), "{err}");
    }

    #[test]
    fn settings_offer_every_toolset() {
        let dir = tempfile::tempdir().unwrap();
        let tokens = MemoryStore::new();
        let spec = adapter(dir.path(), &tokens).settings();
        assert_eq!(spec.toolsets.len(), wiki_api::spec::toolsets().len());
        let defaults: Vec<&str> = spec
            .toolsets
            .iter()
            .filter(|toolset| toolset.default)
            .map(|toolset| toolset.slug.as_str())
            .collect();
        assert_eq!(defaults, wiki_mcp_core::default_toolsets());
        assert!(spec.dynamic_toolsets && spec.grants.is_empty());
    }

    #[tokio::test]
    async fn check_account_shows_the_user_of_the_token() {
        let api = MockServer::start().await;
        Mock::given(method("GET"))
            .and(path(ME_PATH))
            .and(header("authorization", "OAuth ui-test-token"))
            .and(header("x-org-id", "12345"))
            .respond_with(ResponseTemplate::new(200).set_body_json(json!({
                "username": "robot",
                "org": {"dir_id": "12345"}
            })))
            .expect(1)
            .mount(&api)
            .await;
        let dir = tempfile::tempdir().unwrap();
        let tokens = MemoryStore::new();
        tokens.set("work", &ApiToken::new("ui-test-token")).unwrap();
        let adapter = adapter(dir.path(), &tokens);
        adapter.repo.upsert("work", work_settings()).unwrap();

        // Сервер адаптера ходит в настоящий Wiki API, поэтому в тесте вызов идёт через
        // такую же сессию с адресом wiremock.
        let mut setup = adapter.setup("work").unwrap();
        setup.client.base_url = api.uri().parse().unwrap();
        let session = Session::start(setup.server().unwrap()).await.unwrap();
        let result = session
            .call(
                "api_request",
                object(json!({ "method": "GET", "path": ME_PATH })),
            )
            .await
            .unwrap();
        session.close().await;
        let fields = user_fields(&result);
        assert_eq!(
            fields,
            [
                Field::new("User", "robot"),
                Field::new("Wiki org", "dir_id 12345")
            ]
        );

        // Без токена — поля профиля и причина, а не ошибка всей проверки.
        let fields = adapter.check_account("missing").await.unwrap();
        let text = format!("{fields:?}");
        assert!(text.contains("not checked"), "{text}");
        assert!(text.contains("auth login --profile missing"), "{text}");
    }

    #[test]
    fn user_errors_are_short() {
        let err = CallToolResult::error(vec![ContentBlock::text(
            "Wiki returned 401 Unauthorized\nmore",
        )]);
        assert_eq!(
            user_fields(&err),
            [Field::new("User", "failed: Wiki returned 401 Unauthorized")]
        );
    }

    fn registration(
        client: registrations::Client,
        scope: registrations::Scope,
        args: &[&str],
    ) -> Registration {
        let args: Vec<String> = args.iter().map(|s| (*s).to_owned()).collect();
        Registration {
            client,
            scope,
            name: "wiki".into(),
            command: PathBuf::from(TEST_EXE),
            serve: registrations::parse_serve(&args, None, DEFAULT_PROFILE),
            args,
            env_names: vec![],
            enabled: true,
        }
    }

    #[test]
    fn reregisters_codex_with_the_profile_only() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().join("codex");
        std::fs::create_dir_all(&home).unwrap();
        let args = [
            "serve",
            "--profile",
            "work",
            "--allow-write",
            "--toolsets",
            "pages",
        ];
        std::fs::write(
            codex::config_path(&home),
            format!(
                "[mcp_servers.wiki]\ncommand = {TEST_EXE:?}\nargs = {args:?}\n\
                 tool_timeout_sec = 30\n\n[mcp_servers.wiki.env]\nRUST_LOG = \"info\"\n"
            ),
        )
        .unwrap();
        let mut reg = registration(
            registrations::Client::Codex,
            registrations::Scope::User,
            &args,
        );
        reg.env_names = vec!["RUST_LOG".into()];
        let message = reregister(&reg, Path::new(TEST_EXE), Some(&home), None).unwrap();
        assert!(message.contains("Codex now runs"), "{message}");
        assert!(
            message.contains("Removed options: `--allow-write`, `--toolsets pages`"),
            "{message}"
        );
        assert!(message.contains("tab 2 (Settings)"), "{message}");
        let text = std::fs::read_to_string(codex::config_path(&home)).unwrap();
        assert!(
            text.contains(&format!("args = {:?}\n", reg.repaired_args())),
            "{text}"
        );
        // Остальное в записи осталось.
        assert!(text.contains("tool_timeout_sec = 30"), "{text}");
        assert!(text.contains("RUST_LOG = \"info\""), "{text}");

        let reg = registration(
            registrations::Client::Codex,
            registrations::Scope::User,
            &["serve", "--profile", "work"],
        );
        let message = reregister(&reg, Path::new(TEST_EXE), Some(&home), None).unwrap();
        assert!(!message.contains("Removed options"), "{message}");

        // Запись в виде встроенной таблицы тоже не теряет остальные поля.
        std::fs::write(
            codex::config_path(&home),
            "[mcp_servers]\nwiki = { command = \"wiki-mcp\", env = { RUST_LOG = \"info\" } }\n",
        )
        .unwrap();
        reregister(&reg, Path::new(TEST_EXE), Some(&home), None).unwrap();
        let text = std::fs::read_to_string(codex::config_path(&home)).unwrap();
        let found = registrations::codex_toml(&text, &IDENTITY).unwrap();
        assert_eq!(found.len(), 1, "{text}");
        assert_eq!(found[0].command, Path::new(TEST_EXE));
        assert_eq!(found[0].args, reg.repaired_args());
        assert!(text.contains("RUST_LOG = \"info\""), "{text}");
    }

    /// Записи, которые программа не меняет: инструкция с новой командой.
    #[test]
    fn other_registrations_are_changed_by_hand() {
        let here = Path::new(if cfg!(windows) { r"C:\here" } else { "/here" });
        let elsewhere = if cfg!(windows) {
            r"C:\elsewhere"
        } else {
            "/elsewhere"
        };
        let claude = |scope| {
            registration(
                registrations::Client::ClaudeCode,
                scope,
                &["serve", "--profile", "work", "--allow-write"],
            )
        };
        let mut with_env = claude(registrations::Scope::User);
        with_env.env_names = vec!["RUST_LOG".into()];
        for (reg, reason) in [
            (
                claude(registrations::Scope::Project(elsewhere.into())),
                elsewhere,
            ),
            (claude(registrations::Scope::Local(here.into())), "local"),
            (with_env, "RUST_LOG"),
        ] {
            let err = reregister(&reg, Path::new(TEST_EXE), None, Some(here)).unwrap_err();
            assert!(err.contains(reason), "{err}");
            assert!(err.contains("serve --profile work`"), "{err}");
            assert!(err.contains("Removed options: `--allow-write`"), "{err}");
            assert!(err.contains("tab 2 (Settings)"), "{err}");
        }

        let reg = registration(
            registrations::Client::Codex,
            registrations::Scope::User,
            &["serve", "--http", "--allow-write"],
        );
        let err = reregister(&reg, Path::new(TEST_EXE), None, None).unwrap_err();
        assert!(err.contains("by hand"), "{err}");

        let reg = registration(
            registrations::Client::Codex,
            registrations::Scope::User,
            &["auth", "status"],
        );
        let err = reregister(&reg, Path::new(TEST_EXE), None, None).unwrap_err();
        assert!(err.contains("does not run `wiki-mcp serve`"), "{err}");
    }

    #[test]
    fn identity_matches_serve_defaults() {
        let dir = tempfile::tempdir().unwrap();
        let tokens = MemoryStore::new();
        let adapter = adapter(dir.path(), &tokens);
        let id = adapter.identity();
        assert_eq!(id.exe_stem, "wiki-mcp");
        assert_eq!(id.default_profile, DEFAULT_PROFILE);
        assert_eq!(adapter.service_name(), "Yandex Wiki");
    }
}
