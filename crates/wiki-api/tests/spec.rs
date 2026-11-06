//! Проверки встроенной объединённой OpenAPI-спецификации Wiki API.

use std::collections::BTreeSet;

use serde_json::Value;

const METHODS: [&str; 5] = ["get", "post", "put", "patch", "delete"];

fn spec() -> Value {
    serde_json::from_str(wiki_api::OPENAPI_JSON).expect("спецификация должна быть корректным JSON")
}

fn operations(spec: &Value) -> Vec<(String, &'static str, &Value)> {
    let mut out = Vec::new();
    for (path, item) in spec["paths"].as_object().into_iter().flatten() {
        for method in METHODS {
            if let Some(op) = item.get(method) {
                out.push((path.clone(), method, op));
            }
        }
    }
    out
}

#[test]
fn spec_is_openapi_3_1() {
    let spec = spec();
    assert!(
        spec["openapi"]
            .as_str()
            .is_some_and(|version| version.starts_with("3.1")),
        "ожидается OpenAPI 3.1"
    );
}

#[test]
fn every_operation_has_name_access_level_and_toolset() {
    let spec = spec();
    let toolsets: BTreeSet<&str> = spec["tags"]
        .as_array()
        .expect("tags должен быть списком наборов")
        .iter()
        .filter_map(|tag| tag["name"].as_str())
        .collect();
    let ops = operations(&spec);
    assert!(!ops.is_empty(), "в спецификации нет операций");
    let mut names = BTreeSet::new();
    for (path, method, op) in ops {
        assert!(path.starts_with("/v1/"), "{method} {path}: путь не из /v1/");
        let name = op["operationId"].as_str().unwrap_or_default();
        assert!(!name.is_empty(), "{method} {path}: нет operationId");
        assert!(
            names.insert(name.to_owned()),
            "{method} {path}: имя {name} повторяется"
        );
        let level = op["x-access-level"].as_str();
        assert!(
            matches!(level, Some("read" | "write" | "destructive")),
            "{method} {path}: неизвестный x-access-level {level:?}"
        );
        let tags: Vec<&str> = op["tags"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .collect();
        assert!(
            tags.len() == 1 && toolsets.contains(tags[0]),
            "{method} {path}: у операции должен быть ровно один известный набор, а есть {tags:?}"
        );
    }
}
