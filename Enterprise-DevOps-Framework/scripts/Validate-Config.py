#!/usr/bin/env python3
"""
Enterprise DevOps Framework - master config validator.

Validates framework-config.yaml (the single source of truth) before anything
consumes it. Runs automatically in the CI_Validate stage of azure-pipelines.yml.

Checks:
  1. SCHEMA       - required sections, required fields, correct types.
  2. SEQUENCE     - deployment.sequence == environments keys, in order, and the
                    order is DEV -> INT -> UAT -> PRD.
  3. CROSS-REFS   - every agentPool referenced by an environment or technology
                    exists in agentPools; approval types are valid; manual
                    approvals have approvers.
  4. SECRET LEAKS - rejects password/clientSecret/tenantSecret style keys or
                    base64/PAT-like values anywhere in the config.

Usage:
    python scripts/Validate-Config.py --config framework-config.yaml
Exit codes: 0 = valid, 1 = validation failures (printed as a consolidated list).
"""

import argparse
import re
import sys

try:
    import yaml
except ImportError:
    sys.exit("PyYAML is required: pip install pyyaml")

REQUIRED_SECTIONS = [
    "metadata", "deployment", "environments", "agentPools",
    "technologies", "ci", "security", "monitoring", "terraform",
]

REQUIRED_ENV_FIELDS = [
    "displayName", "subscriptionId", "resourceGroup", "location", "keyVault",
    "serviceConnection", "adoEnvironment", "agentPool", "terraform",
    "variables", "approvals",
]

REQUIRED_TECH_FIELDS = [
    "displayName", "category", "repository", "agentPool", "enabled",
    "build", "deploy", "rollback",
]

VALID_APPROVAL_TYPES = {"automatic", "automatic-after-previous", "manual"}
EXPECTED_SEQUENCE = ["dev", "int", "uat", "prd"]

# Keys that must NEVER appear in the config - secrets live in Key Vault only.
FORBIDDEN_KEY_PATTERN = re.compile(
    r"(password|clientsecret|tenantsecret|accesskey|secretkey|apikey|"
    r"storagekey|connectionstring|saskey|authorizationkey|tokenvalue)",
    re.IGNORECASE,
)
# Looks like a leaked credential VALUE (PAT / storage key / JWT).
SUSPICIOUS_VALUE_PATTERNS = [
    re.compile(r"^[A-Za-z0-9]{52}$"),           # classic 52-char Azure DevOps PAT
    re.compile(r"^eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}$"),  # JWT
    re.compile(r"AccountKey=", re.IGNORECASE),   # storage connection string
]

errors = []


def fail(msg: str) -> None:
    errors.append(msg)


def check_no_secrets(node, path: str) -> None:
    """Recursively reject secret-like keys or credential-looking values."""
    if isinstance(node, dict):
        for key, value in node.items():
            key_path = f"{path}.{key}" if path else str(key)
            if FORBIDDEN_KEY_PATTERN.search(str(key)):
                fail(f"secret-like key not allowed in config: {key_path} "
                     "(secrets belong in Azure Key Vault, referenced by name)")
            if isinstance(value, str) and not str(key).lower().endswith("keyvault"):
                for pattern in SUSPICIOUS_VALUE_PATTERNS:
                    if pattern.search(value):
                        fail(f"suspicious credential-like value at {key_path} - remove it and store in Key Vault")
            check_no_secrets(value, key_path)
    elif isinstance(node, list):
        for index, item in enumerate(node):
            check_no_secrets(item, f"{path}[{index}]")


def validate(config: dict) -> None:
    # --- 1. SCHEMA ---------------------------------------------------------
    for section in REQUIRED_SECTIONS:
        if section not in config:
            fail(f"missing required section: '{section}'")
    if errors:
        return  # nothing else can be checked meaningfully

    environments = config["environments"] or {}
    agent_pools = config["agentPools"] or {}
    technologies = config["technologies"] or {}

    for env_name, env in environments.items():
        for field in REQUIRED_ENV_FIELDS:
            if field not in (env or {}):
                fail(f"environments.{env_name}: missing field '{field}'")

    for tech_name, tech in technologies.items():
        for field in REQUIRED_TECH_FIELDS:
            if field not in (tech or {}):
                fail(f"technologies.{tech_name}: missing field '{field}'")

    if not isinstance(config.get("deployment", {}).get("sequence"), list):
        fail("deployment.sequence must be a list")

    # --- 2. SEQUENCE -------------------------------------------------------
    sequence = config["deployment"].get("sequence", [])
    if sequence != EXPECTED_SEQUENCE:
        fail(f"deployment.sequence {sequence} must be exactly {EXPECTED_SEQUENCE} "
             "(DEV -> INT -> UAT -> PRD promotion order)")
    if sorted(environments.keys()) != sorted(sequence):
        fail(f"deployment.sequence {sequence} must contain exactly the environments keys "
             f"{sorted(environments.keys())}")

    # --- 3. CROSS-REFERENCES -----------------------------------------------
    for env_name, env in environments.items():
        if env.get("agentPool") and env["agentPool"] not in agent_pools:
            fail(f"environments.{env_name}.agentPool '{env['agentPool']}' not defined in agentPools")

        approvals = env.get("approvals", {}) or {}
        approval_type = approvals.get("type")
        if approval_type not in VALID_APPROVAL_TYPES:
            fail(f"environments.{env_name}.approvals.type '{approval_type}' invalid; "
                 f"allowed: {sorted(VALID_APPROVAL_TYPES)}")
        if approval_type == "manual" and not approvals.get("approvers"):
            fail(f"environments.{env_name}: manual approval requires at least one approver")

        tf = env.get("terraform", {}) or {}
        if not tf.get("stateKey") or not tf.get("stateContainer"):
            fail(f"environments.{env_name}.terraform needs stateKey and stateContainer")

    for tech_name, tech in technologies.items():
        if tech.get("agentPool") and tech["agentPool"] not in agent_pools:
            fail(f"technologies.{tech_name}.agentPool '{tech['agentPool']}' not defined in agentPools")
        if not (tech.get("rollback", {}) or {}).get("strategy"):
            fail(f"technologies.{tech_name}.rollback.strategy is required")

    # Production pool must never run PR workloads.
    prd_pool = environments.get("prd", {}).get("agentPool")
    if prd_pool and agent_pools.get(prd_pool, {}).get("runPullRequests") is True:
        fail(f"agentPools.{prd_pool}.runPullRequests must be false (untrusted PR code "
             "must never run on production agents)")

    # --- 4. SECRET LEAKS ----------------------------------------------------
    check_no_secrets(config, "")


def main() -> int:
    parser = argparse.ArgumentParser(description="Validate the master framework config")
    parser.add_argument("--config", default="framework-config.yaml", help="path to framework-config.yaml")
    args = parser.parse_args()

    try:
        with open(args.config, "r", encoding="utf-8") as handle:
            config = yaml.safe_load(handle)
    except FileNotFoundError:
        print(f"FAIL: config not found: {args.config}")
        return 1
    except yaml.YAMLError as exc:
        print(f"FAIL: YAML syntax error: {exc}")
        return 1

    if not isinstance(config, dict):
        print("FAIL: config root must be a mapping")
        return 1

    validate(config)

    if errors:
        print(f"framework-config.yaml: {len(errors)} validation error(s):")
        for error in errors:
            print(f"  - {error}")
        return 1

    envs = len(config["environments"])
    techs = len(config["technologies"])
    print(f"OK: framework-config.yaml is valid ({envs} environments, {techs} technologies, "
          f"sequence {config['deployment']['sequence']}).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
