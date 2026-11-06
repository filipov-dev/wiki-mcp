//! Проверки встроенного снимка OpenAPI-спецификации Wiki API.

use std::collections::BTreeSet;

use serde_json::Value;

const METHODS: [&str; 5] = ["get", "post", "put", "patch", "delete"];

fn spec() -> Value {
    serde_json::from_str(wiki_api::UPSTREAM_OPENAPI_JSON)
        .expect("снимок спецификации должен быть корректным JSON")
}

#[test]
fn snapshot_is_openapi_3_1() {
    let spec = spec();
    assert!(
        spec["openapi"]
            .as_str()
            .is_some_and(|version| version.starts_with("3.1")),
        "ожидается OpenAPI 3.1"
    );
}

#[test]
fn snapshot_operation_ids_are_unique() {
    let spec = spec();
    let mut seen = BTreeSet::new();
    let mut count = 0;
    for (path, item) in spec["paths"].as_object().into_iter().flatten() {
        for method in METHODS {
            let Some(op) = item.get(method) else { continue };
            count += 1;
            let id = op["operationId"].as_str().unwrap_or_default();
            assert!(!id.is_empty(), "{method} {path}: нет operationId");
            assert!(
                seen.insert(id.to_owned()),
                "{method} {path}: operationId {id} повторяется"
            );
            assert!(path.starts_with("/v1/"), "{method} {path}: путь не из /v1/");
        }
    }
    assert!(count > 0, "в снимке нет операций");
}
