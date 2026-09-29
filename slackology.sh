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
jobs=""
apiConcurrency="3"
delay="1.1"
if [ -n "${XDG_CACHE_HOME:-}" ]; then
	cacheDir="$XDG_CACHE_HOME/slackology"
elif [ -n "${HOME:-}" ]; then
	cacheDir="$HOME/.cache/slackology"
else
	cacheDir=""
fi
cacheEntriesDir="$cacheDir/entries"
cacheTtl=$((24 * 3600))
cacheSchema=4
cacheEnd="end"
useCache=true
clearCache=false
buildEnabled=false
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
sourceDir="$scriptDir/source"

fieldSep='@'

reset=$'\033[0m'
bold=$'\033[1m'
cyan=$'\033[0;36m'
green=$'\033[0;32m'
red=$'\033[0;31m'
yellow=$'\033[0;33m'
brown=$'\033[1;33m'

tagWidth=12

batchSizeMax=32

bulkThreshold=200

statusRows=(
	"outdated|$red|outdated"
	"legacy|$cyan|on an older branch"
	"uptodate|$green|up to date"
	"newer|$yellow|ahead of tracker"
	"norelease|$yellow|without upstream release"
	"snapshot|$yellow|without upstream release"
	"nottracked|$brown|not tracked"
	"failed|$red|with a failed lookup"
)

httpGet() {
	local timeout="$1"
	shift
	curl -fsSL --compressed --max-time "$timeout" -A "$userAgent" "$@"
}

jsonField() {
	httpGet 30 "$1" 2>/dev/null | jq -r "$2" 2>/dev/null | head -n1
}

printStatus() {
	printf '  %s%-*s%s %s\n' "$1" "$tagWidth" "[$2]" "$reset" "$3"
}

readLines() {
	local __name
	for __name in "$@"; do
		IFS= read -r "$__name" || :
	done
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

toMicros() {
	local __whole="${2%%.*}" __frac=""
	[ "$__whole" = "$2" ] || __frac="${2#*.}"
	__frac="${__frac}000000"
	printf -v "$1" '%d' "$((10#0$__whole * 1000000 + 10#${__frac:0:6}))"
}

urlBasename() {
	local __base="${2%/}"
	__base="${__base##*/}"
	printf -v "$1" '%s' "${__base%%\?*}"
}

urlHost() {
	local __host="${2#*://}"
	__host="${__host%%/*}"
	__host="${__host%%\?*}"
	printf -v "$1" '%s' "${__host,,}"
}

reEscape() {
	local __value="$2" __out="" __i __c
	for ((__i = 0; __i < ${#__value}; __i++)); do
		__c="${__value:__i:1}"
		case "$__c" in
		[A-Za-z0-9_-]) __out+="$__c" ;;
		*) __out+="\\$__c" ;;
		esac
	done
	printf -v "$1" '%s' "$__out"
}

needValue() {
	[ "$2" -ge 2 ] || die "$1 requires a value."
}

requirePositiveInt() {
	[[ "$1" =~ ^[1-9][0-9]*$ ]] || die "$2 must be a positive integer."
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
	local cacheTtlHours=$((cacheTtl / 3600))
	cat <<EOF
Usage: ${0##*/} [options]

Downloads a Slackware repository FILE_LIST and compares each package's
packaged version against its upstream project's latest known version via
the Repology aggregator (https://repology.org). Every package in the
listing is checked -- there's no dependency on what's installed locally.

The FILE_LIST itself is never cached; it's downloaded fresh on every run
(or read straight from -f/--file). What IS cached is each package's
Repology lookup result, for ${cacheTtlHours}h, under:
  ${cacheDir:-(set HOME or XDG_CACHE_HOME)}

When a run would need more than $bulkThreshold live lookups, the whole
repository's data is fetched from Repology's bulk endpoint in a handful of
requests instead of one request per package; anything the bulk listing
doesn't cover falls back to a per-package lookup.

Pass -b/--build to, for each outdated package, fetch that package's newest
upstream release (via its upstreamLinks.tsv URL) into the package's local
SlackBuild directory in the source tree (a source/ folder laid out like
source/<category>/<pkg>/), then run its <pkg>.SlackBuild with VERSION set to
the fetched version. Only a release matching the version Repology reported is
accepted -- if it can't be found, the fetch is reported as failed and the
existing sources are built instead. The fetch method is chosen from the URL
(git forge -> release tag, packed into a source tarball; PyPI/RubyGems ->
sdist/gem; SourceForge -> release file; plain http/ftp dir -> matching
tarball, one version subdirectory deep). Off by default.

Pass -i/--installed to check only the packages actually installed on this
machine, read from $pkgDbDir, instead of the FILE_LIST universe
(-u/-f are ignored in this mode).

The --build fetch step reads each package's upstream source location from
a TSV file (columns: package<TAB>upstream_url). Keys must match the Slackware
package name exactly. If a file named upstreamLinks.tsv sits next to this
script it is used automatically; override with -U/--upstream-file, disable
with -U ''.

Repology already links each Slackware package to its project, so packages
are looked up by their Slackware name. The map file (lines: "slackware_name
repology_name") only overrides links Repology gets wrong -- e.g. Slackware's
cairo sits in cairo-unclassified, which tracks no upstream release. If a file
named repologyNames.map sits next to this script it is used automatically;
override with -R/--repology-map, disable with -R ''. Packages Repology doesn't
know under the Slackware repository are queried by their name, lowercased
with _ turned into -.

Options:
  -u, --url URL              FILE_LIST URL to parse for the package universe
                             (default: $fileListUrl)
  -f, --file PATH            Use a local repo listing instead of downloading
  -i, --installed            Check only packages installed on this machine
                             (reads $pkgDbDir, ignores -u/-f)
  -s, --source-dir DIR       Local Slackware source tree used by --build
                             (default: $sourceDir)
  -p, --package NAME         Check only this package (repeatable; case and
                             _/- differences don't matter)
  -j, --jobs N               Parallel workers (default: number of CPU cores)
  -r, --parallel-requests N  Concurrent live API requests allowed (default: $apiConcurrency)
  -d, --delay SECONDS        Minimum spacing between live API calls within
                             the same request slot (default: $delay)
  -n, --no-cache             Ignore cached Repology lookups (normally kept
                             for ${cacheTtlHours}h) and re-query every package
  -b, --build                Fetch newest release + build each outdated
                             package from its local SlackBuild (see -s)
  -U, --upstream-file PATH   TSV of package<TAB>upstream_url used by --build
                             to fetch sources (default: auto-detect
                             upstreamLinks.tsv beside the script; '' disables)
  -R, --repology-map PATH    Map of "slackware_name repology_name" that
                             overrides Repology's own package links
                             (default: auto-detect repologyNames.map; '' off)
  -c, --clear-cache          Delete all cached Repology lookups, then run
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
	-s | --source-dir)
		needValue "$1" $#
		sourceDir="$2"
		shift 2
		;;
	-p | --package)
		needValue "$1" $#
		onlyPackages+=("$2")
		shift 2
		;;
	-j | --jobs)
		needValue "$1" $#
		requirePositiveInt "$2" "-j/--jobs"
		jobs="$2"
		shift 2
		;;
	-r | --parallel-requests)
		needValue "$1" $#
		requirePositiveInt "$2" "-r/--parallel-requests"
		apiConcurrency="$2"
		shift 2
		;;
	-d | --delay)
		needValue "$1" $#
		[[ "$2" =~ ^([0-9]+(\.[0-9]*)?|\.[0-9]+)$ ]] || die "-d/--delay must be a non-negative number."
		delay="$2"
		shift 2
		;;
	-n | --no-cache)
		useCache=false
		shift
		;;
	-b | --build)
		buildEnabled=true
		shift
		;;
	-U | --upstream-file)
		needValue "$1" $#
		upstreamFile="$2"
		shift 2
		;;
	-R | --repology-map)
		needValue "$1" $#
		repologyMapFile="$2"
		shift 2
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

requiredBins=(curl jq xargs flock mktemp sleep wc)
[ -n "$jobs" ] || requiredBins+=(nproc)
[ "$buildEnabled" = false ] || requiredBins+=(git timeout awk grep sort tail head find cp)
for bin in "${requiredBins[@]}"; do
	command -v "$bin" >/dev/null 2>&1 || die "'$bin' is required but not installed."
done

[ -n "$jobs" ] || jobs=$(nproc)
toMicros delayUs "$delay"

[ -n "$cacheDir" ] || die "cannot locate a cache directory: set HOME or XDG_CACHE_HOME."

resolveOptionalFile upstreamFile "$scriptDir/upstreamLinks.tsv" "upstream file"
resolveOptionalFile repologyMapFile "$scriptDir/repologyNames.map" "repology map"

declare -A repologyNameMap
if [ -n "$repologyMapFile" ]; then
	while read -r mapKey mapValue || [ -n "$mapKey" ]; do
		[ -n "$mapKey" ] && [ -n "$mapValue" ] || continue
		normalizeName mapKey "$mapKey"
		repologyNameMap["$mapKey"]="$mapValue"
	done <"$repologyMapFile"
fi

resultsDir=$(mktemp -d) || die "cannot create a temporary directory (check TMPDIR)."
trap 'rm -rf "$resultsDir"' EXIT
resultsFile="$resultsDir/results.tsv"
: >"$resultsFile" || die "cannot write to $resultsFile"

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
		packagesFile="$resultsDir/FILE_LIST"
		echo "Fetching repo listing from $fileListUrl..."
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
mkdir -p "$cacheEntriesDir" || die "cannot create cache directory $cacheEntriesDir"
for ((slot = 0; slot < apiConcurrency; slot++)); do
	: >>"$cacheDir/api-lock-$slot" || die "cannot write rate-limit lock $cacheDir/api-lock-$slot"
done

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
batchSize=$(((total + jobs - 1) / jobs))
[ "$batchSize" -ge 1 ] || batchSize=1
[ "$batchSize" -le "$batchSizeMax" ] || batchSize="$batchSizeMax"

cacheFileOf() {
	local __key="${3}${fieldSep}${2}"
	printf -v "$1" '%s' "$cacheEntriesDir/${__key//[!A-Za-z0-9._+@-]/_}"
}

readCacheEntry() {
	local file="$1" schema ts sentinel
	[ -f "$file" ] || return 1
	readLines schema ts newest tracked slackStatus sentinel <"$file"
	[ "$sentinel" = "$cacheEnd" ] || return 1
	[ "$schema" = "$cacheSchema" ] || return 1
	[[ $ts =~ ^[0-9]+$ ]] || return 1
	[ $((runStartTs - ts)) -lt "$cacheTtl" ] || return 1
	[ "$useCache" = true ] || [ "$ts" -ge "$runStartTs" ] || return 1
	return 0
}

writeCacheEntry() {
	local file="$1" tmp="$1.$BASHPID"
	printf '%s\n%s\n%s\n%s\n%s\n%s\n' \
		"$cacheSchema" "$EPOCHSECONDS" "$2" "$3" "$4" "$cacheEnd" >"$tmp" &&
		mv -f "$tmp" "$file" && return 0
	rm -f "$tmp"
	return 1
}

readLinkEntry() {
	local __file newest tracked slackStatus
	cacheFileOf __file link "${fieldSep}$2"
	readCacheEntry "$__file" || return 1
	printf -v "$1" '%s' "$newest"
}

writeLinkEntry() {
	local file
	cacheFileOf file link "${fieldSep}$1"
	writeCacheEntry "$file" "$2" "" "" ||
		echo "Warning: cannot write cache entry $file" >&2
}

pickProject() {
	if [[ -n $3 && $3 != *-unclassified ]]; then
		printf -v "$1" '%s' "$3"
	else
		normalizeName "$1" "$2"
	fi
}

toProcess=()
pending=()
for pkgName in "${repoNames[@]}"; do
	normalizeName normName "$pkgName"
	project="${repologyNameMap[$normName]:-}"
	[ -n "$project" ] || readLinkEntry project "$pkgName" || :
	toProcess+=("${pkgName}${fieldSep}${repoVersion[$pkgName]}${fieldSep}${project}")
	if [ -n "$project" ]; then
		cacheFileOf cacheFile "${repoVersion[$pkgName]}" "$project"
		readCacheEntry "$cacheFile" && continue
	fi
	pending+=("$((${#toProcess[@]} - 1))")
done

repologyHost="${repologyHosts[0]}"
if [ ${#pending[@]} -gt 0 ]; then
	for host in "${repologyHosts[@]}"; do
		if httpGet 15 --connect-timeout 5 -o /dev/null "$host/api/v1/project/bash" 2>/dev/null; then
			repologyHost="$host"
			break
		fi
	done
fi

echo -e "${bold}${cyan}Upstream package version checker${reset}"
if [ "$installedOnly" = true ]; then
	echo "Package source: installed packages in $pkgDbDir ($total unique packages)"
else
	echo "Repo listing:   $packagesFile ($total unique packages)"
fi
if [ ${#pending[@]} -gt 0 ]; then
	echo "Upstream data source: $repologyHost (API)"
else
	echo "Upstream data source: cache (no requests needed)"
fi
if [ -n "$upstreamFile" ]; then
	echo "Upstream links: $upstreamFile"
fi
if [ -n "$repologyMapFile" ]; then
	echo "Repology name map: $repologyMapFile"
fi
echo "Workers: $jobs parallel ($apiConcurrency concurrent API requests, min ${delay}s apart per slot)"
if [ "$buildEnabled" = true ]; then
	echo "Build: enabled (--build) -- will fetch newest release into $sourceDir and build outdated packages"
else
	echo "Build: disabled (pass --build to enable)"
fi
echo

prefetchProjects() {
	local repo="$1"

	echo "Prefetching $repo project data from Repology (about $((${#pending[@]} / 200 + 1)) pages)..."

	local -A rowOf=() projectOfBin=()
	local cursor="" page=0 keys project newest tracked pairs binNames bin bins
	while [ "$page" -lt 40 ]; do
		page=$((page + 1))
		keys=0
		while IFS="$fieldSep" read -r project newest tracked pairs binNames || [ -n "$project" ]; do
			[ -n "$project" ] || continue
			keys=$((keys + 1))
			cursor="$project"
			rowOf["$project"]="$newest$fieldSep$tracked$fieldSep$pairs"
			IFS=',' read -r -a bins <<<"$binNames"
			for bin in "${bins[@]}"; do
				projectOfBin["$bin"]="$project"
			done
		done < <(httpGet 120 "$repologyHost/api/v1/projects/${cursor:+$cursor/}?inrepo=$repo" 2>/dev/null |
			jq -r --arg repo "$repo" '
				to_entries[] |
				[
					.key,
					([.value[] | select(.status == "newest")][0].version // ""),
					(if (.value | length) > 0 then "yes" else "no" end),
					([.value[] | select(.repo | startswith("slackware")) |
						"\(.version):\(.status)"] | join(",")),
					([.value[] | select(.repo == $repo) | .binname // empty] | unique | join(","))
				] | join("'"$fieldSep"'")' 2>/dev/null)
		[ "$keys" -gt 0 ] || break
		[ "$keys" -ge 200 ] || break
		sleep "$delay"
	done

	local i pkgName pkgVersion repoName cacheFile row status haystack rest
	for i in "${pending[@]}"; do
		IFS="$fieldSep" read -r pkgName pkgVersion repoName <<<"${toProcess[$i]}"
		if [ -z "$repoName" ]; then
			[ -n "${projectOfBin[$pkgName]:-}" ] || continue
			pickProject repoName "$pkgName" "${projectOfBin[$pkgName]}"
			writeLinkEntry "$pkgName" "$repoName"
			toProcess[i]+="$repoName"
		fi
		row="${rowOf[$repoName]:-}"
		[ -n "$row" ] || continue
		IFS="$fieldSep" read -r newest tracked pairs <<<"$row"
		status=""
		haystack=",$pairs,"
		rest="${haystack#*",$pkgVersion:"}"
		[ "$rest" = "$haystack" ] || status="${rest%%,*}"
		cacheFileOf cacheFile "$pkgVersion" "$repoName"
		writeCacheEntry "$cacheFile" "$newest" "$tracked" "$status" ||
			echo "Warning: cannot write cache entry $cacheFile" >&2
	done
}

lookupRepo="slackware64_current"
if [[ $installedOnly = false && $fileListUrl =~ /(slackware(64|arm)?-[A-Za-z0-9.]+)/ ]]; then
	lookupRepo="${BASH_REMATCH[1]//[-.]/_}"
fi
if [ "${#pending[@]}" -gt "$bulkThreshold" ]; then
	prefetchProjects "$lookupRepo"
fi

apiLockFd=-1
apiSlot=0

acquireApiSlot() {
	local slot
	for ((slot = 0; slot < apiConcurrency; slot++)); do
		exec {apiLockFd}>"$cacheDir/api-lock-$slot" 2>/dev/null || continue
		if flock -n "$apiLockFd"; then
			apiSlot="$slot"
			return 0
		fi
		exec {apiLockFd}>&-
		apiLockFd=-1
	done
	slot=$((RANDOM % apiConcurrency))
	exec {apiLockFd}>"$cacheDir/api-lock-$slot" 2>/dev/null || return 1
	flock -x "$apiLockFd" || return 1
	apiSlot="$slot"
	return 0
}

releaseApiSlot() {
	[ "$apiLockFd" -lt 0 ] || exec {apiLockFd}>&-
	apiLockFd=-1
}

awaitApiSlot() {
	local stampFile="$cacheDir/api-last-$apiSlot" lastUs=0 nowUs waitUs
	[ -f "$stampFile" ] && read -r lastUs <"$stampFile"
	[[ $lastUs =~ ^[0-9]+$ ]] || lastUs=0
	nowUs=$((10#${EPOCHREALTIME/[.,]/}))
	waitUs=$((delayUs - (nowUs - lastUs)))
	if [ "$waitUs" -gt 0 ] && [ "$waitUs" -le "$delayUs" ]; then
		sleep "$(printf '%d.%06d' $((waitUs / 1000000)) $((waitUs % 1000000)))"
		nowUs=$((10#${EPOCHREALTIME/[.,]/}))
	fi
	printf '%s\n' "$nowUs" >"$stampFile" 2>/dev/null || :
}

binaryArtifactRe='win32|win64|windows|macos|darwin|solaris|android|\.exe'
archiveExtRe='\.(tar\.(gz|bz2|xz|lz|zst)|tgz|tbz2?|txz|zip)'

archiveVersion() {
	local __file="$2" __pkgLen="$3" __value
	__value="${__file%.tar.*}"
	[ "$__value" = "$__file" ] && __value="${__file%.*}"
	printf -v "$1" '%s' "${__value:__pkgLen+1}"
}

pickArchive() {
	local __out="$1" listing="$2" pkg="$3" want="$4"
	local pkgRe cand candVer best=""
	reEscape pkgRe "$pkg"
	printf -v "$__out" ''
	while read -r cand; do
		[ -n "$cand" ] || continue
		[[ ${cand,,} =~ $binaryArtifactRe ]] && continue
		archiveVersion candVer "$cand" "${#pkg}"
		normalizeVersion candVer "$candVer"
		[ "$candVer" = "$want" ] || continue
		if [ -z "$best" ] || { [[ $best != *.tar.* ]] && [[ $cand == *.tar.* ]]; }; then
			best="$cand"
		fi
	done < <(printf '%s' "$listing" |
		grep -oiE "$pkgRe-[0-9][A-Za-z0-9._+-]*($archiveExtRe)" | sort -u)
	printf -v "$__out" '%s' "$best"
}

pickVersionDir() {
	local __out="$1" listing="$2" pkg="$3" want="$4"
	local pkgRe dir series best=""
	reEscape pkgRe "$pkg"
	printf -v "$__out" ''
	while read -r dir; do
		dir="${dir#*\"}"
		dir="${dir%%/*}"
		[ -n "$dir" ] || continue
		series="$dir"
		[[ ${series,,} == "${pkg,,}-"* ]] && series="${series:${#pkg}+1}"
		normalizeVersion series "$series"
		if [ "$want" = "$series" ] || [[ $want == "$series".* ]]; then
			best="$dir"
		fi
	done < <(printf '%s' "$listing" |
		grep -oiE "href=\"([0-9]|$pkgRe-)[A-Za-z0-9._-]*/\"")
	printf -v "$__out" '%s' "$best"
}

listingUrlOf() {
	local __url="$2"
	[[ ${__url##*/} == *.* ]] || __url="${__url%/}/"
	printf -v "$1" '%s' "$__url"
}

fetchGit() {
	local url="$1" dest="$2" pkg="$3" want="$4"
	url="${url%/}"
	url="${url%.git}"
	local pkgRe tag
	reEscape pkgRe "$pkg"
	tag=$(GIT_TERMINAL_PROMPT=0 timeout 60 git ls-remote --tags --refs "$url" 2>/dev/null |
		awk -v want="$want" -v pkgRe="$pkgRe" '
			{
				tag = $2
				sub(/^refs\/tags\//, "", tag)
				key = tolower(tag)
				sub("^" tolower(pkgRe) "[-_.]", "", key)
				sub(/^(v|ver|rel|release)[-_.]?/, "", key)
				gsub(/[_-]/, ".", key)
				if (key == want) { print tag; exit }
			}')
	[ -n "$tag" ] || return 1

	local archive="$pkg-$want.tar.gz"
	GIT_TERMINAL_PROMPT=0 timeout 600 git clone --quiet --depth 1 \
		--branch "$tag" "$url" "$dest/.checkout" >/dev/null 2>&1 || return 1
	if ! (cd "$dest/.checkout" &&
		git archive --format=tar.gz --prefix="$pkg-$want/" -o "../$archive" HEAD) 2>/dev/null; then
		rm -rf "$dest/.checkout"
		return 1
	fi
	rm -rf "$dest/.checkout"
	echo "$archive"
}

fetchTarball() {
	local fileUrl="$1" dest="$2" name="${3:-}"
	[ -n "$name" ] || urlBasename name "$fileUrl"
	[ -n "$name" ] || return 1
	httpGet 600 -o "$dest/$name" "$fileUrl" 2>/dev/null || return 1
	echo "$name"
}

fetchPypi() {
	local name sdist
	urlBasename name "$1"
	sdist=$(jsonField "https://pypi.org/pypi/$name/$4/json" \
		'.urls[]? | select(.packagetype=="sdist") | .url')
	[ -n "$sdist" ] || return 1
	fetchTarball "$sdist" "$2"
}

fetchGem() {
	local name
	urlBasename name "$1"
	fetchTarball "https://rubygems.org/downloads/$name-$4.gem" "$2"
}

fetchSourceForge() {
	local url="$1" host proj file name
	urlHost host "$url"
	if [[ $host == *.sourceforge.* ]] && [[ $host != downloads.sourceforge.* ]]; then
		proj="${host%%.*}"
	elif [[ $url == */projects/* ]]; then
		proj="${url#*/projects/}"
		proj="${proj%%/*}"
	else
		proj="${url#*://*/}"
		proj="${proj%%/*}"
	fi
	[ -n "$proj" ] || return 1
	file=$(jsonField "https://sourceforge.net/projects/$proj/best_release.json" \
		'.release.filename // empty')
	[ -n "$file" ] || return 1
	urlBasename name "$file"
	local fileVer
	archiveVersion fileVer "$name" "${#3}"
	normalizeVersion fileVer "$fileVer"
	[ "$fileVer" = "$4" ] || return 1
	fetchTarball "https://sourceforge.net/projects/$proj/files$file/download" "$2" "$name"
}

fetchFromDir() {
	local url="$1" dest="$2" pkg="$3" want="$4"
	local listingUrl listing file sub
	listingUrlOf listingUrl "$url"
	listing=$(httpGet 90 "$listingUrl" 2>/dev/null) || return 1
	[ -n "$listing" ] || return 1
	pickArchive file "$listing" "$pkg" "$want"
	if [ -z "$file" ]; then
		pickVersionDir sub "$listing" "$pkg" "$want"
		[ -n "$sub" ] || return 1
		listingUrl="${listingUrl%/}/$sub/"
		listing=$(httpGet 90 "$listingUrl" 2>/dev/null) || return 1
		pickArchive file "$listing" "$pkg" "$want"
	fi
	[ -n "$file" ] || return 1
	fetchTarball "${listingUrl%/}/$file" "$dest"
}

fetchInto() {
	local url="$1" dest="$2" pkg="$3" want="$4"
	local host
	urlHost host "$url"

	local handler
	case "$host" in
	*.sourceforge.net | *.sourceforge.io | sourceforge.net | sourceforge.io)
		handler=fetchSourceForge
		;;
	*github* | *gitlab* | *codeberg* | *invent.kde* | *salsa* | *code.videolan* | \
		*gitweb* | *lovelyhq* | *forge.slackware* | *adelielinux* | sr.ht | *.sr.ht | git.*)
		handler=fetchGit
		;;
	pypi.org | pypi.python.org) handler=fetchPypi ;;
	rubygems.org) handler=fetchGem ;;
	*)
		case "$url" in
		http://* | https://* | ftp://*) handler=fetchFromDir ;;
		*) return 1 ;;
		esac
		;;
	esac

	local tmp artifact
	tmp=$(mktemp -d "$resultsDir/fetch.XXXXXX") || return 1
	if artifact=$("$handler" "$url" "$tmp" "$pkg" "$want") &&
		[ -n "$artifact" ] && [ -s "$tmp/$artifact" ]; then
		local old
		for old in "$dest/$pkg"-[0-9]*; do
			[ -f "$old" ] || continue
			[ "${old##*/}" = "$artifact" ] && continue
			[[ ${old##*/} =~ ($archiveExtRe|\.gem)$ ]] && rm -f "$old"
		done
		if cp -a "$tmp/$artifact" "$dest/$artifact"; then
			rm -rf "$tmp"
			printf '%s' "$artifact"
			return 0
		fi
	fi
	rm -rf "$tmp"
	return 1
}

buildPackage() {
	local token="$1" pkg pkgVersion newest url
	IFS="$fieldSep" read -r pkg pkgVersion newest url <<<"$token"

	local -a matches=("$sourceDir"/*/"$pkg"/"$pkg.SlackBuild")
	local sb="${matches[0]-}"
	if [ ! -e "$sb" ]; then
		sb=$(find "$sourceDir" -type f -name "$pkg.SlackBuild" 2>/dev/null | head -n1)
	fi
	if [ -z "$sb" ] || [ ! -e "$sb" ]; then
		printStatus "$yellow" build "$pkg: no $pkg.SlackBuild found under $sourceDir"
		return 2
	fi
	local dir="${sb%/*}"

	local want artifact="" buildVersion=""
	normalizeVersion want "$newest"
	if [ -n "$url" ]; then
		if artifact=$(fetchInto "$url" "$dir" "$pkg" "$want"); then
			printStatus "$green" fetch "$pkg: fetched $artifact -> $dir"
			buildVersion="$newest"
		else
			printStatus "$yellow" fetch "$pkg: no $newest release found at $url (keeping existing sources)"
		fi
	else
		printStatus "$yellow" fetch "$pkg: no upstream link on file (keeping existing sources)"
	fi

	local rc
	if [ -n "$buildVersion" ]; then
		printStatus "$cyan" build "$pkg: building $pkgVersion -> $newest ($sb)"
		(cd "$dir" && VERSION="$buildVersion" bash "./$pkg.SlackBuild")
		rc=$?
	else
		printStatus "$cyan" build "$pkg: rebuilding existing sources, still $pkgVersion not $newest ($sb)"
		(cd "$dir" && bash "./$pkg.SlackBuild")
		rc=$?
	fi
	if [ "$rc" -eq 0 ]; then
		printStatus "$green" build "$pkg: build succeeded"
	else
		printStatus "$red" build "$pkg: build FAILED (exit $rc)"
		return 1
	fi
	return 0
}

statusColorOf() {
	local __rest="${statusColors#*"|$2="}"
	if [ "$__rest" = "$statusColors" ]; then
		printf -v "$1" '%s' "$yellow"
	else
		printf -v "$1" '%s' "${__rest%%|*}"
	fi
}

processOne() {
	local token="$1"
	local pkgName pkgVersion repoName
	IFS="$fieldSep" read -r pkgName pkgVersion repoName <<<"$token"
	local cacheEntryFile=""
	[ -z "$repoName" ] || cacheFileOf cacheEntryFile "$pkgVersion" "$repoName"
	local newest="" tracked="" slackStatus="" status=""

	if [ -z "$cacheEntryFile" ] || ! readCacheEntry "$cacheEntryFile"; then
		local response="" httpCode="" link="" curlRc=1 apiShape=""
		newest="" tracked="" slackStatus=""
		if acquireApiSlot; then
			awaitApiSlot
			if [ -z "$repoName" ]; then
				link=$(httpGet 15 --no-location -o /dev/null -w '%{http_code} %{redirect_url}' --get \
					"$repologyHost/tools/project-by" --data-urlencode "repo=$lookupRepo" \
					--data-urlencode "name_type=binname" --data-urlencode "target_page=api_v1_project" \
					--data-urlencode "name=$pkgName" 2>/dev/null)
				case "$link" in
				3??" "?*)
					urlBasename link "${link#* }"
					printf -v link '%b' "${link//%/\\x}"
					pickProject repoName "$pkgName" "$link"
					writeLinkEntry "$pkgName" "$repoName"
					;;
				404" "*)
					pickProject repoName "$pkgName" ""
					writeLinkEntry "$pkgName" "$repoName"
					;;
				200" "*) pickProject repoName "$pkgName" "" ;;
				esac
				if [ -n "$repoName" ]; then
					cacheFileOf cacheEntryFile "$pkgVersion" "$repoName"
					sleep "$delay"
				fi
			fi
			if [ -n "$repoName" ]; then
				response=$(httpGet 15 -w '\n%{http_code}' "$repologyHost/api/v1/project/$repoName" 2>/dev/null)
				curlRc=$?
			fi
			releaseApiSlot
		fi
		httpCode="${response##*$'\n'}"
		response="${response%$'\n'*}"
		if [ "$curlRc" -eq 0 ] && [ "$httpCode" = "200" ]; then
			readLines apiShape newest tracked slackStatus < <(jq -r --arg v "$pkgVersion" '
				if type != "array" then "invalid"
				else
					("array",
						([.[] | select(.status == "newest")][0].version // ""),
						(if length > 0 then "yes" else "no" end),
						([.[] | select((.repo | startswith("slackware")) and .version == $v)][0].status // ""))
				end' <<<"$response" 2>/dev/null)
		fi
		if [ "$apiShape" = "array" ]; then
			writeCacheEntry "$cacheEntryFile" "$newest" "$tracked" "$slackStatus" ||
				echo "Warning: cannot write cache entry $cacheEntryFile" >&2
		else
			status="failed"
			newest="?"
		fi
	fi

	if [ -z "$status" ]; then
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
			local normRepo normNewest order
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

	printf '%s%s%s%s%s%s%s\n' \
		"$status" "$fieldSep" "$pkgName" "$fieldSep" "$pkgVersion" "$fieldSep" "$newest" >>"$resultsFile"

	local statusColor note=""
	statusColorOf statusColor "$status"
	if [ "$status" = "snapshot" ]; then
		note="  ($slackStatus on Repology)"
	fi
	printStatus "$statusColor" "$status" "$pkgName ($pkgVersion -> $newest)${note}"
}

statusColors="|"
for row in "${statusRows[@]}"; do
	IFS='|' read -r rowName rowColor _ <<<"$row"
	statusColors+="$rowName=$rowColor|"
done

export -f processOne acquireApiSlot releaseApiSlot awaitApiSlot printStatus readLines \
	normalizeVersion normalizeName versionCompare statusColorOf cacheFileOf readCacheEntry writeCacheEntry httpGet \
	writeLinkEntry pickProject urlBasename
export repologyHost lookupRepo userAgent delay delayUs useCache cacheTtl cacheSchema cacheEnd cacheDir cacheEntriesDir
export apiConcurrency apiLockFd apiSlot runStartTs resultsFile fieldSep tagWidth reset yellow statusColors

printf '%s\n' "${toProcess[@]}" |
	xargs -d '\n' -P "$jobs" -n "$batchSize" \
		bash -c 'set -uo pipefail; for token; do processOne "$token"; done' _
workersRc=$?

declare -A upstreamUrlOf
if [ "$buildEnabled" = true ] && [ -n "$upstreamFile" ]; then
	while IFS=$'\t' read -r pkg url || [ -n "$pkg" ]; do
		[ "$pkg" = "package" ] && continue
		[ -n "$pkg" ] && [ -n "$url" ] && upstreamUrlOf["$pkg"]="$url"
	done <"$upstreamFile"
fi

declare -A statusCount
buildTokens=()
recorded=0
while IFS="$fieldSep" read -r status pkgName pkgVersion newest || [ -n "$status" ]; do
	[ -n "$status" ] || continue
	recorded=$((recorded + 1))
	statusCount[$status]=$((${statusCount[$status]:-0} + 1))
	if [ "$buildEnabled" = true ] && [ "$status" = "outdated" ]; then
		buildTokens+=("$pkgName$fieldSep$pkgVersion$fieldSep$newest$fieldSep${upstreamUrlOf[$pkgName]:-}")
	fi
done <"$resultsFile"

buildFailures=0
notBuilt=0
if [ ${#buildTokens[@]} -gt 0 ]; then
	echo
	echo -e "${bold}${cyan}Fetching + building ${#buildTokens[@]} outdated package(s) from $sourceDir...${reset}"
	for token in "${buildTokens[@]}"; do
		buildPackage "$token"
		case $? in
		0) ;;
		2) notBuilt=$((notBuilt + 1)) ;;
		*) buildFailures=$((buildFailures + 1)) ;;
		esac
	done
fi

summaryLabels=()
declare -A labelCount labelColor
accounted=0
for row in "${statusRows[@]}"; do
	IFS='|' read -r rowName rowColor rowLabel <<<"$row"
	if [[ ! -v labelCount[$rowLabel] ]]; then
		summaryLabels+=("$rowLabel")
		labelCount[$rowLabel]=0
		labelColor[$rowLabel]="$rowColor"
	fi
	labelCount[$rowLabel]=$((labelCount[$rowLabel] + ${statusCount[$rowName]:-0}))
	accounted=$((accounted + ${statusCount[$rowName]:-0}))
done

summary=""
for label in "${summaryLabels[@]}"; do
	summary+=", ${labelColor[$label]}${labelCount[$label]} ${label}${reset}"
done

echo
echo -e "${bold}Summary:${reset} $recorded of $total packages checked${summary}."

incomplete=false
if [ "$recorded" -ne "$total" ]; then
	echo -e "${red}$((total - recorded)) package(s) produced no result at all -- a worker died. Rerun.${reset}" >&2
	incomplete=true
fi
if [ "$accounted" -ne "$recorded" ]; then
	echo -e "${red}$((recorded - accounted)) result(s) had a status missing from the summary table.${reset}" >&2
	incomplete=true
fi
if [ "$workersRc" -ne 0 ]; then
	echo -e "${red}The package workers exited with status $workersRc.${reset}" >&2
	incomplete=true
fi
if [ "${statusCount[failed]:-0}" -gt 0 ]; then
	echo -e "${red}Failed lookups are not cached; rerun to retry, or reduce -r / raise -d if rate-limited.${reset}"
fi
if [ "$notBuilt" -gt 0 ]; then
	echo -e "${yellow}${notBuilt} package(s) had no local SlackBuild and were not built.${reset}" >&2
fi
if [ "$buildFailures" -gt 0 ]; then
	echo -e "${red}${buildFailures} package(s) failed to build.${reset}" >&2
fi

if [ "$incomplete" = true ] || [ "$buildFailures" -gt 0 ] || [ "$notBuilt" -gt 0 ]; then
	exit 1
fi
