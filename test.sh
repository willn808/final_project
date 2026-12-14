#!/bin/bash
# End-to-end tests using curl only.
#
#   ./test.sh                                  # dev stack on http://localhost:1142
#   BASE_URL=http://localhost:1142 ./test.sh   # any other server
#   SKIP_SEARCH=1 ./test.sh                    # skip every /search check
#   TEST_STALE_SESSION=1 ./test.sh             # DEV ONLY: also delete the test account with
#                                              # docker compose + psql and replay its cookie
#
# The search checks can be adapted to the data that is loaded:
#   SEARCH_WORD (default happy), TYPO_QUERY (default hapy), TYPO_EXPECT (default happy)
#
# Every run creates two accounts and three messages on the server it tests.
set -e

BASE_URL="${BASE_URL:-http://localhost:1142}"
BASE_URL="${BASE_URL%/}"
SKIP_SEARCH="${SKIP_SEARCH:-0}"
TEST_STALE_SESSION="${TEST_STALE_SESSION:-0}"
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
JAR3="$TMP_DIR/cookies3.txt"
: > "$BODY"
: > "$HEADERS"
: > "$JAR"
: > "$JAR2"
: > "$JAR3"

pass() {
    echo "PASS: $1"
}

fail() {
    echo "FAIL: $1"
    exit 1
}

# repeat <character> <count>
repeat() {
    printf "%${2}s" "" | tr ' ' "$1"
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
EMOJI_MARKER="emoji${RANDOM}${RANDOM}${RANDOM}"
ENTITY_MARKER="entity${RANDOM}${RANDOM}${RANDOM}"
INJECTION="' OR '1'='1' --"
GARBAGE_COOKIE="this.is.not-a-signed-cookie"
LONG_NAME=$(repeat u 300)
LONG_PASSWORD=$(repeat p 5000)
LONG_MESSAGE=$(repeat m 1001)
LONG_QUERY=$(repeat a 2000)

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

request "POST /create_message while logged out" 302 \
    --data-urlencode "text=hello" \
    "$BASE_URL/create_message"
redirects_to "logged out POST to create_message goes to /login" "/login"

request "GET /logout while logged out" 302 "$BASE_URL/logout"
redirects_to "logout redirects to /" "/"

echo "--- error pages ---"
request "GET an address that does not exist" 404 "$BASE_URL/no_such_page_$MARKER"
body_has "404 page explains the problem" "Page not found"
body_has "404 page keeps the Home link" 'href="/"'
body_has "404 page keeps the Search link" 'href="/search"'
body_has "404 page keeps the Login link" 'href="/login"'

request "POST / gets the styled error page" 405 \
    --data-urlencode "x=1" \
    "$BASE_URL/"
body_has "405 page explains the problem" "Method not allowed"
body_has "405 page keeps the menu" 'href="/search"'

request "POST /search gets the styled error page" 405 \
    --data-urlencode "q=$SEARCH_WORD" \
    "$BASE_URL/search"
body_has "405 page for /search keeps the menu" 'href="/search"'

request "POST /logout gets the styled error page" 405 \
    --data-urlencode "x=1" \
    "$BASE_URL/logout"
body_has "405 page for /logout keeps the menu" 'href="/search"'

echo "--- broken session cookie ---"
request "GET / with a garbage session cookie" 200 -b "session=$GARBAGE_COOKIE" "$BASE_URL/"
body_has "garbage cookie is treated as logged out" 'href="/login"'
body_lacks "garbage cookie does not log in" 'href="/logout"'
request "GET /create_message with a garbage session cookie" 302 -b "session=$GARBAGE_COOKIE" "$BASE_URL/create_message"
redirects_to "garbage cookie is sent to /login" "/login"

echo "--- create account ---"
request "create account with empty fields" 200 \
    --data-urlencode "username=" \
    --data-urlencode "password=" \
    --data-urlencode "password2=" \
    "$BASE_URL/create_account"
body_has "empty fields are rejected" "both password fields are required"

request "POST /create_account without any form field" 200 \
    --data-urlencode "unrelated=1" \
    "$BASE_URL/create_account"
body_has "missing fields are rejected" "both password fields are required"

request "create account with NUL bytes as the username" 200 \
    --data "username=%00%00&password=x&password2=x" \
    "$BASE_URL/create_account"
body_has "NUL-only username is rejected" "both password fields are required"

request "create account with a 300 character username" 200 \
    --data-urlencode "username=$LONG_NAME" \
    --data-urlencode "password=$PASSWORD" \
    --data-urlencode "password2=$PASSWORD" \
    "$BASE_URL/create_account"
body_has "long username is rejected" "at most 50 characters"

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

request "create an account with an emoji username and a 5000 character password" 302 \
    --data "username=${USERNAME}%F0%9F%98%80&password=${LONG_PASSWORD}&password2=${LONG_PASSWORD}" \
    "$BASE_URL/create_account"
redirects_to "emoji account redirects to /" "/"

request "log in to the emoji account with the 5000 character password" 302 \
    --data "username=${USERNAME}%F0%9F%98%80&password=${LONG_PASSWORD}" \
    "$BASE_URL/login"
redirects_to "emoji login redirects to /" "/"

echo "--- logout ---"
request "GET /logout" 302 -c "$JAR" -b "$JAR" "$BASE_URL/logout"
redirects_to "logout redirects to /" "/"
request "GET / after logout" 200 -c "$JAR" -b "$JAR" "$BASE_URL/"
body_has "menu has Login after logout" 'href="/login"'
body_lacks "menu hides Logout after logout" 'href="/logout"'

echo "--- login ---"
request "POST /login without any form field" 200 \
    --data-urlencode "unrelated=1" \
    "$BASE_URL/login"
body_has "missing login fields show the normal error" "Incorrect username or password"

request "login with a 300 character username and a 5000 character password" 200 \
    --data-urlencode "username=$LONG_NAME" \
    --data-urlencode "password=$LONG_PASSWORD" \
    "$BASE_URL/login"
body_has "very long login shows the normal error" "Incorrect username or password"

request "login with NUL bytes" 200 \
    --data "username=%00${USERNAME}&password=%00" \
    "$BASE_URL/login"
body_has "NUL byte login shows the normal error" "Incorrect username or password"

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

request "GET a missing page while logged in" 404 -c "$JAR" -b "$JAR" "$BASE_URL/no_such_page_$MARKER"
body_has "404 page keeps the Logout link when logged in" 'href="/logout"'

echo "--- create message ---"
request "GET /create_message while logged in" 200 -c "$JAR" -b "$JAR" "$BASE_URL/create_message"

request "post an empty message" 200 -c "$JAR" -b "$JAR" \
    --data-urlencode "text=   " \
    "$BASE_URL/create_message"
body_has "empty message is rejected" "Message cannot be empty"

request "POST /create_message without any form field" 200 -c "$JAR" -b "$JAR" \
    --data-urlencode "unrelated=1" \
    "$BASE_URL/create_message"
body_has "missing message field is rejected" "Message cannot be empty"

request "post a 1001 character message" 200 -c "$JAR" -b "$JAR" \
    --data-urlencode "text=$LONG_MESSAGE" \
    "$BASE_URL/create_message"
body_has "too long message is rejected" "at most 1000 characters"

request "post a message" 302 -c "$JAR" -b "$JAR" \
    --data-urlencode "text=test message <b>$MARKER</b> '; DROP TABLE tweets; --" \
    "$BASE_URL/create_message"
redirects_to "create_message redirects to /" "/"

request "post a message with an emoji and a NUL byte" 302 -c "$JAR" -b "$JAR" \
    --data "text=${EMOJI_MARKER}%20%F0%9F%98%80%00" \
    "$BASE_URL/create_message"
redirects_to "emoji message redirects to /" "/"

request "post a message with & < > and entity-like text" 302 -c "$JAR" -b "$JAR" \
    --data-urlencode "text=$ENTITY_MARKER fish & chips <i>italic</i> &amp; AT&T &copy 2024" \
    "$BASE_URL/create_message"
redirects_to "entity message redirects to /" "/"

request "GET / after posting" 200 -c "$JAR" -b "$JAR" "$BASE_URL/"
body_has "new message is on the home page" "$MARKER"
body_has "message text is HTML-escaped" "&lt;b&gt;$MARKER&lt;/b&gt;"
body_lacks "message text is not rendered as HTML" "<b>$MARKER"
body_has "message shows its author" "@$USERNAME"
body_has "emoji message is on the home page" "$EMOJI_MARKER"
body_has "stored entities are decoded once and typed text comes back unchanged" \
    "$ENTITY_MARKER fish &amp; chips &lt;i&gt;italic&lt;/i&gt; &amp;amp; AT&amp;T &amp;copy 2024"
body_lacks "the ampersand is not escaped twice" "$ENTITY_MARKER fish &amp;amp; chips"
body_lacks "decoded text is not rendered as HTML" "<i>italic"

echo "--- pagination ---"
request "GET /?page=2" 200 "$BASE_URL/?page=2"
body_has "page 2 links back to page 1" "page=1"
request "GET /?page=abc" 200 "$BASE_URL/?page=abc"
request "GET /?page=999999" 200 "$BASE_URL/?page=999999"
request "GET /?page=-3" 200 "$BASE_URL/?page=-3"
request "GET /?page=0" 200 "$BASE_URL/?page=0"
request "GET /?page=1.5" 200 "$BASE_URL/?page=1.5"
request "GET /?page= with a NUL byte" 200 "$BASE_URL/?page=%00"
request "GET /?page= with a 30 digit number" 200 "$BASE_URL/?page=999999999999999999999999999999"
request "GET /?page= (empty)" 200 "$BASE_URL/?page="

if [ "$SKIP_SEARCH" = "1" ]; then
    echo "SKIP: all /search checks (SKIP_SEARCH=1)"
else
    echo "--- search ---"
    request "GET /search" 200 "$BASE_URL/search"
    body_has "search page has a query box" 'name="q"'

    request "GET /search?q= (empty)" 200 "$BASE_URL/search?q="
    body_has "empty search asks for words" "Enter one or more words"

    request "GET /search?q=$SEARCH_WORD" 200 -G \
        --data-urlencode "q=$SEARCH_WORD" \
        "$BASE_URL/search"
    body_has "search results are highlighted" "<mark>"

    request "GET /search?q=$SEARCH_WORD&page=2" 200 -G \
        --data-urlencode "q=$SEARCH_WORD" \
        --data-urlencode "page=2" \
        "$BASE_URL/search"
    body_has "search page 2 links back to page 1" "page=1"

    request "GET /search with page=abc" 200 -G \
        --data-urlencode "q=$SEARCH_WORD" \
        --data-urlencode "page=abc" \
        "$BASE_URL/search"
    body_has "bad search page falls back to page 1" "<mark>"

    request "GET /search with page=999999" 200 -G \
        --data-urlencode "q=$SEARCH_WORD" \
        --data-urlencode "page=999999" \
        "$BASE_URL/search"
    body_has "huge search page returns the normal page" 'name="q"'

    request "GET /search?q=$TYPO_QUERY" 200 -G \
        --data-urlencode "q=$TYPO_QUERY" \
        "$BASE_URL/search"
    body_has "misspelled search shows a suggestion" "Did you mean"
    body_has "suggestion links to $TYPO_EXPECT" "q=$TYPO_EXPECT"

    request "GET /search with stop words only" 200 -G \
        --data-urlencode "q=the" \
        "$BASE_URL/search"
    body_has "stop word search shows a friendly message" "Try more specific words"

    request "GET /search with punctuation only" 200 -G \
        --data-urlencode "q=!!! ??? ... &&& ---" \
        "$BASE_URL/search"
    body_has "punctuation search shows a friendly message" "Try more specific words"

    request "GET /search with emoji only" 200 "$BASE_URL/search?q=%F0%9F%98%80%F0%9F%8E%89"
    body_has "emoji search returns the normal page" 'name="q"'

    request "GET /search with NUL bytes" 200 "$BASE_URL/search?q=%00${SEARCH_WORD}%00"
    body_has "NUL bytes are removed from the query" "<mark>"

    request "GET /search with a 2000 character query" 200 -G \
        --data-urlencode "q=$LONG_QUERY" \
        "$BASE_URL/search"
    body_has "very long search returns the normal page" 'name="q"'

    request "GET /search with a quoted phrase" 200 -G \
        --data-urlencode "q=\"$SEARCH_WORD\"" \
        "$BASE_URL/search"
    body_has "quoted search is highlighted" "<mark>"

    request "GET /search with an unbalanced quote" 200 -G \
        --data-urlencode "q=\"$SEARCH_WORD or -" \
        "$BASE_URL/search"
    body_has "unbalanced quote returns the normal page" 'name="q"'

    request "GET /search with OR" 200 -G \
        --data-urlencode "q=$SEARCH_WORD OR zzzqqqxxx" \
        "$BASE_URL/search"
    body_has "OR search is highlighted" "<mark>"

    request "GET /search with an excluded word" 200 -G \
        --data-urlencode "q=$SEARCH_WORD -zzzqqqxxx" \
        "$BASE_URL/search"
    body_has "search with an excluded word is highlighted" "<mark>"

    request "GET /search with only an excluded word" 200 -G \
        --data-urlencode "q=-$SEARCH_WORD" \
        "$BASE_URL/search"
    body_has "exclusion-only search shows a friendly message" "Try more specific words"
    body_lacks "exclusion-only search runs no search" "<mark>"

    request "GET /search for the message with entities" 200 -G \
        --data-urlencode "q=$ENTITY_MARKER" \
        "$BASE_URL/search"
    body_has "the new message is found and highlighted" "<mark>"
    body_has "highlighted result decodes the ampersand" "fish &amp; chips"
    body_lacks "highlighted result does not escape the ampersand twice" "fish &amp;amp; chips"
    body_has "highlighted result keeps tags escaped" "&lt;i&gt;italic&lt;/i&gt;"
    body_lacks "highlighted result is not rendered as HTML" "<i>italic"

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

if [ "$TEST_STALE_SESSION" = "1" ]; then
    echo "--- stale session (development database only) ---"
    cp "$JAR" "$JAR3"
    (cd "$(dirname "$0")" && docker compose exec -T db psql -q -v ON_ERROR_STOP=1 -c "DELETE FROM credentials WHERE username = '$USERNAME'") || fail "could not delete the test account"
    request "GET / with the cookie of a deleted account" 200 -b "$JAR3" "$BASE_URL/"
    body_has "deleted account is shown the Login link" 'href="/login"'
    body_lacks "deleted account loses the Logout link" 'href="/logout"'
    request "GET /create_message with the cookie of a deleted account" 302 -b "$JAR3" "$BASE_URL/create_message"
    redirects_to "deleted account is sent to /login" "/login"
    request "POST /create_message with the cookie of a deleted account" 302 -b "$JAR3" \
        --data-urlencode "text=stale $MARKER" \
        "$BASE_URL/create_message"
    redirects_to "deleted account cannot post" "/login"
else
    echo "SKIP: stale session check (set TEST_STALE_SESSION=1 on the dev stack)"
fi

request "final logout" 302 -c "$JAR" -b "$JAR" "$BASE_URL/logout"
redirects_to "final logout redirects to /" "/"

echo "ALL TESTS PASSED"
