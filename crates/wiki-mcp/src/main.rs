//! Бинарник `wiki-mcp`: CLI и транспорт MCP-сервера Yandex Wiki.
//!
//! `main` только разбирает аргументы и вызывает модуль подкоманды из [`cli`]. Подкоманды
//! `serve` и `connect` появятся вместе с сервером и регистрацией в MCP-клиентах.

// `browser` и большая часть `oauth` нужны подкоманде `connect`, которая появится позже;
// `auth` пока берёт из них только ссылку авторизации.
#[allow(dead_code)]
mod browser;
mod cli;
mod login;
#[allow(dead_code)]
mod oauth;
mod profiles;
mod ui;
mod verify;

use clap::{Parser, Subcommand};

/// MCP server and CLI for the Yandex Wiki Public API.
#[derive(Debug, Parser)]
#[command(name = "wiki-mcp", version, about)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Manage stored tokens and Wiki organizations of profiles.
    #[command(subcommand)]
    Auth(cli::auth::AuthCommand),
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // Спецификация встроена в бинарник; ссылка на неё не даёт линковщику её выбросить.
    let _ = wiki_mcp_core::wiki_api::OPENAPI_JSON.len();
    match Cli::parse().command {
        Command::Auth(command) => cli::auth::run(command).await,
    }
}
