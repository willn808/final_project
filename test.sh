#!/bin/bash
# End-to-end tests using curl only.
#
#   ./test.sh                                  # dev stack on http://localhost:1142
#   BASE_URL=http://localhost:1142 ./test.sh   # any other server
#   SKIP_SEARCH=1 ./test.sh                    # skip every /search check
#
# The search checks can be adapted to the data that is loaded:
#   SEARCH_WORD (default happy), TYPO_QUERY (default hapy), TYPO_EXPECT (default happy)
set -e

BASE_URL="${BASE_URL:-http://localhost:1142}"
BASE_URL="${BASE_URL%/}"
SKIP_SEARCH="${SKIP_SEARCH:-0}"
SEARCH_WORD="${SEARCH_WORD:-happy}"
TYPO_QUERY="${TYPO_QUERY:-hapy}"
TYPO_EXPECT="${TYPO_EXPECT:-happy}"
CURL_TIMEOUT="${CURL_TIMEOUT:-120}"

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
BODY="$TMP_DIR/body.html"
HEADERS="$TMP_DIR/headers.txt"
JAR="$TMP_DIR/cookies.txt"
JAR2="$TMP_DIR/cookies2.txt"
: > "$BODY"
: > "$HEADERS"
: > "$JAR"
: > "$JAR2"

pass() {
    echo "PASS: $1"
}

fail() {
    echo "FAIL: $1"
    exit 1
}

# request <description> <expected status> <curl arguments...>
request() {
    local name="$1"
    local expected="$2"
    shift 2
    local code
    : > "$BODY"
    : > "$HEADERS"
    code=$(curl -s --max-time "$CURL_TIMEOUT" -o "$BODY" -D "$HEADERS" -w '%{http_code}' "$@" || true)
    if [ "$code" = "$expected" ]; then
        pass "$name (HTTP $code)"
    else
        fail "$name: expected HTTP $expected, got HTTP $code"
    fi
}

# redirects_to <description> <path>
redirects_to() {
    local name="$1"
    local path="$2"
    if grep -Eqi "^location: (https?://[^/]+)?${path}[[:space:]]*\$" "$HEADERS"; then
        pass "$name"
    else
        fail "$name: no redirect to $path"
    fi
}

# body_has <description> <fixed string>
body_has() {
    local name="$1"
    local needle="$2"
    if grep -qF -- "$needle" "$BODY"; then
        pass "$name"
    else
        fail "$name: page does not contain: $needle"
    fi
}

# body_lacks <description> <fixed string>
body_lacks() {
    local name="$1"
    local needle="$2"
    if grep -qF -- "$needle" "$BODY"; then
        fail "$name: page must not contain: $needle"
    else
        pass "$name"
    fi
}

USERNAME="test_${RANDOM}${RANDOM}${RANDOM}"
PASSWORD="pw_${RANDOM}${RANDOM}${RANDOM}"
MARKER="marker${RANDOM}${RANDOM}${RANDOM}"
INJECTION="' OR '1'='1' --"

echo "Testing $BASE_URL as $USERNAME"

echo "--- routes while logged out ---"
request "GET /" 200 "$BASE_URL/"
body_has "menu has Home" 'href="/"'
body_has "menu has Search" 'href="/search"'
body_has "menu has Login when logged out" 'href="/login"'
body_has "menu has Create account when logged out" 'href="/create_account"'
body_lacks "menu hides Logout when logged out" 'href="/logout"'
body_lacks "menu hides Create message when logged out" 'href="/create_message"'

request "GET /login" 200 "$BASE_URL/login"
body_has "login form uses a password input" 'type="password"'

request "GET /create_account" 200 "$BASE_URL/create_account"
body_has "create account form uses a password input" 'type="password"'

request "GET /create_message redirects when logged out" 302 "$BASE_URL/create_message"
redirects_to "create_message sends logged out users to /login" "/login"

request "GET /logout while logged out" 302 "$BASE_URL/logout"
redirects_to "logout redirects to /" "/"

echo "--- create account ---"
request "create account with empty fields" 200 \
    --data-urlencode "username=" \
    --data-urlencode "password=" \
    --data-urlencode "password2=" \
    "$BASE_URL/create_account"
body_has "empty fields are rejected" "required"

request "create account with mismatched passwords" 200 \
    --data-urlencode "username=$USERNAME" \
    --data-urlencode "password=$PASSWORD" \
    --data-urlencode "password2=${PASSWORD}x" \
    "$BASE_URL/create_account"
body_has "mismatched passwords are rejected" "Passwords do not match"

request "create account $USERNAME" 302 -c "$JAR" -b "$JAR" \
    --data-urlencode "username=$USERNAME" \
    --data-urlencode "password=$PASSWORD" \
    --data-urlencode "password2=$PASSWORD" \
    "$BASE_URL/create_account"
redirects_to "create account redirects to /" "/"

request "GET / after creating the account" 200 -c "$JAR" -b "$JAR" "$BASE_URL/"
body_has "new account is logged in" 'href="/logout"'
body_has "menu shows the username" "$USERNAME"

request "create the same account again" 200 \
    --data-urlencode "username=$USERNAME" \
    --data-urlencode "password=$PASSWORD" \
    --data-urlencode "password2=$PASSWORD" \
    "$BASE_URL/create_account"
body_has "duplicate username is rejected" "already taken"

echo "--- logout ---"
request "GET /logout" 302 -c "$JAR" -b "$JAR" "$BASE_URL/logout"
redirects_to "logout redirects to /" "/"
request "GET / after logout" 200 -c "$JAR" -b "$JAR" "$BASE_URL/"
body_has "menu has Login after logout" 'href="/login"'
body_lacks "menu hides Logout after logout" 'href="/logout"'

echo "--- login ---"
request "login with a wrong password" 200 -c "$JAR2" -b "$JAR2" \
    --data-urlencode "username=$USERNAME" \
    --data-urlencode "password=wrong_$PASSWORD" \
    "$BASE_URL/login"
body_has "wrong password shows an error" "Incorrect username or password"
request "GET / after the wrong password" 200 -c "$JAR2" -b "$JAR2" "$BASE_URL/"
body_lacks "wrong password does not log in" 'href="/logout"'

request "login with a SQL injection string" 200 -c "$JAR2" -b "$JAR2" \
    --data-urlencode "username=$INJECTION" \
    --data-urlencode "password=$INJECTION" \
    "$BASE_URL/login"
body_has "SQL injection login shows the normal error" "Incorrect username or password"
request "GET / after the SQL injection login" 200 -c "$JAR2" -b "$JAR2" "$BASE_URL/"
body_lacks "SQL injection does not log in" 'href="/logout"'

request "login with the correct password" 302 -c "$JAR" -b "$JAR" \
    --data-urlencode "username=$USERNAME" \
    --data-urlencode "password=$PASSWORD" \
    "$BASE_URL/login"
redirects_to "login redirects to /" "/"

request "GET / while logged in" 200 -c "$JAR" -b "$JAR" "$BASE_URL/"
body_has "menu has Logout when logged in" 'href="/logout"'
body_has "menu has Create message when logged in" 'href="/create_message"'
body_lacks "menu hides Login when logged in" 'href="/login"'
body_lacks "menu hides Create account when logged in" 'href="/create_account"'
body_has "menu shows the username when logged in" "$USERNAME"

echo "--- create message ---"
request "GET /create_message while logged in" 200 -c "$JAR" -b "$JAR" "$BASE_URL/create_message"

request "post an empty message" 200 -c "$JAR" -b "$JAR" \
    --data-urlencode "text=   " \
    "$BASE_URL/create_message"
body_has "empty message is rejected" "Message cannot be empty"

request "post a message" 302 -c "$JAR" -b "$JAR" \
    --data-urlencode "text=test message <b>$MARKER</b> '; DROP TABLE tweets; --" \
    "$BASE_URL/create_message"
redirects_to "create_message redirects to /" "/"

request "GET / after posting" 200 -c "$JAR" -b "$JAR" "$BASE_URL/"
body_has "new message is on the home page" "$MARKER"
body_has "message text is HTML-escaped" "&lt;b&gt;$MARKER&lt;/b&gt;"
body_lacks "message text is not rendered as HTML" "<b>$MARKER"
body_has "message shows its author" "@$USERNAME"

echo "--- pagination ---"
request "GET /?page=2" 200 "$BASE_URL/?page=2"
body_has "page 2 links back to page 1" "page=1"
request "GET /?page=abc" 200 "$BASE_URL/?page=abc"
request "GET /?page=999999" 200 "$BASE_URL/?page=999999"

if [ "$SKIP_SEARCH" = "1" ]; then
    echo "SKIP: all /search checks (SKIP_SEARCH=1)"
else
    echo "--- search ---"
    request "GET /search" 200 "$BASE_URL/search"
    body_has "search page has a query box" 'name="q"'

    request "GET /search?q=$SEARCH_WORD" 200 -G \
        --data-urlencode "q=$SEARCH_WORD" \
        "$BASE_URL/search"
    body_has "search results are highlighted" "<mark>"

    request "GET /search?q=$SEARCH_WORD&page=2" 200 -G \
        --data-urlencode "q=$SEARCH_WORD" \
        --data-urlencode "page=2" \
        "$BASE_URL/search"
    body_has "search page 2 links back to page 1" "page=1"

    request "GET /search?q=$TYPO_QUERY" 200 -G \
        --data-urlencode "q=$TYPO_QUERY" \
        "$BASE_URL/search"
    body_has "misspelled search shows a suggestion" "Did you mean"
    body_has "suggestion links to $TYPO_EXPECT" "q=$TYPO_EXPECT"

    request "GET /search with stop words only" 200 -G \
        --data-urlencode "q=the" \
        "$BASE_URL/search"
    body_has "stop word search shows a friendly message" "Try more specific words"

    request "GET /search with a SQL injection string" 200 -G \
        --data-urlencode "q='; DROP TABLE tweets; --" \
        "$BASE_URL/search"
    body_has "SQL injection search returns the normal page" 'name="q"'

    request "GET /search with a second SQL injection string" 200 -G \
        --data-urlencode "q=$INJECTION" \
        "$BASE_URL/search"
    body_has "second SQL injection search returns the normal page" 'name="q"'
fi

echo "--- final checks ---"
request "GET / still works after the injection attempts" 200 -c "$JAR" -b "$JAR" "$BASE_URL/"
body_has "the posted message is still there" "$MARKER"
request "final logout" 302 -c "$JAR" -b "$JAR" "$BASE_URL/logout"
redirects_to "final logout redirects to /" "/"

echo "ALL TESTS PASSED"
