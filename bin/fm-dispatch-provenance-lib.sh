#!/usr/bin/env bash
# shellcheck disable=SC2034 # output globals are read by sourcing callers.
# fm-dispatch-provenance-lib.sh - single owner of crew-dispatch routing
# authority resolution, inheritance receipt/freshness verification, and
# declared-profile agreement checks.
#
# Sourced by bin/fm-dispatch-resolve.sh, bin/fm-spawn.sh, and
# bin/fm-bootstrap.sh.
#
# Freshness contract:
#   - In a primary home (no .fm-secondmate-home) or when FM_CONFIG_OVERRIDE
#     points outside $FM_HOME/config, $CONFIG/crew-dispatch.json is the local
#     routing authority. Its revision identity is its SHA-256 digest.
#   - In a secondmate home (.fm-secondmate-home present as a regular file)
#     operating on its own $FM_HOME/config:
#     * If config/.fm-inherit-crew-dispatch.json.generation exists (written by
#       bin/fm-config-inherit-lib.sh on local propagation and by
#       bin/fm-remote-inherit.sh on remote propagation), it must be a safe
#       4-line record (<gen>, <bytes>, <sha256>, <put|absent>) matching the
#       current destination bytes or absence.
#     * If .fm-secondmate-parent exists, it is parsed with
#       bin/fm-secondmate-parent-lib.sh (fail closed if malformed/unsafe).
#       - route=local: walks local parents to the local root home and compares
#         <root>/config/crew-dispatch.json directly against this home's copy.
#         Any divergence (stale copy, missing local copy when primary has one,
#         leftover local copy when primary has none, or unreachable primary)
#         refuses so a partially synchronized home never passes as current.
#       - route=remote: live primary bytes are on another host and cannot be
#         verified locally (residual boundary). A present local copy requires a
#         valid put receipt matching its bytes and reports
#         inherited-remote-receipt.
#     * If .fm-secondmate-parent is absent (legacy seeded home), a present local
#       copy requires a valid put receipt and reports inherited-receipt-only.
#
# Public functions:
#   fm_dispatch_sha256 <file>
#   fm_dispatch_inherit_receipt_path <config-dir>
#   fm_dispatch_inherit_receipt_check <rules-file> <receipt-file>
#   fm_dispatch_authority_resolve <home> <config-dir>
#   fm_dispatch_profile_matches_rules <rules-file> <harness> <model> <effort> <raw-launch> [<crew-harness>]

FM_DISPATCH_PROV_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_DISPATCH_EMPTY_SHA256="e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

# fm_dispatch_sha256 <file> - print lowercase 64-hex SHA-256 of <file>.
fm_dispatch_sha256() {
  local file=$1 digest=''
  [ -f "$file" ] && [ -r "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    digest=$(shasum -a 256 "$file" 2>/dev/null | awk '{print $1}') || digest=''
  elif command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$file" 2>/dev/null | awk '{print $1}') || digest=''
  elif command -v perl >/dev/null 2>&1; then
    digest=$(perl -MDigest::SHA=sha256_hex -e '
      open my $fh, "<:raw", $ARGV[0] or exit 1;
      local $/;
      my $data = <$fh>;
      $data = "" unless defined $data;
      print sha256_hex($data), "\n";
    ' -- "$file" 2>/dev/null) || digest=''
  elif command -v python3 >/dev/null 2>&1; then
    digest=$(python3 -c '
import hashlib, sys
with open(sys.argv[1], "rb") as f:
    print(hashlib.sha256(f.read()).hexdigest())
' "$file" 2>/dev/null) || digest=''
  else
    return 1
  fi
  digest=$(printf '%s' "$digest" | tr 'A-F' 'a-f')
  case "$digest" in
    ''|*[!0-9a-f]*) return 1 ;;
  esac
  [ "${#digest}" -eq 64 ] || return 1
  printf '%s\n' "$digest"
}

# fm_dispatch_inherit_receipt_path <config-dir>
fm_dispatch_inherit_receipt_path() {
  printf '%s/.fm-inherit-crew-dispatch.json.generation\n' "${1%/}"
}

# fm_dispatch_inherit_receipt_check <rules-file> <receipt-file>
# Validate the 4-line inheritance receipt against <rules-file>.
# Sets FM_DISPATCH_RECEIPT_GEN, FM_DISPATCH_RECEIPT_CMD,
# FM_DISPATCH_RECEIPT_SHA256, and FM_DISPATCH_RECEIPT_DIAG.
fm_dispatch_inherit_receipt_check() {
  local rules_file=$1 receipt=$2 gen='' bytes='' sha='' cmd='' extra='' have=''
  # shellcheck disable=SC2034 # Output globals read by callers.
  FM_DISPATCH_RECEIPT_GEN=''
  # shellcheck disable=SC2034
  FM_DISPATCH_RECEIPT_CMD=''
  # shellcheck disable=SC2034
  FM_DISPATCH_RECEIPT_SHA256=''
  # shellcheck disable=SC2034
  FM_DISPATCH_RECEIPT_DIAG=''

  if [ -L "$receipt" ] || [ ! -f "$receipt" ]; then
    FM_DISPATCH_RECEIPT_DIAG="inheritance receipt is missing or unsafe"
    return 1
  fi
  if [ ! -r "$receipt" ]; then
    FM_DISPATCH_RECEIPT_DIAG="inheritance receipt is unreadable"
    return 1
  fi
  {
    IFS= read -r gen \
      && IFS= read -r bytes \
      && IFS= read -r sha \
      && IFS= read -r cmd \
      && { ! IFS= read -r extra && [ -z "$extra" ]; }
  } < "$receipt" || {
    FM_DISPATCH_RECEIPT_DIAG="inheritance receipt is malformed"
    return 1
  }
  case "$gen" in
    ''|*[!0-9]*)
      FM_DISPATCH_RECEIPT_DIAG="inheritance receipt generation is malformed"
      return 1
      ;;
  esac
  if [ "${#gen}" -gt 18 ] || [ "$gen" -lt 1 ]; then
    FM_DISPATCH_RECEIPT_DIAG="inheritance receipt generation is out of range"
    return 1
  fi
  case "$bytes" in
    ''|*[!0-9]*)
      FM_DISPATCH_RECEIPT_DIAG="inheritance receipt byte count is malformed"
      return 1
      ;;
  esac
  sha=$(printf '%s' "$sha" | tr 'A-F' 'a-f')
  case "$sha" in
    ''|*[!0-9a-f]*)
      FM_DISPATCH_RECEIPT_DIAG="inheritance receipt hash is malformed"
      return 1
      ;;
  esac
  if [ "${#sha}" -ne 64 ]; then
    FM_DISPATCH_RECEIPT_DIAG="inheritance receipt hash is malformed"
    return 1
  fi
  case "$cmd" in
    put|absent) ;;
    *)
      FM_DISPATCH_RECEIPT_DIAG="inheritance receipt records an unknown operation '$cmd'"
      return 1
      ;;
  esac
  if [ "$cmd" = absent ]; then
    if [ "$bytes" != 0 ] || [ "$sha" != "$FM_DISPATCH_EMPTY_SHA256" ]; then
      FM_DISPATCH_RECEIPT_DIAG="inheritance receipt records an invalid absent payload"
      return 1
    fi
    if [ -e "$rules_file" ] || [ -L "$rules_file" ]; then
      FM_DISPATCH_RECEIPT_DIAG="inheritance receipt (gen $gen) records crew-dispatch.json absent, but a local copy exists"
      return 1
    fi
    # shellcheck disable=SC2034
    FM_DISPATCH_RECEIPT_GEN=$gen
    # shellcheck disable=SC2034
    FM_DISPATCH_RECEIPT_CMD=$cmd
    # shellcheck disable=SC2034
    FM_DISPATCH_RECEIPT_SHA256=$sha
    return 0
  fi
  if [ -L "$rules_file" ] || [ ! -f "$rules_file" ] || [ ! -r "$rules_file" ]; then
    FM_DISPATCH_RECEIPT_DIAG="inherited config/crew-dispatch.json is missing, unreadable, or unsafe (receipt gen $gen)"
    return 1
  fi
  have=$(LC_ALL=C wc -c < "$rules_file" 2>/dev/null | tr -d '[:space:]')
  if [ "$have" != "$bytes" ]; then
    FM_DISPATCH_RECEIPT_DIAG="config/crew-dispatch.json diverges from its inheritance receipt (gen $gen)"
    return 1
  fi
  have=$(fm_dispatch_sha256 "$rules_file") || {
    FM_DISPATCH_RECEIPT_DIAG="cannot hash config/crew-dispatch.json to verify inheritance receipt (gen $gen)"
    return 1
  }
  if [ "$have" != "$sha" ]; then
    FM_DISPATCH_RECEIPT_DIAG="config/crew-dispatch.json diverges from its inheritance receipt (gen $gen)"
    return 1
  fi
  # shellcheck disable=SC2034
  FM_DISPATCH_RECEIPT_GEN=$gen
  # shellcheck disable=SC2034
  FM_DISPATCH_RECEIPT_CMD=$cmd
  # shellcheck disable=SC2034
  FM_DISPATCH_RECEIPT_SHA256=$sha
  return 0
}

# _fm_dispatch_local_root_home <home> - walk local .fm-secondmate-parent links
# to the local root home (same contract as fm_firstmate_root_home).
_fm_dispatch_local_root_home() {
  local home=$1 marker parent seen="|" depth=0
  home=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  if ! declare -F fm_secondmate_parent_record_parse >/dev/null 2>&1; then
    # shellcheck source=bin/fm-secondmate-parent-lib.sh
    . "$FM_DISPATCH_PROV_LIB_DIR/fm-secondmate-parent-lib.sh"
  fi
  while [ -e "$home/.fm-secondmate-parent" ] || [ -L "$home/.fm-secondmate-parent" ]; do
    marker="$home/.fm-secondmate-parent"
    fm_secondmate_parent_record_parse "$marker" || return 1
    case "$FM_SECONDMATE_PARENT_ROUTE" in
      local) ;;
      remote) break ;;
      *) return 1 ;;
    esac
    parent=$(CDPATH='' cd -- "$FM_SECONDMATE_PARENT_HOME" 2>/dev/null && pwd -P) || return 1
    case "$seen" in *"|$parent|"*) return 1 ;; esac
    seen="$seen$home|"
    home=$parent
    depth=$((depth + 1))
    [ "$depth" -le 64 ] || return 1
  done
  printf '%s\n' "$home"
}

# _fm_dispatch_config_belongs_to_home <home> <config-dir> - true when
# <config-dir> refers to <home>/config (even if config/ does not exist yet).
_fm_dispatch_config_belongs_to_home() {
  local home=$1 config=$2 home_real config_real home_cfg_real
  home_real=$(CDPATH='' cd -- "$home" 2>/dev/null && pwd -P) || return 1
  if [ -d "$config" ] && [ -d "$home_real/config" ]; then
    config_real=$(CDPATH='' cd -- "$config" 2>/dev/null && pwd -P) || return 1
    home_cfg_real=$(CDPATH='' cd -- "$home_real/config" 2>/dev/null && pwd -P) || return 1
    [ "$config_real" = "$home_cfg_real" ]
    return
  fi
  [ "${config%/}" = "${home%/}/config" ] || [ "${config%/}" = "$home_real/config" ]
}

# fm_dispatch_authority_resolve <home> <config-dir>
# Sets:
#   FM_DISPATCH_AUTH_STATE   (active|absent|refused)
#   FM_DISPATCH_AUTH_SOURCE  (local|inherited-local-verified|inherited-remote-receipt|inherited-receipt-only)
#   FM_DISPATCH_RULES_SHA256 (64-hex or empty)
#   FM_DISPATCH_INHERIT_GEN  (positive integer or empty)
#   FM_DISPATCH_PARENT_HOME  (root home path when local parent checked, else empty)
#   FM_DISPATCH_AUTH_REASON  (actionable refusal reason when refused, else empty)
# Returns 0 on active/absent, 1 on refused.
fm_dispatch_authority_resolve() {
  local home=$1 config=$2 rules receipt receipt_present=0 local_sha='' parent_root=''
  local parent_rules='' parent_sha='' marker parent_marker
  FM_DISPATCH_AUTH_STATE=refused
  FM_DISPATCH_AUTH_SOURCE=local
  FM_DISPATCH_RULES_SHA256=''
  FM_DISPATCH_INHERIT_GEN=''
  FM_DISPATCH_PARENT_HOME=''
  FM_DISPATCH_AUTH_REASON=''

  rules="${config%/}/crew-dispatch.json"
  marker="${home%/}/.fm-secondmate-home"

  # Determine whether this home is a secondmate operating on its own config dir.
  if [ -L "$marker" ]; then
    FM_DISPATCH_AUTH_REASON="secondmate identity marker $marker must not be a symlink"
    return 1
  fi
  if [ -f "$marker" ] && _fm_dispatch_config_belongs_to_home "$home" "$config"; then
    receipt=$(fm_dispatch_inherit_receipt_path "$config")
    if [ -e "$receipt" ] || [ -L "$receipt" ]; then
      receipt_present=1
      if ! fm_dispatch_inherit_receipt_check "$rules" "$receipt"; then
        FM_DISPATCH_AUTH_REASON="invalid inherited routing receipt: $FM_DISPATCH_RECEIPT_DIAG"
        return 1
      fi
      FM_DISPATCH_INHERIT_GEN=$FM_DISPATCH_RECEIPT_GEN
    fi

    parent_marker="${home%/}/.fm-secondmate-parent"
    if [ -e "$parent_marker" ] || [ -L "$parent_marker" ]; then
      if ! declare -F fm_secondmate_parent_record_parse >/dev/null 2>&1; then
        # shellcheck source=bin/fm-secondmate-parent-lib.sh
        . "$FM_DISPATCH_PROV_LIB_DIR/fm-secondmate-parent-lib.sh"
      fi
      if ! fm_secondmate_parent_record_parse "$parent_marker"; then
        FM_DISPATCH_AUTH_REASON="secondmate parent binding $parent_marker is malformed or unsafe; cannot verify routing authority"
        return 1
      fi
      if [ "$FM_SECONDMATE_PARENT_ROUTE" = local ]; then
        parent_root=$(_fm_dispatch_local_root_home "$home") || {
          FM_DISPATCH_AUTH_REASON="local primary home for routing authority is unreachable; cannot verify config/crew-dispatch.json freshness"
          return 1
        }
        FM_DISPATCH_PARENT_HOME=$parent_root
        FM_DISPATCH_AUTH_SOURCE=inherited-local-verified
        parent_rules="$parent_root/config/crew-dispatch.json"
        if [ -e "$parent_rules" ] || [ -L "$parent_rules" ]; then
          if [ ! -f "$parent_rules" ] || [ ! -r "$parent_rules" ]; then
            FM_DISPATCH_AUTH_REASON="primary routing policy at $parent_rules is not a readable regular file; cannot verify freshness"
            return 1
          fi
          parent_sha=$(fm_dispatch_sha256 "$parent_rules") || {
            FM_DISPATCH_AUTH_REASON="cannot hash primary routing policy at $parent_rules; cannot verify freshness"
            return 1
          }
          if [ ! -e "$rules" ] && [ ! -L "$rules" ]; then
            FM_DISPATCH_AUTH_REASON="partially synchronized secondmate home: primary home $parent_root has active config/crew-dispatch.json (sha256:${parent_sha:0:12}) that is missing here; run bin/fm-config-push.sh to converge"
            return 1
          fi
          if [ -L "$rules" ] || [ ! -f "$rules" ] || [ ! -r "$rules" ]; then
            FM_DISPATCH_AUTH_REASON="local config/crew-dispatch.json is not a readable regular file"
            return 1
          fi
          local_sha=$(fm_dispatch_sha256 "$rules") || {
            FM_DISPATCH_AUTH_REASON="cannot hash local config/crew-dispatch.json"
            return 1
          }
          if [ "$local_sha" != "$parent_sha" ]; then
            FM_DISPATCH_AUTH_REASON="stale secondmate routing copy: local config/crew-dispatch.json (sha256:${local_sha:0:12}${FM_DISPATCH_INHERIT_GEN:+, inherit gen $FM_DISPATCH_INHERIT_GEN}) does not match primary home $parent_root (sha256:${parent_sha:0:12}); run bin/fm-config-push.sh to converge"
            return 1
          fi
          FM_DISPATCH_AUTH_STATE=active
          FM_DISPATCH_RULES_SHA256=$local_sha
          return 0
        fi
        # Primary has no config/crew-dispatch.json.
        if [ -e "$rules" ] || [ -L "$rules" ]; then
          FM_DISPATCH_AUTH_REASON="stale secondmate routing copy: primary home $parent_root has no config/crew-dispatch.json, but a local copy still exists here; run bin/fm-config-push.sh to converge"
          return 1
        fi
        FM_DISPATCH_AUTH_STATE=absent
        return 0
      fi
      # route=remote: live parent lives on another host and is not locally readable.
      FM_DISPATCH_AUTH_SOURCE=inherited-remote-receipt
      if [ -e "$rules" ] || [ -L "$rules" ]; then
        if [ "$receipt_present" -ne 1 ] || [ "$FM_DISPATCH_RECEIPT_CMD" != put ]; then
          FM_DISPATCH_AUTH_REASON="unverified inherited config/crew-dispatch.json in remote secondmate home: missing inheritance receipt config/.fm-inherit-crew-dispatch.json.generation"
          return 1
        fi
        FM_DISPATCH_AUTH_STATE=active
        FM_DISPATCH_RULES_SHA256=$FM_DISPATCH_RECEIPT_SHA256
        return 0
      fi
      FM_DISPATCH_AUTH_STATE=absent
      return 0
    fi

    # Legacy secondmate home without .fm-secondmate-parent.
    FM_DISPATCH_AUTH_SOURCE=inherited-receipt-only
    if [ -e "$rules" ] || [ -L "$rules" ]; then
      if [ "$receipt_present" -ne 1 ] || [ "$FM_DISPATCH_RECEIPT_CMD" != put ]; then
        FM_DISPATCH_AUTH_REASON="unverified config/crew-dispatch.json in secondmate home: neither .fm-secondmate-parent nor inheritance receipt config/.fm-inherit-crew-dispatch.json.generation is present"
        return 1
      fi
      FM_DISPATCH_AUTH_STATE=active
      FM_DISPATCH_RULES_SHA256=$FM_DISPATCH_RECEIPT_SHA256
      return 0
    fi
    FM_DISPATCH_AUTH_STATE=absent
    return 0
  fi

  # Primary home (or explicit external FM_CONFIG_OVERRIDE).
  FM_DISPATCH_AUTH_SOURCE=local
  if [ ! -e "$rules" ] && [ ! -L "$rules" ]; then
    FM_DISPATCH_AUTH_STATE=absent
    return 0
  fi
  if [ ! -f "$rules" ] || [ ! -r "$rules" ]; then
    FM_DISPATCH_AUTH_REASON="config/crew-dispatch.json is not a readable regular file"
    return 1
  fi
  local_sha=$(fm_dispatch_sha256 "$rules") || {
    FM_DISPATCH_AUTH_REASON="cannot hash config/crew-dispatch.json to verify routing revision"
    return 1
  }
  FM_DISPATCH_AUTH_STATE=active
  FM_DISPATCH_RULES_SHA256=$local_sha
  return 0
}

# fm_dispatch_profile_matches_rules <rules-file> <harness> <model> <effort> <raw-launch> [<crew-harness>]
# Checks whether the launch flags match a profile declared in <rules-file>.
# Sets:
#   FM_DISPATCH_PROFILE_MATCH (declared|fallback-crew-harness|unconstrained|mismatch|error)
#   FM_DISPATCH_PROFILE_DIAG  (detail on error, else empty)
fm_dispatch_profile_matches_rules() {
  local rules_file=$1 harness=$2 model=${3:-} effort=${4:-} raw=${5:-0} crew_harness=${6:-}
  local norm_model='' norm_effort='' result=''
  FM_DISPATCH_PROFILE_MATCH=error
  # shellcheck disable=SC2034 # Output global read by callers.
  FM_DISPATCH_PROFILE_DIAG=''

  if ! command -v jq >/dev/null 2>&1; then
    FM_DISPATCH_PROFILE_DIAG="jq is required to verify launch flags against config/crew-dispatch.json"
    return 1
  fi
  if [ ! -f "$rules_file" ] || [ ! -r "$rules_file" ]; then
    FM_DISPATCH_PROFILE_DIAG="config/crew-dispatch.json is not readable"
    return 1
  fi
  [ "$model" = default ] || norm_model=$model
  [ "$effort" = default ] || norm_effort=$effort

  result=$(jq -r \
    --arg harness "$harness" \
    --arg model "$norm_model" \
    --arg effort "$norm_effort" \
    --arg raw "$raw" \
    --arg crew "$crew_harness" '
    def profiles($v):
      if ($v | type) == "array" then $v
      elif ($v | type) == "object" then [$v]
      else []
      end;
    if type != "object" then "error:top-level value must be an object"
    elif has("rules") and (.rules | type) != "array" then "error:rules must be an array"
    elif has("default") and ((.default | type) != "object" and (.default | type) != "array") then "error:default must be a profile object or array"
    elif any((.rules // [])[]; type != "object") then "error:each rule must be an object"
    else
      ([(.rules // [])[] | profiles(.use?)[]] + [profiles(.default // null)[]]) as $raw_profiles
      | if any($raw_profiles[]; type != "object" or (.harness | type) != "string" or (.harness | length) == 0) then "error:each profile must be an object with a non-empty harness"
        elif any($raw_profiles[]; has("model") and ((.model | type) != "string" or (.model | length) == 0)) then "error:profile model must be a non-empty string when present"
        elif any($raw_profiles[]; has("effort") and ((.effort | type) != "string" or (.effort | length) == 0)) then "error:profile effort must be a non-empty string when present"
        else
          (has("default") and (profiles(.default) | length) > 0) as $has_default
          | if ($raw_profiles | length) == 0 then "unconstrained"
            elif $raw == "1" then "mismatch"
            elif any($raw_profiles[];
              .harness == $harness
              and (((.model // "") == "") or ($model == .model))
              and (((.effort // "") == "") or ($effort == .effort)))
            then "declared"
            elif (($has_default | not) and $crew != "" and $harness == $crew and $model == "")
            then "fallback-crew-harness"
            else "mismatch"
            end
        end
    end
  ' "$rules_file" 2>/dev/null) || {
    FM_DISPATCH_PROFILE_DIAG="malformed JSON in config/crew-dispatch.json"
    return 1
  }
  case "$result" in
    error:*)
      FM_DISPATCH_PROFILE_MATCH=error
      FM_DISPATCH_PROFILE_DIAG=${result#error:}
      return 1
      ;;
    declared|fallback-crew-harness|unconstrained|mismatch)
      FM_DISPATCH_PROFILE_MATCH=$result
      return 0
      ;;
    *)
      FM_DISPATCH_PROFILE_MATCH=error
      FM_DISPATCH_PROFILE_DIAG="unexpected profile verification result"
      return 1
      ;;
  esac
}
