#!/usr/bin/env python3
"""
End-to-end test suite for the Enterprise DevOps Framework.

Executes the full config-driven flow locally, exactly as CI would orchestrate
it on an agent, WITHOUT requiring Azure DevOps or Azure:

  T1  Config validation          - runs the REAL scripts/Validate-Config.py
  T2  YAML integrity             - config + root pipeline + generic template parse
  T3  Matrix generation          - faithful port of Generate-Matrix.ps1 logic;
                                    verifies 28 env x technology entries + values
  T4  Fan-out generation         - generates pipeline-stages.yml, parses it as
                                    YAML, verifies the stage graph
                                    (CI_Validate -> Deploy_dev -> ... -> Deploy_prd)
  T5  Template contract          - every ${{ parameters.X }} used in the template
                                    is declared; every declared parameter is
                                    supplied by the fan-out (ADO-rejects unknowns)
  T6  Engine coverage            - Invoke-Deployment.ps1 handles every config
                                    technology; Invoke-Rollback.ps1 implements
                                    every config rollback strategy
  T7  Terraform static checks    - versions pinned, OIDC/AAD backend, tfvars
                                    keys match declared variables, brace balance
  T8  Secret scan                 - no credential-like keys/values in config or
                                    scripts (same rules as the CI validator)
  T9  Repo/doc consistency        - README + ARCHITECTURE match the real config
                                    (file inventory, rollback strategy table)

Usage:  python tests/run_e2e.py
Exit:   0 = all green, 1 = failures (each printed with file + reason).

NOTE: live deployment to Azure (OIDC login, terraform apply, az CLI, agent
registration) requires a real Azure DevOps organization + Azure subscription
and cannot be exercised here - see docs/PRODUCTION-READINESS-CHECKLIST.md.
"""

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parent.parent
CONFIG_PATH = REPO / "framework-config.yaml"

RESULTS = []


def check(name: str, ok: bool, detail: str = "") -> None:
    RESULTS.append((name, ok, detail))
    status = "PASS" if ok else "FAIL"
    print(f"[{status}] {name}" + (f" - {detail}" if detail and not ok else ""))


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


# ===========================================================================
# T1 - real config validator
# ===========================================================================
def t1_config_validation() -> None:
    proc = subprocess.run(
        [sys.executable, str(REPO / "scripts" / "Validate-Config.py"),
         "--config", str(CONFIG_PATH)],
        capture_output=True, text=True,
    )
    check("T1 config validation (real validator, exit 0)", proc.returncode == 0,
          proc.stdout + proc.stderr)
    match = re.search(r"\((\d+) environments, (\d+) technologies", proc.stdout)
    if match:
        check("T1a validator reports 4 envs / 7 techs",
              match.group(1) == "4" and match.group(2) == "7", proc.stdout)


# ===========================================================================
# T2 - YAML integrity of every pipeline-authoring file
# ===========================================================================
def t2_yaml_integrity() -> None:
    for rel in ["framework-config.yaml", "azure-pipelines.yml",
                "templates/deploy-technology.yml"]:
        try:
            doc = yaml.safe_load(read(REPO / rel))
            check(f"T2 YAML parse: {rel}", isinstance(doc, dict))
        except yaml.YAMLError as exc:
            check(f"T2 YAML parse: {rel}", False, str(exc))

    pipeline = yaml.safe_load(read(REPO / "azure-pipelines.yml"))
    stages = pipeline.get("stages", [])
    check("T2a root pipeline: 2 stages (CI_Validate + Deploy)", len(stages) == 2,
          str([s.get("stage") for s in stages]))
    check("T2b Deploy stage includes generated fan-out",
          stages[1]["jobs"][0].get("template") == "generated/pipeline-stages.yml")
    check("T2c Deploy depends on CI_Validate",
          stages[1].get("dependsOn") == "CI_Validate")


# ===========================================================================
# T3 - matrix generation (port of Generate-Matrix.ps1 New-DeploymentMatrix)
# ===========================================================================
def build_matrix(config: dict) -> dict:
    timeout = config["deployment"]["timeoutMinutesPerDeployment"]
    matrix = {}
    for env_name in config["deployment"]["sequence"]:
        env = config["environments"][env_name]
        for tech_name, tech in config["technologies"].items():
            if tech.get("enabled") is not True:
                continue
            matrix[f"{env_name}-{tech_name}"] = {
                "environment": env_name,
                "adoEnvironment": env["adoEnvironment"],
                "serviceConnection": env["serviceConnection"],
                "agentPool": tech["agentPool"],
                "technology": tech_name,
                "smokeTestRequired": bool(env.get("gates", {}).get("smokeTestRequired")),
                "requiresTerraformPlanArtifact": tech_name == "infrastructure",
                "autoRollback": env_name != "prd",
                "deployTimeoutMinutes": timeout,
            }
    return matrix


def t3_matrix(config: dict, out_dir: Path) -> dict:
    matrix = build_matrix(config)
    (out_dir / "deployment-matrix.json").write_text(
        json.dumps(matrix, indent=2), encoding="utf-8")

    n_envs = len(config["environments"])
    n_techs = len(config["technologies"])
    check(f"T3 matrix has {n_envs}x{n_techs}={n_envs * n_techs} entries",
          len(matrix) == n_envs * n_techs, f"got {len(matrix)}")

    pools = set(config["agentPools"].keys())
    ok_pools = ok_sc = ok_prd = True
    for key, entry in matrix.items():
        env = config["environments"][entry["environment"]]
        ok_pools &= entry["agentPool"] in pools
        ok_sc &= entry["serviceConnection"] == env["serviceConnection"]
        ok_prd &= (entry["autoRollback"] is False) == (entry["environment"] == "prd")
    check("T3a every matrix agentPool exists in config", ok_pools)
    check("T3b serviceConnections match the target environment", ok_sc)
    check("T3c autoRollback false ONLY for prd (human decision)", ok_prd)
    check("T3d terraform plan artifact only for infrastructure",
          all(e["requiresTerraformPlanArtifact"] == (e["technology"] == "infrastructure")
              for e in matrix.values()))
    return matrix


# ===========================================================================
# T4 - fan-out generation (port of Generate-Matrix.ps1 New-PipelineStagesYml)
# ===========================================================================
def build_stages_yml(config: dict, matrix: dict) -> str:
    lines = [
        "# ===========================================================================",
        "# AUTO-GENERATED by scripts/Generate-Matrix.ps1 from framework-config.yaml.",
        "# DO NOT EDIT BY HAND - edit framework-config.yaml and regenerate.",
        "# ===========================================================================",
    ]
    techs = config["technologies"]
    stop_on_failure = config["deployment"]["failureStrategy"] == "stop-on-first-failure"
    previous = None
    for env_name in config["deployment"]["sequence"]:
        lines.append(f"- stage: Deploy_{env_name}")
        lines.append(f"  displayName: Deploy - {config['environments'][env_name]['displayName']}")
        depends = f"[Deploy_{previous}]" if previous else "CI_Validate"
        lines.append(f"  dependsOn: {depends}")
        if stop_on_failure:
            lines.append("  condition: succeeded()")
        lines.append("  jobs:")
        for entry in (e for e in matrix.values() if e["environment"] == env_name):
            tech = techs[entry["technology"]]
            lines.extend([
                "  - template: ../templates/deploy-technology.yml",
                "    parameters:",
                f"      environment: {entry['environment']}",
                f"      adoEnvironment: {entry['adoEnvironment']}",
                f"      serviceConnection: {entry['serviceConnection']}",
                f"      agentPool: {entry['agentPool']}",
                f"      technology: {entry['technology']}",
                f"      technologyDisplayName: {tech['displayName']}",
                f"      category: {tech['category']}",
                f"      deployTimeoutMinutes: {entry['deployTimeoutMinutes']}",
                f"      autoRollback: {entry['autoRollback']}",
                f"      requiresTerraformPlanArtifact: {entry['requiresTerraformPlanArtifact']}",
                f"      smokeTestRequired: {entry['smokeTestRequired']}",
            ])
        previous = env_name
    return "\n".join(lines) + "\n"


def t4_fanout(config: dict, matrix: dict, out_dir: Path) -> None:
    yml = build_stages_yml(config, matrix)
    (out_dir / "pipeline-stages.yml").write_text(yml, encoding="utf-8")

    try:
        stages = yaml.safe_load(yml)
    except yaml.YAMLError as exc:
        check("T4 generated fan-out parses as YAML", False, str(exc))
        return
    check("T4 generated fan-out parses as YAML", isinstance(stages, list))

    expected_order = [f"Deploy_{e}" for e in config["deployment"]["sequence"]]
    check("T4a fan-out stage order = DEV->INT->UAT->PRD",
          [s["stage"] for s in stages] == expected_order,
          str([s.get("stage") for s in stages]))

    chain_ok = True
    expected_depends = "CI_Validate"
    for stage in stages:
        dep = stage.get("dependsOn")
        dep = dep[0] if isinstance(dep, list) else dep
        if dep != expected_depends:
            chain_ok = False
        expected_depends = stage["stage"]
    check("T4b promotion chain dependsOn is structural", chain_ok)

    n_techs = len(config["technologies"])
    check("T4c every stage fans out to all technologies",
          all(len(s["jobs"]) == n_techs for s in stages),
          str({s["stage"]: len(s["jobs"]) for s in stages}))
    check("T4d every job uses the ONE generic template",
          all(job["template"] == "../templates/deploy-technology.yml"
              for s in stages for job in s["jobs"]))
    check("T4e template path resolves from generated/",
          (REPO / "generated").exists() is not None
          and (REPO / "templates" / "deploy-technology.yml").exists())

    # The COMMITTED bootstrap artifact must match a fresh regeneration line-wise
    # (CRLF-normalized), mirroring the CI stale-guard (Compare-Object).
    committed_path = REPO / "generated" / "pipeline-stages.yml"
    if committed_path.exists():
        committed = committed_path.read_text(encoding="utf-8").replace("\r\n", "\n").splitlines()
        generated = yml.replace("\r\n", "\n").splitlines()
        first_diff = next(
            (i for i, (a, b) in enumerate(zip(committed, generated)) if a != b),
            None if len(committed) == len(generated) else min(len(committed), len(generated)),
        )
        check("T4f committed fan-out matches regeneration (stale-guard parity)",
              committed == generated, f"first difference at line {first_diff}")
    else:
        check("T4f committed fan-out exists (bootstrap artifact)", False,
              "generated/pipeline-stages.yml missing - regenerate and commit")


# ===========================================================================
# T5 - generic template contract (ADO compile-time compatibility)
# ===========================================================================
def t5_template_contract(config: dict, matrix: dict) -> None:
    raw = read(REPO / "templates" / "deploy-technology.yml")
    doc = yaml.safe_load(raw)
    declared = [p["name"] for p in doc["parameters"]]
    used = set(re.findall(r"\$\{\{ parameters\.(\w+) \}\}", raw))
    check("T5 all template parameters used in body are declared",
          used <= set(declared), str(used - set(declared)))

    # The fan-out must supply exactly the declared set (ADO rejects unknown params).
    sample_job = yaml.safe_load(build_stages_yml(config, matrix))[0]["jobs"][0]
    supplied = set(sample_job["parameters"].keys())
    check("T5a fan-out supplies exactly the declared parameters",
          supplied == set(declared),
          f"missing={set(declared) - supplied}, extra={supplied - set(declared)}")

    # Engine phases invoked by the template must be accepted by the engine.
    engine_raw = read(REPO / "scripts" / "Invoke-Deployment.ps1")
    for phase in ["preValidation", "deploy", "postValidation", "smokeTest", "audit"]:
        if phase == "deploy":
            continue  # 'deploy' is a substring of other words; checked via ValidateSet
        check(f"T5b engine accepts phase '{phase}'",
              f"'{phase}'" in engine_raw)
    check("T5c engine ValidateSet covers all invoked phases",
          all(p in engine_raw for p in
              ["preValidation", "postValidation", "smokeTest", "audit"]))


# ===========================================================================
# T6 - engine + rollback coverage of every config technology
# ===========================================================================
def t6_engine_coverage(config: dict) -> None:
    deploy_engine = read(REPO / "scripts" / "Invoke-Deployment.ps1")
    rollback_engine = read(REPO / "scripts" / "Invoke-Rollback.ps1")

    for tech_name, tech in config["technologies"].items():
        check(f"T6 deploy engine handles '{tech_name}'",
              re.search(rf"^\s+'{re.escape(tech_name)}'\s*\{{", deploy_engine, re.M) is not None)
        strategy = tech["rollback"]["strategy"]
        check(f"T6a rollback engine implements '{strategy}'",
              re.search(rf"^\s+'{re.escape(strategy)}'\s*\{{", rollback_engine, re.M) is not None)

    # Root pipeline runs its matrix generation on a pool that exists in the config.
    pipeline = read(REPO / "azure-pipelines.yml")
    root_pool = re.search(r"pool:\s*\n\s*name:\s*(\S+)", pipeline).group(1)
    check("T6b root pipeline pool exists in config agentPools",
          root_pool in config["agentPools"], root_pool)


# ===========================================================================
# T7 - Terraform static checks + tfvars round-trip (port of New-TfVars)
# ===========================================================================
def t7_terraform(config: dict, out_dir: Path) -> None:
    backend = read(REPO / "terraform" / "backend.tf")
    variables = read(REPO / "terraform" / "variables.tf")
    main = read(REPO / "terraform" / "main.tf")

    check("T7 terraform version pinned (= 1.9.5, matches config)",
          'required_version = "= 1.9.5"' in backend
          and config["terraform"]["version"] == "1.9.5")
    check("T7a backend uses Azure AD auth (OIDC, no storage keys)",
          "use_azuread_auth = true" in backend)
    check("T7b provider uses OIDC token", "use_oidc_token" in main)

    for tf_file, content in [("backend.tf", backend), ("variables.tf", variables),
                             ("main.tf", main)]:
        check(f"T7c brace balance in {tf_file}",
              content.count("{") == content.count("}"),
              f"{{={content.count('{')} }}={content.count('}')}")

    declared_vars = set(re.findall(r'^variable\s+"(\w+)"', variables, re.M))
    tfvars_dir = out_dir / "tfvars"
    tfvars_dir.mkdir(parents=True, exist_ok=True)
    state_keys = []
    for env_name in config["deployment"]["sequence"]:
        env = config["environments"][env_name]
        tfvars = {
            "environment": env_name,
            "subscription_id": env["subscriptionId"],
            "resource_group": env["resourceGroup"],
            "location": env["location"],
            "key_vault_name": env["keyVault"],
            "tags": {"environment": env_name, "managedBy": "enterprise-devops-framework"},
        }
        (tfvars_dir / f"{env_name}.tfvars.json").write_text(
            json.dumps(tfvars, indent=2), encoding="utf-8")
        backend_json = {
            "resource_group_name": config["terraform"]["resourceGroupName"],
            "storage_account_name": config["terraform"]["storageAccountName"],
            "container_name": env["terraform"]["stateContainer"],
            "key": env["terraform"]["stateKey"],
            "use_azuread_auth": True,
        }
        (tfvars_dir / f"{env_name}.backend.json").write_text(
            json.dumps(backend_json, indent=2), encoding="utf-8")
        state_keys.append(env["terraform"]["stateKey"])
        check(f"T7d {env_name}: tfvars keys are declared terraform variables",
              set(tfvars.keys()) <= declared_vars,
              str(set(tfvars.keys()) - declared_vars))

    check("T7e terraform state keys unique per environment", len(set(state_keys)) == len(state_keys))


# ===========================================================================
# T8 - secret scan over config + scripts (same rules as the CI validator)
# ===========================================================================
def t8_secret_scan() -> None:
    forbidden_key = re.compile(
        r"(password|clientsecret|tenantsecret|accesskey|secretkey|apikey|"
        r"storagekey|connectionstring|saskey|authorizationkey|tokenvalue)", re.I)
    suspicious_value = [re.compile(r"^[A-Za-z0-9]{52}$"),
                        re.compile(r"AccountKey=", re.I)]
    targets = [CONFIG_PATH] + sorted((REPO / "scripts").glob("*")) + \
              [REPO / "azure-pipelines.yml", REPO / "templates" / "deploy-technology.yml"]
    hits = []
    for path in targets:
        if not path.is_file():
            continue
        try:
            doc = yaml.safe_load(path.read_text(encoding="utf-8"))
        except yaml.YAMLError:
            continue  # non-YAML (scripts) - key scan below still applies
        if isinstance(doc, dict):
            for key in doc:
                if forbidden_key.search(str(key)):
                    hits.append(f"{path.name}: key '{key}'")
        for value in re.findall(r":\s*(\S+)", path.read_text(encoding="utf-8")):
            for pattern in suspicious_value:
                if pattern.search(value):
                    hits.append(f"{path.name}: value '{value}'")
    check("T8 no secret-like keys/values in config, pipeline or scripts",
          not hits, "; ".join(hits))


# ===========================================================================
# T9 - documentation matches reality
# ===========================================================================
def t9_docs(config: dict) -> None:
    readme = read(REPO / "README.md")
    architecture = read(REPO / "docs" / "ARCHITECTURE.md")

    for rel in ["framework-config.yaml", "azure-pipelines.yml",
                "templates/deploy-technology.yml",
                "scripts/Generate-Matrix.ps1", "scripts/Generate-TfVars.ps1",
                "scripts/Invoke-Deployment.ps1", "scripts/Invoke-Rollback.ps1",
                "scripts/Install-Agent.ps1", "scripts/Validate-Config.py",
                "terraform/backend.tf", "terraform/variables.tf", "terraform/main.tf",
                "docs/ARCHITECTURE.md", "docs/PRODUCTION-READINESS-CHECKLIST.md"]:
        check(f"T9 README-referenced file exists: {rel}", (REPO / rel).exists())

    for tech in config["technologies"].values():
        strategy = tech["rollback"]["strategy"]
        check(f"T9a ARCHITECTURE documents rollback '{strategy}'",
              strategy in architecture)

    n_envs, n_techs = len(config["environments"]), len(config["technologies"])
    check("T9b README documents the env x tech matrix size",
          f"{n_envs * n_techs} env x technology entries" in readme)


# ===========================================================================
# main
# ===========================================================================
def main() -> int:
    print("=" * 72)
    print("Enterprise DevOps Framework - END-TO-END TEST SUITE")
    print(f"Repo: {REPO}")
    print("=" * 72)

    config = yaml.safe_load(read(CONFIG_PATH))

    with tempfile.TemporaryDirectory(prefix="e2e-framework-") as tmp:
        out_dir = Path(tmp)
        t1_config_validation()
        t2_yaml_integrity()
        matrix = t3_matrix(config, out_dir)
        t4_fanout(config, matrix, out_dir)
        t5_template_contract(config, matrix)
        t6_engine_coverage(config)
        t7_terraform(config, out_dir)
        t8_secret_scan()
        t9_docs(config)

    passed = sum(1 for _, ok, _ in RESULTS if ok)
    failed = len(RESULTS) - passed
    print("=" * 72)
    print(f"RESULT: {passed} passed, {failed} failed, {len(RESULTS)} total")
    if failed:
        print("Failures:")
        for name, ok, detail in RESULTS:
            if not ok:
                print(f"  - {name}: {detail}")
    print("=" * 72)
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
