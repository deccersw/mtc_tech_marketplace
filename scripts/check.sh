set -euo pipefail
cd "$(dirname "$0")/.."
export CHECKPOINT_DISABLE=1
unset PYTHONOPTIMIZE
K8S_VERSION=1.34.0
ISTIO_VERSION=1.29.2
ISTIO_REPO=https://istio-release.storage.googleapis.com/charts
PROM_REPO=https://prometheus-community.github.io/helm-charts
PROM_VERSION=82.4.0
ARGO_VERSION=v3.3.2
platform=infra/platform
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
helm version --short
kubeconform -v
terraform version
python3 -c 'import yaml; print("PyYAML", yaml.__version__)'
terraform fmt -recursive -check infra
for dir in infra/terraform infra/platform; do
  export TF_DATA_DIR="$tmp/$dir"
  terraform -chdir="$dir" init -backend=false -input=false -no-color
  terraform -chdir="$dir" validate -no-color
done

# Одинаковые официальные чарты из дистрибутива для сетей, где Google Storage недоступен.
charts=${ISTIO_CHARTS_DIR:-}
if [[ -z "$charts" ]] && ! curl -fsL --max-time 20 "$ISTIO_REPO/index.yaml" -o /dev/null; then
  file="istio-$ISTIO_VERSION-osx-arm64.tar.gz"
  echo "Using charts from the official Istio $ISTIO_VERSION distribution"
  curl -fsSL --retry 2 "https://github.com/istio/istio/releases/download/$ISTIO_VERSION/$file" -o "$tmp/istio.tgz"
  echo "dffa0ff011774cf65fbae5d53f84d54bd12b541a35cff68be60db1c6674f03b4  $tmp/istio.tgz" | shasum -a 256 -c -
  tar -xzf "$tmp/istio.tgz" -C "$tmp" "istio-$ISTIO_VERSION/manifests/charts"
  charts="$tmp/istio-$ISTIO_VERSION/manifests/charts"
fi

# Загружаем четыре штатные strict-схемы через curl, в том числе за прокси.
k8s="https://raw.githubusercontent.com/yannh/kubernetes-json-schema/master/v$K8S_VERSION-standalone-strict"
for kind in service-v1 deployment-apps-v1 horizontalpodautoscaler-autoscaling-v2 poddisruptionbudget-policy-v1; do
  curl -fsSL --retry 2 "$k8s/$kind.json" -o "$tmp/$kind.json"
done
for kind in application appproject; do
  curl -fsSL --retry 2 "https://raw.githubusercontent.com/argoproj/argo-cd/$ARGO_VERSION/manifests/crds/$kind-crd.yaml" -o "$tmp/$kind.yaml"
done

render_istio() {
  local name=$1 chart=$2 ns=$3
  shift 3
  local source=("$chart" --repo "$ISTIO_REPO")
  if [[ -n "$charts" ]]; then
    local path="$charts/$chart"
    if [[ "$chart" == istiod ]]; then path="$charts/istio-control/istio-discovery"; fi
    grep -Fxq "version: $ISTIO_VERSION" "$path/Chart.yaml"
    source=("$path")
  fi
  helm template "$name" "${source[@]}" --version "$ISTIO_VERSION" --namespace "$ns" \
    --kube-version "$K8S_VERSION" "$@" > "$tmp/$chart.yaml"
}

for env in dev prod; do
  echo "=== $env / Kubernetes $K8S_VERSION ==="
  render_istio istio-base base istio-system
  render_istio istiod istiod istio-system -f "$platform/istiod-$env.yaml"
  render_istio istio-ingressgateway gateway istio-ingress -f "$platform/gateway-$env.yaml" \
    --set-string service.loadBalancerIP=192.0.2.10
  helm template monitoring kube-prometheus-stack --repo "$PROM_REPO" --version "$PROM_VERSION" \
    --namespace monitoring --include-crds --kube-version "$K8S_VERSION" \
    -f "$platform/monitoring-values-$env.yaml" > "$tmp/monitoring.yaml"
  helm lint --strict deploy/market -f "deploy/market/values-$env.yaml" --kube-version "$K8S_VERSION"
  helm template m35 deploy/market --namespace market --kube-version "$K8S_VERSION" \
    -f "deploy/market/values-$env.yaml" > "$tmp/apps.yaml"
  manifests=("$tmp/apps.yaml" deploy/argocd/*.yaml monitoring/scrape/*.yaml monitoring/rules/*.yaml)
  python3 scripts/check.py "$tmp" "$env" "${manifests[@]}"
  kubeconform -strict -summary -kubernetes-version "$K8S_VERSION" \
    -schema-location "$tmp/{{.Group}}-{{.ResourceKind}}-{{.ResourceAPIVersion}}.json" \
    -schema-location "$tmp/{{.ResourceKind}}{{.KindSuffix}}.json" "${manifests[@]}"
done
promtool --version
promtool check rules "$tmp"/rules-*.yaml
