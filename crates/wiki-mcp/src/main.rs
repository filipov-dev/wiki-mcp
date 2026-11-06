//! Бинарник `wiki-mcp`: CLI и транспорт MCP-сервера Yandex Wiki.
//!
//! Подкоманды (`serve`, `connect`, `auth`) появятся вместе с сервером; пока
//! бинарник умеет только показывать версию.

use clap::Parser;

/// MCP server and CLI for the Yandex Wiki Public API.
#[derive(Parser)]
#[command(name = "wiki-mcp", version, about)]
struct Cli {}

fn main() -> anyhow::Result<()> {
    let _cli = Cli::parse();
    // Спецификация встроена в бинарник; ссылка на неё не даёт линковщику её выбросить.
    let _ = wiki_mcp_core::wiki_api::UPSTREAM_OPENAPI_JSON.len();
    eprintln!("wiki-mcp: the MCP server is not implemented yet, see --help");
    Ok(())
}
