#!/bin/sh
set -u
export LC_ALL=C

die() {
    echo "pollution: $1" >&2
    exit 2
}

base=origin/main
old=
new=
while [ $# -gt 0 ]; do
    case $1 in
        --base) [ $# -ge 2 ] || die "--base needs a ref"; base=$2; shift 2 ;;
        --base=*) base=${1#--base=}; shift ;;
        --renamed) [ $# -ge 2 ] || die "--renamed needs OLD=NEW"; pair=$2; shift 2
            case $pair in ?*=?*) old=${pair%%=*}; new=${pair#*=} ;; *) die "--renamed needs OLD=NEW" ;; esac ;;
        *) die "unknown argument: $1" ;;
    esac
done

top=$(git rev-parse --show-toplevel) || die "not a git work tree"
cd "$top" || die "cannot enter $top"
commit=$(git rev-parse --verify --quiet "$base^{commit}") || die "unknown base ref: $base"
mb=$(git merge-base "$commit" HEAD) || die "no merge base with $base"

tmp=$(mktemp -d) || die "mktemp failed"
trap 'rm -rf "$tmp"' EXIT
trap 'exit 2' HUP INT TERM

index=$(git rev-parse --git-path index) || die "no index"
if [ -f "$index" ]; then
    cp -p "$index" "$tmp/index" || die "cannot copy the index"
fi
GIT_INDEX_FILE=$tmp/index
export GIT_INDEX_FILE
git add -A >/dev/null || die "git add failed"
git diff --cached --name-status -z -M --no-ext-diff "$mb" -- >"$tmp/status" || die "git diff failed"
tr '\0' '\n' <"$tmp/status" >"$tmp/names" || die "cannot read the file list"

cat >"$tmp/lex.awk" <<'AWK'
function push(m) { sp++; st[sp] = m; depth[sp] = 0 }
function pop() { if (sp > 0) sp-- }
function emit(t, id) {
    n++
    line[n] = NR
    cid[n] = id
    text[n] = t
    if (t ~ /[Hh][Tt][Tt][Pp][Ss]?:\/\/[A-Za-z0-9\[]/) url[id] = 1
}
function odd_backslash(s,    k) {
    k = 0
    while (length(s) > k && substr(s, length(s) - k, 1) == "\\") k++
    return k % 2
}
function skip_char(s, i) {
    if (match(substr(s, i), /^\047(\\.[^\047]*|[^\047\\]+)\047/) && RLENGTH <= 12) return i + RLENGTH
    return i + 1
}
function clike(s,    i, len, m, c, two, p, at, pre, h) {
    len = length(s)
    i = 1
    if (cont) {
        emit(s, cont)
        if (!odd_backslash(s)) cont = 0
        return
    }
    while (i <= len) {
        m = sp ? st[sp] : "code"
        c = substr(s, i, 1)
        two = substr(s, i, 2)
        if (m == "block") {
            p = index(substr(s, i), "*/")
            if (!p) { emit(substr(s, i), blockid); return }
            emit(substr(s, i, p + 1), blockid)
            i += p + 1
            pop()
        } else if (m == "raw") {
            p = index(substr(s, i), rawend)
            if (!p) return
            i += p - 1 + length(rawend)
            pop()
        } else if (m == "str") {
            if (c == "\\") i += 2
            else if (lang == "blood" && two == "$$") i += 2
            else if (lang == "blood" && two == "${") { push("interp"); i += 2 }
            else { if (c == "\"") pop(); i++ }
        } else if (two == "//") {
            emit(substr(s, i), ++ids)
            if (lang == "c" && odd_backslash(s)) cont = ids
            return
        } else if (two == "/*") {
            push("block")
            blockid = ++ids
            at = i
            p = index(substr(s, i + 2), "*/")
            if (!p) { emit(substr(s, at), blockid); return }
            emit(substr(s, at, p + 3), blockid)
            i += p + 3
            pop()
        } else if (c == "\"") {
            pre = substr(s, 1, i - 1)
            if (lang == "blood" && match(pre, /(^|[^A-Za-z0-9_])b?r#*$/)) {
                h = substr(pre, RSTART)
                sub(/^[^#]*/, "", h)
                rawend = "\"" h
                push("raw")
            } else push("str")
            i++
        } else if (c == "\047") {
            i = skip_char(s, i)
        } else {
            if (m == "interp") {
                if (c == "{") depth[sp]++
                else if (c == "}") { if (depth[sp] == 0) pop(); else depth[sp]-- }
            }
            i++
        }
    }
    if (lang == "c" && sp && st[sp] == "str" && !odd_backslash(s)) pop()
}
function shell(s,    i, len, m, c, two, prev, rest, word, dash) {
    len = length(s)
    if (nhere) {
        word = s
        if (heredash[1]) sub(/^\t+/, "", word)
        if (word == here[1]) {
            for (i = 1; i < nhere; i++) { here[i] = here[i + 1]; heredash[i] = heredash[i + 1] }
            nhere--
        }
        return
    }
    i = 1
    while (i <= len) {
        m = sp ? st[sp] : "code"
        c = substr(s, i, 1)
        two = substr(s, i, 2)
        if (m == "sq") { if (c == "\047") pop(); i++; continue }
        if (m == "ansi") {
            if (c == "\\") i += 2
            else { if (c == "\047") pop(); i++ }
            continue
        }
        if (c == "\\") { i += 2; continue }
        if (substr(s, i, 3) == "$((") { push("arith"); i += 3; continue }
        if (two == "$(") { push("sub"); i += 2; continue }
        if (two == "${") { push("param"); i += 2; continue }
        if (c == "`") { if (m == "tick") pop(); else push("tick"); i++; continue }
        if (m == "dq") { if (c == "\"") pop(); i++; continue }
        if (c == "\"") { push("dq"); i++; continue }
        if (two == "$\047") { push("ansi"); i += 2; continue }
        if (c == "\047") { push("sq"); i++; continue }
        if (m == "param") { if (c == "}") pop(); i++; continue }
        if (m == "arith") {
            if (two == "))") { pop(); i += 2; continue }
            if (c == "(") push("arith1")
            i++
            continue
        }
        if (m == "arith1") {
            if (c == "(") push("arith1")
            else if (c == ")") pop()
            i++
            continue
        }
        if (two == "((") { push("arith"); i += 2; continue }
        if (c == "(") { push("paren"); i++; continue }
        if (c == ")") { if (m == "paren" || m == "sub") pop(); i++; continue }
        if (substr(s, i, 3) == "<<<") { i += 3; continue }
        if (two == "<<") {
            rest = substr(s, i + 2)
            if (match(rest, /^-?[ \t]*[\\"\047]?[A-Za-z_][A-Za-z0-9_.-]*[\047"]?/)) {
                word = substr(rest, 1, RLENGTH)
                i += 2 + RLENGTH
                dash = (substr(word, 1, 1) == "-")
                sub(/^-?[ \t]*[\\"\047]?/, "", word)
                sub(/[\047"]$/, "", word)
                nhere++
                here[nhere] = word
                heredash[nhere] = dash
                continue
            }
        }
        if (c == "#") {
            prev = i > 1 ? substr(s, i - 1, 1) : " "
            if (prev ~ /[ \t;&|()<>`]/) { emit(substr(s, i), ++ids); return }
        }
        i++
    }
}
function yaml(s,    i, len, c, prev, before, ind) {
    match(s, /^ */)
    ind = RLENGTH
    if (inblock) {
        if (s ~ /^[ \t]*$/) return
        if (ind > blockind) { shell(s); return }
        inblock = 0
        sp = 0
        nhere = 0
    }
    len = length(s)
    i = 1
    while (i <= len) {
        c = substr(s, i, 1)
        if (yq == "\"") {
            if (c == "\\") i += 2
            else { if (c == "\"") yq = ""; i++ }
            continue
        }
        if (yq == "\047") {
            if (substr(s, i, 2) == "\047\047") i += 2
            else { if (c == "\047") yq = ""; i++ }
            continue
        }
        if (c == "\"" || c == "\047") {
            before = substr(s, 1, i - 1)
            sub(/[ \t]+$/, "", before)
            if (before == "" || before ~ /[:\[{,?-]$/ || before ~ /(^|[ \t])[!&][^ \t]*$/) yq = c
        } else if (c == "#") {
            prev = i > 1 ? substr(s, i - 1, 1) : " "
            if (prev == " " || prev == "\t") {
                emit(substr(s, i), ++ids)
                s = substr(s, 1, i - 1)
                break
            }
        }
        i++
    }
    if (yq == "" && s ~ /(^|[:-])[ \t]+([!&][^ \t]*[ \t]+)?[|>][-+0-9]*[ \t]*$/) {
        inblock = 1
        blockind = ind
        if (s ~ /^ *- +[^ ].*:[ \t]/) { match(s, /^ *- +/); blockind = RLENGTH }
        sp = 0
        nhere = 0
    }
}
function xml(s,    p, q) {
    while (s != "") {
        if (xm == "comment") {
            p = index(s, "-->")
            if (!p) { emit(s, blockid); return }
            emit(substr(s, 1, p + 2), blockid)
            s = substr(s, p + 3)
            xm = ""
        } else if (xm == "cdata") {
            p = index(s, "]]>")
            if (!p) return
            s = substr(s, p + 3)
            xm = ""
        } else {
            p = index(s, "<!--")
            q = index(s, "<![CDATA[")
            if (q && (!p || q < p)) { s = substr(s, q + 9); xm = "cdata" }
            else if (p) {
                blockid = ++ids
                xm = "comment"
                q = index(substr(s, p + 4), "-->")
                if (!q) { emit(substr(s, p), blockid); return }
                emit(substr(s, p, q + 6), blockid)
                s = substr(s, p + q + 6)
                xm = ""
            } else return
        }
    }
}
{
    sub(/\r$/, "")
    if (lang == "blood" || lang == "c") clike($0)
    else if (lang == "xml") xml($0)
    else if (NR == 1 && /^#!/) next
    else if (lang == "yaml") yaml($0)
    else shell($0)
}
END {
    for (k = 1; k <= n; k++) {
        t = text[k]
        gsub(/\t/, " ", t)
        sub(/ +$/, "", t)
        printf "%d\t%d\t%s\n", line[k], (cid[k] in url), t
    }
}
AWK

cat >"$tmp/judge.awk" <<'AWK'
function swap(s, from,    out, low, p) {
    out = ""
    low = tolower(s)
    from = tolower(from)
    while ((p = index(low, from)) > 0) {
        out = out substr(s, 1, p - 1) ENVIRON["POLLUTION_NEW"]
        s = substr(s, p + length(from))
        low = substr(low, p + length(from))
    }
    return out s
}
function norm(s) { return swap(swap(s, ENVIRON["POLLUTION_OLD"]), ENVIRON["POLLUTION_NEW"]) }
function body(s) { sub(/^[^\t]*\t[^\t]*\t/, "", s); sub(/^[ \t]+/, "", s); return s }
BEGIN { FS = "\t"; renamed = ENVIRON["POLLUTION_OLD"] != "" }
FILENAME == ARGV[1] {
    if ($0 ~ /^@@ /) {
        split($0, h, " ")
        for (j = 2; j <= 3; j++) {
            c = split(substr(h[j], 2), r, ",")
            count = c > 1 ? r[2] : 1
            for (k = 0; k < count; k++) {
                if (j == 2) removed[r[1] + k] = 1
                else added[r[1] + k] = 1
            }
        }
    }
    next
}
FILENAME == ARGV[2] {
    if (renamed && ($1 in removed)) pool[norm(body($0))]++
    next
}
($1 in added) && $2 == 0 {
    if (renamed) {
        key = norm(body($0))
        if (pool[key] > 0) { pool[key]--; next }
    }
    if ($1 != last) printf "%s:%d: added comment without a URL: %s\n", ENVIRON["POLLUTION_PATH"], $1, body($0)
    last = $1
}
AWK

language() {
    name=${1##*/}
    case $name in
        *.blood) echo blood ;;
        *.c|*.h|*.m) echo c ;;
        *.sh) echo shell ;;
        *.yml|*.yaml) echo yaml ;;
        *.plist|*.xml) echo xml ;;
        *)
            case ${name#.} in
                *.*) ;;
                *) first=$(head -n 1 "$2" | tr -d '\000')
                    case $first in
                        '#!'*) echo shell ;;
                        *) [ "$3" = 100755 ] && echo shell ;;
                    esac ;;
            esac ;;
    esac
}

found=$tmp/found
: >"$found"
while IFS= read -r status; do
    IFS= read -r from || die "bad file list"
    path=$from
    case $status in
        R*|C*) IFS= read -r path || die "bad file list" ;;
    esac
    case $status in
        D*) continue ;;
        A*|R*|C*)
            case $path in
                README.md) ;;
                *.[Mm][Dd])
                    if ! git cat-file -e "$mb:$path" 2>/dev/null; then
                        echo "$path:1: new .md file" >>"$found"
                    fi ;;
            esac ;;
    esac
    entry=$(git --literal-pathspecs ls-files -s -- "$path") || die "git ls-files failed"
    mode=${entry%% *}
    case $mode in 100*) ;; *) continue ;; esac
    git cat-file blob ":$path" >"$tmp/new" || die "cannot read $path"
    lang=$(language "$path" "$tmp/new" "$mode")
    [ -n "$lang" ] || continue
    git --literal-pathspecs diff --cached -M -U0 --text --no-color --no-ext-diff --no-textconv "$mb" -- "$from" "$path" >"$tmp/diff" || die "git diff failed on $path"
    awk -v lang="$lang" -f "$tmp/lex.awk" "$tmp/new" >"$tmp/newc" || die "cannot scan $path"
    : >"$tmp/oldc"
    case $status in
        A*) ;;
        *)
            if [ -n "$old" ]; then
                git cat-file blob "$mb:$from" >"$tmp/old" || die "cannot read $from at the base"
                awk -v lang="$lang" -f "$tmp/lex.awk" "$tmp/old" >"$tmp/oldc" || die "cannot scan $from"
            fi ;;
    esac
    POLLUTION_OLD=$old POLLUTION_NEW=$new POLLUTION_PATH=$path \
        awk -f "$tmp/judge.awk" "$tmp/diff" "$tmp/oldc" "$tmp/newc" >>"$found" || die "cannot judge $path"
done <"$tmp/names"

if [ -s "$found" ]; then
    cat "$found"
    exit 1
fi
exit 0
