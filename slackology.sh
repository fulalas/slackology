#!/bin/bash

set -uo pipefail

die() {
	echo "Error: $*" >&2
	exit 1
}

scriptDir="${BASH_SOURCE[0]%/*}"
[ "$scriptDir" = "${BASH_SOURCE[0]}" ] && scriptDir="."
scriptDir=$(cd "$scriptDir" && pwd) || die "cannot determine the script's own directory."

fileListUrl="http://ftp.slackware.com/pub/slackware/slackware64-current/slackware64/FILE_LIST"
packagesFile=""
repologyHosts=(https://repology.org https://repology.amdmi3.ru)
userAgent="SlackwareBot/1.0 (+https://github.com/fulalas; personal use script)"
delayUs=1100000
if [ -n "${XDG_CACHE_HOME:-}" ]; then
	cacheDir="$XDG_CACHE_HOME/slackology"
elif [ -n "${HOME:-}" ]; then
	cacheDir="$HOME/.cache/slackology"
else
	cacheDir=""
fi
cacheTtl=$((24 * 3600))
cacheSchema=5
clearCache=false
extraLookups=false
onlyPackages=()
installedOnly=false
pkgDbCandidates=(/var/lib/pkgtools/packages /var/log/packages)
pkgDbDir="${pkgDbCandidates[-1]}"
for candidate in "${pkgDbCandidates[@]}"; do
	if [ -d "$candidate" ]; then
		pkgDbDir="$candidate"
		break
	fi
done

fieldSep='@'

reset=$'\033[0m'
bold=$'\033[1m'
cyan=$'\033[0;36m'
green=$'\033[0;32m'
red=$'\033[0;31m'
yellow=$'\033[0;33m'
brown=$'\033[1;33m'

tagWidth=12

statusRows=(
	"outdated|$red|outdated"
	"legacy|$cyan|on an older branch"
	"uptodate|$green|up to date"
	"newer|$yellow|ahead of tracker"
	"norelease|$yellow|without upstream release"
	"snapshot|$yellow|without upstream release"
	"nottracked|$brown|not tracked"
	"skipped|$brown|outside Slackware data (see -e)"
	"failed|$red|with a failed lookup"
)

httpGet() {
	local timeout="$1"
	shift
	curl -fsSL --compressed --max-time "$timeout" -A "$userAgent" "$@"
}

lastRequestUs=0
hostIndex=0

apiGet() {
	local out="$1" path="$2" attempt nowUs waitUs rc
	for attempt in 1 2 3 4 5 6; do
		nowUs=$((10#${EPOCHREALTIME/[.,]/}))
		waitUs=$((delayUs - (nowUs - lastRequestUs)))
		[ "$waitUs" -le 0 ] || sleep "$(printf '%d.%06d' $((waitUs / 1000000)) $((waitUs % 1000000)))"
		lastRequestUs=$((10#${EPOCHREALTIME/[.,]/}))
		apiCode=$(httpGet 60 --connect-timeout 5 -o "$out" -w '%{http_code}' \
			"${repologyHosts[hostIndex]}$path" 2>/dev/null)
		rc=$?
		[ "$rc" -eq 0 ] || [ "$apiCode" != "200" ] || apiCode="000"
		[ "$apiCode" = "200" ] && return 0
		case "$apiCode" in
		429) [ "$attempt" -lt 6 ] && sleep $((attempt * 5)) ;;
		000 | 5??) [ "$attempt" -ne 3 ] || hostIndex=$(((hostIndex + 1) % ${#repologyHosts[@]})) ;;
		*) return 1 ;;
		esac
	done
	return 1
}

printStatus() {
	printf '  %s%-*s%s %s\n' "$1" "$tagWidth" "[$2]" "$reset" "$3"
}

normalizeName() {
	local __value="${2,,}"
	printf -v "$1" '%s' "${__value//_/-}"
}

normalizeVersion() {
	local __value="${2//[_-]/.}"
	__value="${__value,,}"
	if [[ $__value == *p[0-9]* ]]; then
		local __head="${__value%%p[0-9]*}"
		__value="${__head%.}.${__value#"$__head"p}"
	fi
	printf -v "$1" '%s' "$__value"
}

versionCompare() {
	local __out="$1"
	local -a fa fb
	IFS='.' read -r -a fa <<<"$2"
	IFS='.' read -r -a fb <<<"$3"
	local i n=${#fa[@]} result=0 x y xn yn xr yr
	[ "${#fb[@]}" -gt "$n" ] && n=${#fb[@]}
	for ((i = 0; i < n; i++)); do
		x="${fa[i]:-0}"
		y="${fb[i]:-0}"
		[ "$x" = "$y" ] && continue
		xn="${x%%[!0-9]*}"
		yn="${y%%[!0-9]*}"
		xr="${x#"$xn"}"
		yr="${y#"$yn"}"
		if [ "$((10#0$xn))" -ne "$((10#0$yn))" ]; then
			[ "$((10#0$xn))" -lt "$((10#0$yn))" ] && result=-1 || result=1
			break
		fi
		if [ -z "$xr" ] && [ -n "$yr" ]; then
			result=1
			break
		fi
		if [ -n "$xr" ] && [ -z "$yr" ]; then
			result=-1
			break
		fi
		if [ "$xr" != "$yr" ]; then
			[[ "$xr" < "$yr" ]] && result=-1 || result=1
			break
		fi
	done
	printf -v "$__out" '%d' "$result"
}

needValue() {
	[ "$2" -ge 2 ] || die "$1 requires a value."
}

resolveOptionalFile() {
	local -n __path="$1"
	if [[ ! -v $1 ]]; then
		__path=""
		[ -f "$2" ] && __path="$2"
	fi
	[ -z "$__path" ] || [ -f "$__path" ] || die "$3 not found: $__path"
}

printHelp() {
	cat <<EOF
Usage: ${0##*/} [options]

Compares Slackware packages with the newest upstream versions known to
Repology (https://repology.org). Repology's data for the Slackware repo is
downloaded once (about 13 requests), cached for 24h in $cacheDir,
and checked locally.

Options:
  -u, --url URL              FILE_LIST URL to read packages from
                             (default: $fileListUrl)
  -f, --file PATH            Read packages from a local FILE_LIST
  -i, --installed            Check only installed packages ($pkgDbDir)
  -p, --package NAME         Check only this package (repeatable)
  -e, --extra-lookups        Also look up packages outside the Slackware data,
                             one request each (always on with -p)
  -R, --repology-map PATH    "slackware_name repology_name" overrides for wrong
                             Repology links (default: repologyNames.map; '' off)
  -c, --clear-cache          Delete cached Repology data first
  -h, --help                 Show this help
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	-u | --url)
		needValue "$1" $#
		fileListUrl="$2"
		shift 2
		;;
	-f | --file)
		needValue "$1" $#
		packagesFile="$2"
		shift 2
		;;
	-i | --installed)
		installedOnly=true
		shift
		;;
	-p | --package)
		needValue "$1" $#
		onlyPackages+=("$2")
		shift 2
		;;
	-R | --repology-map)
		needValue "$1" $#
		repologyMapFile="$2"
		shift 2
		;;
	-e | --extra-lookups)
		extraLookups=true
		shift
		;;
	-c | --clear-cache)
		clearCache=true
		shift
		;;
	-h | --help)
		printHelp
		exit 0
		;;
	*)
		die "Unknown option: $1"
		;;
	esac
done

[ ${#onlyPackages[@]} -eq 0 ] || extraLookups=true

requiredBins=(curl jq mktemp sleep)
for bin in "${requiredBins[@]}"; do
	command -v "$bin" >/dev/null 2>&1 || die "'$bin' is required but not installed."
done

[ -n "$cacheDir" ] || die "cannot locate a cache directory: set HOME or XDG_CACHE_HOME."

resolveOptionalFile repologyMapFile "$scriptDir/repologyNames.map" "repology map"

declare -A repologyNameMap
if [ -n "$repologyMapFile" ]; then
	while read -r mapKey mapValue || [ -n "$mapKey" ]; do
		[ -n "$mapKey" ] && [ -n "$mapValue" ] || continue
		normalizeName mapKey "$mapKey"
		repologyNameMap["$mapKey"]="$mapValue"
	done <"$repologyMapFile"
fi

tmpDir=$(mktemp -d) || die "cannot create a temporary directory (check TMPDIR)."
trap 'rm -rf "$tmpDir" "$cacheDir"/*.tmp.$$' EXIT

repoNames=()
declare -A repoVersion

addPackage() {
	local full="$1" nameVersion name version
	nameVersion="${full%-*}"
	nameVersion="${nameVersion%-*}"
	name="${nameVersion%-*}"
	if [ "$name" = "$nameVersion" ]; then
		version=""
	else
		version="${nameVersion##*-}"
	fi
	if [[ ! -v repoVersion[$name] ]]; then
		repoVersion[$name]="$version"
		repoNames+=("$name")
	fi
}

if [ "$installedOnly" = true ]; then
	if [ ! -d "$pkgDbDir" ]; then
		die "package database directory not found (tried ${pkgDbCandidates[*]})"
	fi

	for pkgFile in "$pkgDbDir"/*; do
		[ -f "$pkgFile" ] || continue
		addPackage "${pkgFile##*/}"
	done

	if [ ${#repoNames[@]} -eq 0 ]; then
		die "no installed packages found in $pkgDbDir"
	fi
else
	if [ -z "$packagesFile" ]; then
		packagesFile="$tmpDir/FILE_LIST"
		echo "Fetching repo listing from $fileListUrl..." >&2
		httpGet 60 "$fileListUrl" -o "$packagesFile" || die "failed to download $fileListUrl"
	elif [ ! -f "$packagesFile" ]; then
		die "repo listing not found: $packagesFile"
	fi

	while IFS= read -r line || [ -n "$line" ]; do
		if [[ $line == -* && $line == *.txz ]]; then
			entry="${line##*/}"
			addPackage "${entry%.txz}"
		fi
	done <"$packagesFile"

	if [ ${#repoNames[@]} -eq 0 ]; then
		die "no *.txz entries found in $packagesFile -- is it a valid repo listing?"
	fi
fi

if [ "$clearCache" = true ]; then
	rm -rf "$cacheDir"
	echo "Cache cleared."
fi
mkdir -p "$cacheDir" || die "cannot create cache directory $cacheDir"

if [ ${#onlyPackages[@]} -gt 0 ]; then
	declare -A actualName
	for pkgName in "${repoNames[@]}"; do
		normalizeName normName "$pkgName"
		actualName["$normName"]="$pkgName"
	done
	filtered=()
	declare -A wanted
	for want in "${onlyPackages[@]}"; do
		normalizeName normName "$want"
		if [[ ! -v actualName[$normName] ]]; then
			echo "Warning: package not in listing, skipping: $want" >&2
		elif [[ ! -v wanted[$normName] ]]; then
			wanted["$normName"]=1
			filtered+=("${actualName[$normName]}")
		fi
	done
	[ ${#filtered[@]} -gt 0 ] || die "none of the requested packages are in the listing."
	repoNames=("${filtered[@]}")
fi

total=${#repoNames[@]}
runStartTs=$EPOCHSECONDS

declare -A statusColor
for row in "${statusRows[@]}"; do
	IFS='|' read -r rowName rowColor _ <<<"$row"
	statusColor["$rowName"]="$rowColor"
done

lookupRepo="slackware64_current"
if [[ $installedOnly = false && $fileListUrl =~ /(slackware(64|arm)?-[A-Za-z0-9.]+)/ ]]; then
	lookupRepo="${BASH_REMATCH[1]//[-.]/_}"
fi
repoCacheFile="$cacheDir/repo-$lookupRepo-v$cacheSchema.tsv"
extraCacheFile="$cacheDir/extra-v$cacheSchema.tsv"
pageFile="$tmpDir/page.json"

echo -e "${bold}${cyan}Upstream package version checker${reset}"
if [ "$installedOnly" = true ]; then
	echo "Package source: installed packages in $pkgDbDir ($total unique packages)"
else
	[ "$packagesFile" != "$tmpDir/FILE_LIST" ] || packagesFile="$fileListUrl"
	echo "Repo listing:   $packagesFile ($total unique packages)"
fi
echo

cacheFresh() {
	[[ $1 =~ ^[0-9]+$ ]] && [ $((runStartTs - $1)) -lt "$cacheTtl" ]
}

rowJq='def row: [
	([.[] | select(.status == "newest")][0].version // ""),
	(if length > 0 then "yes" else "no" end),
	([.[] | select(.repo | startswith("slackware")) | "\(.version):\(.status)"] | join(","))
];'

downloadRepoData() {
	local tmp="$repoCacheFile.tmp.$$" cursor="" page=0 rows
	printf '%s\n' "$runStartTs" >"$tmp" || die "cannot write cache file $tmp"
	while [ "$page" -lt 100 ]; do
		page=$((page + 1))
		printf '\rDownloading %s data from Repology: page %d...' "$lookupRepo" "$page" >&2
		if ! apiGet "$pageFile" "/api/v1/projects/${cursor:+$cursor/}?inrepo=$lookupRepo"; then
			echo >&2
			echo "Warning: Repology download failed on page $page (HTTP $apiCode)." >&2
			return 1
		fi
		mapfile -t rows < <(jq -r --arg repo "$lookupRepo" --arg sep "$fieldSep" "$rowJq"'
			to_entries | sort_by(.key)[] |
			[.key] + (.value | row) +
			[[.value[] | select(.repo == $repo) | .binname // empty] | unique | join(",")] |
			join($sep)' "$pageFile" 2>/dev/null)
		if [ ${#rows[@]} -eq 0 ]; then
			echo >&2
			echo "Warning: Repology sent unreadable data on page $page." >&2
			return 1
		fi
		printf '%s\n' "${rows[@]}" >>"$tmp" || die "cannot write cache file $tmp"
		[ ${#rows[@]} -ge 200 ] || break
		cursor="${rows[-1]%%"$fieldSep"*}"
	done
	echo >&2
	mv -f "$tmp" "$repoCacheFile" || die "cannot write cache file $repoCacheFile"
}

repoTs=""
[ -f "$repoCacheFile" ] && read -r repoTs <"$repoCacheFile"
if ! cacheFresh "$repoTs" && ! downloadRepoData; then
	[ -f "$repoCacheFile" ] || die "no Repology data available. Rerun later."
	echo "Warning: using older cached Repology data." >&2
fi

declare -A rowOf projectOfBin
{
	read -r _
	while IFS="$fieldSep" read -r project newest tracked pairs binNames; do
		rowOf["$project"]="$newest$fieldSep$tracked$fieldSep$pairs"
		IFS=',' read -r -a bins <<<"$binNames"
		for bin in "${bins[@]}"; do
			projectOfBin["$bin"]="$project"
		done
	done
} <"$repoCacheFile"

extraRows=()
if [ -f "$extraCacheFile" ]; then
	while IFS="$fieldSep" read -r ts project row; do
		cacheFresh "$ts" && [[ ! -v rowOf[$project] ]] || continue
		rowOf["$project"]="$row"
		extraRows+=("$ts$fieldSep$project$fieldSep$row")
	done <"$extraCacheFile"
fi

declare -A projectOf=() missing=()
for pkgName in "${repoNames[@]}"; do
	normalizeName normName "$pkgName"
	project="${repologyNameMap[$normName]:-}"
	mapped="$project"
	if [ -z "$project" ]; then
		project="${projectOfBin[$pkgName]:-}"
		[[ -n $project && $project != *-unclassified ]] || project="$normName"
	fi
	projectOf["$pkgName"]="$project"
	if [[ ! -v rowOf[$project] ]] && { [ -n "$mapped" ] || [ "$extraLookups" = true ]; }; then
		missing["$project"]=1
	fi
done

declare -A failedCode
if [ ${#missing[@]} -gt 0 ]; then
	lookedUp=0
	for project in "${!missing[@]}"; do
		lookedUp=$((lookedUp + 1))
		printf '\rLooking up packages one by one: %d/%d...' "$lookedUp" "${#missing[@]}" >&2
		if apiGet "$pageFile" "/api/v1/project/$project" &&
			row=$(jq -r --arg sep "$fieldSep" "$rowJq"'
				if type == "array" then row | join($sep) else empty end' "$pageFile" 2>/dev/null) &&
			[ -n "$row" ]; then
			rowOf["$project"]="$row"
			extraRows+=("$EPOCHSECONDS$fieldSep$project$fieldSep$row")
		else
			failedCode["$project"]="HTTP $apiCode"
			[ "$apiCode" != "200" ] || failedCode["$project"]="bad data"
		fi
	done
	echo >&2
	{ [ ${#extraRows[@]} -eq 0 ] || printf '%s\n' "${extraRows[@]}"; } >"$extraCacheFile.tmp.$$" &&
		mv -f "$extraCacheFile.tmp.$$" "$extraCacheFile" ||
		echo "Warning: cannot write cache file $extraCacheFile" >&2
fi
echo

declare -A statusCount
for pkgName in "${repoNames[@]}"; do
	pkgVersion="${repoVersion[$pkgName]}"
	project="${projectOf[$pkgName]}"
	status="" newest="" tracked="" pairs="" slackStatus="" note=""
	if [[ -v failedCode[$project] ]]; then
		status="failed"
		newest="?"
		note="  (${failedCode[$project]})"
	elif [[ ! -v rowOf[$project] ]]; then
		status="skipped"
	else
		IFS="$fieldSep" read -r newest tracked pairs <<<"${rowOf[$project]}"
		haystack=",$pairs,"
		rest="${haystack#*",$pkgVersion:"}"
		[ "$rest" = "$haystack" ] || slackStatus="${rest%%,*}"
		case "$slackStatus" in
		newest) status="uptodate" ;;
		devel) status="newer" ;;
		ignored | rolling | untrusted | incorrect | noscheme) status="snapshot" ;;
		legacy) status="legacy" ;;
		outdated) [ -n "$newest" ] && status="outdated" ;;
		esac
	fi
	if [ -z "$status" ]; then
		if [ -n "$newest" ]; then
			normalizeVersion normRepo "$pkgVersion"
			normalizeVersion normNewest "$newest"
			versionCompare order "$normRepo" "$normNewest"
			case "$order" in
			-1) status="outdated" ;;
			0) status="uptodate" ;;
			*) status="newer" ;;
			esac
		elif [ "$tracked" = "yes" ]; then
			status="norelease"
		else
			status="nottracked"
		fi
	fi
	[ -n "$newest" ] || newest="-"
	[ "$status" != "snapshot" ] || note="  ($slackStatus on Repology)"

	statusCount[$status]=$((${statusCount[$status]:-0} + 1))
	printStatus "${statusColor[$status]}" "$status" "$pkgName ($pkgVersion -> $newest)${note}"
done

summaryLabels=()
declare -A labelCount labelColor
for row in "${statusRows[@]}"; do
	IFS='|' read -r rowName rowColor rowLabel <<<"$row"
	if [[ ! -v labelCount[$rowLabel] ]]; then
		summaryLabels+=("$rowLabel")
		labelCount[$rowLabel]=0
		labelColor[$rowLabel]="$rowColor"
	fi
	labelCount[$rowLabel]=$((labelCount[$rowLabel] + ${statusCount[$rowName]:-0}))
done

summary=""
for label in "${summaryLabels[@]}"; do
	summary+=", ${labelColor[$label]}${labelCount[$label]} ${label}${reset}"
done

echo
echo -e "${bold}Summary:${reset} $total packages checked${summary}."

if [ "${statusCount[failed]:-0}" -gt 0 ]; then
	echo -e "${red}Failed lookups are not cached; rerun to retry.${reset}"
fi
