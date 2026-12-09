#!/usr/bin/env bash
#
# Looks for signs that something prov.sh installs has been compromised or is
# being actively exploited. Reads the inventory written by check-sources.sh
# (run it w/ INVENTORY_DIR=dir) and checks:
#   - debian: source packages w/ a CVE that's open in testing and listed in
#     CISA's Known Exploited Vulnerabilities catalog;
#   - git release assets: re-uploaded assets and assets uploaded by an account
#     that uploaded none of the previous releases' assets; downloads each asset
#     and scans its embedded dependencies (Go buildinfo, Cargo.lock, ...) w/ grype;
#   - every github/codeberg repo referenced from prov.sh's active lines, plus
#     test/scan-extra-repos.txt: transferred/renamed, archived & deleted repos,
#     recently published repo security advisories, and recent open issues
#     mentioning compromise/malware/backdoor etc.
#
# Findings fail the run; notes (archived repos, critical dependency vulns,
# assets that couldn't be scanned, ...) are only reported. Findings that were
# reviewed & deemed fine are acknowledged by adding their key (printed in
# backticks) to test/scan-ignore.txt.
#
# deps: curl, jq, grype; optionally unsquashfs (AppImages), dpkg-deb, unzip, zstd.
# GitHub API requests are authenticated w/ $GITHUB_TOKEN, falling back to `gh auth token`.
#
# downloaded assets are untrusted: they're only ever extracted & read, never executed.
#
# usage: scan-advisories.sh <inventory-dir> [debian] [assets] [repos]   (default: all checks)

set -o pipefail

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || exit 1
readonly REPO="${SELF_DIR%/*}"
readonly IGNORE_FILE="$SELF_DIR/scan-ignore.txt"
readonly EXTRA_REPOS_FILE="$SELF_DIR/scan-extra-repos.txt"
readonly ADVISORY_DAYS=30      # report repo security advisories published within this many days
readonly ISSUE_DAYS=90         # report matching open issues created within this many days
readonly REUPLOAD_SECS=3600    # asset modified this long after its upload counts as a re-upload
readonly MAX_ASSET_SIZE=1500M
# github search allows at most 5 OR operators:
readonly ISSUE_TERMS='compromised OR malware OR malicious OR backdoor OR hijacked OR "supply chain"'
readonly CODEBERG_ISSUE_TERMS=(compromised malware malicious backdoor hijacked 'supply chain')
# our own repos, and path segments that aren't owners:
readonly SKIP_OWNERS_RGX='^(laur89|laur|api|orgs|sponsors|settings|user-attachments|apps|marketplace|topics|features|login)$'

declare -a FINDINGS NOTES IGNORED
declare -A IGNORE KEV
INV=''
WORK=''
AUTH=''
SKIP_DEPS=''
# jq def turning empty values into '-', as consecutive tabs would collapse in `IFS=$'\t' read`:
readonly JQ_D='def d: if . == null or . == "" then "-" else tostring end;'


finding() {  # $1 - key, $2 - description
    if [[ -n "${IGNORE[$1]}" ]]; then
        IGNORED+=("\`$1\`")
        return 0
    fi
    FINDINGS+=("$2 (\`$1\`)")
    echo "FINDING: $2 [$1]" >&2
}


note() {
    NOTES+=("$1")
    echo "note: $1" >&2
}


# make untrusted text safe for a single markdown line & for stdout, where
# github actions would interpret lines starting w/ '::' as workflow commands
clean() {
    local s="$1"
    s="${s//[$'\r\n\t`']/ }"
    s="${s//::/: :}"
    printf '%s' "${s:0:150}"
}


section() {
    if [[ "$GITHUB_ACTIONS" == true ]]; then
        echo "::group::$1"
    else
        printf '\n=== %s ===\n' "$1"
    fi
}


section_end() {
    [[ "$GITHUB_ACTIONS" == true ]] && echo '::endgroup::'
}


resolve_token() {
    local token="$GITHUB_TOKEN"

    [[ -z "$token" ]] && command -v gh >/dev/null && token="$(gh auth token 2>/dev/null)"
    if [[ -z "$token" ]]; then
        echo "WARN: no GitHub token found, API requests are heavily rate-limited" >&2
        return 0
    fi
    # passed as curl config via stdin, keeping it out of argv:
    token="${token//\\/\\\\}"
    AUTH="header = \"Authorization: Bearer ${token//\"/\\\"}\""
}


# GET from github's REST api, echoing the response body. redirects (e.g. of
# transferred repos) are followed. sleeps until the rate limit resets if it's
# about to be exhausted.
#
# $1 - path after https://api.github.com/
# returns 4 on 404, 1 on other errors
gh_api() {
    local path="$1" code remaining reset wait i limited

    for i in 1 2; do
        code="$(curl -sSL --retry 2 -m 60 -o "$WORK/body" -D "$WORK/headers" -w '%{http_code}' -K - \
                -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
                -- "https://api.github.com/$path" <<< "$AUTH")" || return 1

        remaining="$(awk -F': *' 'tolower($1) == "x-ratelimit-remaining" {r = $2} END {print r + 0}' "$WORK/headers" | tr -d '\r')"
        reset="$(awk -F': *' 'tolower($1) == "x-ratelimit-reset" {r = $2} END {print r + 0}' "$WORK/headers" | tr -d '\r')"
        limited=''
        [[ "$code" == 429 ]] || { [[ "$code" == 403 ]] && grep -qiE '^(retry-after|x-ratelimit-remaining: *0)' "$WORK/headers"; } && limited=1
        if [[ -n "$limited" ]] || [[ "$remaining" -lt 5 && "$reset" -gt 0 ]]; then
            wait=$(( reset - $(date +%s) + 5 ))
            [[ "$wait" -lt 60 ]] && wait=60  # also covers secondary rate limits, which don't set reset
            if [[ "$wait" -gt 1800 ]]; then
                echo "ERR: github rate limit exhausted for ${wait}s" >&2
                return 1
            fi
            echo "rate-limited, sleeping ${wait}s..." >&2
            sleep "$wait"
            [[ -n "$limited" ]] && continue
        fi
        break
    done

    case "$code" in
        2*)  cat -- "$WORK/body" ;;
        404) return 4 ;;
        *)   echo "ERR: github api [$path] returned $code" >&2; return 1 ;;
    esac
}


codeberg_api() {
    curl -fsSL --retry 2 -m 60 -- "https://codeberg.org/api/v1/$1"
}


load_ignores() {
    local key

    [[ -f "$IGNORE_FILE" ]] || return 0
    while read -r key _; do
        [[ -z "$key" || "$key" == '#'* ]] && continue
        IGNORE["$key"]=1
    done < "$IGNORE_FILE"
}


load_kev() {
    local id

    curl -fsSL --retry 2 -m 120 -o "$WORK/kev.json" \
        -- 'https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json' \
        || { note "fetching CISA KEV catalog failed; exploited-vuln checks are skipped"; return 1; }
    while IFS= read -r id; do
        KEV["$id"]=1
    done < <(jq -r '.vulnerabilities[].cveID' "$WORK/kev.json")
    echo "loaded ${#KEV[@]} known exploited CVEs"
}


check_debian() {
    local rel src cve urgency sid_status sid_fix n

    section 'debian packages: open CVEs that are known to be exploited'
    rel="$(cat -- "$INV/codename" 2>/dev/null)"
    if [[ -z "$rel" || ! -s "$INV/apt-src.txt" ]]; then
        note "inventory lacks codename or apt-src.txt; debian check skipped"
        section_end
        return 0
    fi
    if [[ "${#KEV[@]}" -eq 0 ]]; then
        section_end
        return 0
    fi

    curl -fsSL --retry 2 -m 600 -o "$WORK/tracker.json" -- 'https://security-tracker.debian.org/tracker/data/json' \
        || { note "fetching debian security tracker data failed; debian check skipped"; section_end; return 0; }
    jq -r '.vulnerabilities[].cveID' "$WORK/kev.json" > "$WORK/kev.txt"

    n=0
    while IFS=$'\t' read -r src cve urgency sid_status sid_fix; do
        (( n++ ))
        [[ "$sid_fix" == - ]] && sid_fix='' || sid_fix=", fixed in $sid_fix"
        finding "debian:$src:$cve" "debian [$src]: exploited $cve is open in $rel (urgency: $urgency; sid: $sid_status$sid_fix)"
    done < <(jq -r --rawfile src "$INV/apt-src.txt" --rawfile kev "$WORK/kev.txt" --arg rel "$rel" "$JQ_D"'
        ($src | split("\n") | map(select(length > 0) | {(.): true}) | add) as $S
        | ($kev | split("\n") | map(select(length > 0) | {(.): true}) | add) as $K
        | to_entries[] | select($S[.key]) | .key as $p
        | .value | to_entries[]
        | select($K[.key] and .value.releases[$rel].status == "open" and .value.releases[$rel].urgency != "unimportant")
        | [$p, .key, (.value.releases[$rel].urgency | d),
           (.value.releases.sid.status | d), (.value.releases.sid.fixed_version | d)]
        | @tsv' "$WORK/tracker.json")
    echo "checked $(wc -l < "$INV/apt-src.txt") source packages against the $rel tracker; $n hits"
    section_end
}


# echo [forge owner repo tag] of a release asset url
parse_asset_url() {
    local u="$1"

    if [[ "$u" =~ ^https://github\.com/([^/]+)/([^/]+)/releases/download/(.+)/[^/]+$ ]]; then
        echo "github ${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
    elif [[ "$u" =~ ^https://api\.github\.com/repos/([^/]+)/([^/]+)/(tarball|zipball)/([^/]+)$ ]]; then
        echo "github ${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[4]}"
    elif [[ "$u" =~ ^https://codeberg\.org/([^/]+)/([^/]+)/releases/download/(.+)/[^/]+$ ]]; then
        echo "codeberg ${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
    elif [[ "$u" =~ ^https://codeberg\.org/([^/]+)/([^/]+)/archive/(.+)\.(tar\.gz|zip)$ ]]; then
        echo "codeberg ${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]}"
    else
        return 1
    fi
}


urldecode() {
    local s="${1//+/ }"
    printf '%b' "${s//%/\\x}"
}


# flag re-uploaded assets & assets uploaded by an account that uploaded none
# of the previous releases' assets.
check_asset_provenance() {
    local owner="$1" repo="$2" tag="$3" url="$4" json info login created updated immutable prior

    json="$(gh_api "repos/$owner/$repo/releases?per_page=15")" || { note "couldn't list [$owner/$repo] releases"; return 0; }
    info="$(jq -c --arg t "$(urldecode "$tag")" --arg u "$url" '
        (map(.tag_name) | index($t)) as $i
        | if $i == null then empty else
            .[$i] as $rel
            | [$rel.assets[] | select(.browser_download_url == $u)][0] as $a
            | select($a != null)
            | {login: ($a.uploader.login // ""), created: $a.created_at, updated: $a.updated_at,
               immutable: ($rel.immutable // false),
               prior: ([.[$i + 1:][] | .assets[].uploader.login // empty] | unique)}
          end' <<< "$json")"
    if [[ -z "$info" ]]; then
        note "[$owner/$repo] release [$tag] isn't among its 15 newest releases; provenance not checked"
        return 0
    fi

    IFS=$'\t' read -r login created updated immutable prior < <(jq -r "$JQ_D"'[(.login | d), .created, .updated, .immutable, (.prior | join(",") | d)] | @tsv' <<< "$info")
    if [[ "$prior" != - && "$login" != - && ",$prior," != *",$login,"* ]]; then
        finding "uploader:$owner/$repo:$login" "[$owner/$repo] asset [${url##*/}] was uploaded by [$(clean "$login")], who uploaded none of the previous releases' assets (they were: $(clean "$prior"))"
    fi
    if [[ "$immutable" != true ]] \
            && (( $(date -d "$updated" +%s) - $(date -d "$created" +%s) > REUPLOAD_SECS )); then
        finding "reupload:$url" "[$owner/$repo] asset [${url##*/}] was modified at $updated, after its upload at $created"
    fi
}


# offset of the squashfs image appended to an AppImage's ELF runtime
elf_end() {
    readelf -h -- "$1" 2>/dev/null | awk -F: '
        /Start of section headers/ {o = $2 + 0}  /Size of section headers/ {s = $2 + 0}
        /Number of section headers/ {n = $2 + 0}  END {if (o) print o + s * n; else exit 1}'
}


# extract given (untrusted) file into given empty dir for scanning; never executes it.
unpack() {
    local f="$1" d="$2" mime off name

    mime="$(file -b --mime-type -- "$f")"
    name="$(basename -- "$f")"
    case "$mime" in
        application/zip)
            unzip -qq -o "$f" -d "$d" ;;
        application/vnd.debian.binary-package)
            dpkg-deb -x "$f" "$d" ;;
        application/gzip|application/x-xz|application/zstd|application/x-bzip2|application/x-tar)
            # note GNU tar skips members w/ '..' & strips leading '/':
            tar -xf "$f" -C "$d" --no-same-owner --no-same-permissions 2>/dev/null && return 0
            find "$d" -mindepth 1 -delete
            case "$mime" in  # single compressed file
                application/gzip)    gzip -dc -- "$f" ;;
                application/x-xz)    xz -dc -- "$f" ;;
                application/zstd)    zstd -qdc -- "$f" ;;
                application/x-bzip2) bzip2 -dc -- "$f" ;;
                *) false ;;
            esac > "$d/${name%.*}" ;;
        *)
            cp -- "$f" "$d/"
            # type 2 AppImage: magic 'AI\x02' at offset 8, squashfs appended to the ELF:
            if [[ "$(od -An -tx1 -j8 -N3 -- "$f" | tr -d ' \n')" == 414902 ]]; then
                off="$(elf_end "$f")" && unsquashfs -q -n -no-xattrs -o "$off" -d "$d/appimage-root" -- "$f" >/dev/null 2>&1 \
                    || note "unpacking AppImage [$name] failed (is unsquashfs installed?); only its runtime was scanned"
            fi ;;
    esac
}


# download, verify & scan given asset's dependencies w/ grype
scan_asset_deps() {
    local owner="$1" repo="$2" url="$3" chksum="$4" n="$5" dl x f actual id sev pkg ver
    local -a crit

    dl="$WORK/dl/$n"; x="$WORK/x/$n"
    mkdir -p -- "$dl" "$x" || return 1
    if ! curl -fsSL --retry 2 -m 1200 --max-filesize "$MAX_ASSET_SIZE" -o "$dl/asset" -- "$url"; then
        note "downloading [$url] failed (or it's larger than $MAX_ASSET_SIZE); not scanned"
        rm -rf -- "$dl" "$x"
        return 0
    fi
    f="$dl/${url##*/}"
    mv -- "$dl/asset" "$f"

    if [[ "$chksum" =~ ^(sha256|sha512):([[:xdigit:]]+)$ ]]; then
        actual="$("${BASH_REMATCH[1]}sum" -- "$f" | cut -d' ' -f1)"
        if [[ "${actual,,}" != "${BASH_REMATCH[2],,}" ]]; then
            finding "checksum:$url" "[$owner/$repo] asset [${url##*/}] doesn't match its published ${BASH_REMATCH[1]} checksum"
        fi
    fi

    unpack "$f" "$x" || note "unpacking [${url##*/}] failed; scanning what was extracted"
    rm -rf -- "$dl"

    if ! GRYPE_DB_AUTO_UPDATE=false grype "dir:$x" --by-cve -q -o json > "$WORK/grype.json" 2>"$WORK/grype.err"; then
        note "grype failed on [${url##*/}]: $(clean "$(tail -n1 "$WORK/grype.err")")"
        rm -rf -- "$x"
        return 0
    fi
    rm -rf -- "$x"

    while IFS=$'\t' read -r id sev pkg ver; do
        if [[ -n "${KEV[$id]}" || "$id" == MAL-* ]]; then
            finding "deps:$owner/$repo:$id" "[$owner/$repo] asset [${url##*/}] bundles [$(clean "$pkg") $(clean "$ver")], affected by exploited/malicious $id"
        elif [[ "$sev" == Critical ]]; then
            crit+=("$id ($(clean "$pkg") $(clean "$ver"))")
        fi
    done < <(jq -r "$JQ_D"'[.matches[] | [.vulnerability.id, (.vulnerability.severity | d), (.artifact.name | d), (.artifact.version | d)]]
                    | unique[] | @tsv' "$WORK/grype.json")
    [[ "${#crit[@]}" -gt 0 ]] && note "[$owner/$repo] asset [${url##*/}] bundles deps w/ ${#crit[@]} critical vulns: ${crit[*]:0:5}$([[ "${#crit[@]}" -gt 5 ]] && echo ' ...')"
    return 0
}


check_assets() {
    local url chksum loc forge owner repo tag n

    section 'git release assets: provenance & dependencies'
    if [[ ! -s "$INV/git-assets.tsv" ]]; then
        note "inventory lacks git-assets.tsv; asset checks skipped"
        section_end
        return 0
    fi
    if ! grype db update -q >/dev/null 2>"$WORK/grype.err"; then
        note "grype db update failed, dependency scans are skipped: $(clean "$(tail -n1 "$WORK/grype.err")")"
        SKIP_DEPS=1
    fi

    n=0
    while IFS=$'\t' read -r url chksum loc; do
        (( n++ ))
        read -r forge owner repo tag < <(parse_asset_url "$url") || { note "unrecognized asset url [$url] @ $loc"; continue; }
        echo "[$n] $owner/$repo ${url##*/}"
        [[ "$forge" == github && "$url" == https://github.com/* ]] && check_asset_provenance "$owner" "$repo" "$tag" "$url"
        [[ -z "$SKIP_DEPS" ]] && scan_asset_deps "$owner" "$repo" "$url" "$chksum" "$n"
    done < <(sort -u -t$'\t' -k1,1 "$INV/git-assets.tsv")
    section_end
}


# echo [forge owner/repo] of repos referenced from prov.sh's active (not
# fully commented-out) lines & release assets, plus the extra repos file.
collect_repos() {
    {
        grep -vE '^[[:space:]]*#' "$REPO/prov.sh" \
            | grep -oP '(?<![\w.-])(github\.com|raw\.githubusercontent\.com|codeberg\.org)/[\w.-]+/[\w.-]+'
        [[ -s "$INV/git-assets.tsv" ]] && cut -f1 "$INV/git-assets.tsv" | while IFS= read -r u; do
            parse_asset_url "$u" | awk '{print ($1 == "github" ? "github.com" : "codeberg.org") "/" $2 "/" $3}'
        done
        [[ -f "$EXTRA_REPOS_FILE" ]] && sed -E 's/#.*//; s/[[:space:]]+//g; /^$/d' "$EXTRA_REPOS_FILE"
    } | sed -E 's|^raw\.githubusercontent\.com/|github.com/|; s/\.git$//; s/\.+$//' \
      | awk -F/ -v skip="$SKIP_OWNERS_RGX" '$2 !~ skip && $3 != "" {
            print ($1 == "codeberg.org" ? "codeberg" : "github"), $2 "/" $3 }' \
      | sort -uf
}


check_github_repo() {
    local r="$1" since_adv="$2" since_issue="$3" json e full archived id sev summary title url

    json="$(gh_api "repos/$r")"; e=$?
    if [[ "$e" -eq 4 ]]; then
        note "[$r] no longer exists (or went private)"
        return 0
    elif [[ "$e" -ne 0 ]]; then
        note "couldn't fetch [$r] metadata"
    else
        read -r full archived < <(jq -r '[.full_name, .archived] | @tsv' <<< "$json")
        if [[ "${full,,}" != "${r,,}" ]]; then
            finding "moved:$r" "[$r] now redirects to [$(clean "$full")]: transferred or renamed; verify the new owner is legit"
            r="$full"
        fi
        [[ "$archived" == true ]] && note "[$r] is archived, ie unmaintained"
    fi

    if json="$(gh_api "repos/$r/security-advisories?state=published&sort=published&direction=desc&per_page=10")"; then
        while IFS=$'\t' read -r id sev summary url; do
            if [[ "$sev" == critical || "$sev" == high ]]; then
                finding "advisory:$id" "[$r] published $sev advisory: $(clean "$summary") $url"
            else
                note "[$r] published $sev advisory $id: $(clean "$summary") $url"
            fi
        done < <(jq -r --arg s "$since_adv" "$JQ_D"'.[] | select(.published_at >= $s)
            | [.ghsa_id, (.severity | d), (.summary | d), .html_url] | @tsv' <<< "$json")
    fi

    sleep 2  # search api allows 30 requests/min
    json="$(gh_api "search/issues?per_page=20&q=$(jq -rn --arg q "repo:$r is:issue is:open in:title created:>=$since_issue ($ISSUE_TERMS)" '$q | @uri')")" \
        || { note "issue search for [$r] failed"; return 0; }
    while IFS=$'\t' read -r url title; do
        finding "issue:$url" "[$r] open issue: $(clean "$title") $url"
    done < <(jq -r '.items[] | [.html_url, .title] | @tsv' <<< "$json")
}


check_codeberg_repo() {
    local r="$1" since_issue="$2" json full archived term url title

    if ! json="$(codeberg_api "repos/$r")"; then
        note "couldn't fetch codeberg [$r] metadata (deleted?)"
        return 0
    fi
    read -r full archived < <(jq -r '[.full_name, .archived] | @tsv' <<< "$json")
    [[ "${full,,}" != "${r,,}" ]] && finding "moved:$r" "codeberg [$r] now redirects to [$(clean "$full")]; verify the new owner is legit"
    [[ "$archived" == true ]] && note "codeberg [$r] is archived, ie unmaintained"

    for term in "${CODEBERG_ISSUE_TERMS[@]}"; do
        json="$(codeberg_api "repos/$r/issues?state=open&type=issues&limit=20&since=${since_issue}T00:00:00Z&q=$(jq -rn --arg q "$term" '$q | @uri')")" || continue
        while IFS=$'\t' read -r url title; do
            finding "issue:$url" "codeberg [$r] open issue: $(clean "$title") $url"
        done < <(jq -r --arg s "$since_issue" --arg t "$term" '.[] | select(.created_at >= $s and (.title | ascii_downcase | contains($t)))
            | [.html_url, .title] | @tsv' <<< "$json")
    done
}


check_repos() {
    local since_adv since_issue forge r n

    section 'repos: ownership, advisories & issues'
    since_adv="$(date -u -d "-$ADVISORY_DAYS days" +%F)"
    since_issue="$(date -u -d "-$ISSUE_DAYS days" +%F)"
    collect_repos > "$WORK/repos"
    echo "checking $(wc -l < "$WORK/repos") repos (advisories since $since_adv, issues since $since_issue)..."

    n=0
    while read -r forge r; do
        (( n++ ))
        echo "[$n] $forge $r"
        if [[ "$forge" == codeberg ]]; then
            check_codeberg_repo "$r" "$since_issue"
        else
            check_github_repo "$r" "$since_adv" "$since_issue"
        fi
    done < "$WORK/repos"
    section_end
}


summary() {
    local i

    {
        echo "## Advisory scan"
        echo
        if [[ "${#FINDINGS[@]}" -eq 0 ]]; then
            echo "No findings."
        else
            echo "### Findings (${#FINDINGS[@]})"
            echo
            echo "Review each; once deemed fine, add its key to \`test/scan-ignore.txt\`."
            echo
            for i in "${FINDINGS[@]}"; do echo "- $i"; done
        fi
        echo
        echo "<details><summary>Notes (${#NOTES[@]})</summary>"
        echo
        for i in "${NOTES[@]}"; do echo "- $i"; done
        echo
        echo "</details>"
        echo
        echo "_${#IGNORED[@]} acknowledged findings suppressed${IGNORED[*]:+: ${IGNORED[*]}}._"
    } | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"

    [[ "${#FINDINGS[@]}" -eq 0 ]]
}


main() {
    local checks c

    INV="$1"
    [[ -d "$INV" ]] || { echo "usage: ${0##*/} <inventory-dir> [debian] [assets] [repos]" >&2; exit 1; }
    shift
    checks=" ${*:-debian assets repos} "
    for c in curl jq file; do
        command -v "$c" >/dev/null || { echo "[$c] is required" >&2; exit 1; }
    done
    [[ "$checks" == *' assets '* ]] && ! command -v grype >/dev/null && { echo "[grype] is required" >&2; exit 1; }

    WORK="$(mktemp -d)" || exit 1
    trap 'rm -rf -- "$WORK"' EXIT
    resolve_token
    load_ignores
    load_kev

    [[ "$checks" == *' debian '* ]] && check_debian
    [[ "$checks" == *' assets '* ]] && check_assets
    [[ "$checks" == *' repos '* ]] && check_repos
    summary
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"  # sourceable for testing
