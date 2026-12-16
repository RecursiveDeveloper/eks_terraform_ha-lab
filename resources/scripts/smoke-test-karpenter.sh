#!/bin/bash
set -euo pipefail

NAMESPACE="karpenter-smoke-test"
DEPLOYMENT="karpenter-smoke-test"
NODEPOOL="karpenter-smoke-test"
NODECLASS="default"
TIMEOUT="${SMOKE_TEST_TIMEOUT:-10m}"
LOG_SINCE="15m"
CONSOLE_TAIL_LINES=200
NODECLAIM=""
NAMESPACE_CREATED=false
NODEPOOL_CREATED=false

# Best-effort EC2 diagnostics for a Karpenter-launched instance,
# given its provider ID (aws://<zone>/<instance-id>).
collect_instance_diagnostics() {
  local provider_id="$1"
  local instance_id zone region console

  instance_id="${provider_id##*/}"
  zone="${provider_id#aws:///}"
  zone="${zone%%/*}"
  region="${zone%?}" # strip the availability-zone letter to get the region

  case "${instance_id}" in
    i-*) ;;
    *)
      echo "    (could not parse an instance ID from provider ID '${provider_id}')"
      return 0
      ;;
  esac
  if [ -z "${region}" ]; then
    echo "    (could not parse a region from provider ID '${provider_id}')"
    return 0
  fi

  if ! command -v aws >/dev/null 2>&1; then
    echo "    (aws CLI not available; skipping EC2 diagnostics for ${instance_id})"
    return 0
  fi

  echo "---- EC2 instance ${instance_id} (region ${region}) ----"
  aws ec2 describe-instances \
    --region "${region}" \
    --instance-ids "${instance_id}" \
    --query 'Reservations[].Instances[].{State:State.Name,InstanceType:InstanceType,AZ:Placement.AvailabilityZone,Subnet:SubnetId,SecurityGroups:SecurityGroups,PrivateIP:PrivateIpAddress,PublicIP:PublicIpAddress}' \
    --output json || echo "    (failed to describe instance ${instance_id})"

  echo "---- EC2 console output for ${instance_id} (last ${CONSOLE_TAIL_LINES} lines) ----"
  if ! console=$(aws ec2 get-console-output \
    --region "${region}" \
    --instance-id "${instance_id}" \
    --query 'Output' \
    --output text 2>/dev/null); then
    echo "    (failed to fetch console output for ${instance_id})"
    return 0
  fi
  if [ -z "${console}" ]; then
    echo "    (no console output available for ${instance_id})"
    return 0
  fi
  # Newer instances return plain text; older responses are base64-encoded.
  if printf '%s' "${console}" | base64 --decode >/dev/null 2>&1; then
    console=$(printf '%s' "${console}" | base64 --decode 2>/dev/null)
  fi
  printf '%s\n' "${console}" | tail -n "${CONSOLE_TAIL_LINES}"
}

# Best-effort diagnostics when the smoke test fails. Runs before cleanup
# removes the smoke-test resources, while the launched instance still exists.
collect_failure_diagnostics() {
  echo "==> Karpenter smoke test failed; collecting diagnostics..."

  echo "---- NodeClaims ----"
  kubectl get nodeclaims -o wide

  echo "---- Smoke-test workload ----"
  kubectl -n "${NAMESPACE}" get pods -o wide
  kubectl -n "${NAMESPACE}" describe deployment "${DEPLOYMENT}"
  echo "---- Smoke-test namespace events ----"
  kubectl -n "${NAMESPACE}" get events --sort-by=.lastTimestamp

  echo "---- Smoke-test NodeClaim details ----"
  local claims claim provider_id
  claims=$(kubectl get nodeclaims \
    -l "karpenter.sh/nodepool=${NODEPOOL}" \
    -o jsonpath='{.items[*].metadata.name}')
  if [ -z "${claims}" ]; then
    # Fallback in case NodeClaims do not carry the NodePool label:
    # they are named "<nodepool>-<random-suffix>".
    claims=$(kubectl get nodeclaims -o jsonpath='{.items[*].metadata.name}' |
      tr ' ' '\n' | grep "^${NODEPOOL}-" | tr '\n' ' ')
  fi

  if [ -z "${claims}" ]; then
    echo "    (no NodeClaims found for NodePool ${NODEPOOL})"
  fi

  for claim in ${claims}; do
    kubectl describe nodeclaim "${claim}"
    provider_id=$(kubectl get nodeclaim "${claim}" -o jsonpath='{.status.providerID}')
    if [ -n "${provider_id}" ]; then
      collect_instance_diagnostics "${provider_id}"
    else
      echo "    (NodeClaim ${claim} has no provider ID; the instance may not have launched)"
    fi
  done

  echo "---- Karpenter controller logs (last ${LOG_SINCE}) ----"
  kubectl -n kube-system logs \
    -l app.kubernetes.io/name=karpenter \
    --all-pods=true \
    --prefix=true \
    --since="${LOG_SINCE}" \
    --tail=400
}

cleanup() {
  local exit_code=$?
  trap - EXIT
  set +e

  if [ "${exit_code}" -ne 0 ]; then
    collect_failure_diagnostics
  fi

  if [ "${NAMESPACE_CREATED}" = true ]; then
    echo "==> Removing smoke-test namespace ${NAMESPACE}..."
    kubectl delete namespace "${NAMESPACE}" \
      --ignore-not-found=true \
      --wait=true \
      --timeout=2m || exit_code=1
  fi

  if [ -n "${NODECLAIM}" ]; then
    echo "==> Removing smoke-test NodeClaim ${NODECLAIM}..."
    kubectl delete nodeclaim "${NODECLAIM}" \
      --ignore-not-found=true \
      --wait=false || exit_code=1
  fi

  if [ "${NODEPOOL_CREATED}" = true ]; then
    echo "==> Removing temporary NodePool ${NODEPOOL} and any remaining owned NodeClaims..."
    kubectl delete nodepool "${NODEPOOL}" \
      --ignore-not-found=true \
      --wait=false || exit_code=1
  fi

  exit "${exit_code}"
}
trap cleanup EXIT

echo "==> Checking recent Karpenter controller logs for AWS authorization errors..."
if kubectl -n kube-system logs \
  -l app.kubernetes.io/name=karpenter \
  --all-pods=true \
  --prefix=true \
  --since="${LOG_SINCE}" | grep -E 'AccessDenied|UnauthorizedOperation'; then
  echo "ERROR: Karpenter reported an AWS authorization error."
  exit 1
fi

if kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1; then
  echo "ERROR: Namespace ${NAMESPACE} already exists; refusing to modify it."
  exit 1
fi

if kubectl get nodepool "${NODEPOOL}" >/dev/null 2>&1; then
  echo "ERROR: NodePool ${NODEPOOL} already exists; refusing to modify it."
  exit 1
fi

echo "==> Creating isolated smoke-test resources..."
kubectl create namespace "${NAMESPACE}"
NAMESPACE_CREATED=true

kubectl apply -f - <<EOF
apiVersion: karpenter.sh/v1
kind: NodePool
metadata:
  name: ${NODEPOOL}
spec:
  template:
    spec:
      nodeClassRef:
        group: karpenter.k8s.aws
        kind: EC2NodeClass
        name: ${NODECLASS}
      requirements:
        - key: kubernetes.io/arch
          operator: In
          values: ["amd64"]
        - key: kubernetes.io/os
          operator: In
          values: ["linux"]
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
        - key: karpenter.k8s.aws/instance-size
          operator: In
          values: ["small"]
        - key: karpenter.k8s.aws/instance-generation
          operator: Gt
          values: ["2"]
      taints:
        - key: karpenter.sh/smoke-test
          value: "true"
          effect: NoSchedule
EOF
NODEPOOL_CREATED=true

echo "==> Creating a workload that only the temporary NodePool can schedule..."
kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${DEPLOYMENT}
  namespace: ${NAMESPACE}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${DEPLOYMENT}
  template:
    metadata:
      labels:
        app: ${DEPLOYMENT}
    spec:
      nodeSelector:
        karpenter.sh/nodepool: ${NODEPOOL}
      tolerations:
        - key: karpenter.sh/smoke-test
          operator: Equal
          value: "true"
          effect: NoSchedule
      containers:
        - name: pause
          image: registry.k8s.io/pause:3.10
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              memory: 128Mi
EOF

echo "==> Waiting up to ${TIMEOUT} for the smoke-test workload..."
kubectl -n "${NAMESPACE}" wait \
  --for=condition=Available \
  "deployment/${DEPLOYMENT}" \
  --timeout="${TIMEOUT}"

NODE_NAME=$(kubectl -n "${NAMESPACE}" get pods \
  -l "app=${DEPLOYMENT}" \
  -o jsonpath='{.items[0].spec.nodeName}')
if [ -z "${NODE_NAME}" ]; then
  echo "ERROR: The smoke-test pod has no assigned node."
  exit 1
fi

PROVIDER_ID=$(kubectl get node "${NODE_NAME}" -o jsonpath='{.spec.providerID}')
if [ -z "${PROVIDER_ID}" ]; then
  echo "ERROR: Node ${NODE_NAME} has no provider ID."
  exit 1
fi

NODECLAIM=$(kubectl get nodeclaims \
  -o "jsonpath={range .items[?(@.status.providerID==\"${PROVIDER_ID}\")]}{.metadata.name}{\"\n\"}{end}")
if [ -z "${NODECLAIM}" ] || [[ "${NODECLAIM}" == *$'\n'* ]]; then
  echo "ERROR: Expected exactly one NodeClaim for provider ID ${PROVIDER_ID}; found '${NODECLAIM}'."
  exit 1
fi

echo "==> Verifying NodeClaim ${NODECLAIM} for node ${NODE_NAME}..."
kubectl wait \
  --for=condition=Ready \
  "nodeclaim/${NODECLAIM}" \
  --timeout="${TIMEOUT}"

echo "==> Karpenter smoke test passed: NodeClaim ${NODECLAIM} is Ready and the workload is available on ${NODE_NAME}."
