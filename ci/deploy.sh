#!/usr/bin/env bash
# deploy.sh -- blue/green roll-out of $IMAGE:$IMAGE_TAG on an OCI container instance behind a load
# balancer backend set. Called by .build-and-deploy.yml; every setting comes from CI/CD variables.
#
#  1. start a new container instance from the new image
#  2. add its IP as a backend in $LB_BACKEND_SET and wait for the LB health check to say OK
#  3. remove the old backends, then delete the old container instances of this app
# If the new backend never turns healthy, the new instance is removed and the old one keeps serving.
set -euo pipefail

: "${APP_NAME:?}" "${CI_COMPARTMENT_ID:?}" "${CI_AD:?}" "${CI_SUBNET_ID:?}" "${LB_ID:?}" "${LB_BACKEND_SET:?}"
: "${APP_PORT:?}" "${IMAGE:?}" "${IMAGE_TAG:?}" "${OCIR_TOKEN:?}" "${OCI_USER_NAME:?}" "${DEFINED_TAGS:?}"
CI_SHAPE="${CI_SHAPE:-CI.Standard.E4.Flex}"
CI_OCPUS="${CI_OCPUS:-1}"
CI_MEMORY_GB="${CI_MEMORY_GB:-4}"
CI_NSG_IDS="${CI_NSG_IDS:-}"                  # comma separated, optional
HEALTH_WAIT_SECONDS="${HEALTH_WAIT_SECONDS:-600}"

log() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
name="$APP_NAME-${IMAGE_TAG}"
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

# --- what is serving now ---
old_backends=$(oci lb backend-set get --load-balancer-id "$LB_ID" --backend-set-name "$LB_BACKEND_SET" \
  | jq -r '.data.backends[]? | .name')
log "current backends: ${old_backends:-none}"

# new container instance ---
nsgs=$(jq -cn --arg s "$CI_NSG_IDS" '$s | split(",") | map(select(length > 0))')
vnics=$(jq -cn --arg sn "$CI_SUBNET_ID" --argjson n "$nsgs" '[{subnetId: $sn, nsgIds: $n, isPublicIpAssigned: false}]')
containers=$(jq -cn --arg img "$IMAGE:$IMAGE_TAG" --arg n "$APP_NAME" '[{imageUrl: $img, displayName: $n}]')
pull=$(jq -cn --arg h "${IMAGE%%/*}" --arg u "$(b64 "${OCIR_NAMESPACE:-noaafsd}/$OCI_USER_NAME")" --arg p "$(b64 "$OCIR_TOKEN")" \
  '[{secretType: "BASIC", registryEndpoint: $h, username: $u, password: $p}]')
shape=$(jq -cn --argjson o "$CI_OCPUS" --argjson m "$CI_MEMORY_GB" '{ocpus: $o, memoryInGBs: $m}')

log "creating container instance $name"
# This call returns a WORK REQUEST, not the container instance. Its states are
# SUCCEEDED/FAILED -- passing ACTIVE here is rejected by the CLI outright -- and the new
# instance's OCID is in .data.resources[], not .data.id.
wr=$(oci container-instances container-instance create --compartment-id "$CI_COMPARTMENT_ID" \
  --availability-domain "$CI_AD" --shape "$CI_SHAPE" --shape-config "$shape" --display-name "$name" \
  --containers "$containers" --vnics "$vnics" --image-pull-secrets "$pull" --container-restart-policy ALWAYS \
  --defined-tags "$DEFINED_TAGS" --freeform-tags "$(jq -cn --arg a "$APP_NAME" '{app: $a, "deployed-by": "github"}')" \
  --wait-for-state SUCCEEDED --wait-for-state FAILED --wait-interval-seconds 10 --max-wait-seconds 900)
ci_id=$(jq -r '[.data.resources[]?.identifier] | map(select(test("containerinstance"))) | first // empty' <<<"$wr")
if [ -z "$ci_id" ]; then
  # Fall back to a name lookup -- list is authoritative, unlike the search index which does
  # not see a just-created resource.
  ci_id=$(oci container-instances container-instance list --compartment-id "$CI_COMPARTMENT_ID" --all \
    | jq -r --arg n "$name" '.data.items[]? | select(."display-name"==$n)
        | select(."lifecycle-state" | ascii_downcase | test("delet|terminat") | not) | .id')
fi
[ -n "$ci_id" ] || { log "create did not return a container instance id"; jq . <<<"$wr" >&2; exit 1; }
state=$(oci container-instances container-instance get --container-instance-id "$ci_id" \
  | jq -r '.data."lifecycle-state"')
[ "$state" = ACTIVE ] || { log "container instance is $state, not ACTIVE"; exit 1; }
vnic=$(oci container-instances container-instance get --container-instance-id "$ci_id" | jq -r '.data.vnics[0]."vnic-id"')
ip=$(oci network vnic get --vnic-id "$vnic" | jq -r '.data."private-ip"')
new="$ip:$APP_PORT"
log "new instance $ci_id at $new"

rollback() {
  log "ROLLBACK: removing $new and $name; the old backends are untouched"
  oci lb backend delete --load-balancer-id "$LB_ID" --backend-set-name "$LB_BACKEND_SET" --backend-name "$new" \
    --force --wait-for-state SUCCEEDED >/dev/null 2>&1 || true
  oci container-instances container-instance delete --container-instance-id "$ci_id" --force >/dev/null || true
  exit 1
}

# add it to the LB and wait for a healthy check ---
log "adding backend $new to $LB_BACKEND_SET"
oci lb backend create --load-balancer-id "$LB_ID" --backend-set-name "$LB_BACKEND_SET" \
  --ip-address "$ip" --port "$APP_PORT" --wait-for-state SUCCEEDED --wait-for-state FAILED >/dev/null || rollback
deadline=$(( $(date +%s) + HEALTH_WAIT_SECONDS ))
until [ "$(oci lb backend-health get --load-balancer-id "$LB_ID" --backend-set-name "$LB_BACKEND_SET" \
            --backend-name "$new" | jq -r .data.status)" = OK ]; do
  [ "$(date +%s)" -lt "$deadline" ] || { log "backend not healthy after ${HEALTH_WAIT_SECONDS}s"; rollback; }
  sleep 15
done
log "backend $new is healthy"

# retire the old ones ---
for b in $old_backends; do
  [ "$b" = "$new" ] && continue
  log "removing old backend $b"
  oci lb backend delete --load-balancer-id "$LB_ID" --backend-set-name "$LB_BACKEND_SET" --backend-name "$b" \
    --force --wait-for-state SUCCEEDED >/dev/null
done
# Only instances this pipeline made for this app (freeform tags), never anything else in the compartment.
oci container-instances container-instance list --compartment-id "$CI_COMPARTMENT_ID" --all \
  | jq -r --arg a "$APP_NAME" --arg keep "$ci_id" '.data.items[]?
      | select(."lifecycle-state"=="ACTIVE" and ."freeform-tags".app==$a and ."freeform-tags"."deployed-by"=="github" and .id!=$keep)
      | .id' \
  | while read -r old; do
      log "deleting old container instance $old"
      oci container-instances container-instance delete --container-instance-id "$old" --force >/dev/null
    done
log "done: $APP_NAME now serves $IMAGE:$IMAGE_TAG from $new"
