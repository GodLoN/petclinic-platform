#!/usr/bin/env python3
"""Checks behind scripts/validate-helm.sh. Read-only: renders locally, never installs anything."""
import argparse, copy, os, re, shutil, subprocess, sys, tempfile
import yaml

SERVICES = ["config-server", "discovery-server", "api-gateway", "customers-service",
            "visits-service", "vets-service", "genai-service", "admin-server"]
DB = {"customers-service", "visits-service", "vets-service"}
BASELINE_DEFAULT = "k8s/.rendered/helm-baseline-3d00a6b/manifests.yaml"
# service: (Deployment replicas or None when an HPA owns it, (min, max, cpu) or None, minAvailable or None)
PROD = {
    "config-server": (2, None, 1),
    "discovery-server": (1, None, None),
    "api-gateway": (None, (2, 6, 70), 1),
    "customers-service": (None, (2, 4, 70), 1),
    "visits-service": (None, (2, 4, 70), 1),
    "vets-service": (None, (2, 4, 70), 1),
    "genai-service": (None, (1, 3, 70), None),
    "admin-server": (1, None, None),
}
# The committed example: this annotation is rendered for these services and no others.
SCRAPE = "prometheus.io/scrape"
SCRAPED = {"api-gateway": "true"}
ALLOWED_KINDS = {"ServiceAccount", "ConfigMap", "Service", "Deployment",
                 "HorizontalPodAutoscaler", "PodDisruptionBudget"}

p = argparse.ArgumentParser(prog="validate-helm.sh")
p.add_argument("--root", required=True, help=argparse.SUPPRESS)
p.add_argument("--env", choices=["dev", "prod"])
p.add_argument("--service", choices=SERVICES)
p.add_argument("--baseline")
p.add_argument("--require-baseline", action="store_true")
p.add_argument("--skip-client-dry-run", action="store_true")
a = p.parse_args()

ROOT = a.root
CHART = f"{ROOT}/helm/petclinic-service"
FIX = f"{ROOT}/scripts/helm-validate/fixtures"
TMP = tempfile.mkdtemp(prefix="validate-helm.")
ENVS = [a.env] if a.env else ["dev", "prod"]
SELECTED = [a.service] if a.service else SERVICES
results = {"PASS": 0, "FAIL": 0, "SKIP": 0}
SECRETIVE = []  # run-time values that must never be printed


def clean(text):
    for value, label in SECRETIVE:
        text = text.replace(value, label)
    return text


def report(status, name, detail=""):
    results[status] += 1
    print(f"{status}  {name}" + (f"\n      {clean(detail)[:900]}" if detail else ""))


def check(ok, name, detail=""):
    report("PASS" if ok else "FAIL", name, "" if ok else detail)


def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)


def load(text):
    return [d for d in yaml.safe_load_all(text) if d]


def values_args(env, service, runtime, extra=()):
    files = [f"{ROOT}/helm-values/{service}.yaml", f"{ROOT}/helm-values/{env}.yaml", runtime, *extra]
    return [x for f in files for x in ("-f", f)]


def template(env, service, runtime, extra=(), namespace=None, release=None, sets=()):
    return run(["helm", "template", release or service, CHART, "-n", namespace or f"petclinic-{env}",
                *values_args(env, service, runtime, extra), *sets])


def temp_values(name, data):
    path = f"{TMP}/{name}.yaml"
    with open(path, "w") as f:
        yaml.safe_dump(data, f)
    return path


def index(docs):
    return {(d["kind"], d["metadata"]["name"]): d for d in docs}


def diff_paths(want, got, path=""):
    if isinstance(want, dict) and isinstance(got, dict):
        out = []
        for k in sorted(set(want) | set(got)):
            if k not in want:
                out.append(f"{path}.{k}: unexpected {got[k]!r}")
            elif k not in got:
                out.append(f"{path}.{k}: missing {want[k]!r}")
            else:
                out += diff_paths(want[k], got[k], f"{path}.{k}")
        return out
    if isinstance(want, list) and isinstance(got, list) and len(want) == len(got):
        return [x for i, (w, g) in enumerate(zip(want, got)) for x in diff_paths(w, g, f"{path}[{i}]")]
    return [] if want == got else [f"{path}: expected {want!r}, got {got!r}"]


TRACED = {"api-gateway", "customers-service", "visits-service", "vets-service", "genai-service"}


def expected_from_kustomize(docs, service, sampling):
    """Apply ONLY the explained packaging differences to the Kustomize objects of one service."""
    mine = [copy.deepcopy(d) for d in docs
            if d["metadata"].get("labels", {}).get("app.kubernetes.io/name") == service]
    old_cm = [d["metadata"]["name"] for d in mine if d["kind"] == "ConfigMap"]
    assert len(old_cm) == 1 and re.fullmatch(rf"{service}-config-[a-z0-9]+", old_cm[0]), old_cm
    for d in mine:
        labels = [d["metadata"]["labels"]]
        if d["kind"] == "Deployment":
            labels.append(d["spec"]["template"]["metadata"]["labels"])
        for item in labels:
            item.pop("petclinic.io/rendered", None)                      # D1 render-script guard label
            if item.get("app.kubernetes.io/managed-by") == "kubectl":
                item["app.kubernetes.io/managed-by"] = "Helm"            # D2 owner label
        if d["kind"] == "ConfigMap":
            d["metadata"]["name"] = f"{service}-config"                  # D3 stable ConfigMap name
            if service in TRACED:                                        # D7 observability settings (PETPLAT-57/60)
                d["data"].update({
                    "MANAGEMENT_TRACING_EXPORT_ZIPKIN_ENDPOINT": "http://zipkin.tracing:9411/api/v2/spans",
                    "MANAGEMENT_TRACING_SAMPLING_PROBABILITY": sampling,
                    "MANAGEMENT_METRICS_DISTRIBUTION_PERCENTILES_HISTOGRAM_HTTP_SERVER_REQUESTS": "true"})
        if d["kind"] == "Deployment":
            refs = d["spec"]["template"]["spec"]["containers"][0]["envFrom"]
            assert refs == [{"configMapRef": {"name": old_cm[0]}}], refs
            refs[0]["configMapRef"]["name"] = f"{service}-config"        # D3
    return index(mine)


def declared_annotations(service):
    """podAnnotations committed in the service file (D5). The chart validates them."""
    return yaml.safe_load(open(f"{ROOT}/helm-values/{service}.yaml")).get("podAnnotations") or {}


def strip_checksum(objects, service):
    got = copy.deepcopy(objects)
    meta = got[("Deployment", service)]["spec"]["template"]["metadata"]
    annotations = meta.pop("annotations", {})                            # D4 config checksum
    extra = dict(annotations)
    checksum = extra.pop("checksum/config", "")                          # D4
    ok = extra == declared_annotations(service) and re.fullmatch(r"[0-9a-f]{64}", checksum)        # D5
    return got, bool(ok)


def ci_selected_image(objects, service, registry):
    """D6: a tag written by CI to dev.yaml replaces the reference image of that service."""
    image = yaml.safe_load(open(f"{ROOT}/helm-values/dev.yaml"))["perService"].get(service, {}).get("image", {})
    if "tag" not in image or "digest" in image:
        return objects
    own = f"{registry}/petclinic-dev/{service}"
    pod = objects[("Deployment", service)]["spec"]["template"]["spec"]
    for container in pod["containers"] + pod.get("initContainers", []):
        if re.match(re.escape(own) + "[@:]", container["image"]):
            container["image"] = f"{own}:{image['tag']}"
    return objects


def kustomize_dev(overlay, registry, host):
    """Build a dev overlay from the committed sources with the given values, in a temporary copy."""
    work = tempfile.mkdtemp(dir=TMP)
    for d in ("base", "components", "overlays"):
        shutil.copytree(f"{ROOT}/k8s/{d}", f"{work}/{d}")
    for base, _, files in os.walk(work):
        for name in files:
            if name.endswith(".yaml"):
                path = os.path.join(base, name)
                text = open(path).read()
                new = (text.replace("ECR_REGISTRY.invalid", registry).replace("RDS_ENDPOINT.invalid", host)
                       .replace("NOT RENDERED.invalid", "true-via-render-script"))
                if new != text:
                    open(path, "w").write(new)
    out = run(["kubectl", "kustomize", f"{work}/overlays/{overlay}"])
    assert out.returncode == 0, clean(out.stderr)
    return load(out.stdout)


# --- dev run-time values -------------------------------------------------------------------------
baseline_path = a.baseline or f"{ROOT}/{BASELINE_DEFAULT}"
baseline = None
dev_runtime = f"{FIX}/dev.yaml"
if "dev" in ENVS and os.path.isfile(baseline_path):
    baseline = load(open(baseline_path).read())
    registries = {d["spec"]["template"]["spec"]["containers"][0]["image"].split("/")[0]
                  for d in baseline if d["kind"] == "Deployment"}
    hosts = set(re.findall(r"jdbc:mysql://([^:/]+):3306", open(baseline_path).read()))
    assert len(registries) == 1 and len(hosts) == 1, "baseline must contain one registry and one database host"
    registry, db_host = registries.pop(), hosts.pop()
    SECRETIVE += [(registry, "<registry>"), (db_host, "<db-host>")]
    dev_runtime = temp_values("dev-runtime", {"image": {"registry": registry}, "database": {"host": db_host}})
    print(f"dev values: registry and database host taken from the preserved baseline ({os.path.relpath(baseline_path, ROOT)})")
    source = index(kustomize_dev("dev", registry, db_host))
    check(source == index(baseline), "[dev] baseline equals a build of the current k8s/ dev sources",
          "\n".join(diff_paths({str(k): v for k, v in index(baseline).items()}, {str(k): v for k, v in source.items()})))
elif "dev" in ENVS:
    report("FAIL" if a.require_baseline else "SKIP",
           "[dev] baseline comparison: preserved baseline not found, using LOCAL FIXTURES")

runtime = {"dev": dev_runtime, "prod": f"{FIX}/prod.yaml"}
label = {"dev": "[dev, baseline values]" if baseline else "[dev, local fixtures]", "prod": "[prod, local fixtures]"}
rendered = {}

# --- lint of the chart on its own (lint does not enforce required values or fail guards) ----------
bare = run(["helm", "lint", CHART])
check(bare.returncode == 0 and not re.search(r"\[(ERROR|WARNING)\]", bare.stdout), "helm lint helm/petclinic-service/", bare.stdout)

# --- lint, render, client dry run: every environment and service ----------------------------------
for env in ENVS:
    for service in SELECTED:
        tag = f"{label[env]} {service}"
        lint = run(["helm", "lint", CHART, "-n", f"petclinic-{env}",
                    *values_args(env, service, runtime[env])])
        bad = [l for l in (lint.stdout + lint.stderr).splitlines() if re.search(r"\[(ERROR|WARNING)\]|level=WARN", l)]
        check(lint.returncode == 0 and not bad, f"{tag}: helm lint", "\n".join(bad) or lint.stdout + lint.stderr)
        out = template(env, service, runtime[env])
        if out.returncode:
            report("FAIL", f"{tag}: helm template", out.stderr)
            continue
        try:
            docs = load(out.stdout)
        except yaml.YAMLError as e:
            report("FAIL", f"{tag}: valid YAML", str(e))
            continue
        report("PASS", f"{tag}: helm template renders valid YAML")
        rendered[(env, service)] = index(docs)

        kinds = [d["kind"] for d in docs]
        problems = [f"kind {k} must not be in a service release" for k in kinds if k not in ALLOWED_KINDS]
        for d in docs:
            md = d["metadata"]
            if md.get("namespace") != f"petclinic-{env}":
                problems.append(f"{d['kind']} namespace {md.get('namespace')}")
            if not md["name"].startswith(service):
                problems.append(f"foreign object name {md['name']}")
            if "helm.sh/resource-policy" in md.get("annotations", {}):
                problems.append("resource-policy annotation present")
        dep = index(docs)[("Deployment", service)]["spec"]
        if dep["selector"] != {"matchLabels": {"app.kubernetes.io/name": service}}:
            problems.append(f"selector {dep['selector']}")
        annotations = dict(dep["template"]["metadata"].get("annotations", {}))
        if not re.fullmatch(r"[0-9a-f]{64}", str(annotations.pop("checksum/config", ""))):
            problems.append("checksum/config annotation missing or not a hash")
        if annotations != declared_annotations(service):
            problems.append("pod annotations differ from the service file's podAnnotations")
        pod = dep["template"]["spec"]
        refs = [e["valueFrom"]["secretKeyRef"] for e in pod["containers"][0]["env"] if "valueFrom" in e]
        want_refs = ([{"name": "petclinic-db-credentials", "key": "username"},
                      {"name": "petclinic-db-credentials", "key": "password"}] if service in DB else
                     [{"name": "openai-api-key", "key": "OPENAI_API_KEY", "optional": False}]
                     if service == "genai-service" else [])
        if refs != want_refs:
            problems.append(f"secret references {refs}")
        data = index(docs)[("ConfigMap", f"{service}-config")]["data"]
        if service in DB:
            url = data.get("SPRING_DATASOURCE_URL", "")
            if not (url.startswith(f"jdbc:mysql://petclinic-{env}-mysql.") and "sslMode=VERIFY_IDENTITY" in url
                    and "fallbackToSystemTrustStore=false" in url):
                problems.append("datasource URL is not this environment's verified-TLS URL")
            if data.get("SPRING_SQL_INIT_MODE") != "never" or data.get("SPRING_JPA_HIBERNATE_DDLAUTO") != "none":
                problems.append("SQL init or DDL is not disabled")
        if env == "prod":
            if "petclinic-dev" in out.stdout:
                problems.append("prod output mentions petclinic-dev")
            dev_digests = [v["image"]["digest"] for v in yaml.safe_load(open(f"{ROOT}/helm-values/dev.yaml"))["perService"].values()
                           if "digest" in v.get("image", {})]
            if any(d in out.stdout for d in dev_digests):
                problems.append("prod output contains a dev image digest")
        check(not problems, f"{tag}: ownership, selector, secrets and environment rules", "; ".join(problems))
        scrape = dep["template"]["metadata"]["annotations"].get(SCRAPE)
        everywhere = [d["kind"] for d in docs if SCRAPE in str({**d, "spec": None} if d["kind"] == "Deployment" else d)]
        check(scrape == SCRAPED.get(service) and not everywhere and out.stdout.count(SCRAPE) == (service in SCRAPED),
              f"{tag}: example annotation {SCRAPE} {'present on the pod template' if service in SCRAPED else 'absent'}",
              f"pod template value {scrape!r}")

        if a.skip_client_dry_run:
            report("SKIP", f"{tag}: kubectl client dry run")
        else:
            path = f"{TMP}/{env}-{service}.yaml"
            open(path, "w").write(out.stdout)
            dry = run(["kubectl", "apply", "--dry-run=client", "-f", path])
            lines = dry.stdout.splitlines()
            check(dry.returncode == 0 and len(lines) == len(docs) and all("(dry run)" in l for l in lines),
                  f"{tag}: kubectl apply --dry-run=client ({len(docs)} objects)", dry.stderr or dry.stdout)

# --- dev against the Kustomize reference -----------------------------------------------------------
if "dev" in ENVS and baseline:
    genai_reference = kustomize_dev("dev-genai", registry, db_host)
    for service in SELECTED:
        if ("dev", service) not in rendered:
            continue
        deployed = service != "genai-service"
        want = expected_from_kustomize(baseline if deployed else genai_reference, service, "1")
        want = ci_selected_image(want, service, registry)
        got, checksum_ok = strip_checksum(rendered[("dev", service)], service)
        diffs = diff_paths({str(k): v for k, v in want.items()}, {str(k): v for k, v in got.items()})
        ref = "preserved baseline" if deployed else "committed dev-genai source (NOT a deployed baseline)"
        check(checksum_ok and not diffs, f"[dev] {service}: equals {ref} apart from D1-D7", "\n".join(diffs))

# --- prod against the exception table and the Kustomize prod overlay --------------------------------
if "prod" in ENVS:
    for service in SELECTED:
        objs = rendered.get(("prod", service))
        if objs is None:
            continue
        dep = objs[("Deployment", service)]["spec"]
        hpa = objs.get(("HorizontalPodAutoscaler", service))
        pdb = objs.get(("PodDisruptionBudget", service))
        got = (dep.get("replicas"),
               None if not hpa else (hpa["spec"]["minReplicas"], hpa["spec"]["maxReplicas"],
                                     hpa["spec"]["metrics"][0]["resource"]["target"]["averageUtilization"]),
               None if not pdb else pdb["spec"]["minAvailable"])
        check(got == PROD[service], f"{label['prod']} {service}: replicas/HPA/PDB = {PROD[service]}", f"got {got}")
    overlay = run(["kubectl", "kustomize", f"{ROOT}/k8s/overlays/prod"])
    assert overlay.returncode == 0, overlay.stderr
    text = overlay.stdout.replace("RDS_ENDPOINT.invalid", "petclinic-prod-mysql.RDS_ENDPOINT.invalid")
    reference = load(text)
    for service in SELECTED:
        if ("prod", service) not in rendered:
            continue
        want = expected_from_kustomize(reference, service, "0.1")
        got, checksum_ok = strip_checksum(rendered[("prod", service)], service)
        diffs = diff_paths({str(k): v for k, v in want.items()}, {str(k): v for k, v in got.items()})
        check(checksum_ok and not diffs,
              f"{label['prod']} {service}: equals Kustomize prod overlay apart from D1-D5, D7", "\n".join(diffs))

# --- cross-release and guard checks (full runs only) -------------------------------------------------
if not a.service:
    for env in ENVS:
        keys = [k for s in SERVICES for k in rendered.get((env, s), {})]
        check(len(keys) == len(set(keys)) and all(k != ("ConfigMap", "rds-ca") and not k[1].startswith("rds-ca") for k in keys),
              f"{label[env]} no object is owned by two releases; shared resources are not rendered ({len(keys)} objects)")
    ca = run(["kubectl", "kustomize", f"{ROOT}/k8s/base/rds-ca"])
    ca_name = load(ca.stdout)[0]["metadata"]["name"]
    for env in ENVS:
        configured = yaml.safe_load(open(f"{ROOT}/helm-values/{env}.yaml"))["rdsCa"]["configMapName"]
        check(configured == ca_name, f"[{env}] rdsCa.configMapName matches k8s/base/rds-ca ({ca_name})", configured)
    for name in [*SERVICES, "dev", "prod"]:
        v = yaml.safe_load(open(f"{ROOT}/helm-values/{name}.yaml"))
        image = v.get("image", {})
        if name in SERVICES:
            bad = [k for k in ("environment", "perService", "replicaCount", "rdsCa", "strategy", "database.host")
                   if k in v] + [f"image.{k}" for k in ("registry", "digest", "tag") if k in image]
            bad += ["database.host"] if "host" in v.get("database", {}) else []
        else:
            allowed = {"environment", "replicaCount", "autoscaling", "podDisruptionBudget", "strategy", "rdsCa", "perService", "tracing"}
            bad = sorted(set(v) - allowed)
        check(not bad, f"helm-values/{name}.yaml holds only the keys its layer may set", str(bad))

    print("--- guard checks (each render must FAIL with the stated reason)")
    env0 = "dev"
    no_db = temp_values("no-db", {"image": {"registry": "ECR_REGISTRY.invalid"}})
    wrong_db = temp_values("wrong-db", {"database": {"host": "petclinic-dev-mysql.RDS_ENDPOINT.invalid"}})
    empty = temp_values("empty", {})
    guards = [
        ("no registry", "image.registry is required", template("dev", "admin-server", empty)),
        ("no service file", "serviceName is required",
         run(["helm", "template", "admin-server", CHART, "-n", "petclinic-dev", "-f", f"{ROOT}/helm-values/dev.yaml"])),
        ("no database host", "database.host is required", template("dev", "customers-service", no_db)),
        ("prod without fixtures", "image.registry is required", template("prod", "admin-server", empty)),
        ("prod without a released image", "digest or .tag is required",
         template("prod", "admin-server", no_db)),
        ("dev database host in prod", "must start with petclinic-prod-mysql.",
         template("prod", "customers-service", f"{FIX}/prod.yaml", extra=[wrong_db])),
        ("dev values into the prod namespace", "must be released into namespace",
         template("dev", "admin-server", f"{FIX}/dev.yaml", namespace="petclinic-prod")),
        ("rehearsal namespace not declared", "must be released into namespace",
         template("dev", "admin-server", f"{FIX}/dev.yaml", namespace="petclinic-helm-rehearsal")),
        ("rehearsal namespace for prod values", "must be released into namespace",
         template("prod", "admin-server", f"{FIX}/prod.yaml", namespace="x", sets=["--set", "rehearsalNamespace=x"])),
        ("wrong release name", "must equal serviceName",
         template("dev", "admin-server", f"{FIX}/dev.yaml", release="vets-service")),
        ("image digest outside perService", "only under perService",
         template("dev", "admin-server", f"{FIX}/dev.yaml", sets=["--set-string", "image.digest=sha256:" + "0" * 64])),
        ("resources override in an environment file", "is not allowed",
         template("dev", "admin-server", f"{FIX}/dev.yaml", sets=["--set", "perService.admin-server.resources.limits.cpu=1"])),
        ("image tag latest", "latest is not allowed",
         template("prod", "admin-server", f"{FIX}/prod.yaml", sets=["--set-string", "perService.admin-server.image.tag=latest"])),
        ("unknown probe type", "must be http or tcp",
         template("dev", "admin-server", f"{FIX}/dev.yaml", sets=["--set", "probes.liveness.type=exec"])),
    ]
    for name, reason, out in guards:
        check(out.returncode != 0 and reason in out.stderr, f"guard: {name} is refused",
              f"rc={out.returncode} {out.stderr}")
    ok = template("dev", "admin-server", f"{FIX}/dev.yaml", namespace="petclinic-helm-rehearsal",
                  sets=["--set-string", "rehearsalNamespace=petclinic-helm-rehearsal"])
    check(ok.returncode == 0 and "petclinic-prod" not in ok.stdout, "declared dev rehearsal namespace renders", ok.stderr)

    print("--- podAnnotations (local renders, fixtures)")

    def annotated(value, service="admin-server"):
        out = template("dev", service, f"{FIX}/dev.yaml", extra=[temp_values("annotations", {"podAnnotations": value})])
        if out.returncode:
            return out, None
        meta = index(load(out.stdout))[("Deployment", service)]["spec"]["template"]["metadata"]
        return out, meta["annotations"]

    plain = annotated({})[1]
    for name, value in (("empty map", {}), ("null", None)):
        out, got = annotated(value)
        check(got == plain and list(got or {}) == ["checksum/config"], f"annotations: {name} renders only checksum/config", out.stderr)
    custom = {"example.com/owner": "platform team", "plain-name": "x", "sub.example.com/Mixed_Case.1": "123",
              "bool-like": "false", "null-like": "null", "empty": "", "multi": "line one\nline two: #3\n",
              "template-like": "{{ .Release.Name }}", "p" * 63 + ".io/" + "n" * 63: "long"}
    out, got = annotated(custom)
    check(got == {**plain, **custom}, "annotations: custom string values are rendered exactly, beside an unchanged checksum", out.stderr or str(got))
    out, got = annotated({"example.com/extra": "1"}, "api-gateway")
    check(got is not None and sorted(got) == ["checksum/config", "example.com/extra", SCRAPE],
          "annotations: a custom value merges with the committed Gateway example", out.stderr or str(got))
    rejected = [
        *[(f"non-string value ({kind})", "must be a string", {"example.com/a": value}) for kind, value in
          (("boolean", True), ("integer", 1), ("float", 1.5), ("null", None), ("list", ["a"]), ("map", {"b": "c"}))],
        *[(f"non-map podAnnotations ({kind})", "must be a map", value) for kind, value in
          (("string", "a=b"), ("list", ["a"]), ("empty list", []), ("false", False))],
        ("reserved checksum/config", "must not set checksum/config", {"checksum/config": "x"}),
        ("reserved key beside a valid one", "must not set checksum/config", {"a": "b", "checksum/config": "x"}),
        *[(f"invalid name ({kind})", "is not a valid annotation name", {key: "x"}) for kind, key in
          (("space", "bad key"), ("two slashes", "a/b/c"), ("empty name", "example.com/"), ("name too long", "n" * 64),
           ("prefix too long", ".".join(["p" * 60] * 5) + "/n"), ("leading dash", "-a"))],
    ]
    for name, reason, value in rejected:
        out, _ = annotated(value)
        check(out.returncode != 0 and reason in out.stderr, f"annotations: {name} is refused", f"rc={out.returncode} {out.stderr}")

    print("--- configuration change behaviour (local renders, fixtures)")

    def pod(service, extra=()):
        out = template("dev", service, f"{FIX}/dev.yaml", extra=extra)
        assert out.returncode == 0, out.stderr
        o = index(load(out.stdout))
        return o[("Deployment", service)]["spec"]["template"], o[("ConfigMap", f"{service}-config")]

    t0, c0 = pod("customers-service")
    t1, c1 = pod("customers-service")
    check((t0, c0) == (t1, c1), "same input gives the same checksum and objects")
    t2, c2 = pod("customers-service", [temp_values("cfg", {"config": {"EXTRA": "x"}})])
    check(c2["metadata"]["name"] == c0["metadata"]["name"] and c2["data"] != c0["data"]
          and t2["metadata"]["annotations"] != t0["metadata"]["annotations"],
          "a config change keeps the ConfigMap name and changes the pod checksum")
    t3, c3 = pod("customers-service", [temp_values("img", {"perService": {"customers-service": {"image": {"digest": "sha256:" + "1" * 64}}}})])
    check(c3 == c0 and t3["metadata"]["annotations"] == t0["metadata"]["annotations"] and t3["spec"] != t0["spec"],
          "an image change leaves the config checksum unchanged")
    t4, _ = pod("customers-service", [temp_values("ca", {"rdsCa": {"configMapName": "rds-ca-new"}})])
    check(t4["spec"]["volumes"] != t0["spec"]["volumes"], "a new CA ConfigMap name changes the database pod template")

shutil.rmtree(TMP)
print(f"\nSummary: {results['PASS']} passed, {results['FAIL']} failed, {results['SKIP']} skipped")
sys.exit(1 if results["FAIL"] else 0)
