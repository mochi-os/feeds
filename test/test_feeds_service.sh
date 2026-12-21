#!/bin/bash
# Copyright © 2026 Mochisoft OÜ
# SPDX-License-Identifier: AGPL-3.0-only
# This file is part of Mochi, licensed under the GNU AGPL v3 with the
# Mochi Application Interface Exception - see license.txt and license-exception.md.

# The feeds service's delete as another app calls it, through the test app's
# test_service_permission action: a feed of the caller's own goes, from its
# feeds and from the directory, and a feed the caller only subscribes to is
# refused, staying with its owner and the subscription with the caller. The
# login app's consent page calls it for a home feed it made when the sign-in
# then went no further.
#
# feeds/read and feeds/write are restricted, so the consent dialog cannot
# grant them: the run grants them to the test app for the administrator
# through the apps app, as the app settings page does, and revokes at the end
# what it granted.

CURL="/home/alistair/mochi/claude/scripts/curl.sh"
# Python run with -c takes modules from the working directory before its own.
export PYTHONSAFEPATH=1

PASSED=0
FAILED=0
GRANTED=()
MINE=""
THEIRS=""
USED=""

pass() {
    echo "[PASS] $1"
    ((PASSED++)) || true
}

fail() {
    echo "[FAIL] $1: $2"
    ((FAILED++)) || true
}

# json EXPRESSION: the expression of the JSON read from stdin, as d; empty
# for an answer that is not JSON.
json() {
    python3 -c "import sys, json
try:
    d = json.load(sys.stdin)
    print($1)
except Exception:
    print('')"
}

# service FUNCTION [ARGUMENT]: a call of the feeds service by the test app,
# as the administrator.
service() {
    local data="service=feeds&function=$1"
    [ $# -gt 1 ] && data="$data&argument=$2"
    "$CURL" -a admin -X POST -d "$data" "/test/test_service_permission"
}

# listed FEED: whether the feeds service lists the feed as the caller's.
listed() {
    service list | json "'$1' in [f['id'] for f in d['result']]"
}

# directory FEED: whether the directory holds the feed.
directory() {
    "$CURL" -a admin -X GET "/feeds/-/directory/search?search=$1" | json "any(e.get('id') == '$1' for e in d['data'])"
}

# held AUTH FEED: the owner flags of the feed among the user's feeds, owned
# and subscribed: [] where the user holds none.
held() {
    "$CURL" -a "$1" -X GET "/feeds/-/information" | json "[bool(f.get('owner')) for f in d['data']['feeds'] if f['id'] == '$2']"
}

cleanup() {
    if [ -n "$THEIRS" ]; then
        "$CURL" -a admin -X POST "/feeds/$THEIRS/-/unsubscribe" > /dev/null
        "$CURL" -a user -X POST "/feeds/$THEIRS/-/delete" > /dev/null
    fi
    if [ -n "$MINE" ] && [ "$(held admin "$MINE")" == "[True]" ]; then
        "$CURL" -a admin -X POST "/feeds/$MINE/-/delete" > /dev/null
    fi
    if [ -n "$USED" ]; then
        "$CURL" -a admin -X POST "/feeds/$USED/-/delete" > /dev/null
    fi
    for permission in "${GRANTED[@]}"; do
        "$CURL" -a admin -X POST -d "app=test&permission=$permission&enabled=false" "/apps/-/permissions/set" > /dev/null
    done
}
trap cleanup EXIT

echo "=============================================="
echo "Feeds Service Test Suite"
echo "=============================================="

for permission in feeds/read feeds/write; do
    HELD=$("$CURL" -a admin -X GET "/apps/-/permissions/list?app=test" | json "any(p['permission'] == '$permission' and p['granted'] for p in d['data']['permissions'])")
    if [ "$HELD" != "True" ]; then
        ANSWER=$("$CURL" -a admin -X POST -d "app=test&permission=$permission&enabled=true" "/apps/-/permissions/set")
        case "$ANSWER" in
            *granted*) GRANTED+=("$permission") ;;
            *) echo "ERROR: could not grant $permission to the test app: $ANSWER" >&2; exit 1 ;;
        esac
    fi
done

echo ""
echo "--- A feed of the caller's own ---"

RESULT=$(service create "Service test feed")
MINE=$(echo "$RESULT" | json "d['result']['id']")
if [ -n "$MINE" ]; then
    pass "The service makes a feed (id: $MINE)"
else
    fail "The service makes a feed" "$RESULT"
    exit 1
fi

if [ "$(listed "$MINE")" == "True" ] && [ "$(directory "$MINE")" == "True" ]; then
    pass "The feed is listed, and in the directory"
else
    fail "The feed is listed, and in the directory" "listed $(listed "$MINE"), directory $(directory "$MINE")"
fi

RESULT=$(service delete "$MINE")
if [ "$(echo "$RESULT" | json "d['result']")" == "True" ]; then
    pass "The service deletes the caller's feed"
else
    fail "The service deletes the caller's feed" "$RESULT"
fi

if [ "$(listed "$MINE")" == "False" ] && [ "$(directory "$MINE")" == "False" ] && [ "$(held admin "$MINE")" == "[]" ]; then
    pass "The feed is gone: from the list, the directory and the user's feeds"
else
    fail "The feed is gone" "listed $(listed "$MINE"), directory $(directory "$MINE"), held $(held admin "$MINE")"
fi

RESULT=$(service delete "not-a-feed")
if [ "$(echo "$RESULT" | json "d['result']")" == "False" ]; then
    pass "An id that is no feed is refused"
else
    fail "An id that is no feed is refused" "$RESULT"
fi

echo ""
echo "--- A feed of the caller's own that has been used ---"

RESULT=$(service create "Service test used feed")
USED=$(echo "$RESULT" | json "d['result']['id']")
if [ -n "$USED" ]; then
    pass "The service makes a feed (id: $USED)"
else
    fail "The service makes a feed" "$RESULT"
fi

POSTED=$("$CURL" -a admin -X POST -F "body=Kept by its owner" "/feeds/$USED/-/post/create" | json "d['data']['id']")
if [ -n "$POSTED" ]; then
    pass "A post is made in it"
else
    fail "A post is made in it" "no post id"
fi

RESULT=$(service delete "$USED")
if [ "$(echo "$RESULT" | json "d['result']")" == "False" ]; then
    pass "The service refuses to delete a feed with a post"
else
    fail "The service refuses to delete a feed with a post" "$RESULT"
fi

if [ "$(listed "$USED")" == "True" ] && [ "$(held admin "$USED")" == "[True]" ]; then
    pass "The used feed stays, with its owner"
else
    fail "The used feed stays" "listed $(listed "$USED"), held $(held admin "$USED")"
fi
"$CURL" -a admin -X POST "/feeds/$USED/-/delete" > /dev/null
USED=""

RESULT=$(service create "Service test followed feed")
USED=$(echo "$RESULT" | json "d['result']['id']")
"$CURL" -a user -X POST "/feeds/$USED/-/subscribe" > /dev/null
if [ "$(held user "$USED")" == "[False]" ]; then
    pass "Another user subscribes to a new feed of the caller's"
else
    fail "Another user subscribes to a new feed of the caller's" "held $(held user "$USED")"
fi

RESULT=$(service delete "$USED")
if [ "$(echo "$RESULT" | json "d['result']")" == "False" ] && [ "$(held admin "$USED")" == "[True]" ]; then
    pass "The service refuses to delete a feed with another subscriber, and it stays"
else
    fail "The service refuses to delete a feed with another subscriber" "$RESULT, held $(held admin "$USED")"
fi
"$CURL" -a user -X POST "/feeds/$USED/-/unsubscribe" > /dev/null
"$CURL" -a admin -X POST "/feeds/$USED/-/delete" > /dev/null
USED=""

echo ""
echo "--- A feed of someone else's ---"

RESULT=$("$CURL" -a user -X POST -H "Content-Type: application/json" -d '{"name":"Service test other feed","privacy":"public"}' "/feeds/-/create")
THEIRS=$(echo "$RESULT" | json "d['data']['id']")
if [ -n "$THEIRS" ]; then
    pass "Another user makes a public feed (id: $THEIRS)"
else
    fail "Another user makes a public feed" "$RESULT"
    exit 1
fi

"$CURL" -a admin -X POST "/feeds/$THEIRS/-/subscribe" > /dev/null
for _ in $(seq 50); do
    [ "$(held admin "$THEIRS")" == "[False]" ] && break
    sleep 0.2
done
if [ "$(held admin "$THEIRS")" == "[False]" ]; then
    pass "The caller subscribes to it, holding it as a feed not its own"
else
    fail "The caller subscribes to it" "held $(held admin "$THEIRS")"
    exit 1
fi

RESULT=$(service delete "$THEIRS")
if [ "$(echo "$RESULT" | json "d['result']")" == "False" ]; then
    pass "The service refuses to delete a feed the caller does not own"
else
    fail "The service refuses to delete a feed the caller does not own" "$RESULT"
fi

if [ "$(held admin "$THEIRS")" == "[False]" ] && [ "$(held user "$THEIRS")" == "[True]" ] && [ "$(directory "$THEIRS")" == "True" ]; then
    pass "The feed stays: with its owner, in the directory, and subscribed by the caller"
else
    fail "The feed stays" "caller $(held admin "$THEIRS"), owner $(held user "$THEIRS"), directory $(directory "$THEIRS")"
fi

echo ""
echo "=============================================="
echo "Results: $PASSED passed, $FAILED failed"
echo "=============================================="

[ "$FAILED" -eq 0 ]
