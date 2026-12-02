#!/usr/bin/env bash
# Export every Kubernetes object, as it is, from the cluster a kubeconfig file points at.
#
#   ./export-k8s-manifests.sh <kubeconfig> [output-dir]
#
# Layout:
#   <out>/_cluster/       cluster-scoped: CRDs, ClusterRoles, StorageClasses, ...
#   <out>/<namespace>/    one <type>-<name>.yaml per object, plus the Namespace object itself
#
# Read-only: against the cluster it runs only kubectl get and kubectl api-resources. It makes no other
# network calls and writes only into output-dir, which must be new or empty (kubectl keeps its usual
# cache in ~/.kube/cache).
#
# Secrets are never exported: base64 is not encryption, and they stay in the cluster. Everything else
# is exported as the cluster has it, ConfigMaps and env values included, readable by you only: look
# through a namespace folder before you commit or share it.
#
# Apart from those (and Helm's release records, which contain them) nothing is filtered, on purpose: the
# kinds and fields a cluster writes itself change between Kubernetes versions, so a list here would go
# stale. A namespace folder is therefore raw material for one Cloud 66 import: clean a copy of it first.
# _cluster is for reference only: Cloud 66 imports namespaced applications.

set -uo pipefail # no -e: a kind that fails to export is counted and reported, not fatal
umask 077        # the export can hold sensitive configuration
die() { echo "$1" >&2; exit "${2:-1}"; }

# the kubeconfig is required so the export never silently reads whatever cluster kubectl happens to point at
[ $# -ge 1 ] || die "usage: $0 <kubeconfig> [output-dir]" 2
[ -r "$1" ] || die "kubeconfig not readable: $1"
export KUBECONFIG=$1
OUT=${2:-k8s-export}
ERRLOG="$OUT/.export-errors.log"

for bin in kubectl yq; do command -v "$bin" >/dev/null || die "missing dependency: $bin"; done
yq --version 2>/dev/null | grep -q 'v4\|version 4' || die "needs yq v4 from https://github.com/mikefarah/yq"
# with no current-context kubectl falls back to in-cluster config or localhost: some other cluster
CTX=$(kubectl config current-context) || die "no current-context in $KUBECONFIG"

# a fresh folder every run, so nothing is overwritten or mixed into this export (a failed run's error log aside)
[ -z "$(ls -A -- "$OUT" 2>/dev/null | grep -vxF .export-errors.log)" ] || die "$OUT is not empty: pass a new output-dir"
{ mkdir -p -- "$OUT" && : > "$ERRLOG"; } || die "cannot write to $OUT"
echo "kubeconfig: $KUBECONFIG"
echo "context: $CTX"

types() { # a name is plural[.group]; anything else is malformed or hostile
  kubectl api-resources --verbs=list --namespaced="$1" -o name 2>>"$ERRLOG" \
    | grep -E '^[a-z0-9][a-z0-9.-]*$' | grep -vE '^secrets($|\.)' | sort -u
}

# one fetch per kind, never a batched one: an RBAC gap or a flaky aggregated API on a single
# kind must not take the rest of the export down with it
ATTEMPTED=0 FAILED=0
export_into() {
  local dir=$1 types=$2 type; shift 2
  mkdir -p "$dir"
  for type in $types; do
    ATTEMPTED=$((ATTEMPTED + 1))
    # named after the type, not the kind: API groups share kinds (Istio and Gateway API both have a Gateway)
    # The ".yaml" is NOT decoration: yq only appends .yml to a name without an extension, so a CRD called
    # certificates.cert-manager.io would land as an extension-less file the importer's glob never sees.
    # Helm's configmap storage (and Helm 2's Tiller) keeps each release as a ConfigMap holding every
    # rendered manifest, Secrets included: those records are dropped.
    kubectl get "$type" "$@" --ignore-not-found -o yaml 2>>"$ERRLOG" \
      | DIR=$dir TYPE=$type yq -s 'strenv(DIR) + "/" + strenv(TYPE) + "-" + ((.metadata.name // "unnamed") | sub("[^A-Za-z0-9._-]"; "-")) + ".yaml"' \
           '.items[] | select(.kind != "ConfigMap" or (.metadata.labels.owner != "helm" and .metadata.labels.OWNER != "TILLER"))' 2>>"$ERRLOG"
    # yq stops at its first error (a file it cannot write) and drops the rest of the kind, so it counts too
    [ "${PIPESTATUS[*]}" = "0 0" ] && continue
    FAILED=$((FAILED + 1))
    echo "  ! $type failed or is incomplete (see $ERRLOG)" >&2
  done
}

NS_TYPES=$(types true)
CLUSTER_TYPES=$(types false)
[ -n "$NS_TYPES$CLUSTER_TYPES" ] || die "could not list any API resources — check the kubeconfig, connectivity and permissions (see $ERRLOG)"

echo "==> cluster-scoped (CRDs included)"
export_into "$OUT/_cluster" "$CLUSTER_TYPES"

# a namespace name becomes a path and a kubectl argument, so only a valid one (a DNS label) is used:
# a hostile or intercepted API server could otherwise answer ".." or "--server=..."
for ns in $(kubectl get namespaces -o name 2>>"$ERRLOG" | cut -d/ -f2 | grep -E '^[a-z0-9][a-z0-9-]*$'); do
  echo "==> namespace $ns"
  export_into "$OUT/$ns" "$NS_TYPES" -n "$ns"
  kubectl get namespace "$ns" -o yaml 2>>"$ERRLOG" > "$OUT/$ns/00-namespace.yaml"
done

echo
echo "exported $(find "$OUT" -name '*.yaml' | wc -l | tr -d ' ') manifests to $OUT"
[ "$FAILED" -gt 0 ] && echo "$FAILED of $ATTEMPTED fetches failed — $ERRLOG (RBAC gaps are normal)"
[ "$FAILED" -lt "$ATTEMPTED" ] || die "nothing could be read from this cluster — check the kubeconfig and its permissions"
echo
echo "Secrets were not exported: they stay in the cluster, unmanaged (base64 is not encryption)"
echo "Everything else is as the cluster has it, status and runtime objects included: look through a namespace folder before you commit or share it"
