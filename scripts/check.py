"""Проверка релизов, извлечение схем CRD и правил Prometheus."""
import json
import sys
from pathlib import Path

import yaml

root, env = Path(sys.argv[1]), sys.argv[2]
prod = env == "prod"
loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
# В CRD оператора встречается знак «=» без кавычек.
loader.add_constructor("tag:yaml.org,2002:value", loader.construct_scalar)


def read(path):
    with Path(path).open() as stream:
        return [obj for obj in yaml.load_all(stream, Loader=loader) if obj]


def objects(docs, kind):
    return {r["metadata"]["name"]: r for r in docs if r["kind"] == kind}


def one(docs, kind):
    obj, = objects(docs, kind).values()
    return obj


def strict(schema):
    if not isinstance(schema, dict):
        return
    if "properties" in schema and not schema.get("x-kubernetes-preserve-unknown-fields"):
        schema.setdefault("additionalProperties", False)
    for child in schema.get("properties", {}).values():
        strict(child)
    strict(schema.get("items"))
    strict(schema.get("additionalProperties"))


base, pilot, gw, mon, application, project = (
    read(root / f"{name}.yaml")
    for name in ("base", "istiod", "gateway", "monitoring", "application", "appproject")
)
app = [obj for path in sys.argv[3:] for obj in read(path)]
crds = objects(base + mon + application + project, "CustomResourceDefinition")
used = {(obj["apiVersion"], obj["kind"]) for obj in app}
for crd in crds.values():
    spec = crd["spec"]
    for entry in spec["versions"]:
        api = f"{spec['group']}/{entry['name']}"
        if not entry["served"] or (api, spec["names"]["kind"]) not in used:
            continue
        kind = spec["names"]["kind"].lower()
        schema = entry["schema"]["openAPIV3Schema"]
        # Общие поля Kubernetes могут отсутствовать в описании CRD.
        props = schema["properties"]
        props.setdefault("apiVersion", {"type": "string"})
        props.setdefault("kind", {"type": "string"})
        props.setdefault("metadata", {"type": "object"})
        strict(schema)
        name = f"{spec['group']}-{kind}-{entry['name']}.json"
        (root / name).write_text(json.dumps(schema))

required = {"Prometheus", "PrometheusRule", "ServiceMonitor", "PodMonitor"}
assert required <= {v["spec"]["names"]["kind"] for v in crds.values()}
assert "monitoring-kube-prometheus-operator" in objects(mon, "Deployment")
assert not objects(mon, "DaemonSet")
for name, rule in objects(app, "PrometheusRule").items():
    (root / f"rules-{name}.yaml").write_text(yaml.safe_dump(rule["spec"]))
prom = one(mon, "Prometheus")["spec"]
assert prom["replicas"] == (2 if prod else 1)
pvc = prom["storage"]["volumeClaimTemplate"]["spec"]
assert pvc["resources"]["requests"]["storage"] == ("100Gi" if prod else "10Gi")
assert one(pilot, "Deployment")["spec"]["replicas"] == (3 if prod else 1)
ingress = one(gw, "Deployment")["spec"]
assert ingress["replicas"] == (12 if prod else 1)
lb = one(gw, "Service")["spec"]
assert lb["type"] == "LoadBalancer" and lb["ports"][0]["nodePort"] == 30443
assert lb["loadBalancerIP"] == "192.0.2.10"
selector = one(app, "Gateway")["spec"]["selector"]
assert selector.items() <= ingress["template"]["metadata"]["labels"].items()
assert one(app, "Telemetry")["spec"]["selector"]["matchLabels"] == selector

hpa = len(objects(app, "HorizontalPodAutoscaler"))
pdb = len(objects(app, "PodDisruptionBudget"))
assert (hpa, pdb) == ((1, 2) if prod else (0, 0))
print(f"{env}: Istio, CRD, operator, Prometheus OK, HPA={hpa}, PDB={pdb}")
