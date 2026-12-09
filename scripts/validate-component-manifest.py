#!/usr/bin/env python3
"""Validate share/owo/components/harness.json against .owo-spec/schemas/v1/component-manifest.schema.json."""

import json
import os
import re
import sys


def resolve_ref(root_schema: dict, ref: str) -> dict:
    if not ref.startswith("#/"):
        raise ValueError(f"unsupported $ref: {ref}")
    node = root_schema
    for part in ref[2:].split("/"):
        if not isinstance(node, dict) or part not in node:
            raise ValueError(f"unresolved $ref: {ref}")
        node = node[part]
    return node


# shortcut: validates only the Draft 2020-12 subset used by component-manifest.schema.json; upgrade to jsonschema if schema adds arrays or combinators.
def validate_node(value, schema: dict, root_schema: dict, path: str, errors: list[str]) -> None:
    if "$ref" in schema:
        schema = resolve_ref(root_schema, schema["$ref"])

    if "const" in schema:
        expected = schema["const"]
        if type(value) is not type(expected) or value != expected:
            errors.append(f"{path}: expected const {expected!r}, got {value!r}")
            return

    expected_type = schema.get("type")
    if expected_type == "object":
        if not isinstance(value, dict):
            errors.append(f"{path}: expected object, got {type(value).__name__}")
            return
        for req in schema.get("required", []):
            if req not in value:
                errors.append(f"{path}: missing required property {req!r}")
        props = schema.get("properties", {})
        if schema.get("additionalProperties") is False:
            for key in value:
                if key not in props:
                    errors.append(f"{path}: unexpected property {key!r}")
        for key, subval in value.items():
            if key in props:
                validate_node(subval, props[key], root_schema, f"{path}.{key}", errors)
    elif expected_type == "string":
        if not isinstance(value, str):
            errors.append(f"{path}: expected string, got {type(value).__name__}")
            return
        if "minLength" in schema and len(value) < schema["minLength"]:
            errors.append(f"{path}: length {len(value)} < minLength {schema['minLength']}")
        if "maxLength" in schema and len(value) > schema["maxLength"]:
            errors.append(f"{path}: length {len(value)} > maxLength {schema['maxLength']}")
        if "pattern" in schema and not re.search(schema["pattern"], value):
            errors.append(f"{path}: {value!r} does not match pattern {schema['pattern']!r}")
        if "enum" in schema and value not in schema["enum"]:
            errors.append(f"{path}: {value!r} not in enum {schema['enum']!r}")
        if "not" in schema and isinstance(schema["not"], dict) and "pattern" in schema["not"]:
            if re.search(schema["not"]["pattern"], value):
                errors.append(f"{path}: {value!r} matched forbidden pattern {schema['not']['pattern']!r}")
    elif expected_type == "boolean":
        if not isinstance(value, bool):
            errors.append(f"{path}: expected boolean, got {type(value).__name__}")
    elif expected_type == "integer":
        if not isinstance(value, int) or isinstance(value, bool):
            errors.append(f"{path}: expected integer, got {type(value).__name__}")


def validate_manifest_file(manifest_path: str, schema_path: str) -> list[str]:
    errors: list[str] = []
    try:
        with open(schema_path, "r", encoding="utf-8") as fh:
            schema = json.load(fh)
    except (OSError, json.JSONDecodeError) as err:
        return [f"failed to load schema {schema_path}: {err}"]

    try:
        with open(manifest_path, "r", encoding="utf-8") as fh:
            manifest = json.load(fh)
    except (OSError, json.JSONDecodeError) as err:
        return [f"failed to load manifest {manifest_path}: {err}"]

    validate_node(manifest, schema, schema, "$", errors)
    if not isinstance(manifest, dict):
        return errors

    stem = os.path.splitext(os.path.basename(manifest_path))[0]
    service_id = manifest.get("service_id")
    if service_id != stem:
        errors.append(f"$.service_id: {service_id!r} must match manifest filename stem {stem!r}")

    config_file = manifest.get("config_file")
    if config_file is not None and config_file != f"{service_id}.toml":
        errors.append(f"$.config_file: {config_file!r} must equal '{service_id}.toml'")

    direct_socket = manifest.get("direct_socket")
    if isinstance(direct_socket, str) and len(direct_socket.encode("utf-8")) > 103:
        errors.append("$.direct_socket: UTF-8 byte length exceeds 103-byte SUN_LEN limit")

    return errors


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    manifest_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        repo_root, "share", "owo", "components", "harness.json"
    )
    schema_path = sys.argv[2] if len(sys.argv) > 2 else os.path.join(
        repo_root, ".owo-spec", "schemas", "v1", "component-manifest.schema.json"
    )
    errors = validate_manifest_file(manifest_path, schema_path)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    print(f"Component manifest validated: {manifest_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
