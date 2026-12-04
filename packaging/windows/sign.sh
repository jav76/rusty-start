#!/usr/bin/env bash
# Signs Windows executables with Azure Artifact Signing through jsign, then verifies each signature
# and its timestamp against the pinned Microsoft root.
#
# Usage: sign.sh <file>...
#
# Runs inside a GitHub Actions job that has `id-token: write`: the job's OIDC token is exchanged for
# an Entra access token through the app registration's federated credential, so no client secret
# exists anywhere. Needs curl, jq, java and osslsigncode.
set -euo pipefail

: "${AZURE_TENANT_ID:?}" "${AZURE_CLIENT_ID:?}"
: "${ARTIFACT_SIGNING_ENDPOINT:?}" "${ARTIFACT_SIGNING_ACCOUNT:?}" "${ARTIFACT_SIGNING_PROFILE:?}"
: "${JSIGN_JAR:?path to the jsign jar}"
: "${ACTIONS_ID_TOKEN_REQUEST_URL:?the job needs the id-token: write permission}"
: "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:?the job needs the id-token: write permission}"

if [ "$#" -eq 0 ]; then
    echo "usage: sign.sh <file>..." >&2
    exit 2
fi

root_certificate="$(dirname "$0")/microsoft-identity-verification-root-2020.pem"

# Tokens travel through pipes rather than arguments so they never show up in the process list of
# the shared runner host.
github_token="$(
    printf 'Authorization: bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
        | curl --silent --show-error --fail-with-body --header @- \
            "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=api://AzureADTokenExchange" \
        | jq --exit-status --raw-output .value
)"
echo "::add-mask::$github_token"

token_response="$(
    printf '%s' "$github_token" \
        | curl --silent --show-error --fail-with-body \
            "https://login.microsoftonline.com/$AZURE_TENANT_ID/oauth2/v2.0/token" \
            --data-urlencode "client_id=$AZURE_CLIENT_ID" \
            --data-urlencode "grant_type=client_credentials" \
            --data-urlencode "scope=https://codesigning.azure.net/.default" \
            --data-urlencode "client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer" \
            --data-urlencode "client_assertion@-"
)" || {
    # The body carries the AADSTS code, which names the cause (for example a subject that does not
    # match the federated credential) and holds no secret.
    echo "failed to get an Artifact Signing token: $token_response" >&2
    exit 1
}
ARTIFACT_SIGNING_TOKEN="$(jq --exit-status --raw-output .access_token <<<"$token_response")"
echo "::add-mask::$ARTIFACT_SIGNING_TOKEN"
export ARTIFACT_SIGNING_TOKEN

# Artifact Signing certificates are valid for three days, so the RFC 3161 timestamp is what keeps
# the signature valid afterwards.
java -jar "$JSIGN_JAR" \
    --storetype TRUSTEDSIGNING \
    --keystore "$ARTIFACT_SIGNING_ENDPOINT" \
    --storepass env:ARTIFACT_SIGNING_TOKEN \
    --alias "$ARTIFACT_SIGNING_ACCOUNT/$ARTIFACT_SIGNING_PROFILE" \
    --tsaurl http://timestamp.acs.microsoft.com \
    --tsmode RFC3161 \
    "$@"

# Debian's CA bundle has no code-signing roots, so both chains are checked against the pinned root.
for file in "$@"; do
    report="$(osslsigncode verify -CAfile "$root_certificate" -TSA-CAfile "$root_certificate" -in "$file" 2>&1)" || {
        echo "$report" >&2
        echo "the signature on $file does not verify" >&2
        exit 1
    }
    if ! grep -q '^Timestamp Server Signature verification: ok' <<<"$report"; then
        echo "$report" >&2
        echo "the signature on $file has no valid timestamp" >&2
        exit 1
    fi
    echo "$file: signed and timestamped"
done
