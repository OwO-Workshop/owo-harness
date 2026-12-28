#!/usr/bin/env python3
"""Validate share/owo/components/harness.json against .owo-spec/schemas/v2/owo-component.schema.json."""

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


def regex_matches(pattern: str, text: str) -> bool:
    if pattern.endswith("$") and not pattern.endswith(r"\$"):
        pattern = pattern[:-1] + r"\Z"
    return re.search(pattern, text) is not None


def validate_node(value, schema: dict, root_schema: dict, path: str, errors: list[str]) -> None:
    if "$ref" in schema:
        schema = resolve_ref(root_schema, schema["$ref"])

    if "const" in schema:
        expected = schema["const"]
        if type(value) is not type(expected) or value != expected:
            errors.append(f"{path}: expected const {expected!r}, got {value!r}")
            return

    def matches(subschema: dict) -> bool:
        sub_errors: list[str] = []
        validate_node(value, subschema, root_schema, path, sub_errors)
        return not sub_errors

    if "allOf" in schema:
        for idx, branch in enumerate(schema["allOf"]):
            if not isinstance(branch, dict):
                errors.append(f"{path}: allOf[{idx}] is not an object schema")
                continue
            validate_node(value, branch, root_schema, path, errors)

    if "if" in schema and isinstance(schema["if"], dict):
        if matches(schema["if"]):
            then_schema = schema.get("then")
            if isinstance(then_schema, dict):
                validate_node(value, then_schema, root_schema, path, errors)
        else:
            else_schema = schema.get("else")
            if isinstance(else_schema, dict):
                validate_node(value, else_schema, root_schema, path, errors)

    if "not" in schema and isinstance(schema["not"], dict) and matches(schema["not"]):
        errors.append(f"{path}: value matched forbidden 'not' schema")

    if "anyOf" in schema and not any(matches(branch) for branch in schema["anyOf"]):
        errors.append(f"{path}: value failed all 'anyOf' branches")

    if "oneOf" in schema:
        hit_count = sum(1 for branch in schema["oneOf"] if matches(branch))
        if hit_count != 1:
            errors.append(f"{path}: value matched {hit_count} 'oneOf' branches (expected 1)")

    expected_type = schema.get("type")
    if expected_type == "object" or (expected_type is None and isinstance(value, dict)):
        if not isinstance(value, dict):
            errors.append(f"{path}: expected object, got {type(value).__name__}")
            return
        for req in schema.get("required", []):
            if req not in value:
                errors.append(f"{path}: missing required property {req!r}")
        if "maxProperties" in schema and len(value) > schema["maxProperties"]:
            errors.append(f"{path}: property count {len(value)} > maxProperties {schema['maxProperties']}")
        if "propertyNames" in schema and isinstance(schema["propertyNames"], dict):
            pat = schema["propertyNames"].get("pattern")
            if pat:
                for key in value:
                    if not regex_matches(pat, key):
                        errors.append(f"{path}: property name {key!r} does not match {pat!r}")
        props = schema.get("properties", {})
        pattern_props = schema.get("patternProperties", {})
        addl = schema.get("additionalProperties", True)
        pattern_matched: set[str] = set()
        if isinstance(pattern_props, dict):
            for key, subval in value.items():
                for pat, subschema in pattern_props.items():
                    if regex_matches(pat, key) and isinstance(subschema, dict):
                        pattern_matched.add(key)
                        validate_node(subval, subschema, root_schema, f"{path}.{key}", errors)
        if addl is False:
            for key in value:
                if key not in props and key not in pattern_matched:
                    errors.append(f"{path}: unexpected property {key!r}")
        for key, subval in value.items():
            if key in props:
                validate_node(subval, props[key], root_schema, f"{path}.{key}", errors)
            elif isinstance(addl, dict) and key not in pattern_matched:
                validate_node(subval, addl, root_schema, f"{path}.{key}", errors)
    elif expected_type == "array" or (expected_type is None and isinstance(value, list)):
        if not isinstance(value, list):
            errors.append(f"{path}: expected array, got {type(value).__name__}")
            return
        if "minItems" in schema and len(value) < schema["minItems"]:
            errors.append(f"{path}: len {len(value)} < minItems {schema['minItems']}")
        if "maxItems" in schema and len(value) > schema["maxItems"]:
            errors.append(f"{path}: len {len(value)} > maxItems {schema['maxItems']}")
        if "items" in schema and isinstance(schema["items"], dict):
            for idx, item in enumerate(value):
                validate_node(item, schema["items"], root_schema, f"{path}[{idx}]", errors)
    elif expected_type == "string" or (expected_type is None and isinstance(value, str)):
        if not isinstance(value, str):
            errors.append(f"{path}: expected string, got {type(value).__name__}")
            return
        if "minLength" in schema and len(value) < schema["minLength"]:
            errors.append(f"{path}: length {len(value)} < minLength {schema['minLength']}")
        if "maxLength" in schema and len(value) > schema["maxLength"]:
            errors.append(f"{path}: length {len(value)} > maxLength {schema['maxLength']}")
        if "pattern" in schema and not regex_matches(schema["pattern"], value):
            errors.append(f"{path}: {value!r} does not match pattern {schema['pattern']!r}")
        if "enum" in schema and value not in schema["enum"]:
            errors.append(f"{path}: {value!r} not in enum {schema['enum']!r}")
    elif expected_type == "boolean":
        if not isinstance(value, bool):
            errors.append(f"{path}: expected boolean, got {type(value).__name__}")
    elif expected_type == "integer":
        if not isinstance(value, int) or isinstance(value, bool):
            errors.append(f"{path}: expected integer, got {type(value).__name__}")
            return
        if "minimum" in schema and value < schema["minimum"]:
            errors.append(f"{path}: {value} < minimum {schema['minimum']}")
        if "maximum" in schema and value > schema["maximum"]:
            errors.append(f"{path}: {value} > maximum {schema['maximum']}")


def resolve_config_schema(repo_root: str, rel: str):
    direct = os.path.join(repo_root, rel)
    if os.path.isfile(direct):
        return direct
    prefix = "share/owo/"
    if rel.startswith(prefix):
        mirror = os.path.join(repo_root, ".owo-spec", rel[len(prefix) :])
        if os.path.isfile(mirror):
            return mirror
    return None


def validate_manifest_file(manifest_path: str, schema_path: str, repo_root=None) -> list:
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

    if "direct_socket" in manifest:
        errors.append("$.direct_socket: forbidden in OwO v2 component manifests (use owod.sock only)")

    config_schema_rel = manifest.get("config_schema_rel")
    if isinstance(config_schema_rel, str) and config_schema_rel:
        root = repo_root or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        if resolve_config_schema(root, config_schema_rel) is None:
            errors.append(
                f"$.config_schema_rel: {config_schema_rel!r} does not exist under the repo root "
                "or the .owo-spec mirror of a share/owo/ path"
            )

    return errors


def main() -> int:
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    manifest_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
        repo_root, "share", "owo", "components", "harness.json"
    )
    schema_path = sys.argv[2] if len(sys.argv) > 2 else os.path.join(
        repo_root, ".owo-spec", "schemas", "v2", "owo-component.schema.json"
    )
    errors = validate_manifest_file(manifest_path, schema_path, repo_root=repo_root)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    print(f"Component manifest validated: {manifest_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
