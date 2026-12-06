# Sourced by release.sh. Remote reads are checked before build or publication.
RELEASE_STATE="absent"
SYMBOLS_STATE="absent"
APPCAST_ITEM="absent"
APPCAST_NEWER="absent"
APPCAST_BASE=""
CASK_SHA=""
CASK_VERSION=""
CASK_DIGEST=""
CASK_PREFLIGHT=0
DRAFT_PREFLIGHT=""
DRAFT_NOTES=""

state_tool() { python3 "$REPO/script/release_state.py" "$@"; }

verify_update_archive() {
  if [ -n "${VERIFY_UPDATE_CMD:-}" ]; then
    run_command_seam "$VERIFY_UPDATE_CMD" "$@"
  else
    /usr/bin/swift "$REPO/script/verify_update.swift" "$@"
  fi
}

# One read-only mount owns metadata validation and cleanup for built and published DMGs.
dmg_mount_is_attached() {
  local mount_point
  mount_point="$(cd "$1" && pwd -P)" || return 1
  /sbin/mount | grep -F " on $mount_point (" >/dev/null
}

mounted_dmg_minimum() (
  local dmg="$1" context="$2" version="${3:-}" check_tickets="${4:-0}" symbols="${5:-}"
  local minimum_args
  # A signal trap's exit unwinds function locals before EXIT on Bash 3.2.
  # This subshell owns cleanup state that must survive that unwind.
  dmg_mount_context="$context"
  dmg_attach_in_progress=1
  dmg_mount_point="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-dmg-verify.XXXXXX")" || return 1
  # Always attempt detach once attach has started, even if it failed or the
  # mount probe missed it. An unmounted image is not a detach failure.
  trap 'cleanup_rc=$?; dmg_was_attached=0;
        if dmg_mount_is_attached "$dmg_mount_point"; then dmg_was_attached=1; fi;
        if ! hdiutil detach "$dmg_mount_point" -force >/dev/null 2>&1; then
          if [ "$dmg_was_attached" -eq 1 ] || dmg_mount_is_attached "$dmg_mount_point"; then
            echo "release: $dmg_mount_context: local DMG detach failed" >&2; cleanup_rc=1;
          fi;
        fi;
        if ! rmdir "$dmg_mount_point"; then
          echo "release: $dmg_mount_context: local mount cleanup failed" >&2; cleanup_rc=1;
        fi; exit "$cleanup_rc"' EXIT
  trap 'if [ "$dmg_attach_in_progress" -eq 1 ]; then echo "release: $dmg_mount_context: local DMG attach interrupted" >&2; fi; exit 130' INT
  trap 'if [ "$dmg_attach_in_progress" -eq 1 ]; then echo "release: $dmg_mount_context: local DMG attach interrupted" >&2; fi; exit 143' TERM
  hdiutil attach "$dmg" -mountpoint "$dmg_mount_point" -nobrowse -readonly -quiet >&2 || {
    echo "release: $context: local DMG attach failed" >&2; return 1;
  }
  dmg_attach_in_progress=0
  test -d "$dmg_mount_point/Pensieve.app" || {
    echo "release: $context: no Pensieve.app inside $dmg" >&2; return 1;
  }
  # Only the fresh publish path checks the app's ticket and Gatekeeper assessment.
  if [ "$check_tickets" -eq 1 ]; then
    run_command_seam "$STAPLER_CMD" validate "$dmg_mount_point/Pensieve.app" >&2 || return 1
    spctl --assess --type exec -vv "$dmg_mount_point/Pensieve.app" >&2 || return 1
  fi
  minimum_args=(--app "$dmg_mount_point/Pensieve.app" --context "$context")
  [ -z "$version" ] || minimum_args+=(--version "$version")
  python3 -B "$REPO/script/minimum_system.py" "${minimum_args[@]}" || return 1
  if [ -n "$symbols" ]; then
    python3 -B "$REPO/script/package_artifacts.py" --app "$dmg_mount_point/Pensieve.app" --check-symbols "$symbols" || return $?
  fi
)

verify_published_dmg() (
  local dmg="$1" length="$2" signature="$3" context="$4" source="$5" public_key
  public_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$REPO/Pensieve/Info.plist")" || return 1
  if ! verify_update_archive "$dmg" "$length" "$signature" "$public_key"; then
    echo "release: $context length or EdDSA signature does not match $source" >&2
    return 1
  fi
  mounted_dmg_minimum "$dmg" "$context" "$VERSION" >/dev/null || return 1
)

verify_cask_artifact() (
  ! is_prerelease || return 0
  # Own a read-only snapshot outside build/dist. This path never prepares or
  # changes the signing folder, and GH_TOKEN here is the public-read credential.
  # Explicit returns also stop callers that disable errexit with an if/OR list.
  local read_dir live_feed branch publication length signature
  read_dir="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-cask-appcast.XXXXXX")" || return 1
  trap 'rm -rf "$read_dir"' EXIT
  live_feed="$read_dir/appcast.xml"
  branch="$(resolve_public_branch)" || return 1
  read_live_appcast "$branch" "$live_feed" "cask appcast read failed" "invalid cask appcast contents response" 0 "" public || return 1
  publication="$(state_tool appcast "$live_feed" "$VERSION" "$DOWNLOAD_PREFIX")" || return 1
  read -r length signature <<< "$publication"
  [ "$length" != absent ] || { echo "release: cask requires a live appcast item for $VERSION" >&2; return 1; }
  verify_published_dmg "$DMG_PATH" "$length" "$signature" "cask artifact" "live appcast" || return 1
)

# Check everything GitHub will tell us without writing: push permission and
# bypass eligibility for every active update ruleset on the default branch.
verify_appcast_token_access() (
  local branch="$1" work_dir response status
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-appcast-preflight.XXXXXX")" || return 1
  trap 'rm -rf "$work_dir"' EXIT

  response="$work_dir/repo.txt"
  if ! appcast_api --include "repos/$PUBLIC_REPO" > "$response"; then
    status="$(http_status "$response")" || status=""
    log_response "$response" >&2 || true
    echo "release: APPCAST_REPO_TOKEN repository access check failed (HTTP $(log_text "${status:-unknown}"))" >&2
    return 1
  fi
  if ! state_tool repo-push "$response"; then
    echo "release: APPCAST_REPO_TOKEN cannot write to $PUBLIC_REPO" >&2
    return 1
  fi

  local rules_pages="$work_dir/branch-rules.json" page=1 next
  printf '[]\n' > "$rules_pages" || return 1
  while :; do
    response="$work_dir/rules-page-$page.txt"
    if ! appcast_api --include "repos/$PUBLIC_REPO/rules/branches/$branch?per_page=100&page=$page" > "$response"; then
      status="$(http_status "$response")" || status=""
      log_response "$response" >&2 || true
      echo "release: branch rules read failed for $PUBLIC_REPO $branch on page $page (HTTP $(log_text "${status:-unknown}"))" >&2
      return 1
    fi
    next="$(state_tool branch-rules-page "$response" "$page" "$PUBLIC_REPO" "$branch" "$rules_pages")" || {
      echo "release: branch rules are unreadable for $PUBLIC_REPO $branch on page $page" >&2
      return 1
    }
    [ "$next" != absent ] || break
    page="$next"
  done

  local ruleset_ids ruleset_id bypass_result decision escaped_name
  ruleset_ids="$(state_tool update-ruleset-ids "$rules_pages")" || {
    echo "release: branch rules are unreadable for $PUBLIC_REPO $branch" >&2
    return 1
  }
  while IFS= read -r ruleset_id; do
    [ -n "$ruleset_id" ] || continue
    response="$work_dir/ruleset-$ruleset_id.txt"
    if ! appcast_api --include "repos/$PUBLIC_REPO/rulesets/$ruleset_id" > "$response"; then
      status="$(http_status "$response")" || status=""
      log_response "$response" >&2 || true
      echo "release: ruleset $ruleset_id read failed for $PUBLIC_REPO $branch (HTTP $(log_text "${status:-unknown}"))" >&2
      return 1
    fi
    if ! bypass_result="$(state_tool ruleset-bypass "$response" "$ruleset_id")"; then
      echo "release: ruleset $ruleset_id is unreadable for $PUBLIC_REPO $branch" >&2
      return 1
    fi
    read -r decision escaped_name <<< "$bypass_result"
    case "$decision" in
      allow) ;;
      deny)
        echo "release: ruleset $escaped_name blocks APPCAST_REPO_TOKEN updates on $PUBLIC_REPO $branch" >&2
        return 1
        ;;
      deny_unnamed)
        echo "release: ruleset $ruleset_id blocks APPCAST_REPO_TOKEN updates on $PUBLIC_REPO $branch" >&2
        return 1
        ;;
      *)
        echo "release: ruleset $ruleset_id could not be verified for $PUBLIC_REPO $branch" >&2
        return 1
        ;;
    esac
  done <<< "$ruleset_ids"
)

read_release_state() {
  local response="$DIST_DIR/release-response.txt" status mode=unpublished
  [ "$APPCAST_ITEM" = absent ] || mode=live
  if run_gh api --include "repos/$PUBLIC_REPO/releases/tags/v$VERSION" > "$response"; then
    RELEASE_STATE="$(state_tool release "$response" "$VERSION" "$mode")" || return 1
    SYMBOLS_STATE="$(state_tool release-symbols "$RELEASE_STATE")" || return 1
  else
    status="$(http_status "$response")"
    [ "$status" = 404 ] || { echo "release: release read failed (HTTP $(log_text "${status:-unknown}"))" >&2; return 1; }
    RELEASE_STATE="absent"
    SYMBOLS_STATE="absent"
  fi
}

# Drafts are not visible through the published by-tag endpoint. Read every page
# explicitly so a failed or malformed later page cannot look like absence.
read_draft_snapshot() {
  local output="$1" response="$DIST_DIR/draft-response.txt" page=1 next
  printf '[]\n' > "$output.pages" || return 1
  while :; do
    run_gh api --include "repos/$PUBLIC_REPO/releases?per_page=100&page=$page" > "$response" || {
      echo "release: draft list read failed on page $page" >&2; return 1;
    }
    next="$(state_tool draft-page "$response" "$page" "$PUBLIC_REPO" "$output.pages")" || {
      echo "release: draft list is unreadable on page $page" >&2; return 1;
    }
    [ "$next" != absent ] || break
    page="$next"
  done
  state_tool drafts "$output.pages" "$VERSION" "$DRAFT_NOTES" > "$output" || return 1
}

cleanup_leftover_drafts() {
  local current="$1" response="$DIST_DIR/draft-by-id.txt" ids release_id
  ids="$(state_tool draft-ids "$current")" || return 1
  while IFS= read -r release_id; do
    [ -n "$release_id" ] || continue
    run_gh api --include "repos/$PUBLIC_REPO/releases/$release_id" > "$response" || {
      echo "release: draft $release_id read before delete failed" >&2; return 1;
    }
    state_tool draft-by-id "$response" "$VERSION" "$DRAFT_NOTES" "$release_id" || return 1
    # GitHub has no conditional draft-only DELETE. A person can still publish or
    # edit this draft in the one-request gap between this read and the delete.
    run_gh api -X DELETE "repos/$PUBLIC_REPO/releases/$release_id" || {
      echo "release: draft $release_id delete failed; rerun to finish cleanup" >&2; return 1;
    }
  done <<< "$ids"
}

verify_tag_target() {
  local response="$DIST_DIR/tag-response.txt" target kind sha depth=0
  local endpoint="repos/$PUBLIC_REPO/git/ref/tags/v$VERSION"
  while :; do
    run_gh api --include "$endpoint" > "$response" || {
      echo "release: tag target read failed" >&2; return 1;
    }
    target="$(state_tool tag "$response")" || return 1
    read -r kind sha <<< "$target"
    if [ "$kind" = commit ]; then
      [ "$sha" = "$(git -C "$REPO" rev-parse HEAD)" ] || {
        echo "release: tag target differs from this checkout" >&2; return 1;
      }
      return 0
    fi
    depth=$((depth + 1))
    [ "$depth" -le 8 ] || { echo "release: tag target nesting is too deep" >&2; return 1; }
    endpoint="repos/$PUBLIC_REPO/git/tags/$sha"
  done
}

cask_preflight() {
  ! is_prerelease || { CASK_PREFLIGHT=1; return 0; }
  local response="$DIST_DIR/cask-response.txt" fields status
  mkdir -p "$DIST_DIR/homebrew"
  CASK_REMOTE="$DIST_DIR/homebrew/base.rb"
  CASK_VERSION=""; CASK_DIGEST=""
  if tap_api --include -X GET "repos/$TAP_REPO/contents/Casks/pensieve.rb" > "$response"; then
    CASK_SHA="$(state_tool contents "$response" "$CASK_REMOTE")" || {
      echo "release: invalid cask contents response" >&2; return 1;
    }
    fields="$(state_tool cask "$CASK_REMOTE")" || return 1
    read -r CASK_VERSION CASK_DIGEST <<< "$fields"
  else
    status="$(http_status "$response")"
    [ "$status" = 404 ] || { echo "release: cask read failed (HTTP $(log_text "${status:-unknown}"))" >&2; return 1; }
    CASK_SHA=""
    rm -f "$CASK_REMOTE"
  fi
  CASK_PREFLIGHT=1
}

publication_preflight() {
  local appcast_state
  if [ -n "$APPCAST_BASE" ]; then
    appcast_state="$(state_tool appcast "$APPCAST_BASE" "$VERSION" "$DOWNLOAD_PREFIX")" || return 1
    { read -r APPCAST_ITEM; read -r APPCAST_NEWER; } <<< "$appcast_state"
  fi
  if [ "$APPCAST_NEWER" != absent ]; then
    echo "release: appcast already names newer version $(log_text "$APPCAST_NEWER"); keeping it"
    [ "$APPCAST_ITEM" != absent ] || { echo "release: refusing older appcast publication for $VERSION" >&2; return 1; }
  fi
  read_release_state
  verify_tag_target
  if [ "$APPCAST_ITEM" = absent ]; then
    DRAFT_NOTES="$DIST_DIR/draft-notes.txt"
    notes_for "$VERSION" "$CHANGELOG_PATH" > "$DRAFT_NOTES" || return 1
    DRAFT_PREFLIGHT="$DIST_DIR/drafts-preflight.json"
    read_draft_snapshot "$DRAFT_PREFLIGHT" || return 1
  fi
  cask_preflight
  if [ "$APPCAST_ITEM" != absent ] && [ "$RELEASE_STATE" = absent ]; then
    echo "release: appcast item exists but GitHub release/DMG is missing" >&2; return 1
  fi
  if [ "$APPCAST_ITEM" = absent ] && [ "$CASK_VERSION" = "$VERSION" ]; then
    echo "release: cask names this version before its appcast item exists" >&2; return 1
  fi
}

recover_live_release() (
  local download_dir length signature symbol_check=65 expected="$RELEASE_STATE"
  download_dir="$(mktemp -d "$DIST_DIR/recovery.XXXXXX")" || return 1
  trap 'rm -rf "$download_dir"' EXIT
  # Downloaded bytes stay outside appcast-input and never reach generate_appcast.
  if ! run_gh release download "v$VERSION" --repo "$PUBLIC_REPO" \
      --pattern "Pensieve-$VERSION.dmg" --dir "$download_dir"; then
    echo "release: published DMG download failed or asset missing" >&2; return 1
  fi
  read -r length signature <<< "$APPCAST_ITEM"
  verify_published_dmg "$download_dir/Pensieve-$VERSION.dmg" "$length" "$signature" "published DMG" "appcast" || return 1
  ditto "$download_dir/Pensieve-$VERSION.dmg" "$DMG_PATH" || return 1
  if [ "$SYMBOLS_STATE" = uploaded ]; then
    run_gh release download "v$VERSION" --repo "$PUBLIC_REPO" \
      --pattern "Pensieve-$VERSION-dSYMs.zip" --dir "$download_dir" || return 1
    mounted_dmg_minimum "$DMG_PATH" "published dSYMs" "$VERSION" 0 \
      "$download_dir/Pensieve-$VERSION-dSYMs.zip" >/dev/null || return 1
  else
    if [ -f "$DSYM_PATH" ]; then
      symbol_check=0
      mounted_dmg_minimum "$DMG_PATH" "recovery dSYMs" "$VERSION" 0 "$DSYM_PATH" >/dev/null || symbol_check=$?
    fi
    case "$symbol_check" in
      0)
        verify_tag_target || return 1
        read_release_state || return 1
        [ "$RELEASE_STATE" = "$expected" ] || { echo "release: release changed since preflight; stopping" >&2; return 1; }
        run_gh release upload "v$VERSION" "$DSYM_PATH" --repo "$PUBLIC_REPO" --clobber || return 1
        ;;
      65) echo "release: dSYMs are missing; no local dSYMs match the published DMG" >&2 ;;
      *) return 1 ;;
    esac
  fi
  # The cask step uses this verified artifact with its separate tap credential.
  echo "release: GitHub release and appcast done; verified published DMG"
  report_cask_publication
)

publish_release_asset() {
  local expected="$RELEASE_STATE" current="$DIST_DIR/drafts-current.json"
  verify_tag_target
  read_draft_snapshot "$current" || return 1
  state_tool compare-drafts "$DRAFT_PREFLIGHT" "$current" || return 1
  read_release_state
  [ "$RELEASE_STATE" = "$expected" ] || { echo "release: release changed since preflight; stopping" >&2; return 1; }
  cleanup_leftover_drafts "$current" || return 1
  if [ "$RELEASE_STATE" = absent ]; then
    build_release_args "$CHANGELOG_PATH"
    run_gh "${RELEASE_ARGS[@]+"${RELEASE_ARGS[@]}"}"
    rm -f "$RELEASE_NOTES_FILE"
  else
    echo "release: replacing unpublished DMG and dSYMs assets in existing release"
    run_gh release upload "v$VERSION" "$DMG_PATH" "$DSYM_PATH" --repo "$PUBLIC_REPO" --clobber
  fi
}
